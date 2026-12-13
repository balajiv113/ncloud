import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/app/browse_target.dart';
import 'package:ncloud/app/library_preferences.dart';
import 'package:ncloud/app/shell/library_view.dart';
import 'package:ncloud/app/shell/library_view_state.dart';
import 'package:ncloud/features/settings/settings_screen.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/core/storage/local_cache.dart';
import 'package:ncloud/features/viewer/asset_viewer.dart';
import 'package:ncloud/models.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_account.dart';
import 'package:ncloud/main.dart';

import 'app_test.dart' show MemoryStore;
import 'nextcloud_client_test.dart' show account;
import 'support/sample_library.dart';

class _Cloud extends SampleLibrary implements CloudStorageInfo {
  bool unreachable = false;
  final received = <String>[];
  @override
  Future<StorageUsage> storageUsage(Account account) async =>
      (used: 1024, total: 2048);
  @override
  Future<Account> authenticate(
    Uri server,
    String user,
    String password,
  ) async => NextcloudAccount(
    server: server,
    loginName: user,
    appPassword: password,
    userId: user,
    displayName: user,
  );
  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) async {
    if (unreachable) {
      throw const CloudException('Connection lost', retryable: true);
    }
    return super.listFolder(
      account,
      path,
      metadataOnly: metadataOnly,
      optional: optional,
    );
  }

  @override
  Future<UploadResult> uploadNew(
    Account account,
    List<String> path,
    Stream<List<int>> bytes,
    int size, {
    String? sha1,
    DateTime? modified,
    String? replacing,
  }) async {
    await bytes.drain<void>();
    received.add(path.join('/'));
    return const UploadResult(etag: 'rev');
  }
}

void main() {
  test(
    '100,000 library entries retain their sort and reuse the view across pane changes',
    () {
      final view = LibraryViewState();
      final files = List.generate(
        100000,
        (index) => CloudFile(
          path: ['$index.jpg'],
          name: '$index.jpg',
          isDirectory: false,
          contentType: 'image/jpeg',
          modified: DateTime.fromMillisecondsSinceEpoch(1600000000000 + index),
        ),
      );
      final sorted = view.visibleFiles(files, drive: false, collection: false);
      expect(sorted.first.name, '99999.jpg');
      expect(sorted.last.name, '0.jpg');
      view.visibleFiles(
        sampleFiles(),
        drive: true,
        collection: false,
        driveSort: LibrarySort.name,
      );
      expect(
        identical(
          sorted,
          view.visibleFiles(files, drive: false, collection: false),
        ),
        isTrue,
      );
    },
  );

  testWidgets('Settings can be read at 200% text on a narrow phone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final c = sampleController(_Cloud());
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(controller: c)));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Sign out'), 240);
    await tester.pumpAndSettle();
    expect(find.text('Sign out').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'Reconnect rejects a different owner, then renews the same library and keeps its photo source',
    (tester) async {
      final store = MemoryStore();
      final app = AppController(store: store, client: _Cloud())
        ..timelineIndexAvailable = false
        ..account = account.withPhotoRoot(['Photos']);
      await tester.pumpWidget(NcloudApp(controller: app));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      expect(find.textContaining('of 2.0 KB used'), findsOneWidget);
      await tester.tap(find.text('Reconnect'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isTrue);
      await tester.tap(find.text('Use an app password instead'));
      await tester.pumpAndSettle();
      for (final user in ['bob', 'alice']) {
        await tester.enterText(find.byType(TextField).at(1), user);
        await tester.enterText(find.byType(TextField).at(2), 'replacement');
        await tester.ensureVisible(find.text('Sign in with app password'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Sign in with app password'));
        await tester.pumpAndSettle();
        if (user == 'bob') {
          expect(store.value, isNull);
          expect(find.textContaining('same Nextcloud account'), findsOneWidget);
        }
      }
      expect(app.account!.storageKey, account.storageKey);
      expect(app.account!.photoRoot, ['Photos']);
      expect((app.account! as NextcloudAccount).appPassword, 'replacement');
      expect(find.text('Reconnect Nextcloud'), findsNothing);
    },
  );

  testWidgets(
    'Drive grid preserves navigation, connection retry restores the current folder',
    (tester) async {
      final cloud = _Cloud();
      final app = await pumpSampleLibrary(
        tester,
        controller: sampleController(cloud),
      );
      await tester.tap(find.byTooltip('Drive'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('View options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Grid view'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(app.preferences.driveGrid, isTrue);
      await tester.tap(find.byKey(const ValueKey('drive:Photos')));
      await tester.pumpAndSettle();
      expect(app.directory, ['Photos']);
      cloud.unreachable = true;
      await app.load();
      await tester.pump();
      expect(find.text('Nextcloud unavailable'), findsOneWidget);
      expect(app.items, isNotEmpty);
      cloud.unreachable = false;
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(app.error, isNull);
      expect(app.directory, ['Photos']);
    },
  );

  testWidgets(
    'swipe up shows asset details and swipe down returns to the library',
    (tester) async {
      await pumpSampleLibrary(tester);
      await tester.tap(find.bySemanticsLabel('Alpine morning.jpg'));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(PageView), const Offset(0, -170));
      await tester.pumpAndSettle();
      expect(find.text('Nextcloud · not saved offline'), findsOneWidget);
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(PageView), const Offset(0, 170));
      await tester.pumpAndSettle();
      expect(find.byType(AssetViewer), findsNothing);
      expect(find.byKey(const ValueKey('navigation-dock')), findsOneWidget);
    },
  );

  test(
    'preferences and unfinished playback survive reopen but not account changes',
    () async {
      final root = await Directory.systemTemp.createTemp('ncloud-prefs');
      final cache = LocalCache(() async => Directory('${root.path}/cache'));
      addTearDown(() async {
        await cache.close();
        await root.delete(recursive: true);
      });
      final prefs = LibraryPreferences(cache);
      await prefs.restore(account);
      prefs.update(
        theme: ThemeMode.dark,
        density: 5,
        driveGrid: true,
        driveSort: LibrarySort.name,
      );
      const clip = CloudFile(
        path: ['movie.mp4'],
        name: 'movie.mp4',
        isDirectory: false,
        etag: 'v1',
      );
      prefs.remember(
        clip,
        const Duration(seconds: 35),
        const Duration(minutes: 3),
      );
      await cache.close();
      final reopened = LibraryPreferences(cache);
      await reopened.restore(account);
      expect(reopened.position(clip), const Duration(seconds: 35));
      expect(reopened.position(clip.withRevision('v2')), Duration.zero);
      expect(reopened.density, 5);
      expect(reopened.driveGrid, isTrue);
      expect(reopened.driveSort, LibrarySort.name);
      expect(reopened.theme, ThemeMode.dark);
      await cache.clearAll();
      final fresh = LibraryPreferences(cache);
      await fresh.restore(account);
      expect(fresh.position(clip), Duration.zero);
      expect(fresh.driveGrid, isFalse);
    },
  );

  test(
    'Drive queue stops between files, without opening the next original',
    () async {
      final cloud = _Cloud();
      final app = sampleController(cloud);
      addTearDown(app.dispose);
      await app.select(Destination.drive);
      var opens = 0;
      await app.uploadQueue([
        for (final name in ['a', 'b', 'c'])
          (
            name: name,
            length: () async => 2,
            open: () {
              opens++;
              app.stopUploads();
              return Stream.value([1, 2]);
            },
          ),
      ]);
      expect(cloud.received, ['a']);
      expect(opens, 1);
      expect(app.busy, isFalse);
      expect(app.notice, contains('1 of 3'));
    },
  );
}
