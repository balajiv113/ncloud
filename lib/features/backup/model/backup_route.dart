import 'folder_pair.dart';

/// The transfer a backup rule performs, chosen by its source and target.
enum BackupRoute {
  /// A device folder uploaded to an account.
  deviceToAccount,

  /// Files copied from one signed-in account to another, through the device.
  accountToAccount,

  /// Files from an account downloaded to the device.
  accountToDevice,

  /// The photos inside a Takeout (or similar) export, uploaded to an account.
  archiveToAccount,
}

/// The route for [pair], or null when its source and target do not make a
/// transfer: a device folder to the device, an account to itself, or an archive
/// to the device.
BackupRoute? routeOf(FolderPair pair) {
  final source = pair.sourceAccount;
  final target = pair.targetAccount;
  if (pair.sourceArchive != null) {
    return target == null ? null : BackupRoute.archiveToAccount;
  }
  if (source == null && target == null) return null;
  if (source == null) return BackupRoute.deviceToAccount;
  if (target == null) return BackupRoute.accountToDevice;
  if (source == target) return null;
  return BackupRoute.accountToAccount;
}
