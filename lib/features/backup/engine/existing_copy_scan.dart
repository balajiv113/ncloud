import '../../../core/cloud/cloud_backend.dart';
import '../../../models.dart';
import 'checksum_index.dart';

/// A phone photo the scan can look at. [key] identifies the photo's content
/// version, so a hash is kept while the photo is unchanged.
class PhotoRef {
  const PhotoRef(this.id, this.key);

  final String id;
  final String key;
}

/// Where one account's existing copies are: the signed-in [session], the
/// [client] that can list their checksums, and the cloud folders to index,
/// starting from [roots].
class ScanTarget {
  const ScanTarget({
    required this.session,
    required this.client,
    required this.roots,
  });

  final Account session;
  final CloudChecksums client;
  final List<List<String>> roots;
}

/// The cloud copy a phone photo was found to have.
class CopyMatch {
  const CopyMatch(this.account, this.path);

  final String account;
  final List<String> path;
}

/// Finds which phone photos already exist in the cloud, by content.
///
/// Each target folder is listed (metadata only) into a [ChecksumIndex]. A
/// photo is matched only when its SHA-1 equals a SHA-1 the server stores; names
/// and sizes never decide it. Hashes are kept by [PhotoRef.key], so a photo is
/// hashed once and not again on later scans.
class ExistingCopyScan {
  ExistingCopyScan({ChecksumIndex? index, this.maxFolders = 2000})
    : index = index ?? ChecksumIndex();

  final ChecksumIndex index;
  final int maxFolders;
  final Map<String, String?> _hashes = {};

  /// The hashes kept so far, by photo key, for saving between launches.
  Map<String, String?> get hashes => Map.unmodifiable(_hashes);

  /// Starts from hashes saved by an earlier launch, so only photos with no
  /// saved hash are read again.
  void seed(Map<String, String?> saved) => _hashes.addAll(saved);

  /// Forgets the hashes of photos that are no longer on the phone.
  void keepOnly(Set<String> keys) =>
      _hashes.removeWhere((key, _) => !keys.contains(key));

  /// Indexes every target folder, then matches each photo by its SHA-1.
  /// [sha1Of] is called only for photos whose hash is not kept yet; it returns
  /// null when the phone cannot read the photo, which is never matched.
  Future<Map<String, CopyMatch>> run({
    required List<ScanTarget> targets,
    required List<PhotoRef> photos,
    required Future<String?> Function(PhotoRef photo) sha1Of,
  }) async {
    for (final target in targets) {
      await _index(target);
    }
    final matches = <String, CopyMatch>{};
    for (final photo in photos) {
      final sha1 = _hashes.containsKey(photo.key)
          ? _hashes[photo.key]
          : (_hashes[photo.key] = await sha1Of(photo));
      if (sha1 == null) continue;
      final hit = index.lookup(sha1).firstOrNull;
      if (hit != null) {
        matches[photo.id] = CopyMatch(hit.$1, hit.$2);
      }
    }
    return matches;
  }

  Future<void> _index(ScanTarget target) async {
    final account = target.session.storageKey;
    final queue = [...target.roots];
    var listed = 0;
    while (queue.isNotEmpty && listed < maxFolders) {
      final folder = queue.removeAt(0);
      final listing = await target.client.checksumListing(
        target.session,
        folder,
      );
      listed++;
      index.store(
        account: account,
        folder: folder,
        revision: listing.revision ?? '',
        files: listing.files,
      );
      queue.addAll(listing.folders);
    }
  }

  /// Forgets everything for [account], as when it is removed.
  void drop(String account) => index.drop(account);
}
