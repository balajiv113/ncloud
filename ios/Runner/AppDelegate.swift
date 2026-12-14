import CryptoKit
import Flutter
import UIKit
import UniformTypeIdentifiers
import Network
import UserNotifications
import Photos
import workmanager_apple

@main
@objc class AppDelegate: FlutterAppDelegate {
  let flutterEngine = FlutterEngine(name: "ncloud")
  private(set) var folders: FolderSyncBridge?
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    WorkmanagerPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
      guard let registrar = registry.registrar(forPlugin: FolderSyncBridge.pluginKey) else {
        preconditionFailure("Could not register the background folder sync bridge.")
      }
      FolderSyncBridge.register(with: registrar)
    }
    if SystemAlbumTaskScheduler.backgroundSupported {
      WorkmanagerPlugin.registerBGProcessingTask(withIdentifier: AlbumBackupScheduling.identifier)
    }
    guard flutterEngine.run() else {
      preconditionFailure("Could not start the ncloud Flutter engine.")
    }
    // Flutter requires a running shell to install handlers. Do this synchronously
    // at launch, before the main thread can dispatch Dart's first channel call.
    guard let registrar = flutterEngine.registrar(forPlugin: FolderSyncBridge.pluginKey) else {
      preconditionFailure("Could not register the folder sync bridge.")
    }
    folders = FolderSyncBridge.install(with: registrar)
    GeneratedPluginRegistrant.register(with: flutterEngine)
    UNUserNotificationCenter.current().delegate = self
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func userNotificationCenter(_ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    if notification.request.identifier == "ncloud.backup.progress" {
      if #available(iOS 14.0, *) { completionHandler([.list]) }
      else { completionHandler([.alert]) }
    } else {
      super.userNotificationCenter(center, willPresent: notification, withCompletionHandler: completionHandler)
    }
  }

  final class FolderSyncBridge: NSObject, FlutterPlugin, UIDocumentPickerDelegate {
    static let pluginKey = "NcloudFolderSyncBridge"
    private weak var controller: UIViewController?
    private let channel: FlutterMethodChannel
    private let queue: DispatchQueue
    // Copies off the phone run apart from everything else and from each other, so
    // one very large video does not hold up the small files behind it.
    private let copyQueue = DispatchQueue(label: "app.ncloud.folder-copy", attributes: .concurrent)
    private lazy var photoWatcher = PhotoLibraryWatcher { [weak self] in
      DispatchQueue.main.async { self?.channel.invokeMethod("mediaChanged", arguments: nil) }
    }
    private var pickerResult: FlutterResult?
    private var cleanupTask: UIBackgroundTaskIdentifier = .invalid

    private func endCleanupCheck() {
      guard cleanupTask != .invalid else { return }
      UIApplication.shared.endBackgroundTask(cleanupTask)
      cleanupTask = .invalid
    }
    private let manager = FileManager.default
    private let albums = AlbumBackupService()
    private let scheduling = AlbumBackupScheduling()
    private let runLock = AccountSyncRunLock()
    private let stagingDirectory: URL?
    private var staging: URL {
      stagingDirectory ?? manager.temporaryDirectory.appendingPathComponent("ncloud-sync-staging", isDirectory: true)
    }

    private init(messenger: FlutterBinaryMessenger, queue: DispatchQueue, stagingDirectory: URL?) {
      self.queue = queue
      self.stagingDirectory = stagingDirectory
      channel = FlutterMethodChannel(name: "app.ncloud/folder_sync",
                                     binaryMessenger: messenger)
      super.init()
    }

    static func register(with registrar: FlutterPluginRegistrar) {
      _ = install(with: registrar)
    }

    static func install(with registrar: FlutterPluginRegistrar,
                        messenger: FlutterBinaryMessenger? = nil,
                        stagingDirectory: URL? = nil,
                        queue: DispatchQueue = DispatchQueue(label: "app.ncloud.folder-sync")) -> FolderSyncBridge {
      let bridge = FolderSyncBridge(messenger: messenger ?? registrar.messenger(), queue: queue,
                                    stagingDirectory: stagingDirectory)
      registrar.addMethodCallDelegate(bridge, channel: bridge.channel)
      registrar.publish(bridge)
      return bridge
    }

    func attach(presenter: UIViewController) { controller = presenter }

    func detachFromEngine(for registrar: FlutterPluginRegistrar) {
      endCleanupCheck()
      channel.setMethodCallHandler(nil)
      controller = nil
      pickerResult?(FlutterError(code: "cancelled", message: "The Flutter engine stopped.", details: nil))
      pickerResult = nil
      albums.cancelExports()
      // Retain the bridge until queued native transfers have settled. A new
      // engine must not acquire its account while a Files write is still active.
      queue.async { self.runLock.releaseAll() }
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
      let arguments = call.arguments as? [String: Any] ?? [:]
      // The whole photo library as one list, answered the way Android answers it,
      // so the app shows the phone's photos the same on both.
      switch call.method {
      case "importFreeBytes":
        let info = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        result(info?[.systemFreeSize] as? NSNumber)
        return
      case "appVersion":
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        result("\(version) (\(build))")
        return
      case "beginCleanupCheck":
        endCleanupCheck()
        cleanupTask = UIApplication.shared.beginBackgroundTask(withName: "Verify backed-up originals") { [weak self] in
          self?.endCleanupCheck()
        }
        result(cleanupTask != .invalid)
        return
      case "endCleanupCheck":
        endCleanupCheck()
        result(nil)
        return
      case "backupNotificationPermission":
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in
          DispatchQueue.main.async { result(nil) }
        }
        return
      case "backupNotification":
        let content = UNMutableNotificationContent()
        content.title = arguments["title"] as? String ?? "nCloud backup"
        content.body = arguments["detail"] as? String ?? ""
        if #available(iOS 15.0, *) { content.interruptionLevel = .passive }
        let alert = UNNotificationRequest(identifier: "ncloud.backup.progress", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(alert) { _ in
          DispatchQueue.main.async { result(nil) }
        }
        return
      case "mediaAccess":
        photoWatcher.start()
        result(["status": PhonePhotoList.status()])
        return
      case "mediaRequest":
        PhonePhotoList.request { status in
          DispatchQueue.main.async {
            self.photoWatcher.start()
            result(["status": status])
          }
        }
        return
      case "mediaThumbnail":
        let id = arguments["id"] as? String ?? ""
        let size = (arguments["size"] as? NSNumber)?.intValue ?? 256
        PhonePhotoList.thumbnail(id: id, size: size) { data in
          DispatchQueue.main.async {
            result(data.map { FlutterStandardTypedData(bytes: $0) } ??
              FlutterError(code: "media_thumbnail", message: "The photo has no thumbnail.", details: nil))
          }
        }
        return
      case "mediaImage":
        let id = arguments["id"] as? String ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
          PhonePhotoList.imageData(id: id) { data in
            DispatchQueue.main.async {
              result(data.map { ["bytes": FlutterStandardTypedData(bytes: $0)] })
            }
          }
        }
        return
      case "mediaFavorite", "mediaTrash":
        let trash = call.method == "mediaTrash"
        let ids = trash ? arguments["ids"] as? [String] : (arguments["id"] as? String).map { [$0] }
        let favorite = arguments["favorite"] as? Bool
        guard let ids, ids.count == 1, trash || favorite != nil,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).firstObject else {
          result(FlutterError(code: "photos_changed", message: "Photo is no longer available.", details: nil))
          return
        }
        PHPhotoLibrary.shared().performChanges({
          if trash { PHAssetChangeRequest.deleteAssets([asset] as NSArray) }
          else if let favorite { PHAssetChangeRequest(for: asset).isFavorite = favorite }
        }) { success, error in
          DispatchQueue.main.async {
            if let error, (error as NSError).code != PHPhotosError.userCancelled.rawValue {
              result(Self.flutterError(error))
            } else if trash { result(success ? ids : []) }
            else { result(success) }
          }
        }
        return
      case "mediaPlayable":
        let id = arguments["id"] as? String ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
          PhonePhotoList.playablePath(id: id) { path in
            DispatchQueue.main.async { result(path) }
          }
        }
        return
      case "mediaOriginal":
        let id = arguments["id"] as? String ?? ""
        copyQueue.async {
          do {
            try self.manager.createDirectory(at: self.staging, withIntermediateDirectories: true)
            let destination = try self.newStage(create: false)
            PhonePhotoList.writeOriginal(id: id, to: destination) { error in
              DispatchQueue.main.async {
                if let error = error {
                  try? self.manager.removeItem(at: destination)
                  result(Self.flutterError(error))
                } else {
                  result(destination.path)
                }
              }
            }
          } catch {
            DispatchQueue.main.async { result(Self.flutterError(error)) }
          }
        }
        return
      case "mediaList":
        let offset = (arguments["offset"] as? NSNumber)?.intValue ?? 0
        let limit = (arguments["limit"] as? NSNumber)?.intValue ?? 2000
        DispatchQueue.global(qos: .userInitiated).async {
          let page = PhonePhotoList.page(offset: offset, limit: limit)
          DispatchQueue.main.async { result(page) }
        }
        return
      default:
        break
      }
      if call.method == "albums" {
        guard controller != nil else {
          result(FlutterError(code: "photos_permission",
            message: "Open ncloud to grant Full Access and choose a Photos album.", details: nil))
          return
        }
        albums.requestAlbums { outcome in
          DispatchQueue.main.async {
            switch outcome {
            case .success(let value): result(value)
            case .failure(let error): result(Self.flutterError(error))
            }
          }
        }
        return
      }
      let schedulingMethods = ["acquire", "release", "albumBackgroundSupported", "scheduleAlbums", "cancelAlbums"]
      if schedulingMethods.contains(call.method) {
        do {
          switch call.method {
          case "albumBackgroundSupported":
            result(SystemAlbumTaskScheduler.backgroundSupported)
          case "acquire", "release":
            guard let account = arguments["account"] as? String, !account.isEmpty else {
              throw AlbumBackupError(code: "sync_lock", message: "An account is required for the backup lock.")
            }
            if call.method == "acquire" { result(try runLock.acquire(account: account)) }
            else { runLock.release(account: account); result(nil) }
          case "scheduleAlbums":
            try scheduling.schedule(earliestSeconds: (arguments["earliestSeconds"] as? NSNumber)?.doubleValue ?? 900,
                                    requiresCharging: arguments["requiresCharging"] as? Bool ?? false)
            result(nil)
          default: scheduling.cancel(); result(nil)
          }
        } catch { result(Self.flutterError(error)) }
        return
      }
      if call.method == "pick" {
        guard pickerResult == nil, let controller = controller else {
          result(FlutterError(code: "busy", message: "Folder picker unavailable.", details: nil))
          return
        }
        pickerResult = result
        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
          picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        } else {
          picker = UIDocumentPickerViewController(documentTypes: ["public.folder"], in: .open)
        }
        picker.delegate = self
        picker.view.accessibilityLabel = NSLocalizedString("Choose a backup folder", comment: "Backup directory picker")
        picker.allowsMultipleSelection = false
        controller.present(picker, animated: true)
        return
      }
      if call.method == "conditions" {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let charging = UIDevice.current.batteryState == .charging ||
          UIDevice.current.batteryState == .full
        let monitor = NWPathMonitor()
        var completed = false
        let finish: (Bool) -> Void = { wifi in
          guard !completed else { return }
          completed = true
          monitor.cancel()
          DispatchQueue.main.async { result(["wifi": wifi, "charging": charging]) }
        }
        monitor.pathUpdateHandler = { path in
          finish(path.status == .satisfied && path.usesInterfaceType(.wifi))
        }
        monitor.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { finish(false) }
        return
      }
      guard ["list", "export", "deleteListed", "stage", "import", "discard", "clearStaging"].contains(call.method) else {
        result(FlutterMethodNotImplemented)
        return
      }
      (call.method == "export" ? copyQueue : queue).async {
        do {
          let args = call.arguments as? [String: Any] ?? [:]
          try self.manager.createDirectory(at: self.staging, withIntermediateDirectories: true)
          let value: Any?
          if call.method == "stage" {
            value = try self.newStage().path
          } else if call.method == "discard" {
            let file = try self.stageFile(args["staged"] as? String)
            if self.manager.fileExists(atPath: file.path) { try self.manager.removeItem(at: file) }
            value = nil
          } else if call.method == "clearStaging" {
            for file in try self.manager.contentsOfDirectory(at: self.staging, includingPropertiesForKeys: nil) {
              try self.manager.removeItem(at: file)
            }
            value = nil
          } else if let token = args["token"] as? String, token.hasPrefix("photos:") {
            guard let path = args["path"] as? [String] else { throw self.failure() }
            try self.validate(path)
            switch call.method {
            case "list": value = try self.albums.list(token: token, path: path)
            case "deleteListed":
              guard let names = args["names"] as? [String], !names.isEmpty else { throw self.failure() }
              value = try self.albums.deleteListed(token: token, names: names)
            case "export":
              guard let version = args["version"] as? String else {
                throw AlbumBackupError(code: "photos_changed", message: "Refresh the album before exporting its originals.")
              }
              // PhotoKit requires a nonexistent destination and owns only this unique partial.
              let destination: URL
              if let into = args["into"] as? String {
                // Dart named the file so it can watch it grow; PhotoKit needs it absent.
                destination = try self.stageFile(into)
                try? self.manager.removeItem(at: destination)
              } else {
                destination = try self.newStage(create: false)
              }
              let exported = try self.albums.export(token: token, path: path, version: version,
                                                    destination: destination)
              // Photos writes the original itself, so the fingerprint is worked
              // out right after, natively, while the file is still cached.
              do {
                value = ["path": exported, "sha1": try sha1Hex(of: URL(fileURLWithPath: exported))]
              } catch {
                try? self.manager.removeItem(at: destination)
                throw error
              }
            default:
              throw AlbumBackupError(code: "photos_read_only", message: "Photos albums are read-only backup sources.")
            }
          } else {
            guard let token = args["token"] as? String,
                  let data = Data(base64Encoded: token),
                  let path = args["path"] as? [String] else { throw self.failure() }
            try self.validate(path)
            var stale = false
            let root = try URL(resolvingBookmarkData: data, options: [.withoutUI],
                               relativeTo: nil, bookmarkDataIsStale: &stale)
            guard !stale, root.startAccessingSecurityScopedResource() else { throw self.failure() }
            defer { root.stopAccessingSecurityScopedResource() }
            let coordinator = NSFileCoordinator()
            var coordinationError: NSError?
            var operationError: Error?
            var output: Any?
            // Coordinate the selected tree with its Files provider; access is held
            // only for this operation, never as an unrestricted filesystem grant.
            let operation: (URL) -> Void = { coordinated in
              do {
                switch call.method {
                case "list":
                  let directory = coordinated
                  let files = try self.manager.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])
                  guard files.count <= 100000 else { throw self.failure() }
                  output = try files.map { try self.metadata($0) }
                case "export":
                  let source = coordinated
                  let before = try self.metadata(source)
                  guard let size = args["size"] as? NSNumber,
                        let modified = args["modified"] as? NSNumber,
                        before["directory"] as? Bool == false,
                        before["size"] as? Int64 == size.int64Value,
                        before["modified"] as? Int64 == modified.int64Value else { throw self.failure() }
                  let temp = try (args["into"] as? String).map { try self.stageFile($0) } ?? self.newStage()
                  do {
                    let sha1 = try self.copyBytes(source, temp)
                    let after = try self.metadata(source)
                    guard after["size"] as? Int64 == size.int64Value,
                          after["modified"] as? Int64 == modified.int64Value else { throw self.failure() }
                    output = ["path": temp.path, "sha1": sha1]
                  } catch {
                    try? self.manager.removeItem(at: temp)
                    throw error
                  }
                default:
                  guard !path.isEmpty else { throw self.failure() }
                  let temp = try self.stageFile(args["staged"] as? String)
                  var parent = coordinated
                  for component in path.dropLast() {
                    parent.appendPathComponent(component, isDirectory: true)
                    if !self.manager.fileExists(atPath: parent.path) {
                      try self.manager.createDirectory(at: parent, withIntermediateDirectories: false)
                    }
                    let info = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard info.isDirectory == true, info.isSymbolicLink != true else { throw self.failure() }
                  }
                  let destination = parent.appendingPathComponent(path.last!)
                  // copyItem fails if the destination exists. Never use replace,
                  // remove, or a truncating write on a user-selected destination.
                  try self.manager.copyItem(at: temp, to: destination)
                  output = try self.metadata(destination)
                }
              } catch { operationError = error }
            }
            if call.method == "import" {
              coordinator.coordinate(writingItemAt: root, options: [], error: &coordinationError,
                                     byAccessor: operation)
            } else {
              let source = try self.resolve(root, path)
              coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError,
                                     byAccessor: operation)
            }
            if let error = operationError { throw error }
            if let error = coordinationError { throw error }
            value = output
          }
          DispatchQueue.main.async { result(value) }
        } catch {
          DispatchQueue.main.async {
            result(Self.flutterError(error))
          }
        }
      }
    }

    private static func flutterError(_ error: Error) -> FlutterError {
      if let error = error as? AlbumBackupError {
        return FlutterError(code: error.code, message: error.message, details: nil)
      }
      return FlutterError(code: "folder_access",
        message: "Folder access or transfer failed. Check permission and free space; reselect the folder if needed.",
        details: nil)
    }

    private func failure() -> NSError {
      NSError(domain: "ncloud.folder-sync", code: 1,
              userInfo: [NSLocalizedDescriptionKey: "Folder access or source revision changed."])
    }

    private func validate(_ path: [String]) throws {
      guard path.count <= 64, path.allSatisfy({
        !$0.isEmpty && $0 != "." && $0 != ".." &&
          !$0.contains("/") && !$0.contains("\\") &&
          !$0.unicodeScalars.contains(where: { $0.value < 32 })
      }) else { throw failure() }
    }

    private func resolve(_ root: URL, _ path: [String]) throws -> URL {
      var file = root
      for component in path {
        file.appendPathComponent(component)
        let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw failure() }
      }
      return file
    }

    private func metadata(_ file: URL) throws -> [String: Any] {
      let values = try file.resourceValues(forKeys: [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
      guard values.isSymbolicLink != true,
            values.isDirectory == true || values.isRegularFile == true else { throw failure() }
      return ["name": file.lastPathComponent, "directory": values.isDirectory == true,
              "size": Int64(values.fileSize ?? 0),
              "modified": Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)]
    }

    /// When a staged file was made. New files carry it in their name, because the
    /// modified date cannot be trusted: Photos gives an exported file the photo's
    /// own date, which can be years ago while the file is still being uploaded.
    /// Older files, named without a time, are judged by their modified date.
    private func stagedAt(_ file: URL, _ values: URLResourceValues) -> Date? {
      let stem = file.deletingPathExtension().lastPathComponent
      if let dash = stem.firstIndex(of: "-"), stem[..<dash].count >= 10,
         let seconds = TimeInterval(stem[..<dash]) {
        return Date(timeIntervalSince1970: seconds)
      }
      return values.contentModificationDate
    }

    func newStage(create: Bool = true) throws -> URL {
      let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
      for file in try manager.contentsOfDirectory(
        at: staging, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]) {
        let values = try file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
        if file.pathExtension == "part", values.isRegularFile == true,
           let made = stagedAt(file, values), made < cutoff {
          try manager.removeItem(at: file)
        }
      }
      let name = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).part"
      let file = staging.appendingPathComponent(name)
      if create {
        guard manager.createFile(atPath: file.path, contents: nil) else { throw failure() }
      }
      return file
    }

    private func stageFile(_ path: String?) throws -> URL {
      guard let path = path else { throw failure() }
      let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
      guard file.deletingLastPathComponent() == staging.resolvingSymlinksInPath(),
            file.pathExtension == "part" else { throw failure() }
      return file
    }

    /// Copies a file and returns its SHA-1 as lower-case hex, reading it once.
    private func copyBytes(_ source: URL, _ destination: URL) throws -> String {
      guard let input = InputStream(url: source),
            let output = OutputStream(url: destination, append: false) else { throw failure() }
      input.open()
      output.open()
      defer { input.close(); output.close() }
      let capacity = 1024 * 1024
      let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
      defer { buffer.deallocate() }
      var hasher = Insecure.SHA1()
      while true {
        let count = input.read(buffer, maxLength: capacity)
        guard count >= 0 else { throw input.streamError ?? failure() }
        if count == 0 { break }
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
        var offset = 0
        while offset < count {
          let written = output.write(buffer.advanced(by: offset), maxLength: count - offset)
          guard written > 0 else { throw output.streamError ?? failure() }
          offset += written
        }
      }
      if let error = input.streamError ?? output.streamError { throw error }
      return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
      let result = pickerResult
      pickerResult = nil
      guard let folder = urls.first, folder.startAccessingSecurityScopedResource() else {
        result?(FlutterError(code: "folder_access", message: "Folder permission was not granted.", details: nil))
        return
      }
      defer { folder.stopAccessingSecurityScopedResource() }
      do {
        let bookmark = try folder.bookmarkData(options: [.minimalBookmark],
                                              includingResourceValuesForKeys: nil, relativeTo: nil)
        result?(["token": bookmark.base64EncodedString(), "name": folder.lastPathComponent,
                 "identity": folder.absoluteString])
      } catch {
        result?(FlutterError(code: "folder_access", message: "Could not save folder permission.", details: nil))
      }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
      pickerResult?(nil)
      pickerResult = nil
    }
  }
}

@objc class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard let windowScene = scene as? UIWindowScene,
          let app = UIApplication.shared.delegate as? AppDelegate else {
      preconditionFailure("Could not connect the ncloud window scene.")
    }
    let controller = FlutterViewController(
      engine: app.flutterEngine, nibName: nil, bundle: nil
    )
    let sceneWindow = UIWindow(windowScene: windowScene)
    sceneWindow.rootViewController = controller
    window = sceneWindow
    app.folders?.attach(presenter: controller)
    sceneWindow.makeKeyAndVisible()
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }
}
