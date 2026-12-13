import '../../core/cloud/cloud_backend.dart';
import '../../core/storage/file_store.dart';
import '../../models.dart';

/// Applies a batch of library mutations to the initiating account and cache.
class LibraryMutations {
  LibraryMutations({
    required this.client,
    required this.store,
    required this.resolve,
    required this.checkSession,
    required this.onCompleted,
  });

  final CloudBackend client;
  final FileStore store;
  final Future<CloudFile> Function(CloudFile) resolve;
  final void Function() checkSession;
  final void Function() onCompleted;

  Future<void> run(
    List<CloudFile> files,
    String operation, {
    required Account? account,
    void Function(CloudFile)? onDeleted,
    bool Function()? stopDeleting,
    List<String>? destination,
    String? newName,
    bool favorite = true,
  }) async {
    if (account == null) {
      throw const CloudException('Sign in to manage files.');
    }
    // Resolve timeline placeholders together before issuing any DELETEs.
    // Do not republish the entire library once per resolved photo.
    final ids = operation == 'delete'
        ? {
            for (final file in files)
              if (file.pending && file.id != null) file.id!,
          }
        : const <String>{};
    checkSession();
    final locations = ids.length > 1
        ? await client.resolveFileIds(account, ids.toList())
        : null;
    final resolved = <CloudFile>[];
    for (final file in files) {
      checkSession();
      if (stopDeleting?.call() == true) return;
      if (locations != null && file.pending) {
        final real = locations[file.id];
        if (real == null ||
            real.pending ||
            real.id != file.id ||
            real.isDirectory ||
            file.readOnly) {
          throw CloudException(
            '${file.name} is no longer available. Refresh the selection.',
          );
        }
        // Keep the selected revision as the precondition, not a replacement
        // that happened to be found by the location lookup.
        resolved.add(
          file.etag?.isNotEmpty == true ? real.withRevision(file.etag) : real,
        );
      } else {
        resolved.add(await resolve(file));
      }
      checkSession();
    }
    if (operation == 'delete') {
      await _delete(account, files, resolved, onDeleted, stopDeleting);
      return;
    }
    for (final file in resolved) {
      checkSession();
      if (file.readOnly) {
        throw const CloudException(
          'This album item is view-only. Manage its original on your server.',
        );
      }
      if (operation == 'move' || operation == 'copy' || operation == 'rename') {
        final target = operation == 'rename'
            ? [...file.path.take(file.path.length - 1), newName!]
            : [...?destination, newName ?? file.name];
        validateName(target.last);
        if (file.isDirectory && pathStartsWith(target, file.path)) {
          throw const CloudException(
            'A folder cannot be placed inside itself.',
          );
        }
        if (operation == 'copy') {
          await client.copy(account, file, target);
        } else {
          await client.move(account, file, target);
        }
        checkSession();
        store.moveTree(file.path, target, copy: operation == 'copy');
      } else if (operation == 'favorite') {
        await client.setFavorite(account, file, favorite);
        checkSession();
        store.update(file.key, (f) => f.withFavorite(favorite));
      } else {
        throw const CloudException('This action is not supported.');
      }
      onCompleted();
    }
  }

  Future<void> _delete(
    Account account,
    List<CloudFile> originals,
    List<CloudFile> files,
    void Function(CloudFile)? onDeleted,
    bool Function()? stopped,
  ) async {
    // Never overlap directory operations with their descendants. A small
    // window hides network round trips for large groups of individual files.
    final parallel = files.length >= 4 && files.every((f) => !f.isDirectory);
    var next = 0;
    var halt = false;
    var serverErrors = 0;
    CloudException? firstFailure;
    final locked = <int>[];
    Future<void> remove(int index, {bool retry = false}) async {
      checkSession();
      final file = files[index];
      try {
        if (file.readOnly ||
            file.canDelete == false ||
            originals[index].canDelete == false) {
          throw const CloudException(
            'The server does not allow deleting this item.',
            statusCode: 403,
          );
        }
        await client.delete(account, file);
      } on CloudException catch (error) {
        checkSession();
        final revision = file.etag;
        if (parallel &&
            !retry &&
            error.statusCode == 423 &&
            revision != null &&
            revision.isNotEmpty &&
            !revision.startsWith('W/')) {
          locked.add(index);
          return;
        }
        if (files.length == 1) rethrow;
        final code = error.statusCode;
        final failure = CloudException(
          '${file.name}: ${error.message}${code == null || error.message.contains('HTTP $code') ? '' : ' (HTTP $code)'}',
          statusCode: error.statusCode,
          retryable: error.retryable,
        );
        // A single file can fail inside Nextcloud's trash handling with 500.
        // Leave it for manual review; stop if the server keeps failing.
        final isolated = code == 500 && ++serverErrors == 1;
        if (!isolated && !const {403, 404, 409, 412, 423}.contains(code)) {
          throw failure;
        }
        firstFailure ??= failure;
        return;
      }
      checkSession();
      if (file.isDirectory) {
        store.removeTree(file.path);
      } else {
        store.removeFile(file);
      }
      if (originals[index].pending) store.removeKeys([originals[index].key]);
      onDeleted?.call(originals[index]);
      onCompleted();
    }

    Future<void> worker() async {
      try {
        while (!halt && next < files.length && stopped?.call() != true) {
          await remove(next++);
        }
      } catch (_) {
        // Finish requests already sent, but don't start more on a connection,
        // session or rate-limit failure. Never replay an ambiguous timeout.
        halt = true;
        rethrow;
      }
    }

    await Future.wait([for (var i = 0; i < (parallel ? 3 : 1); i++) worker()]);
    // A server can briefly lock siblings while updating the trash. Retry only
    // explicit lock rejections, serially and with the original If-Match.
    if (locked.isNotEmpty && stopped?.call() != true) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      for (final index in locked) {
        if (stopped?.call() == true) break;
        await remove(index, retry: true);
      }
    }
    if (firstFailure != null) throw firstFailure!;
  }
}
