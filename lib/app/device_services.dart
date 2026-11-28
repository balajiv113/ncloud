import 'dart:io';

import '../core/cloud/cloud_backend.dart';
import '../features/backup/background/android_backup.dart';
import '../features/backup/background/backup_scheduler.dart';
import '../features/backup/background/ios_album_backup.dart';
import '../features/backup/state/backup_controller.dart';
import '../features/phone/phone_choice.dart';
import '../features/phone/phone_library.dart';
import '../features/phone/phone_source.dart';
import '../features/phone/phone_timeline.dart';
import '../models.dart';

/// The device's own services: the phone's library and the backup engine. They
/// belong to the device, not to any one account, so every account's controller
/// shares them. Controllers subscribe to their changes.
class DeviceServices {
  DeviceServices({
    required this.client,
    required this.activeAccount,
    required this.signedInAccounts,
    BackupController? backup,
    PhoneTimeline? phone,
  }) : _backup = backup,
       _phone = phone {
    if (_backup != null) _attachBackup(_backup!);
    if (_phone != null) _attachPhone(_phone!);
  }

  final CloudBackend client;
  final Account? Function() activeAccount;
  final List<Account> Function() signedInAccounts;

  static final PhoneTimeline noPhone = PhoneTimeline.none();

  final List<void Function()> _serverChanged = [];
  final List<void Function()> _runEnded = [];
  final List<void Function()> _phoneChanged = [];

  BackupController? _backup;
  PhoneTimeline? _phone;

  /// Calls [listener] after a backup run that uploaded or moved files. Returns a
  /// function that removes it.
  void Function() onServerChanged(void Function() listener) =>
      _listen(_serverChanged, listener);

  /// Calls [listener] whenever a backup run ends.
  void Function() onBackupRunEnded(void Function() listener) =>
      _listen(_runEnded, listener);

  /// Calls [listener] when the phone's library changed.
  void Function() onPhoneChanged(void Function() listener) =>
      _listen(_phoneChanged, listener);

  static void Function() _listen(
    List<void Function()> listeners,
    void Function() listener,
  ) {
    listeners.add(listener);
    return () => listeners.remove(listener);
  }

  static void _notify(List<void Function()> listeners) {
    for (final listener in List.of(listeners)) {
      listener();
    }
  }

  /// The backup engine if it has been created; creating it is deferred until a
  /// rule or a screen needs it.
  BackupController? get createdBackup => _backup;

  BackupController get backup => _backup ??= _attachBackup(_createBackup());

  PhoneTimeline get phone => _phone ??= _attachPhone(_createPhone());

  BackupController _attachBackup(BackupController backup) {
    backup
      ..addServerChangedListener(() => _notify(_serverChanged))
      ..addRunEndedListener(() => _notify(_runEnded));
    return backup;
  }

  PhoneTimeline _attachPhone(PhoneTimeline phone) {
    phone.watch(() => _notify(_phoneChanged));
    return phone;
  }

  BackupController _createBackup() {
    final journal = SyncJournal();
    return BackupController(
      readAccess: NativeFolderAccess.new,
      client: client,
      account: activeAccount,
      signedInAccount: (key) {
        for (final saved in signedInAccounts()) {
          if (saved.storageKey == key) return saved;
        }
        return null;
      },
      journal: journal,
      scheduler: Platform.isAndroid
          ? AndroidBackupScheduler()
          : Platform.isIOS
          ? IosAlbumScheduler(
              journal: journal,
              readAccount: () async => activeAccount(),
              initialize: initializeBackupDispatcher,
            )
          : UnsupportedBackupScheduler(),
    );
  }

  PhoneTimeline _createPhone() {
    if (!Platform.isAndroid && !Platform.isIOS) return noPhone;
    final source = NativePhoneSource(NativeFolderAccess());
    return PhoneTimeline(
      choices: FilePhoneChoiceStore(),
      source: source,
      library: PhoneLibrary(
        source: source,
        pairs: () async {
          await backup.load();
          return backup.pairs;
        },
        marks: backup.marksOf,
      ),
    );
  }

  void dispose() {
    _backup?.dispose();
    _phone?.dispose();
  }
}
