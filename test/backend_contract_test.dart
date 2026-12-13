import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/app/browse_target.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/features/timeline/change_monitor.dart';
import 'package:ncloud/features/files/file_resolver.dart';
import 'package:ncloud/features/files/library_mutations.dart';
import 'package:ncloud/app/shell/app_shell.dart';
import 'package:ncloud/core/storage/media_listing.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/core/storage/local_cache.dart';
import 'package:ncloud/core/storage/file_store.dart';
import 'package:ncloud/discovery_models.dart';
import 'package:ncloud/models.dart';

class _SessionStore implements SessionStore {
  @override
  Future<String?> read() async => null;
  @override
  Future<void> write(String value) async {}
  @override
  Future<void> clear() async {}
}

class _PortableAccount extends Account {
  const _PortableAccount(this.storageKey, {this.photoRoot});
  @override
  final String storageKey;
  @override
  final List<String>? photoRoot;
  @override
  String get displayName => 'Portable user';
  @override
  String get serverLabel => 'Portable storage';
  @override
  String encode() => storageKey;
  @override
  _PortableAccount withPhotoRoot(List<String> path) =>
      _PortableAccount(storageKey, photoRoot: List.unmodifiable(path));
}

class _PortableBackend implements CloudBackend {
  final hints = StreamController<Set<String>?>.broadcast();
  final requestedLimits = <int>[];
  bool closed = false;
  int resolutionCalls = 0;
  int folderListings = 0;
  int folderInspections = 0;
  int subscriptions = 0;
  final resolution = Completer<Map<String, CloudFile>>();
  final batches = <Completer<List<Uint8List?>>>[];
  Completer<TimelineResult>? delayedPage;
  final pageRequested = Completer<void>();

  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) async {
    if (metadataOnly) {
      folderInspections++;
      return const FolderListing(revision: 'opaque:folder-revision');
    }
    folderListings++;
    return FolderListing(
      revision: 'opaque:folder-revision',
      children: [
        CloudFile(
          path: [...path, 'photo.jpg'],
          name: 'photo.jpg',
          isDirectory: false,
        ),
      ],
    );
  }

  @override
  Future<List<Uint8List?>> previews(
    Account account,
    List<CloudFile> files, {
    int size = 384,
  }) {
    if (files.length == 1) {
      return Future.value([
        Uint8List.fromList([1, 2, 3]),
      ]);
    }
    final response = Completer<List<Uint8List?>>();
    batches.add(response);
    return response.future;
  }

  @override
  Future<Map<String, CloudFile>> resolveFileIds(
    Account account,
    List<String> ids,
  ) {
    resolutionCalls++;
    return resolution.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected operation: ${invocation.memberName}');

  @override
  void close() {
    closed = true;
    unawaited(hints.close());
  }

  @override
  Stream<Set<String>?> changes(Account account) {
    subscriptions++;
    return hints.stream;
  }

  @override
  Future<PlaybackSource> playbackSource(
    Account account,
    CloudFile file,
  ) async => (
    uri: Uri.parse('https://media.example/video/${file.id}'),
    headers: {'Authorization': 'Bearer media-token'},
  );

  @override
  Future<TimelineResult?> timeline(Account account, TimelineQuery query) async {
    if (!query.paged) throw StateError('Expected a page request.');
    requestedLimits.add(query.limit);
    if (delayedPage case final pending?) {
      if (!pageRequested.isCompleted) pageRequested.complete();
      return pending.future;
    }
    final files = [
      for (var i = 0; i < 3; i++)
        CloudFile(
          path: ['Pictures', 'item-$i.jpg'],
          name: 'item-$i.jpg',
          isDirectory: false,
          contentType: 'image/jpeg',
          id: 'opaque:$i',
        ),
    ];
    if (query.cursor == null) {
      return TimelineResult.page(files.take(2).toList(), 'opaque:next');
    }
    if (query.cursor != 'opaque:next') throw StateError('Unexpected cursor.');
    return TimelineResult.page(files.skip(2).toList(), null);
  }
}

class _QueuedResolutionBackend extends _PortableBackend {
  final requests = <Completer<Map<String, CloudFile>>>[];

  @override
  Future<Map<String, CloudFile>> resolveFileIds(
    Account account,
    List<String> ids,
  ) {
    resolutionCalls++;
    final request = Completer<Map<String, CloudFile>>();
    requests.add(request);
    return request.future;
  }

  @override
  Future<void> move(
    Account account,
    CloudFile file,
    List<String> destination,
  ) async {}
}

class _ShareBackend extends _PortableBackend {
  final pendingShares = Completer<List<FileShare>>();
  int listCalls = 0;
  int createCalls = 0;
  int revokeCalls = 0;
  Account? requestedAccount;

  @override
  Future<List<FileShare>> shares(Account account, CloudFile file) {
    requestedAccount = account;
    listCalls++;
    return pendingShares.future;
  }

  @override
  Future<FileShare> createLink(
    Account account,
    CloudFile file, {
    String? password,
    DateTime? expires,
  }) async {
    requestedAccount = account;
    createCalls++;
    return FileShare(
      id: '1',
      kind: ShareKind.link,
      url: Uri.parse('https://example.test/share'),
    );
  }

  @override
  Future<void> revokeShare(Account account, FileShare share) async {
    requestedAccount = account;
    revokeCalls++;
  }
}

class _MapBackend extends _PortableBackend {
  final requests = <Completer<List<PhotoMapCluster>>>[];

  @override
  Future<List<PhotoMapCluster>> mapClusters(
    Account account, {
    required PhotoMapBounds bounds,
    required int zoom,
    List<String> path = const [],
  }) {
    final request = Completer<List<PhotoMapCluster>>();
    requests.add(request);
    return request.future;
  }
}

class _DelayedMoveBackend extends _PortableBackend {
  final started = Completer<void>();
  final finished = Completer<void>();
  final moved = <({Account account, CloudFile file})>[];

  @override
  Future<void> move(
    Account account,
    CloudFile file,
    List<String> destination,
  ) async {
    moved.add((account: account, file: file));
    if (!started.isCompleted) started.complete();
    await finished.future;
  }
}

class _BatchDeleteBackend extends _PortableBackend {
  int? failSecond;
  int inFlight = 0, peak = 0;
  final calls = <String, int>{};
  final gate = Completer<void>();
  final started = Completer<void>();
  @override
  Future<void> delete(Account account, CloudFile file) async {
    expect(file.pending, isFalse);
    expect(file.etag, 'original');
    final attempt = calls.update(file.name, (n) => n + 1, ifAbsent: () => 1);
    inFlight++;
    if (inFlight > peak) peak = inFlight;
    if (inFlight == 3 && !started.isCompleted) started.complete();
    try {
      await gate.future;
      if (file.name == '1.jpg' && failSecond != null) {
        throw CloudException(
          'Server failure',
          statusCode: failSecond,
          retryable: true,
        );
      }
      if (file.name == '7.jpg' && attempt == 1) {
        throw const CloudException('Locked', statusCode: 423);
      }
    } finally {
      inFlight--;
    }
  }
}

class _DelayedPlaybackBackend extends _PortableBackend {
  final started = Completer<void>();
  final result = Completer<PlaybackSource>();

  @override
  Future<PlaybackSource> playbackSource(Account account, CloudFile file) {
    started.complete();
    return result.future;
  }
}

void main() {
  const account = _PortableAccount('portable|account');

  for (final stop in [false, true]) {
    test(
      '63 selected timeline files resolve together, bounded deletes, stop=$stop',
      () async {
        final backend = _BatchDeleteBackend();
        final controller =
            AppController(store: _SessionStore(), client: backend)
              ..account = account
              ..target = DriveTarget([]);
        addTearDown(controller.dispose);
        final files = [
          for (var i = 0; i < 63; i++)
            CloudFile(
              path: [CloudFile.pendingRoot, '$i'],
              name: '$i.jpg',
              id: '$i',
              isDirectory: false,
              etag: 'original',
            ),
        ];
        backend.resolution.complete({
          for (final file in files)
            file.id!: file.atPath(['Photos', file.name]).withRevision('later'),
        });
        final result = controller.organize(files, 'delete');
        await backend.started.future;
        expect(controller.deleting, isTrue);
        expect(backend.resolutionCalls, 1);
        if (stop) controller.stopDeletes();
        backend.gate.complete();
        expect(await result, !stop, reason: controller.error);
        expect(backend.peak, 3);
        expect(backend.inFlight, 0);
        expect(controller.completed, stop ? 3 : 63);
        expect(backend.calls.length, stop ? 3 : 63);
        if (!stop) expect(backend.calls['7.jpg'], 2);
        expect(controller.busy, isFalse);
        expect(controller.deleting, isFalse);
      },
    );
  }

  for (final code in [500, 429]) {
    test('63 Drive deletes with HTTP $code on the second file', () async {
      final backend = _BatchDeleteBackend()..failSecond = code;
      backend.gate.complete();
      final controller = AppController(store: _SessionStore(), client: backend)
        ..account = account
        ..target = DriveTarget([]);
      addTearDown(controller.dispose);
      final files = [
        for (var i = 0; i < 63; i++)
          CloudFile(
            path: ['$i.jpg'],
            name: '$i.jpg',
            isDirectory: false,
            etag: 'original',
          ),
      ];
      final deleted = <String>{};
      expect(
        await controller.organize(
          files,
          'delete',
          onDeleted: (file) => deleted.add(file.name),
        ),
        isFalse,
      );
      expect(controller.error, contains('1.jpg: Server failure (HTTP $code)'));
      expect(deleted, isNot(contains('1.jpg')));
      expect(backend.calls['1.jpg'], 1);
      expect(backend.inFlight, 0);
      expect(controller.busy, isFalse);
      expect(backend.folderListings, 0);
      if (code == 500) {
        expect(deleted, hasLength(62));
      } else {
        expect(backend.calls.length, lessThan(63));
      }
    });
  }

  test('library batch resolves all files before mutating any', () async {
    final backend = _PortableBackend();
    addTearDown(backend.close);
    const file = CloudFile(
      path: ['photo.jpg'],
      name: 'photo.jpg',
      isDirectory: false,
    );
    final actions = LibraryMutations(
      client: backend,
      store: FileStore(),
      resolve: (item) async {
        if (item != file) throw const CloudException('Location unavailable.');
        return item;
      },
      checkSession: () {},
      onCompleted: () => fail('A partial batch was applied.'),
    );
    await expectLater(
      actions.run(
        [
          file,
          file.atPath(['missing.jpg']),
        ],
        'delete',
        account: account,
      ),
      throwsA(isA<CloudException>()),
    );
  });

  test(
    'discovery identities round-trip without numeric provider assumptions',
    () {
      const person = RecognizedPerson(
        id: 'group:people/blue|1',
        name: 'Group',
        count: 2,
        cover: 'photo:opaque/1',
      );
      final restored = RecognizedPerson.fromJson(person.toJson());
      expect(restored.id, person.id);
      expect(restored.cover, person.cover);
      final sorted = [
        const RecognizedPerson(id: '1x', name: '', count: 1),
        const RecognizedPerson(id: '10', name: '', count: 1),
        const RecognizedPerson(id: '2', name: '', count: 1),
      ]..sort(RecognizedPerson.compareByCount);
      expect(sorted.map((item) => item.id), ['2', '10', '1x']);
    },
  );

  test(
    'multi-file actions stop without touching a replacement account',
    () async {
      final backend = _DelayedMoveBackend();
      final controller = AppController(store: _SessionStore(), client: backend)
        ..account = account;
      addTearDown(controller.dispose);
      const first = CloudFile(
        path: ['a.jpg'],
        name: 'a.jpg',
        isDirectory: false,
      );
      const second = CloudFile(
        path: ['b.jpg'],
        name: 'b.jpg',
        isDirectory: false,
      );
      controller.fileStore.putAll([first, second]);
      final result = controller.organize(
        [first, second],
        'move',
        destination: ['Folder'],
      );
      await backend.started.future;
      controller.account = const _PortableAccount('portable|other');
      backend.finished.complete();
      expect(await result, isFalse);
      expect(backend.moved, hasLength(1));
      expect(backend.moved.single.account, same(account));
      expect(controller.fileStore[first.key], isNotNull);
      expect(controller.fileStore['Folder/a.jpg'], isNull);
      expect(controller.busy, isFalse);
    },
  );

  test(
    'resolved locations reconcile every listing and retain timeline data',
    () {
      final store = FileStore();
      final first = MediaListing();
      final second = MediaListing();
      final pending = CloudFile(
        path: const [CloudFile.pendingRoot, 'opaque:1'],
        name: 'photo.jpg',
        isDirectory: false,
        id: 'opaque:1',
        taken: DateTime.utc(2020, 3, 5),
        captureDay: 18326,
        etag: 'timeline-revision',
      );
      final real = pending.atPath(['Pictures', 'photo.jpg']);
      first.add(store, [pending]);
      second.add(store, [pending, real]);
      final result = reconcileFileLocation(
        store,
        [first, second],
        pending,
        real,
      );
      expect(result.listingsChanged, isTrue);
      expect(result.file!.captureDay, pending.captureDay);
      expect(result.file!.etag, 'timeline-revision');
      expect(first.keys, [real.key]);
      expect(second.keys, [real.key]);
      expect(store[pending.key], isNull);
      expect(store[real.key]!.taken, pending.taken);
    },
  );

  test('missing locations are removed from every listing', () {
    final store = FileStore();
    const pending = CloudFile(
      path: [CloudFile.pendingRoot, 'opaque:1'],
      name: 'photo.jpg',
      isDirectory: false,
      id: 'opaque:1',
    );
    final first = MediaListing()..add(store, [pending]);
    final second = MediaListing()..add(store, [pending]);
    final result = reconcileFileLocation(store, [first, second], pending, null);
    expect(result.file, isNull);
    expect(result.listingsChanged, isTrue);
    expect(first.keys, isEmpty);
    expect(second.keys, isEmpty);
    expect(store[pending.key], isNull);
  });

  test(
    'map session merges wrapped clusters and stops superseded requests',
    () async {
      final backend = _MapBackend();
      final controller = AppController(store: _SessionStore(), client: backend)
        ..account = account;
      addTearDown(controller.dispose);
      final bounds = PhotoMapBounds.viewport(
        south: -10,
        north: 10,
        west: 170,
        east: 190,
      );
      final cluster = PhotoMapCluster(
        id: 'cluster:opaque/1',
        location: PhotoLocation(0, 175),
        count: 2,
      );
      var current = true;
      final session = controller.photoMapSession();
      final loading = session.clusters(
        bounds,
        zoom: 5,
        isCurrentViewport: () => current,
      );
      backend.requests.first.complete([cluster]);
      await Future<void>.delayed(Duration.zero);
      expect(backend.requests, hasLength(2));
      backend.requests.last.complete([cluster]);
      expect((await loading)!.map((c) => c.id), ['cluster:opaque/1']);

      final stale = session.clusters(
        bounds,
        zoom: 5,
        isCurrentViewport: () => current,
      );
      current = false;
      backend.requests.last.complete([cluster]);
      expect(await stale, isNull);
      expect(backend.requests, hasLength(3));

      current = true;
      final oldAccount = session.clusters(
        bounds,
        zoom: 5,
        isCurrentViewport: () => current,
      );
      final failed = expectLater(oldAccount, throwsA(isA<CloudException>()));
      controller.account = const _PortableAccount('portable|other');
      backend.requests.last.complete([cluster]);
      await failed;
      expect(backend.requests, hasLength(4));
    },
  );

  test('share lookup resolves lazily and cannot cross accounts', () async {
    final backend = _ShareBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account;
    addTearDown(controller.dispose);
    const file = CloudFile(
      path: [CloudFile.pendingRoot, 'opaque:1'],
      name: 'photo.jpg',
      isDirectory: false,
      id: 'opaque:1',
    );
    final session = controller.shareSession(file);
    final pending = session.createLink();
    final failure = expectLater(pending, throwsA(isA<CloudException>()));
    expect(backend.resolutionCalls, 1);
    expect(backend.createCalls, 0);
    controller.account = const _PortableAccount('portable|other');
    backend.resolution.complete({
      'opaque:1': file.atPath(['Pictures', 'photo.jpg']),
    });
    await failure;
    expect(backend.createCalls, 0);
  });

  test(
    'playback preparation rejects a stale account after resolving',
    () async {
      final backend = _PortableBackend();
      final controller = AppController(store: _SessionStore(), client: backend)
        ..account = account;
      addTearDown(controller.dispose);
      const file = CloudFile(
        path: [CloudFile.pendingRoot, 'opaque:1'],
        name: 'video.mp4',
        isDirectory: false,
        contentType: 'video/mp4',
        id: 'opaque:1',
      );
      final pending = controller.preparePlayback(file);
      final failure = expectLater(pending, throwsA(isA<CloudException>()));
      controller.account = const _PortableAccount('portable|other');
      backend.resolution.complete({
        'opaque:1': file.atPath(['Videos', 'video.mp4']),
      });
      await failure;
    },
  );

  test('late playback source is rejected after account change', () async {
    final backend = _DelayedPlaybackBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account;
    addTearDown(controller.dispose);
    const file = CloudFile(
      path: [CloudFile.pendingRoot, 'opaque:1'],
      name: 'video.mp4',
      isDirectory: false,
      contentType: 'video/mp4',
      id: 'opaque:1',
    );
    final pending = controller.preparePlayback(file, preferStream: true);
    final failure = expectLater(pending, throwsA(isA<CloudException>()));
    await backend.started.future;
    controller.account = const _PortableAccount('portable|other');
    backend.result.complete((
      uri: Uri.parse('https://media.example/video'),
      headers: <String, String>{},
    ));
    await failure;
  });

  test(
    'share panel operations are bound to their initiating account',
    () async {
      final backend = _ShareBackend();
      final controller = AppController(store: _SessionStore(), client: backend)
        ..account = account;
      addTearDown(controller.dispose);
      const file = CloudFile(
        path: ['photo.jpg'],
        name: 'photo.jpg',
        isDirectory: false,
      );
      final session = controller.shareSession(file);
      final created = await session.createLink(password: 'password');
      expect(backend.requestedAccount, same(account));
      await session.revoke(created);
      final pending = session.list();
      final failed = expectLater(pending, throwsA(isA<CloudException>()));
      await Future<void>.delayed(Duration.zero);
      expect(backend.listCalls, 1);
      controller.account = const _PortableAccount('portable|other');
      backend.pendingShares.complete([created]);
      await failed;
      await expectLater(session.createLink(), throwsA(isA<CloudException>()));
      await expectLater(
        session.revoke(created),
        throwsA(isA<CloudException>()),
      );
      expect(backend.createCalls, 1);
      expect(backend.revokeCalls, 1);
      expect(backend.listCalls, 1);
    },
  );

  test('listing persists opaque continuation tokens unchanged', () {
    final listing = MediaListing()
      ..cursor = 'provider:continuation/opaque=='
      ..more = true;
    final restored = MediaListing.fromJson(listing.toJson());
    expect(restored.cursor, 'provider:continuation/opaque==');
    expect(restored.more, isTrue);
  });

  test('moving a file invalidates its cached lazy location', () async {
    final backend = _QueuedResolutionBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account
      ..target = DriveTarget([]);
    addTearDown(controller.dispose);
    const file = CloudFile(
      path: [CloudFile.pendingRoot, 'opaque:1'],
      name: 'photo.jpg',
      isDirectory: false,
      id: 'opaque:1',
    );
    final first = controller.resolve(file);
    backend.requests.first.complete({
      'opaque:1': file.atPath(['Old', 'photo.jpg']),
    });
    final resolved = await first;
    expect(
      await controller.organize([resolved], 'move', destination: ['New']),
      isTrue,
    );
    final refreshed = controller.resolve(file);
    expect(backend.resolutionCalls, 2);
    backend.requests.last.complete({
      'opaque:1': file.atPath(['New', 'photo.jpg']),
    });
    expect((await refreshed).path, ['New', 'photo.jpg']);
  });

  test(
    'folder cache uses provider revision independent of file metadata',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'ncloud-provider-folder-',
      );
      final cache = LocalCache(() async => root);
      final backend = _PortableBackend();
      final controller = AppController(
        store: _SessionStore(),
        client: backend,
        cache: cache,
      )..account = account;
      try {
        expect(await controller.folderContents(['Photos']), hasLength(1));
        await cache.writeLibrary(
          'library-v1|${account.storageKey}',
          controller.fileStore,
        );
        controller.fileStore.markStale();
        expect(await controller.folderContents(['Photos']), hasLength(1));
        expect(backend.folderListings, 1);
        expect(backend.folderInspections, 1);
      } finally {
        controller.dispose();
        await cache.close();
        await root.delete(recursive: true);
      }
    },
  );

  test('late initial page cannot populate a replacement account', () async {
    final backend = _PortableBackend()..delayedPage = Completer();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account
      ..timelineIndexAvailable = false;
    controller.setBrowsingActive(false);
    addTearDown(controller.dispose);
    final pending = controller.load();
    await backend.pageRequested.future;
    controller.account = const _PortableAccount('portable|other');
    backend.delayedPage!.complete(
      const TimelineResult.page([
        CloudFile(
          path: ['Pictures', 'private.jpg'],
          name: 'private.jpg',
          isDirectory: false,
          id: 'private',
        ),
      ], null),
    );
    await pending;
    expect(controller.fileStore.length, 0);
    expect(controller.items, isEmpty);
  });

  test('late initial page cannot overwrite a newer destination', () async {
    final backend = _PortableBackend()..delayedPage = Completer();
    final delayed = backend.delayedPage!;
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account
      ..timelineIndexAvailable = false;
    controller.setBrowsingActive(false);
    addTearDown(controller.dispose);
    final pending = controller.load();
    await backend.pageRequested.future;
    backend.delayedPage = null;
    await controller.select(Destination.favorites);
    final keys = controller.fileStore
        .where((_) => true)
        .map((file) => file.key)
        .toSet();
    delayed.complete(
      const TimelineResult.page([
        CloudFile(
          path: ['Pictures', 'stale.jpg'],
          name: 'stale.jpg',
          isDirectory: false,
        ),
      ], null),
    );
    await pending;
    expect(
      controller.fileStore.where((_) => true).map((file) => file.key).toSet(),
      keys,
    );
    expect(controller.items.any((file) => file.name == 'stale.jpg'), isFalse);
  });

  testWidgets(
    'library monitoring restarts when the account configuration changes',
    (tester) async {
      final backend = _PortableBackend();
      final controller = AppController(store: _SessionStore(), client: backend)
        ..account = account
        ..target = DriveTarget([]);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => AppShell(controller: controller),
          ),
        ),
      );
      await tester.pump();
      expect(backend.subscriptions, 1);
      controller.account = account.withPhotoRoot(['Photos']);
      controller.notifyListeners();
      await tester.pump();
      await tester.pump();
      expect(backend.subscriptions, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('old preview batches cannot strand a new session queue', (
    tester,
  ) async {
    final backend = _PortableBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account
      ..timelineIndexAvailable = true;
    addTearDown(controller.dispose);
    CloudFile photo(int id) => CloudFile(
      path: ['Pictures', '$id.jpg'],
      name: '$id.jpg',
      isDirectory: false,
      contentType: 'image/jpeg',
      id: '$id',
    );
    final cancelled = <Future<void>>[];
    for (var batch = 0; batch < 3; batch++) {
      for (var index = 0; index < 2; index++) {
        cancelled.add(
          expectLater(
            controller.preview(photo(batch * 2 + index)),
            throwsA(isA<PreviewCancelled>()),
          ),
        );
      }
      await tester.pump(const Duration(milliseconds: 12));
    }
    expect(backend.batches, hasLength(3));
    controller.account = account.withPhotoRoot(['Pictures']);
    final next = [controller.preview(photo(10)), controller.preview(photo(11))];
    await tester.pump(const Duration(milliseconds: 12));
    expect(backend.batches, hasLength(3));
    backend.batches.first.complete([null, null]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    expect(backend.batches, hasLength(4));
    for (final batch in backend.batches.skip(1)) {
      batch.complete([null, null]);
    }
    await tester.pump();
    await Future.wait(cancelled);
    expect(await Future.wait(next), [
      [1, 2, 3],
      [1, 2, 3],
    ]);
  });

  testWidgets('disposing cancels previews still queued for batching', (
    tester,
  ) async {
    final backend = _PortableBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account
      ..timelineIndexAvailable = true;
    const file = CloudFile(
      path: ['Pictures', 'one.jpg'],
      name: 'one.jpg',
      isDirectory: false,
      contentType: 'image/jpeg',
      id: 'opaque:one',
    );
    final cancelled = expectLater(
      controller.preview(file),
      throwsA(isA<PreviewCancelled>()),
    );
    controller.dispose();
    await cancelled;
    await tester.pump(const Duration(milliseconds: 20));
    expect(backend.batches, isEmpty);
  });

  testWidgets('queued previews cannot cross account changes', (tester) async {
    final backend = _PortableBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account
      ..timelineIndexAvailable = true;
    addTearDown(controller.dispose);
    const file = CloudFile(
      path: ['Pictures', 'one.jpg'],
      name: 'one.jpg',
      isDirectory: false,
      contentType: 'image/jpeg',
      id: 'opaque:one',
    );
    final cancelled = expectLater(
      controller.preview(file),
      throwsA(isA<PreviewCancelled>()),
    );
    controller.account = const _PortableAccount('portable|other');
    final current = controller.preview(file);
    await tester.pump(const Duration(milliseconds: 12));
    await cancelled;
    expect(await current, [1, 2, 3]);
    expect(backend.batches, isEmpty);
  });

  test(
    'file resolution cannot populate another session with stale paths',
    () async {
      final backend = _PortableBackend();
      final controller = AppController(store: _SessionStore(), client: backend)
        ..account = account;
      addTearDown(controller.dispose);
      const file = CloudFile(
        path: [CloudFile.pendingRoot, 'opaque:1'],
        name: 'photo.jpg',
        isDirectory: false,
        id: 'opaque:1',
      );

      final pending = controller.resolve(file);
      final failed = expectLater(pending, throwsA(isA<CloudException>()));
      controller.account = null;
      backend.resolution.complete({
        'opaque:1': file.atPath(['Pictures', 'photo.jpg']),
      });
      await failed;
      expect(controller.fileStore.length, 0);
    },
  );

  test('resolved file locations are not reused across accounts', () async {
    final backend = _PortableBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account;
    addTearDown(controller.dispose);
    const file = CloudFile(
      path: [CloudFile.pendingRoot, 'opaque:1'],
      name: 'photo.jpg',
      isDirectory: false,
      id: 'opaque:1',
    );
    backend.resolution.complete({
      'opaque:1': file.atPath(['Pictures', 'photo.jpg']),
    });
    await controller.resolve(file);
    controller.account = const _PortableAccount('portable|other');
    await controller.resolve(file);
    expect(backend.resolutionCalls, 2);
  });

  test('concurrent resolution shares one provider request', () async {
    final backend = _PortableBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account;
    addTearDown(controller.dispose);
    const file = CloudFile(
      path: [CloudFile.pendingRoot, 'opaque:1'],
      name: 'photo.jpg',
      isDirectory: false,
      id: 'opaque:1',
    );
    final first = controller.resolve(file);
    final second = controller.resolve(file);
    expect(backend.resolutionCalls, 1);
    backend.resolution.complete({
      'opaque:1': file.atPath(['Pictures', 'photo.jpg']),
    });
    expect((await first).path, ['Pictures', 'photo.jpg']);
    expect((await second).path, ['Pictures', 'photo.jpg']);
  });

  test('resolution preserves timeline metadata after store eviction', () async {
    final backend = _PortableBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account;
    addTearDown(controller.dispose);
    final taken = DateTime.utc(2020, 3, 5);
    final file = CloudFile(
      path: const [CloudFile.pendingRoot, 'opaque:1'],
      name: 'photo.jpg',
      isDirectory: false,
      id: 'opaque:1',
      taken: taken,
      captureDay: 18326,
      etag: 'timeline-revision',
    );
    final pending = controller.resolve(file);
    backend.resolution.complete({
      'opaque:1': const CloudFile(
        path: ['Pictures', 'photo.jpg'],
        name: 'photo.jpg',
        isDirectory: false,
        id: 'opaque:1',
        etag: 'provider-revision',
      ),
    });
    final resolved = await pending;
    expect(resolved.taken, taken);
    expect(resolved.captureDay, 18326);
    expect(resolved.etag, 'timeline-revision');
  });

  test(
    'late download metadata cannot refill an invalidated location cache',
    () {
      final backend = _PortableBackend();
      addTearDown(backend.close);
      const file = CloudFile(
        path: [CloudFile.pendingRoot, 'opaque:1'],
        name: 'photo.jpg',
        isDirectory: false,
        id: 'opaque:1',
      );
      var applications = 0;
      final resolver = FileResolver(
        client: backend,
        account: () => account,
        active: () => true,
        apply: (original, resolved) {
          applications++;
          return resolved;
        },
      );
      final generation = resolver.generation;
      resolver.clear();
      resolver.remember(
        account,
        file,
        file.atPath(['Pictures', 'photo.jpg']),
        generation: generation,
      );
      expect(applications, 0);
      expect(resolver.cached(file), isNull);
    },
  );

  test(
    'late resolution cannot overwrite a remembered download location',
    () async {
      final backend = _PortableBackend();
      addTearDown(backend.close);
      const pending = CloudFile(
        path: [CloudFile.pendingRoot, 'opaque:1'],
        name: 'photo.jpg',
        isDirectory: false,
        id: 'opaque:1',
      );
      final downloaded = pending.atPath(['new', 'photo.jpg']);
      final older = pending.atPath(['old', 'photo.jpg']);
      final applied = <CloudFile?>[];
      final resolver = FileResolver(
        client: backend,
        account: () => account,
        active: () => true,
        apply: (original, result) {
          applied.add(result);
          return result;
        },
      );
      final request = resolver.resolve(pending);
      resolver.remember(
        account,
        pending,
        downloaded,
        generation: resolver.generation,
      );
      backend.resolution.complete({'opaque:1': older});
      expect(await request, same(downloaded));
      expect(applied, [downloaded]);
      expect(resolver.cached(pending), same(downloaded));
    },
  );

  test(
    'resolution cannot refill a cache cleared during reconciliation',
    () async {
      final backend = _PortableBackend();
      addTearDown(backend.close);
      const file = CloudFile(
        path: [CloudFile.pendingRoot, 'opaque:1'],
        name: 'photo.jpg',
        isDirectory: false,
        id: 'opaque:1',
      );
      late final FileResolver resolver;
      resolver = FileResolver(
        client: backend,
        account: () => account,
        active: () => true,
        apply: (id, result) {
          resolver.clear();
          return result;
        },
      );
      final pending = resolver.resolve(file);
      final failed = expectLater(pending, throwsA(isA<CloudException>()));
      backend.resolution.complete({
        'opaque:1': file.atPath(['Pictures', 'photo.jpg']),
      });
      await failed;
      expect(resolver.cached(file), isNull);
    },
  );

  test(
    'an old resolution cannot displace a new request after clearing',
    () async {
      final backend = _QueuedResolutionBackend();
      addTearDown(backend.close);
      const file = CloudFile(
        path: [CloudFile.pendingRoot, 'opaque:1'],
        name: 'photo.jpg',
        isDirectory: false,
        id: 'opaque:1',
      );
      final resolver = FileResolver(
        client: backend,
        account: () => account,
        active: () => true,
        apply: (id, result) => result,
      );
      final old = resolver.resolve(file);
      final oldFailure = expectLater(old, throwsA(isA<CloudException>()));
      resolver.clear();
      final current = resolver.resolve(file);
      backend.requests.first.complete({
        'opaque:1': file.atPath(['Old', 'photo.jpg']),
      });
      await oldFailure;
      final joined = resolver.resolve(file);
      expect(backend.resolutionCalls, 2);
      backend.requests.last.complete({
        'opaque:1': file.atPath(['New', 'photo.jpg']),
      });
      expect((await current).path, ['New', 'photo.jpg']);
      expect((await joined).path, ['New', 'photo.jpg']);
    },
  );

  test('file resolution cannot refill an explicitly cleared cache', () async {
    final backend = _PortableBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account;
    addTearDown(controller.dispose);
    const file = CloudFile(
      path: [CloudFile.pendingRoot, 'opaque:1'],
      name: 'photo.jpg',
      isDirectory: false,
      id: 'opaque:1',
    );
    final pending = controller.resolve(file);
    final failed = expectLater(pending, throwsA(isA<CloudException>()));
    await controller.clearCache();
    backend.resolution.complete({
      'opaque:1': file.atPath(['Pictures', 'photo.jpg']),
    });
    await failed;
    expect(controller.fileStore.length, 0);
  });

  test(
    'controller pages, previews and streams through a different backend',
    () async {
      final backend = _PortableBackend();
      final controller = AppController(store: _SessionStore(), client: backend)
        ..account = account
        ..timelineIndexAvailable = false;
      addTearDown(controller.dispose);
      await controller.load();
      expect(controller.error, isNull);
      expect(controller.items, hasLength(2));
      expect(controller.hasMore, isTrue);
      await controller.loadNextPage();
      expect(controller.items, hasLength(3));
      expect(controller.hasMore, isFalse);
      expect(backend.requestedLimits, [200, 200]);
      final source = (await controller.preparePlayback(
        controller.items.first,
      )).source!;
      expect(source.uri.host, 'media.example');
      expect(source.headers, {'Authorization': 'Bearer media-token'});
      expect(await controller.preview(controller.items.first, size: 64), [
        1,
        2,
        3,
      ]);
    },
  );

  testWidgets('controller monitor ignores hints after its account changes', (
    tester,
  ) async {
    final backend = _PortableBackend();
    final controller = AppController(store: _SessionStore(), client: backend)
      ..account = account;
    addTearDown(controller.dispose);
    var checks = 0;
    final monitor = controller.createChangeMonitor((ids, pushed) async {
      checks++;
      return false;
    })!;
    addTearDown(monitor.dispose);
    monitor.activity();
    await tester.pump();
    expect(checks, 1);
    controller.account = const _PortableAccount('portable|other');
    backend.hints.add({'opaque:1'});
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(checks, 1);
    monitor.dispose();
  });

  testWidgets(
    'change monitoring accepts opaque backend hints and cancels them',
    (tester) async {
      final backend = _PortableBackend();
      final checks = <({Set<String>? ids, bool pushed})>[];
      final monitor = ChangeMonitor(
        client: backend,
        account: account,
        check: (ids, pushed) async {
          checks.add((ids: ids, pushed: pushed));
          return false;
        },
        onActive: (_) {},
        onError: (error) => fail('$error'),
      );
      addTearDown(() {
        monitor.dispose();
        backend.close();
      });
      monitor.activity();
      await tester.pump();
      expect(backend.hints.hasListener, isTrue);
      backend.hints.add({'opaque:file-A', 'opaque:file-B'});
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(checks.last.ids, {'opaque:file-A', 'opaque:file-B'});
      expect(checks.last.pushed, isTrue);
      backend.hints.add({for (var i = 0; i < 300; i++) 'first:$i'});
      backend.hints.add({for (var i = 0; i < 300; i++) 'second:$i'});
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(checks.last.ids, isNull);
      expect(checks.last.pushed, isTrue);
      monitor.setForeground(false);
      await tester.pump();
      expect(backend.hints.hasListener, isFalse);
    },
  );
}
