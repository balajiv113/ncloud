import 'dart:async';
import 'dart:io';

import '../engine/sync_progress.dart';
import 'folder_access.dart';

/// Android updates the existing foreground service notification, including
/// its Pause action. iOS delivers one quiet notification per phase instead.
class BackupNotifications {
  BackupNotifications({this.androidId = 9145});
  final int androidId;
  String? _phase;
  DateTime? _sent;

  Future<void> request() async {
    try {
      await NativeFolderAccess.channel.invokeMethod<void>(
        'backupNotificationPermission',
      );
    } on Exception {
      // An optional alert must not decide whether originals are backed up.
    }
  }

  void checkingCleanup(int done, int total) {
    final now = DateTime.now();
    if (_sent != null && now.difference(_sent!).inSeconds < 2) return;
    _sent = now;
    unawaited(
      _post(
        'Checking backed-up files',
        '$done of $total checked · no files removed',
        done,
        total,
      ),
    );
  }

  void update(SyncProgress p) {
    final checking = p.phase == 'Checking cloud copies';
    if (!checking && p.phase != 'Uploading') return;
    final now = DateTime.now();
    final changed = _phase != p.phase;
    if (!changed && (Platform.isIOS || now.difference(_sent!).inSeconds < 2)) {
      return;
    }
    _phase = p.phase;
    _sent = now;
    final total = checking ? p.toUpload : p.toUpload - p.recognised - p.moved;
    final done = checking ? p.cloudChecked : p.transferred;
    final title = checking ? 'Checking cloud copies' : 'Backing up files';
    final detail = Platform.isIOS ? '$total files' : '$done of $total files';
    unawaited(
      _post(
        title,
        p.retrying > 0 ? 'Connection interrupted · retrying' : detail,
        done,
        total,
      ),
    );
  }

  Future<void> finish(
    SyncProgress p, {
    required bool stopped,
    String? error,
  }) async {
    if (!Platform.isIOS) return;
    final title = stopped
        ? 'Backup paused'
        : error != null || p.problems > 0
        ? 'Backup needs attention'
        : 'Backup complete';
    await _post(
      title,
      '${p.transferred} uploaded · ${p.recognised + p.moved + p.alreadyBackedUp} already saved',
      0,
      0,
    );
  }

  Future<void> _post(String title, String detail, int done, int total) async {
    try {
      await NativeFolderAccess.channel
          .invokeMethod<void>('backupNotification', {
            'id': androidId,
            'title': title,
            'detail': detail,
            'done': done,
            'total': total,
          })
          .timeout(const Duration(seconds: 3));
    } on Exception {
      // Permission may have changed since the service started.
    }
  }
}
