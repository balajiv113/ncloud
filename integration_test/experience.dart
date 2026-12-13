// Simulator / emulator fixture: exercise the real app shell and navigation
// without replacing a tester's saved session or uploading device photos.
import 'package:flutter_driver/driver_extension.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/features/phone/phone_timeline.dart';
import 'package:ncloud/main.dart';
import 'package:ncloud/models.dart';

import '../test/app_test.dart' show MemoryStore;
import '../test/features/backup/folder_backup_screen_test.dart'
    show MemoryBackupController, PickerAccess, savedPair;
import '../test/nextcloud_client_test.dart' show account;
import '../test/support/sample_library.dart';

class _PreviewCloud extends SampleLibrary implements CloudStorageInfo {
  @override
  Future<StorageUsage> storageUsage(Account account) async =>
      (used: 16 << 30, total: 64 << 30);
}

void main() {
  late final AppController app;
  enableFlutterDriverExtension(
    handler: (message) async {
      if (message == 'grid') return app.preferences.driveGrid.toString();
      if (message == 'destination') return app.destination.name;
      if (message == 'theme') return app.preferences.theme.name;
      throw ArgumentError(message);
    },
  );
  WidgetsBinding.instance.ensureSemantics();
  final sync = MemoryBackupController(picker: PickerAccess());
  sync.pairs = [savedPair('Camera')];
  sync.results['Camera'] = {
    'status': 'success',
    'found': 1250,
    'toUpload': 16,
    'transferred': 16,
    'activity': [
      {
        'at': DateTime.now().toUtc().toIso8601String(),
        'message': 'Up to date · no files deleted',
      },
    ],
  };
  app =
      AppController(
          store: MemoryStore(),
          client: _PreviewCloud(),
          phoneTimeline: PhoneTimeline.none(),
          backupController: sync,
        )
        ..account = account.withPhotoRoot(['Photos'])
        ..timelineIndexAvailable = false;
  runApp(NcloudApp(controller: app));
}
