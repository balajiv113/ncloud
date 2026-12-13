import 'package:ncloud/features/backup/background/backup_scheduler.dart';
import 'package:ncloud/features/backup/archive/export_metadata.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/features/backup/state/backup_controller.dart';
import 'package:ncloud/features/backup/ui/backup_setup_screen.dart';
import 'package:ncloud/features/backup/ui/backup_shortcut.dart';
import 'package:ncloud/features/backup/engine/backup_preview.dart';
import 'package:ncloud/features/backup/ui/folder_backup_screen.dart';
import 'package:ncloud/features/backup/model/sync_rules.dart';
import 'package:ncloud/features/backup/model/backup_schedule.dart';

import '../../app_test.dart' show MemoryStore;
import 'backup_controller_test.dart' show CloudFolders;
import '../../nextcloud_client_test.dart' as fixtures;

class PickerAccess implements FolderAccess, PhotoAlbumAccess, RemovableAccess {
  int folderPicks = 0, albumLists = 0;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
  @override
  Future<DeviceFolder?> pick() async {
    folderPicks++;
    return const DeviceFolder('folder', 'Camera', 'folder');
  }

  @override
  Future<List<DeviceFolder>> albums() async {
    albumLists++;
    return const [
      DeviceFolder(
        'album',
        'Travel',
        'album',
        kind: DeviceSourceKind.photoAlbum,
      ),
    ];
  }
}

class BrowsingCloud extends CloudFolders {}

class MemoryBackupController extends BackupController {
  MemoryBackupController({required PickerAccess picker, bool ios = false})
    : super(
        client: CloudFolders(),
        account: () => fixtures.account,
        access: picker,
        android: !ios,
        ios: ios,
        scheduler: AvailableScheduler(),
      );
  int singleRuns = 0, batchRuns = 0;
  bool failSchedule = false;
  @override
  bool get loaded => true;
  @override
  Future<BackupPreview> preview(FolderPair pair) async => const BackupPreview(
    found: 2,
    alreadyBackedUp: 1,
    toUpload: 1,
    bytes: 2048,
    blocked: 0,
    folders: [],
  );
  @override
  Future<void> load() async {}
  @override
  Future<void> refreshResults() async {}
  @override
  Future<void> run(FolderPair pair) async {
    singleRuns++;
  }

  @override
  Future<void> runAll() async {
    batchRuns++;
  }

  @override
  Future<void> add(
    String name,
    DeviceFolder folder,
    List<String> remote, {
    bool wifiOnly = true,
    bool removeAfterUpload = false,
    bool trustNameSize = false,
    SyncRules rules = const SyncRules.all(),
    int uploadConcurrency = 1,
    FolderPair? replacing,
    BackupSchedule? schedule,
  }) async {
    if (replacing == null && pairs.isNotEmpty) {
      throw const FormatException('Pair already exists');
    }
    pairs = [
      FolderPair(
        id: replacing?.id ?? 'new',
        account: syncAccount(account()!),
        name: name,
        folder: folder,
        remote: remote,
        rules: rules,
        wifiOnly: wifiOnly,
        removeAfterUpload: removeAfterUpload,
        schedule: schedule,
      ),
    ];
    notifyListeners();
    if (failSchedule) {
      throw BackupScheduleFailure(pairs.single, 'Scheduling failed');
    }
  }

  @override
  Future<void> forget(FolderPair pair) async {
    pairs.removeWhere((p) => p.id == pair.id);
    notifyListeners();
  }
}

class AvailableScheduler extends UnsupportedBackupScheduler {
  @override
  bool get supported => true;
}

FolderPair savedPair(String name) => FolderPair(
  id: name,
  account: syncAccount(fixtures.account),
  name: name,
  folder: DeviceFolder(name, name, name),
  remote: const ['Backup'],
);

void main() {
  late PickerAccess picker;
  late MemoryBackupController sync;
  late AppController app;

  void setup({bool ios = false}) {
    picker = PickerAccess();
    sync = MemoryBackupController(picker: picker, ios: ios);
    app = AppController(
      store: MemoryStore(),
      client: BrowsingCloud(),
      backupController: sync,
    )..account = fixtures.account;
  }

  tearDown(() => app.dispose());

  testWidgets(
    'completed imports have history but no scheduling, run or repeat actions',
    (tester) async {
      setup();
      final id = '1' * 32;
      final token = '${FolderPair.importPrefix}$id';
      final imported = FolderPair(
        id: id,
        account: syncAccount(fixtures.account),
        name: 'Snapchat',
        folder: DeviceFolder(token, 'Snapchat', token),
        remote: const ['Trips'],
        directDestination: true,
        lastRun: DateTime(2026),
      );
      sync.pairs = [imported, savedPair('Camera')];
      sync.results[id] = {'status': 'success', 'transferred': 4, 'found': 4};
      await tester.pumpWidget(
        MaterialApp(home: FolderBackupScreen(controller: app)),
      );
      await tester.pumpAndSettle();
      expect(find.text('One-time import · Complete'), findsOneWidget);
      expect(find.text('Back up'), findsOneWidget);
      expect(find.text('Back up all'), findsNothing);
      await tester.tap(find.byTooltip('More for Snapchat'));
      await tester.pumpAndSettle();
      expect(find.text('Check uploaded dates'), findsOneWidget);
      expect(find.text('Back up again'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'insufficient free space blocks preparation and selecting a device source restores scheduling',
    (tester) async {
      setup();
      await tester.pumpWidget(
        MaterialApp(
          home: BackupSetupScreen(
            controller: app,
            pickExport: () async => (
              kind: ExportKind.googlePhotos,
              paths: ['takeout.zip'],
              bytes: 2000,
              available: 200,
            ),
          ),
        ),
      );
      Future<void> choose(String label) async {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      await choose('Cloud destination');
      await choose('Use this folder');
      await choose('What to back up');
      await choose('Photo export');
      expect(find.textContaining('Free up space'), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, 'Prepare'))
            .onPressed,
        isNull,
      );
      expect(find.text('Schedule'), findsNothing);
      await choose('Google Photos import');
      await choose('A folder');
      expect(find.text('Schedule'), findsOneWidget);
      expect(find.text('Manual'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'import setup requires a destination and returns the selected backup options on iOS',
    (tester) async {
      setup(ios: true);
      ImportOptions? options;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  options = await Navigator.of(context).push<ImportOptions>(
                    MaterialPageRoute(
                      builder: (_) => BackupSetupScreen(
                        controller: app,
                        pickExport: () async => (
                          kind: ExportKind.snapchat,
                          paths: ['media.zip', 'history.zip'],
                          bytes: 900,
                          available: 1000,
                        ),
                      ),
                    ),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('What to back up'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Photo export'));
      await tester.pumpAndSettle();
      expect(find.text('Snapchat import'), findsOneWidget);
      expect(find.text('Schedule'), findsNothing);
      expect(picker.albumLists, 0);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, 'Prepare'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('Cloud destination'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use this folder'));
      await tester.pumpAndSettle();
      expect(find.text('/'), findsOneWidget);
      await tester.tap(find.text('Wi-Fi only'));
      await tester.tap(find.text('Advanced settings'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '*.jpg');
      await tester.tap(find.text('Prepare'));
      await tester.pumpAndSettle();
      expect(options!.kind, ExportKind.snapchat);
      expect(options!.paths, ['media.zip', 'history.zip']);
      expect(options!.destination, isEmpty);
      expect(options!.wifiOnly, isFalse);
      expect(options!.rules.includeText, '*.jpg');
      expect(sync.pairs, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'import offers both supported export formats before opening the picker',
    (tester) async {
      setup();
      await tester.pumpWidget(
        MaterialApp(home: FolderBackupScreen(controller: app)),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('Import photos and videos'), findsNothing);
      await tester.tap(find.byTooltip('Add backup'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('What to back up'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Google Photos or Snapchat'), findsOneWidget);
      expect(sync.pairs, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Photos shortcut leads through setup and preview before uploading',
    (tester) async {
      setup();
      app.offerBackup = true;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: BackupShortcut(controller: app)),
        ),
      );
      for (final label in [
        'Set up backup',
        'Add backup',
        'What to back up',
        'A folder',
        'Cloud destination',
        'Use this folder',
        'Save',
      ]) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      expect(sync.singleRuns, 0);
      expect(find.text('1 already backed up'), findsOneWidget);
      await tester.tap(find.text('Start backup'));
      await tester.pumpAndSettle();
      expect(sync.singleRuns, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('compact cards expose individual and all backup actions', (
    tester,
  ) async {
    setup();
    // Backups that have run before start straight away; the first one shows a
    // preview first.
    sync.pairs = [
      savedPair('Camera')..lastRun = DateTime(2025),
      savedPair('Travel')..lastRun = DateTime(2025),
    ];
    await tester.pumpWidget(
      MaterialApp(home: FolderBackupScreen(controller: app)),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(Card).first).height,
      lessThanOrEqualTo(150),
    );
    await tester.tap(find.text('Back up').first);
    await tester.pump();
    expect(sync.singleRuns, 1);
    await tester.tap(find.text('Back up all'));
    await tester.pump();
    expect(sync.batchRuns, 1);
    expect(find.text('Continue in background'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Android setup saves patterns and confirms rule removal', (
    tester,
  ) async {
    setup();
    final pair = savedPair('Documents');
    sync.pairs = [pair];
    await tester.pumpWidget(
      MaterialApp(home: FolderBackupScreen(controller: app)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Edit Documents'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('What to back up'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Advanced settings'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), '*.jpg, *.mp4');
    await tester.enterText(find.byType(TextField).at(1), '*.tmp');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(picker.folderPicks, 1);
    expect(picker.albumLists, 0);
    expect(sync.pairs.single.rules.include, ['*.jpg', '*.mp4']);
    expect(sync.pairs.single.rules.exclude, ['*.tmp']);
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.byTooltip('Edit Camera'));
    await tester.pumpAndSettle();
    await tester.dragUntilVisible(
      find.text('Remove backup'),
      find.byType(Scrollable).first,
      const Offset(0, -200),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove backup'));
    await tester.pumpAndSettle();
    expect(sync.pairs, hasLength(1));
    await tester.tap(find.text('Remove rule'));
    await tester.pumpAndSettle();
    expect(sync.pairs, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('iOS selects albums and has no charging or cron options', (
    tester,
  ) async {
    setup(ios: true);
    await tester.pumpWidget(
      MaterialApp(
        home: BackupSetupScreen(controller: app, pair: savedPair('Old')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('What to back up'), findsNothing);
    await tester.tap(find.text('Photos album'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Travel'));
    await tester.pumpAndSettle();
    expect(picker.albumLists, 1);
    final toggle = find.widgetWithText(
      SwitchListTile,
      'Remove from device after upload',
    );
    await tester.ensureVisible(toggle);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(picker.folderPicks, 0);
    expect(find.text('Only while charging'), findsNothing);
    expect(find.text('Cron'), findsNothing);
    expect(find.text('Transfer direction'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a saved new pair can retry scheduling without adding a duplicate',
    (tester) async {
      setup();
      sync.failSchedule = true;
      await tester.pumpWidget(
        MaterialApp(home: BackupSetupScreen(controller: app)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('What to back up'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('A folder'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cloud destination'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use this folder'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Edit backup'), findsOneWidget);
      expect(sync.pairs, hasLength(1));
      sync.failSchedule = false;
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(sync.pairs, hasLength(1));
      await tester.pumpWidget(const SizedBox());
    },
  );
}
