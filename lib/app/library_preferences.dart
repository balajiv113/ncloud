import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/storage/local_cache.dart';
import '../models.dart';
import 'shell/library_view.dart';

/// Account-scoped view choices and a bounded list of unfinished videos. Only
/// opaque keys are persisted, never media URLs or account credentials.
class LibraryPreferences extends ChangeNotifier {
  LibraryPreferences(this._cache);
  final LocalCache? _cache;
  String? _key;
  ThemeMode theme = ThemeMode.system;
  int density = 3;
  bool driveGrid = false;
  LibrarySort driveSort = LibrarySort.newest;
  LibrarySort albumSort = LibrarySort.newest;
  final _positions = <String, int>{};
  final _covers = <String, String>{};
  void setCover(CloudAlbum album, CloudFile file) {
    if (file.id == null) return;
    _covers[cacheDigest(album.reference.join('/'))] = file.id!;
    _save();
    notifyListeners();
  }

  CloudFile? cover(CloudAlbum album) {
    final id = _covers[cacheDigest(album.reference.join('/'))];
    if (id == null) return album.cover;
    return CloudFile(
      path: ['album-cover', ...album.reference, id],
      name: album.name,
      id: id,
      contentType: 'image/jpeg',
      isDirectory: false,
    );
  }

  Future<void> restore(Account account) async {
    if (_key != null && _key != cacheDigest(account.storageKey)) reset();
    final key = _key = cacheDigest(account.storageKey);
    final saved = await _cache?.readPreferences(key);
    if (_key != key || saved == null) return;
    theme =
        ThemeMode.values.where((v) => v.name == saved['theme']).firstOrNull ??
        ThemeMode.system;
    driveGrid = saved['driveGrid'] == true;
    if (saved['covers'] case final Map covers) {
      for (final entry in covers.entries) {
        if (entry.key is String && entry.value is String) {
          _covers[entry.key as String] = entry.value as String;
        }
      }
    }
    driveSort =
        LibrarySort.values
            .where((v) => v.name == saved['driveSort'])
            .firstOrNull ??
        LibrarySort.newest;
    albumSort =
        LibrarySort.values
            .where((v) => v.name == saved['albumSort'])
            .firstOrNull ??
        LibrarySort.newest;
    if (saved['density'] case final int n) density = n.clamp(2, 6);
    if (saved['positions'] case final Map positions) {
      for (final entry in positions.entries.take(100)) {
        if (entry.key is String && entry.value is int) {
          _positions[entry.key as String] = entry.value as int;
        }
      }
    }
    notifyListeners();
  }

  void update({
    ThemeMode? theme,
    int? density,
    bool? driveGrid,
    LibrarySort? driveSort,
    LibrarySort? albumSort,
  }) {
    this.theme = theme ?? this.theme;
    this.density = density ?? this.density;
    this.driveGrid = driveGrid ?? this.driveGrid;
    this.driveSort = driveSort ?? this.driveSort;
    this.albumSort = albumSort ?? this.albumSort;
    _save();
    notifyListeners();
  }

  String _videoKey(CloudFile file) =>
      cacheDigest('${file.id ?? file.key}|${file.etag}|${file.size}');
  Duration position(CloudFile file) =>
      Duration(milliseconds: _positions[_videoKey(file)] ?? 0);

  void remember(CloudFile file, Duration position, Duration duration) {
    if (duration <= Duration.zero) return;
    final key = _videoKey(file);
    final old = _positions.remove(key);
    if (position.inSeconds >= 3 &&
        duration - position > const Duration(seconds: 3)) {
      _positions[key] = position.inMilliseconds;
    }
    if (_positions.length > 100) _positions.remove(_positions.keys.first);
    if (_positions[key] != old) _save();
  }

  void _save() {
    final key = _key;
    if (key == null) return;
    unawaited(
      _cache?.writePreferences(key, {
        'theme': theme.name,
        'density': density,
        'driveGrid': driveGrid,
        'driveSort': driveSort.name,
        'albumSort': albumSort.name,
        'positions': Map.of(_positions),
        'covers': Map.of(_covers),
      }),
    );
  }

  void reset() {
    _key = null;
    _positions.clear();
    _covers.clear();
    theme = ThemeMode.system;
    density = 3;
    driveSort = LibrarySort.newest;
    albumSort = LibrarySort.newest;
    driveGrid = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _key = null;
    super.dispose();
  }
}
