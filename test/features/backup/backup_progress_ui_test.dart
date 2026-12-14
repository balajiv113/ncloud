import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/backup/engine/sync_progress.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/features/backup/engine/backup_preview.dart';
import 'package:ncloud/features/backup/engine/phone_removal.dart';
import 'package:ncloud/features/backup/state/backup_controller.dart';
import 'package:ncloud/features/backup/ui/backup_status.dart';
import 'package:ncloud/features/backup/ui/folder_backup_screen.dart';

import '../../app_test.dart' show MemoryStore;
import '../../nextcloud_client_test.dart' as fixtures;
import 'backup_controller_test.dart' show CloudFolders;
import 'folder_backup_screen_test.dart' show AvailableScheduler;

class _Access implements FolderAccess {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

class _Backup extends BackupController {
  _Backup()
    : super(
        client: CloudFolders(),
        account: () => fixtures.account,
        access: _Access(),
        android: true,
        ios: false,
        scheduler: AvailableScheduler(),
      );

  List<StoredFailure> stored = [];
  int retries = 0;
  int again = 0;
  int runs = 0;
  Future<BackupPreview> Function()? onPreview;
  bool removable = true;
  List<RemovalTarget> targets = [];
  RemovalPlan? removalPlan;
  Completer<RemovalPlan>? checking;
  int removalChecks = 0;
  Object? removalError;
  RemovalResult? removalResult;
  RemovalPlan? removed;

  @override
  Future<void> load() async {}
  @override
  Future<void> refreshResults() async {}
  @override
  Future<List<StoredFailure>> failures(FolderPair pair) async => stored;
  @override
  Future<void> retryFailed(FolderPair pair) async => retries++;
  @override
  Future<void> backUpAgain(FolderPair pair) async => again++;
  @override
  Future<void> run(FolderPair pair) async => runs++;
  @override
  Future<BackupPreview> preview(FolderPair pair) => onPreview!();
  @override
  bool canRemoveFromPhone(FolderPair pair) => removable;
  @override
  Future<List<RemovalTarget>> removalTargetsOf(FolderPair pair) async =>
      targets;
  @override
  Future<RemovalPlan> planRemovalOf(
    FolderPair pair,
    RemovalTarget target,
  ) async {
    removalChecks++;
    if (checking != null) return checking!.future;
    if (removalError != null) throw removalError!;
    return removalPlan!;
  }

  @override
  Future<RemovalResult> removeFromPhoneWith(
    FolderPair pair,
    RemovalPlan plan, {
    void Function(int removed, int total)? onProgress,
    bool Function()? shouldStop,
  }) async {
    removed = plan;
    onProgress?.call(plan.removable.length, plan.removable.length);
    return removalResult!;
  }
}

FolderPair pair() => FolderPair(
  id: 'p',
  account: syncAccount(fixtures.account),
  name: 'Camera',
  folder: const DeviceFolder('t', 'Camera', 'camera'),
  remote: const ['Backup'],
);

void main() {
  group('formatting', () {
    test('counts get thousands separators', () {
      expect(formatCount(0), '0');
      expect(formatCount(999), '999');
      expect(formatCount(1000), '1,000');
      expect(formatCount(12431), '12,431');
      expect(formatCount(1234567), '1,234,567');
    });

    test('time left is said the way a person would say it', () {
      expect(
        formatRemaining(const Duration(seconds: 20)),
        'less than a minute left',
      );
      expect(formatRemaining(const Duration(minutes: 12)), 'about 12 min left');
      expect(
        formatRemaining(const Duration(hours: 2, minutes: 10)),
        'about 2 h left',
      );
      expect(formatRemaining(const Duration(days: 3)), 'about 3 days left');
    });

    test('sizes use the right unit', () {
      expect(formatSize(512), '512 B');
      expect(formatSize(2048), '2.0 KB');
      expect(formatSize(5 * 1024 * 1024), '5.0 MB');
      expect(formatSize(3 * 1024 * 1024 * 1024), '3.0 GB');
    });
  });

  group('BackupNumbers', () {
    test('describe a run in progress', () {
      final progress = SyncProgress()
        ..found = 12460
        ..toUpload = 12460
        ..bytesTotal = 1000
        ..transferred = 3204;
      final numbers = BackupNumbers.fromProgress(progress);
      expect(numbers.progressLine, '3,204 of 12,460');
      expect(numbers.percent, isNotNull);
      expect(numbers.problemLine, isNull);
    });

    test('summarise a finished run and name the problems', () {
      final numbers = BackupNumbers.fromState({
        'found': 12460,
        'toUpload': 100,
        'transferred': 71,
        'failed': 29,
      });
      expect(numbers.summaryLine, '12,431 of 12,460 backed up');
      expect(numbers.problemLine, '29 files could not be backed up');
      expect(numbers.fraction, 1);
    });

    test('a clean run says so, and one problem is singular', () {
      expect(BackupNumbers.fromState({'found': 5}).summaryLine, '5 backed up');
      // A run that stopped before the last file is not called complete.
      expect(
        BackupNumbers.fromState({
          'found': 4,
          'toUpload': 4,
          'transferred': 3,
        }).summaryLine,
        '3 of 4 backed up',
      );
      expect(
        BackupNumbers.fromState({
          'found': 4,
          'recognised': 1,
          'moved': 1,
        }).summaryLine,
        '4 backed up · 1 already on your server · 1 moved on your server',
      );
      expect(
        BackupNumbers.fromState({'found': 5, 'blocked': 1}).problemLine,
        '1 file could not be backed up',
      );
    });

    test('files waiting for a retry count as problems', () {
      final numbers = BackupNumbers.fromState({
        'found': 10,
        'failed': 1,
        'blocked': 2,
      });
      expect(numbers.problems, 3);
      expect(numbers.backedUp, 7);
    });

    test('nothing is claimed before there is anything to say', () {
      final numbers = BackupNumbers.fromState(null);
      expect(numbers.summaryLine, isNull);
      expect(numbers.progressLine, isNull);
      expect(numbers.percent, isNull);
    });
  });

  group('the backup card', () {
    late _Backup sync;

    Future<void> show(WidgetTester tester) async {
      final controller = AppController(
        store: MemoryStore(),
        client: CloudFolders(),
        backupController: sync,
      )..account = fixtures.account;
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(home: FolderBackupScreen(controller: controller)),
      );
      // A running backup animates its bar forever, so wait a fixed moment.
      await tester.pump(const Duration(milliseconds: 200));
    }

    setUp(() {
      sync = _Backup()..pairs = [pair()];
    });

    testWidgets('shows live progress, the file in hand and time left', (
      tester,
    ) async {
      sync.activeId = 'p';
      sync.progress
        ..found = 12460
        ..toUpload = 12460
        ..bytesTotal = 1000000
        ..transferred = 3204
        ..bytesDone = 250000
        ..failed = 2;
      sync.progress.start('IMG_2031.jpg', 100000)
        ..step = ActiveFile.upload
        ..sent = 40000;
      await show(tester);
      expect(find.textContaining('3,206 of 12,460'), findsWidgets);
      // The file in hand has its own row, with how far it has got.
      expect(find.text('IMG_2031.jpg'), findsNothing);
      await tester.tap(find.text('View activity'));
      await tester.pumpAndSettle();
      expect(find.text('IMG_2031.jpg'), findsOneWidget);
      expect(find.text('Uploading 40% · 39 KB of 98 KB'), findsOneWidget);
      expect(find.text('Uploading 1'), findsOneWidget);
      // How much has gone, and no speed yet because nothing has been measured.
      expect(find.text('283 KB of 977 KB'), findsOneWidget);
      expect(
        find.textContaining('2 files could not be backed up so far'),
        findsOneWidget,
      );
      final bar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator).first,
      );
      expect(bar.value, isNotNull);
      expect(find.text('Pause'), findsOneWidget);
    });

    testWidgets('shows the real upload speed once it is measured', (
      tester,
    ) async {
      sync.activeId = 'p';
      final start = DateTime(2025);
      sync.progress
        ..toUpload = 100
        ..bytesTotal = 100 * 1024 * 1024
        ..begin(start)
        ..uploaded(10 * 1024 * 1024, start.add(const Duration(seconds: 10)));
      await show(tester);
      expect(find.text('10 MB of 100 MB · 1.0 MB/s'), findsOneWidget);
    });

    testWidgets('before the count is known the bar just moves', (tester) async {
      sync.activeId = 'p';
      sync.progress.phase = 'Reading selected device folder';
      await show(tester);
      expect(
        find.textContaining('Reading selected device folder'),
        findsOneWidget,
      );
      final bar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator).first,
      );
      expect(bar.value, isNull);
    });

    testWidgets('a clean run says how much is backed up', (tester) async {
      sync.results['p'] = {'status': 'success', 'found': 12460, 'toUpload': 0};
      await show(tester);
      expect(find.text('12,460 backed up'), findsOneWidget);
      expect(find.textContaining('could not be backed up'), findsNothing);
      expect(find.text('Back up'), findsOneWidget);
    });

    testWidgets('problems are named, explained in a list, and can be retried', (
      tester,
    ) async {
      sync.results['p'] = {
        'status': 'partial',
        'found': 12460,
        'toUpload': 100,
        'transferred': 71,
        'failed': 29,
      };
      sync.stored = [
        StoredFailure(
          path: const ['2024', 'IMG_9.jpg'],
          version: 'v',
          message: 'Could not read this file.',
          attempts: 3,
          at: DateTime(2025),
        ),
      ];
      await show(tester);
      expect(find.text('12,431 of 12,460 backed up'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      await tester.tap(find.textContaining('see why'));
      await tester.pumpAndSettle();
      expect(find.text('Could not be backed up'), findsOneWidget);
      expect(find.text('2024/IMG_9.jpg'), findsOneWidget);
      expect(find.textContaining('Could not read this file.'), findsOneWidget);
      expect(find.textContaining('tried 3 times'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(sync.retries, 1);
    });

    testWidgets('Back up again asks first, then checks everything', (
      tester,
    ) async {
      sync.results['p'] = {'status': 'success', 'found': 10};
      await show(tester);
      await tester.tap(find.byTooltip('More for Camera'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Back up again'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('recognised and not uploaded twice'),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(sync.again, 0);
      await tester.tap(find.byTooltip('More for Camera'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Back up again'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Back up again'));
      await tester.pumpAndSettle();
      expect(sync.again, 1);
    });

    testWidgets('files moved on the server are mentioned', (tester) async {
      sync.results['p'] = {'status': 'success', 'found': 100, 'moved': 12};
      await show(tester);
      expect(
        find.text('100 backed up · 12 moved on your server'),
        findsOneWidget,
      );
    });

    BackupPreview sample({
      int toUpload = 12431,
      int found = 12460,
      int alreadyBackedUp = 29,
      bool? exists = false,
    }) => BackupPreview(
      found: found,
      alreadyBackedUp: alreadyBackedUp,
      toUpload: toUpload,
      bytes: 48 * 1024 * 1024 * 1024,
      blocked: 0,
      folders: const [
        FolderShare('Camera', 8210, 31 * 1024 * 1024 * 1024),
        FolderShare('WhatsApp Images', 4000, 15 * 1024 * 1024 * 1024),
        FolderShare('Screenshots', 221, 2 * 1024 * 1024 * 1024),
      ],
      oldest: DateTime(2014, 3, 5),
      newest: DateTime(2025, 11, 9),
      destinationExists: exists,
    );

    testWidgets('the first backup shows what it will do and waits for a yes', (
      tester,
    ) async {
      sync.onPreview = () async => sample();
      await show(tester);
      await tester.tap(find.text('Back up'));
      await tester.pumpAndSettle();
      expect(sync.runs, 0, reason: 'nothing starts until asked');
      expect(find.text('Back up Camera'), findsOneWidget);
      expect(find.text('12,431 files · 48 GB'), findsOneWidget);
      expect(find.textContaining('about'), findsWidgets);
      expect(find.text('29 already backed up'), findsOneWidget);
      expect(
        find.textContaining('will be created on your server'),
        findsOneWidget,
      );
      expect(find.text('Biggest folders'), findsOneWidget);
      expect(find.text('WhatsApp Images'), findsOneWidget);
      expect(find.textContaining('Nothing is deleted'), findsOneWidget);
      await tester.tap(find.text('Start backup'));
      await tester.pumpAndSettle();
      expect(sync.runs, 1);
    });

    testWidgets('saying not now starts nothing', (tester) async {
      sync.onPreview = () async => sample();
      await show(tester);
      await tester.tap(find.text('Back up'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(sync.runs, 0);
    });

    testWidgets('a backup that has run before just runs', (tester) async {
      sync.pairs = [pair()..lastRun = DateTime(2025)];
      sync.results['p'] = {'status': 'success', 'found': 10};
      sync.onPreview = () async => throw StateError('should not be asked');
      await show(tester);
      await tester.tap(find.text('Back up'));
      await tester.pumpAndSettle();
      expect(sync.runs, 1);
      expect(find.text('Back up Camera'), findsNothing);
    });

    testWidgets('the menu previews at any time, for looking only', (
      tester,
    ) async {
      sync.pairs = [pair()..lastRun = DateTime(2025)];
      sync.results['p'] = {'status': 'success', 'found': 10};
      sync.onPreview = () async => sample(exists: true);
      await show(tester);
      await tester.tap(find.byTooltip('More for Camera'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Preview what will be backed up'));
      await tester.pumpAndSettle();
      expect(find.text('Close'), findsOneWidget);
      expect(find.text('Start backup'), findsNothing);
      expect(find.textContaining('Goes to /Backup/Camera'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(sync.runs, 0);
    });

    testWidgets('an up-to-date folder says so and offers nothing to start', (
      tester,
    ) async {
      sync.onPreview = () async =>
          sample(toUpload: 0, found: 500, alreadyBackedUp: 500);
      await show(tester);
      await tester.tap(find.text('Back up'));
      await tester.pumpAndSettle();
      expect(find.text('Everything is already backed up.'), findsOneWidget);
      final start = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Nothing to back up'),
      );
      expect(start.onPressed, isNull);
    });

    const shots = RemovalTarget(
      'Screenshots',
      ['Screenshots'],
      8,
      3 * 1024 * 1024,
    );

    RemovableFile file(String name) => RemovableFile(
      ['Screenshots', name],
      DeviceEntry(name, false, 1024 * 1024, 1),
      const Receipt(
        path: ['x'],
        version: 'v',
        target: ['x'],
        targetVersion: 'e|1',
      ),
    );

    Future<void> openRemoval(WidgetTester tester) async {
      sync.pairs = [pair()..lastRun = DateTime(2025)];
      sync.results['p'] = {'status': 'success', 'found': 10};
      sync.targets = [shots];
      await show(tester);
      await tester.tap(find.byTooltip('More for Camera'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove from this phone…'));
      await tester.pumpAndSettle();
    }

    testWidgets('the menu offers removal only for photo sources', (
      tester,
    ) async {
      sync.removable = false;
      sync.pairs = [pair()..lastRun = DateTime(2025)];
      sync.results['p'] = {'status': 'success', 'found': 10};
      await show(tester);
      await tester.tap(find.byTooltip('More for Camera'));
      await tester.pumpAndSettle();
      expect(find.text('Back up again'), findsOneWidget);
      expect(find.text('Remove from this phone…'), findsNothing);
    });

    testWidgets(
      'leaving a cleanup scan and reopening its results never repeats the check or triggers removal',
      (tester) async {
        sync.checking = Completer<RemovalPlan>();
        await openRemoval(tester);
        await tester.tap(find.text('Screenshots'));
        await tester.pump();
        await tester.tap(find.text('Continue in background'));
        await tester.pumpAndSettle();
        expect(sync.checkingCleanup, isTrue);
        expect(sync.removed, isNull);
        sync.checking!.complete(
          RemovalPlan(
            target: shots,
            removable: [file('one.png')],
            kept: const [],
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Review cleanup · Screenshots'));
        await tester.pumpAndSettle();
        expect(find.text('Move 1 to the trash'), findsOneWidget);
        expect(sync.removalChecks, 1);
        expect(sync.removed, isNull);
      },
    );

    testWidgets('download verification refreshes the plan without trashing', (
      tester,
    ) async {
      sync.removalPlan = RemovalPlan(
        target: shots,
        removable: const [],
        kept: const [
          KeptFile(['Screenshots', 'a.png'], KeepReason.needsDownload),
        ],
      );
      await openRemoval(tester);
      await tester.tap(find.text('Screenshots'));
      await tester.pumpAndSettle();
      expect(find.textContaining('no longer on your server'), findsNothing);
      expect(sync.cleanup!.verifyByDownload, isFalse);
      sync.removalPlan = RemovalPlan(
        target: shots,
        removable: [file('a.png')],
        kept: const [],
      );
      await tester.tap(find.text('Verify by download'));
      await tester.pumpAndSettle();
      expect(sync.cleanup!.verifyByDownload, isTrue);
      expect(find.text('Move 1 to the trash'), findsOneWidget);
      expect(sync.removed, isNull);
    });

    testWidgets('removal shows what is safe and what stays, and asks twice', (
      tester,
    ) async {
      sync.removalPlan = RemovalPlan(
        target: shots,
        removable: [file('a.png'), file('b.png'), file('c.png')],
        kept: const [
          KeptFile(['Screenshots', 'new.png'], KeepReason.notBackedUp),
          KeptFile(['Screenshots', 'gone.png'], KeepReason.notOnServer),
        ],
      );
      sync.removalResult = const RemovalResult(
        removed: 3,
        bytes: 3 * 1024 * 1024,
        stopped: false,
      );
      await openRemoval(tester);
      expect(find.text('Screenshots'), findsOneWidget);
      expect(find.text('8 files · 3.0 MB'), findsOneWidget);
      await tester.tap(find.text('Screenshots'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('3 files, 3.0 MB, are safely'),
        findsOneWidget,
      );
      expect(find.textContaining('1 not backed up yet'), findsOneWidget);
      expect(find.textContaining('1 no longer on your server'), findsOneWidget);
      await tester.tap(find.text('Move 3 to the trash'));
      await tester.pumpAndSettle();
      expect(find.text('Move 3 files to the trash?'), findsOneWidget);
      expect(
        find.textContaining('Storage may not be reclaimed'),
        findsOneWidget,
      );
      expect(sync.removed, isNull, reason: 'nothing happens before the yes');
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(sync.removed!.removable, hasLength(3));
      expect(find.textContaining('Moved 3 files (3.0 MB)'), findsOneWidget);
    });

    testWidgets('keeping them at the confirmation removes nothing', (
      tester,
    ) async {
      sync.removalPlan = RemovalPlan(
        target: shots,
        removable: [file('a.png')],
        kept: const [],
      );
      await openRemoval(tester);
      await tester.tap(find.text('Screenshots'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Move 1 to the trash'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep them'));
      await tester.pumpAndSettle();
      expect(sync.removed, isNull);
    });

    testWidgets('an album with nothing safe to remove cannot be started', (
      tester,
    ) async {
      sync.removalPlan = RemovalPlan(
        target: shots,
        removable: const [],
        kept: const [
          KeptFile(['Screenshots', 'a.png'], KeepReason.notBackedUp),
        ],
      );
      await openRemoval(tester);
      await tester.tap(find.text('Screenshots'));
      await tester.pumpAndSettle();
      expect(find.text('Nothing here can be removed yet.'), findsOneWidget);
      final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Nothing to remove'),
      );
      expect(button.onPressed, isNull);
    });

    testWidgets('a stopped removal says why', (tester) async {
      sync.removalPlan = RemovalPlan(
        target: shots,
        removable: [file('a.png')],
        kept: const [],
      );
      sync.removalResult = const RemovalResult(
        removed: 0,
        bytes: 0,
        stopped: true,
        reason:
            'Some files changed since the check, so nothing more was removed.',
      );
      await openRemoval(tester);
      await tester.tap(find.text('Screenshots'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Move 1 to the trash'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.textContaining('nothing more was removed'), findsOneWidget);
    });

    testWidgets('a phone that cannot do it says so', (tester) async {
      sync.removalError = PlatformException(
        code: 'unsupported',
        message: 'Removing photos needs Android 11 or later.',
      );
      await openRemoval(tester);
      await tester.tap(find.text('Screenshots'));
      await tester.pumpAndSettle();
      expect(
        find.text('Removing photos needs Android 11 or later.'),
        findsOneWidget,
      );
    });

    testWidgets('an empty folder says there is nothing yet', (tester) async {
      sync.onPreview = () async =>
          sample(toUpload: 0, found: 0, alreadyBackedUp: 0);
      await show(tester);
      await tester.tap(find.text('Back up'));
      await tester.pumpAndSettle();
      expect(find.text('There is nothing to back up yet.'), findsOneWidget);
    });

    testWidgets(
      'a folder that cannot be read shows why, and cannot be started',
      (tester) async {
        sync.onPreview = () async => throw const FormatException(
          'The folder provider supplies no file size.',
        );
        await show(tester);
        await tester.tap(find.text('Back up'));
        await tester.pumpAndSettle();
        expect(
          find.text('The folder provider supplies no file size.'),
          findsOneWidget,
        );
        expect(find.text('Start backup'), findsOneWidget);
        final start = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Start backup'),
        );
        expect(start.onPressed, isNull);
      },
    );

    testWidgets('a failed run shows its reason and offers Retry', (
      tester,
    ) async {
      sync.results['p'] = {
        'status': 'error',
        'error': 'Your server storage is full.',
      };
      await show(tester);
      expect(find.text('Your server storage is full.'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
    });
  });
}
