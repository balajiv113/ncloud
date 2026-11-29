/// One file in a cloud folder, as the server reports it: its path, and the
/// SHA-1 the server stores for it when it has one.
class IndexedFile {
  const IndexedFile(this.path, this.sha1);

  final List<String> path;
  final String? sha1;
}

/// The SHA-1 index of the cloud folders that can hold a phone album's photos,
/// per account. A folder is cached with the revision it was read at, so it is
/// read again only when its revision changes. A phone photo is backed up when
/// its SHA-1 is in the index of some account; names and sizes never decide it.
class ChecksumIndex {
  final Map<String, Map<String, _Folder>> _accounts = {};

  /// Records the files of [folder] in [account], read at [revision].
  void store({
    required String account,
    required List<String> folder,
    required String revision,
    required List<IndexedFile> files,
  }) {
    final folders = _accounts.putIfAbsent(account, () => {});
    folders[folder.join('/')] = _Folder(revision, files);
  }

  /// Whether [folder] in [account] is cached at [revision], so it need not be
  /// read again.
  bool isCurrent({
    required String account,
    required List<String> folder,
    required String revision,
  }) => _accounts[account]?[folder.join('/')]?.revision == revision;

  /// Every cloud copy of a file with [sha1], in every account, as the account
  /// key and the path. Empty when nothing has that SHA-1.
  List<(String, List<String>)> lookup(String sha1) => [
    for (final account in _accounts.entries)
      for (final folder in account.value.values)
        for (final file in folder.files)
          if (file.sha1 == sha1) (account.key, file.path),
  ];

  /// Forgets everything stored for [account], as when it is removed.
  void drop(String account) => _accounts.remove(account);

  /// Forgets all indexes.
  void clear() => _accounts.clear();
}

class _Folder {
  const _Folder(this.revision, this.files);

  final String revision;
  final List<IndexedFile> files;
}
