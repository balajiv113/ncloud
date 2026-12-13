import '../../../models.dart';
import '../platform/folder_access.dart';
import 'sync_rules.dart';
import 'backup_schedule.dart';

String syncAccount(Account account) => account.storageKey;

class FolderPair {
  FolderPair({
    required this.id,
    required this.account,
    this.sourceAccount,
    String? targetAccount,
    bool toDevice = false,
    this.sourceArchive,
    required this.name,
    required this.folder,
    required this.remote,
    this.directDestination = false,
    this.wifiOnly = true,
    this.removeAfterUpload = false,
    this.trustNameSize = false,
    this.lastRun,
    this.rules = const SyncRules.all(),
    this.uploadConcurrency = defaultUploadConcurrency,
    this.schedule,
    this.revision = '',
  }) : targetAccount = toDevice ? null : (targetAccount ?? account);

  /// Files sent at once. One at a time leaves the connection idle while the
  /// next file is copied out of the library and checksummed.
  static const defaultUploadConcurrency = 3;

  final String id;

  /// The account that owns this rule's state: the target when files are
  /// uploaded, or the source when they are downloaded to the device.
  final String account;

  /// The account the files come from, or null when they come from a device
  /// folder.
  final String? sourceAccount;

  /// The Takeout (or similar) export this rule reads its photos from, or null.
  /// Its media is uploaded to [targetAccount]; the archive itself is never
  /// uploaded.
  final String? sourceArchive;
  static const importPrefix = 'prepared-import:';
  bool get oneTime =>
      sourceArchive != null || folder.token == '$importPrefix$id';

  /// The account the files go to, or null when they go to the device. Defaults
  /// to [account], which is how upload rules were always written.
  final String? targetAccount;
  final String name;
  final DeviceFolder folder;
  final List<String> remote;

  /// A flat import uses the selected folder itself, including the cloud root.
  final bool directDestination;
  final bool wifiOnly;

  /// Offer device trash confirmation for newly uploaded phone originals.
  final bool removeAfterUpload;

  /// Whether a cloud file with the same name, size and modification time counts as
  /// the same photo without being read. Off by default: names and sizes can
  /// repeat for different photos, so this is an explicit choice.
  final bool trustNameSize;
  DateTime? lastRun;
  final SyncRules rules;
  final int uploadConcurrency;
  final BackupSchedule? schedule;
  final String revision;

  List<String> get cloudRoot => [
    ...remote,
    if (!directDestination) folder.name,
  ];

  /// The scheduled occurrence that is due at [now] and has not been run for
  /// this version of the pair, or null. [state] is the pair's journal state,
  /// which records the last occurrence handled and the revision it ran under.
  String? dueSlot(Map<String, dynamic> state, DateTime now) {
    if (oneTime) return null;
    if (pausedAt(state, now)) return null;
    final schedule = this.schedule;
    final slot = schedule?.dueSlot(now);
    if (schedule == null || slot == null) return null;
    final handled =
        state['revision'] == revision &&
        schedule.handled(slot, state['slot'] as String?);
    return handled ? null : slot;
  }

  bool pausedAt(Map<String, dynamic> state, DateTime now) {
    final until = DateTime.tryParse('${state['pausedUntil']}');
    return state['runRevision'] == revision &&
        until != null &&
        now.isBefore(until);
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'account': account,
    'sourceAccount': sourceAccount,
    'targetAccount': targetAccount,
    'sourceArchive': sourceArchive,
    'name': name,
    'token': folder.token,
    'folderName': folder.name,
    'identity': folder.identity,
    'sourceKind': folder.kind.name,
    'remote': remote,
    if (directDestination) 'directDestination': true,
    'wifiOnly': wifiOnly,
    if (removeAfterUpload) 'removeAfterUpload': true,
    'trustNameSize': trustNameSize,
    'lastRun': lastRun?.toIso8601String(),
    'rules': rules.toJson(),
    'uploadConcurrency': uploadConcurrency,
    'schedule': schedule?.toJson(),
    'revision': revision,
  };

  factory FolderPair.fromJson(Map<String, dynamic> value) => FolderPair(
    id: value['id'] as String,
    account: value['account'] as String,
    sourceAccount: value['sourceAccount'] as String?,
    sourceArchive: value['sourceArchive'] as String?,
    // An explicit null means the device; a missing key means an upload to
    // [account], as rules written before targets existed.
    targetAccount: value['targetAccount'] as String?,
    toDevice:
        value.containsKey('targetAccount') && value['targetAccount'] == null,
    name: value['name'] as String,
    folder: DeviceFolder(
      value['token'] as String,
      value['folderName'] as String,
      value['identity'] as String,
      kind: DeviceSourceKind.values.byName(
        value['sourceKind'] as String? ?? DeviceSourceKind.folder.name,
      ),
    ),
    remote: (value['remote'] as List).cast<String>(),
    directDestination: value['directDestination'] == true,
    wifiOnly: value['wifiOnly'] as bool,
    removeAfterUpload: value['removeAfterUpload'] == true,
    lastRun: DateTime.tryParse(value['lastRun'] as String? ?? ''),
    rules: SyncRules.fromJson((value['rules'] as Map).cast<String, dynamic>()),
    // No screen ever set this, so a saved 1 is the old default, not a choice.
    uploadConcurrency: (value['uploadConcurrency'] as int) == 1
        ? defaultUploadConcurrency
        : value['uploadConcurrency'] as int,
    schedule: value['schedule'] == null
        ? null
        : BackupSchedule.fromJson(
            (value['schedule'] as Map).cast<String, dynamic>(),
          ),
    revision: value['revision'] as String? ?? '',
    trustNameSize: value['trustNameSize'] as bool? ?? false,
  );
}
