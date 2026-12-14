import 'dart:async';
import 'dart:collection';

import '../../core/cloud/cloud_backend.dart';
import '../../core/storage/local_cache.dart';
import '../../diagnostics.dart';
import '../../models.dart';

/// The albums of an account: Smart albums found by walking the photo source
/// folder, and albums stored on the server. It restores them from disk,
/// reuses them for fifteen minutes (or while the source folder's revision is
/// unchanged), and drops results that arrive after the account or a newer load
/// replaced them.
class AlbumCatalogue {
  static const _parallelFolders = 4;
  static const _coverBatch = 80;
  static const _batchThreshold = 12;
  AlbumCatalogue({
    required this.client,
    required this.cache,
    required this.account,
    required this.disposed,
    required this.onChanged,
    required this.photoRoot,
    required this.listFolder,
    required this.ensureIndex,
    required this.indexAvailable,
    required this.hydrate,
  });

  final CloudBackend client;
  final LocalCache? cache;
  final Account? Function() account;
  final bool Function() disposed;
  final void Function() onChanged;

  /// The folder albums are discovered under.
  final List<String> Function() photoRoot;

  /// Lists a folder through the shared folder cache.
  final Future<List<CloudFile>> Function(
    Account session,
    List<String> path, {
    bool force,
    bool Function()? isCurrent,
  })
  listFolder;

  /// Finds out whether the server has a day index before discovery uses it.
  final Future<void> Function(Account session) ensureIndex;
  final bool Function() indexAvailable;

  /// Brings stored cover thumbnails into memory.
  final void Function(Iterable<CloudFile> files) hydrate;

  final List<SmartAlbum> smart = [];
  List<CloudAlbum> server = [];
  bool discovering = false;
  int discovered = 0;
  String? error;
  String? serverError;

  /// The photo source chosen automatically when the account names none.
  List<String>? autoRoot;

  DateTime? _updated;
  String? _rootKey;
  String? _etag;
  int _version = 0;
  Future<void>? _task;
  Account? _session;

  bool _current(int generation, Account session) =>
      generation == _version && account() == session && !disposed();

  Future<void> load({bool refresh = false}) async {
    final session = account();
    if (session == null || disposed()) return;
    final pending = _task;
    if (!refresh && pending != null && _session == session) {
      return pending;
    }
    final generation = _version + 1;
    final task = () async {
      try {
        await _discover(session, refresh: refresh);
      } catch (e) {
        if (_current(generation, session)) {
          error = errorMessage(e);
          onChanged();
        }
      }
    }();
    _task = task;
    _session = session;
    try {
      await task;
    } finally {
      if (identical(_task, task)) _task = null;
    }
  }

  Future<void> _discover(Account session, {required bool refresh}) async {
    final generation = ++_version;
    if (client is MediaLibraryProvider) {
      discovering = true;
      error = null;
      onChanged();
      try {
        await _loadServerAlbums(session, generation);
      } finally {
        if (_current(generation, session)) {
          discovering = false;
          onChanged();
        }
      }
      return;
    }
    if (session.photoRoot == null && autoRoot == null) {
      final sourceKey = 'album-source|${session.storageKey}';
      final saved = await cache?.readDocument(sourceKey);
      if (!_current(generation, session)) {
        return;
      }
      if (saved != null) {
        autoRoot = (saved['path'] as List).cast<String>();
      } else {
        final roots = await listFolder(
          session,
          [],
          isCurrent: () => generation == _version,
        );
        if (!_current(generation, session)) {
          return;
        }
        autoRoot = roots.any((f) => f.isDirectory && f.name == 'Photos')
            ? ['Photos']
            : [];
        await cache?.writeDocument(sourceKey, {'path': autoRoot});
      }
    }
    if (!_current(generation, session)) {
      return;
    }
    final root = [...photoRoot()];
    final rootKey = '${session.storageKey}|${root.join('/')}';
    if (!refresh &&
        _rootKey == rootKey &&
        _updated != null &&
        DateTime.now().difference(_updated!) < const Duration(minutes: 15)) {
      return;
    }
    final key = 'album-catalogue-v5|$rootKey';
    if (_rootKey != rootKey) {
      smart.clear();
      _updated = null;
      _etag = null;
      _rootKey = rootKey;
      server = [];
    }
    if (_updated == null) {
      final saved = await cache?.readDocument(key);
      if (!_current(generation, session)) return;
      if (saved != null) {
        smart.clear();
        smart.addAll(
          (saved['albums'] as List).map(
            (value) =>
                SmartAlbum.fromJson((value as Map).cast<String, dynamic>()),
          ),
        );
        server = [
          for (final value in saved['native'] as List)
            CloudAlbum.fromJson((value as Map).cast<String, dynamic>()),
        ];
        hydrate([
          ...smart.expand((album) => album.files.take(1)),
          ...server.map((album) => album.cover).nonNulls,
        ]);
        onChanged();
        final updated = DateTime.tryParse(saved['updated'] as String? ?? '');
        _updated = updated;
        _etag = saved['etag'] as String?;
        if (!refresh &&
            updated != null &&
            DateTime.now().difference(updated) < const Duration(minutes: 15)) {
          return;
        }
      }
    }
    // Only a stale snapshot needs a revision before deciding whether to walk.
    // On first load the ETag is useful for next time, not a prerequisite.
    Future<String?> revision() async {
      if (cache == null) return null;
      try {
        return (await client.listFolder(
          session,
          root,
          metadataOnly: true,
          optional: true,
        )).revision;
      } on Object {
        // An optional revision lookup must not block discovery.
        return null;
      }
    }

    final pendingRevision = revision();
    final etag = !refresh && _updated != null ? await pendingRevision : null;
    if (!_current(generation, session)) {
      return;
    }
    if (!refresh && _updated != null && etag != null && etag == _etag) {
      // Album memberships can change independently of the files' etags.
      await _loadServerAlbums(session, generation);
      if (!_current(generation, session)) {
        return;
      }
      _updated = DateTime.now();
      await _save(key);
      return;
    }
    discovering = true;
    error = null;
    discovered = 0;
    final nativeLoad = _loadServerAlbums(session, generation);
    onChanged();
    try {
      await ensureIndex(session);
      if (!_current(generation, session)) return;
      final found = await _walk(session, root, generation, refresh);
      if (!_current(generation, session)) return;
      smart
        ..clear()
        ..addAll(found);
      onChanged();
      await nativeLoad;
      final revision = await pendingRevision;
      if (!_current(generation, session)) {
        return;
      }
      _updated = DateTime.now();
      _etag = revision;
      await _save(key);
    } catch (e) {
      if (_current(generation, session)) {
        error = errorMessage(e);
      }
      rethrow;
    } finally {
      if (generation == _version) {
        discovering = false;
        onChanged();
      }
    }
  }

  /// Independent branches share a small work queue. A grouping folder can
  /// enqueue its children without waiting for a slower sibling to finish.
  Future<List<SmartAlbum>> _walk(
    Account session,
    List<String> root,
    int generation,
    bool refresh,
  ) async {
    final source = PhotoFolder(root, const []);
    final queue = Queue<PhotoFolder>()..add(source);
    final batches = Queue<List<PhotoFolder>>();
    var batchSupported = true;
    final indexed = indexAvailable();
    final cold = smart.isEmpty;
    final children = <PhotoFolder, List<PhotoFolder>>{};
    final albums = <PhotoFolder, SmartAlbum>{};
    final seen = {root.map(Uri.encodeComponent).join('/')};
    final finished = Completer<void>();
    var active = 0;
    Timer? repaint;
    bool current() => !finished.isCompleted && _current(generation, session);

    void publish(PhotoFolder folder, List<CloudFile> covers) {
      final album = SmartAlbum(path: folder.path, files: covers);
      albums[folder] = album;
      // Keep a complete old catalogue visible during refresh. Never persist a
      // partial first scan, and don't rebuild the gallery for every response.
      if (!cold) return;
      smart.add(album);
      if (smart.length == 1) {
        onChanged();
      } else {
        repaint ??= Timer(const Duration(milliseconds: 150), () {
          repaint = null;
          if (current()) onChanged();
        });
      }
    }

    void enqueue(List<PhotoFolder> next) {
      if (!indexed || !batchSupported || next.length < _batchThreshold) {
        queue.addAll(next);
        return;
      }
      // Don't put the first cards behind a potentially slow DAV search.
      queue.addAll(next.take(2));
      for (var start = 2; start < next.length; start += _coverBatch) {
        batches.add(
          next.sublist(start, (start + _coverBatch).clamp(0, next.length)),
        );
      }
    }

    // Memories can return a preview inherited from a nested album. One DAV
    // lookup resolves many covers, but only a *direct* child proves an album.
    // Missing, moved or inherited covers still get the normal folder check.
    Future<void> resolveCovers(List<PhotoFolder> batch) async {
      final ids = {
        for (final folder in batch) ?folder.previews.firstOrNull?.id,
      };
      if (!batchSupported || ids.isEmpty) {
        queue.addAll(batch);
        return;
      }
      final Map<String, CloudFile> files;
      try {
        files = await client.resolveFileIds(session, ids.toList());
      } on Exception {
        batchSupported = false;
        queue.addAll(batch);
        return;
      }
      if (!current()) return;
      for (final folder in batch) {
        final file = files[folder.previews.firstOrNull?.id];
        if (file != null &&
            file.isMedia &&
            !file.isDirectory &&
            !file.pending &&
            file.path.length == folder.path.length + 1 &&
            pathStartsWith(file.path, folder.path)) {
          discovered++;
          publish(folder, folder.previews);
        } else {
          queue.add(folder);
        }
      }
    }

    Future<void> visit(PhotoFolder folder) async {
      final atRoot = identical(folder, source);
      final List<CloudFile> covers;
      final List<PhotoFolder> branches;
      if (indexed) {
        final result = await client.photoFolder(
          session,
          folder,
          includeChildrenWithMedia: atRoot,
        );
        covers = result.covers;
        branches = result.children;
      } else {
        final contents = await listFolder(
          session,
          folder.path,
          force: refresh,
          isCurrent: current,
        );
        covers = contents.where((file) => file.isMedia).take(1).toList();
        branches = [
          if (atRoot || covers.isEmpty)
            for (final file in contents)
              if (file.isDirectory) PhotoFolder(file.path, const []),
        ];
      }
      if (!current()) return;
      discovered++;
      // A preview can be inherited from a descendant. Stop only at the first
      // folder with direct media, except for loose photos at the source root.
      if (atRoot || covers.isEmpty) {
        final next = [
          for (final child in branches)
            if (child.path.length == folder.path.length + 1 &&
                pathStartsWith(child.path, folder.path) &&
                seen.add(child.path.map(Uri.encodeComponent).join('/')))
              child,
        ];
        children[folder] = next;
        enqueue(next);
      }
      if (covers.isNotEmpty) publish(folder, covers);
    }

    void pump() {
      if (finished.isCompleted) return;
      while (current() &&
          active < _parallelFolders &&
          (queue.isNotEmpty || batches.isNotEmpty)) {
        active++;
        final task = queue.isNotEmpty
            ? visit(queue.removeFirst())
            : resolveCovers(batches.removeFirst());
        task.then(
          (_) {
            active--;
            pump();
          },
          onError: (Object error, StackTrace stack) {
            if (!finished.isCompleted) finished.completeError(error, stack);
          },
        );
      }
      if (active == 0) finished.complete();
    }

    pump();
    try {
      await finished.future;
    } finally {
      repaint?.cancel();
    }
    if (!_current(generation, session)) return const [];
    // Network completion order must not change the saved discovery order.
    final ordered = <SmartAlbum>[];
    queue.add(source);
    while (queue.isNotEmpty) {
      final folder = queue.removeFirst();
      if (albums[folder] case final album?) ordered.add(album);
      queue.addAll(children[folder] ?? const []);
    }
    return ordered;
  }

  Future<void> _save(String key) async {
    await cache?.writeDocument(key, {
      'updated': _updated!.toIso8601String(),
      'etag': _etag,
      'albums': smart.map((a) => a.toJson()).toList(),
      'native': [for (final album in server) album.toJson()],
    });
  }

  Future<void> _loadServerAlbums(Account session, int generation) async {
    serverError = null;
    try {
      final lists = await Future.wait([
        client.albums(session),
        client.albums(session, shared: true),
      ]);
      if (_current(generation, session)) {
        server = lists.expand((list) => list).toList();
      }
    } catch (e) {
      if (_current(generation, session)) {
        serverError = 'Could not load server albums. ${errorMessage(e)}';
      }
    } finally {
      if (_current(generation, session)) {
        onChanged();
      }
    }
  }

  /// Keeps what is shown but marks it stale, so the next load refreshes it and
  /// anything in flight is dropped.
  void invalidate() {
    if (_updated != null) _updated = DateTime.fromMillisecondsSinceEpoch(0);
    _version++;
    _task = null;
    _session = null;
    discovering = false;
  }

  /// Forgets everything, as after signing out.
  void reset() {
    smart.clear();
    server = [];
    _version++;
    _updated = null;
    _rootKey = null;
    _etag = null;
    _task = null;
    _session = null;
    discovering = false;
    discovered = 0;
    error = null;
    serverError = null;
    autoRoot = null;
  }
}
