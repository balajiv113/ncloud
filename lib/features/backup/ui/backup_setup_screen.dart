import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/app_controller.dart';
import '../archive/export_metadata.dart';
import '../archive/export_selection.dart';
import 'backup_status.dart';
import '../state/backup_controller.dart';
import '../../../core/ui/messages.dart' show showError;
import '../../../shared/ui/folder_picker.dart' show chooseFolder;
import '../model/sync_rules.dart';
import '../model/backup_schedule.dart';
import '../platform/album_folders.dart';
import '../platform/device_library.dart';
import 'album_exclude_sheet.dart';
import 'album_folders_sheet.dart';

typedef ImportOptions = ({
  ExportKind kind,
  List<String> paths,
  List<String> destination,
  bool wifiOnly,
  bool trustNameSize,
  SyncRules rules,
});

class BackupSetupScreen extends StatefulWidget {
  const BackupSetupScreen({
    super.key,
    required this.controller,
    this.pair,
    this.suggestedAlbum,
    this.pickExport = pickPhotoExport,
  });
  final String? suggestedAlbum;
  final Future<ExportSelection?> Function() pickExport;
  final AppController controller;
  final FolderPair? pair;

  @override
  State<BackupSetupScreen> createState() => _BackupSetupScreenState();
}

class _BackupSetupScreenState extends State<BackupSetupScreen> {
  BackupController get sync => widget.controller.backup;
  late final TextEditingController _include;
  late final TextEditingController _exclude;
  DeviceFolder? _source;
  ExportSelection? _export;
  ExportKind? _kind;
  bool get _lowSpace =>
      _export?.available != null && _export!.available! < _export!.bytes;

  /// How much of the photo library may be read, when the source is the library.
  LibraryPermission? _libraryPermission;
  FolderPair? _pair;
  List<String>? _destination;
  bool _daily = false;
  bool _onNewPhotos = false;
  bool _wifiOnly = true;
  bool _removeAfterUpload = false;
  bool get _canTrash =>
      !sync.mediaLibrary &&
      _export == null &&
      _source != null &&
      _source!.kind != DeviceSourceKind.folder &&
      sync.access is RemovableAccess;
  bool _trustNameSize = false;
  bool _busy = false;
  TimeOfDay _time = const TimeOfDay(hour: 14, minute: 0);

  @override
  void initState() {
    super.initState();
    final pair = widget.pair;
    _pair = pair;
    _source = pair?.folder;
    _destination = sync.mediaLibrary ? const [] : pair?.remote;
    _include = TextEditingController(text: pair?.rules.includeText ?? '');
    _exclude = TextEditingController(text: pair?.rules.excludeText ?? '');
    _wifiOnly = pair?.wifiOnly ?? true;
    _removeAfterUpload = pair?.removeAfterUpload ?? false;
    _trustNameSize = pair?.trustNameSize ?? false;
    _daily = pair?.schedule != null;
    _onNewPhotos = pair?.schedule?.onNewPhotos ?? false;
    if (widget.suggestedAlbum != null && pair == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _suggest();
      });
    }
    if (pair?.schedule case final schedule?) {
      _time = TimeOfDay(hour: schedule.hour, minute: schedule.minute);
    }
  }

  Future<void> _suggest() => _perform(() async {
    final source = sync.ios
        ? (await sync.photoAlbums())
              .where((a) => a.name == widget.suggestedAlbum)
              .singleOrNull
        : await sync.access.pick();
    if (mounted && source != null) setState(() => _source = source);
  });

  @override
  void dispose() {
    _include.dispose();
    _exclude.dispose();
    super.dispose();
  }

  Future<void> _perform(Future<void> Function() operation) async {
    setState(() => _busy = true);
    try {
      await operation();
    } catch (e) {
      if (e is BackupScheduleFailure) _pair = e.pair;
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Chooses which albums get a folder of their own in the whole-library backup.
  Future<void> _chooseAlbums() => _perform(() async {
    final source = _source;
    if (source == null) return;
    final chosen = albumsOf(source.token) ?? const <AlbumChoice>[];
    final left = {for (final a in excludedOf(source.token)) a.token};
    final available = [
      for (final album in await sync.photoAlbums())
        if (album.token != cameraRollToken && !left.contains(album.token))
          AlbumChoice(album.token, album.name),
    ];
    if (!mounted) return;
    final result = await showModalBottomSheet<List<AlbumChoice>>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => AlbumFoldersSheet(available: available, chosen: chosen),
    );
    if (mounted && result != null) {
      setState(
        () =>
            _source = cameraRollWith(result, exclude: excludedOf(source.token)),
      );
    }
  });

  /// Chooses which phone folders are left out of the whole-library backup.
  Future<void> _chooseExcludedFolders() => _perform(() async {
    final source = _source;
    if (source == null) return;
    final left = {
      for (final path in DeviceFolder.excludedFolders(source.token))
        path.join('/'),
    };
    final folders = [
      for (final folder in await sync.libraryFolders())
        // Files at the very top of the storage have no folder to name.
        if (folder.path.isNotEmpty)
          AlbumChoice(
            folder.path.join('/'),
            folder.name,
            subtitle: '${folder.files} ${folder.files == 1 ? 'file' : 'files'}',
          ),
    ];
    if (!mounted) return;
    final result = await showModalBottomSheet<List<AlbumChoice>>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => AlbumExcludeSheet(
        available: folders,
        chosen: [
          for (final folder in folders)
            if (left.contains(folder.token)) folder,
        ],
        title: 'Leave out folders',
        empty: 'No photo folders were found on this phone.',
      ),
    );
    if (mounted && result != null) {
      setState(
        () => _source = DeviceFolder.library(
          excluded: [for (final folder in result) folder.token.split('/')],
        ),
      );
    }
  });

  /// Chooses which albums are left out of the whole-library backup.
  Future<void> _chooseExcluded() => _perform(() async {
    final source = _source;
    if (source == null) return;
    final folders = albumsOf(source.token) ?? const <AlbumChoice>[];
    final inFolders = {for (final a in folders) a.token};
    final available = [
      for (final album in await sync.photoAlbums())
        if (album.token != cameraRollToken && !inFolders.contains(album.token))
          AlbumChoice(album.token, album.name),
    ];
    if (!mounted) return;
    final result = await showModalBottomSheet<List<AlbumChoice>>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => AlbumExcludeSheet(
        available: available,
        chosen: excludedOf(source.token),
      ),
    );
    if (mounted && result != null) {
      setState(() => _source = cameraRollWith(folders, exclude: result));
    }
  });

  Future<void> _pick() => _perform(() async {
    DeviceFolder? selected;
    final library = !sync.ios && await sync.libraryPermission() != null;
    if (!mounted) return;
    final choice = (_pair != null && (sync.ios || !library))
        ? 'device'
        : await showModalBottomSheet<String>(
            context: context,
            showDragHandle: true,
            isScrollControlled: true,
            builder: (context) => SafeArea(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (library)
                      ListTile(
                        leading: const Icon(Icons.photo_library_outlined),
                        title: const Text('All photos & videos'),
                        subtitle: const Text(
                          'Everything in your phone’s gallery, by its own folders',
                        ),
                        onTap: () => Navigator.pop(context, 'library'),
                      ),
                    ListTile(
                      leading: Icon(
                        sync.ios
                            ? Icons.collections_outlined
                            : Icons.folder_outlined,
                      ),
                      title: Text(sync.ios ? 'Photos album' : 'A folder'),
                      subtitle: Text(
                        sync.ios
                            ? 'Camera Roll or a specific album'
                            : 'Any folder, such as Documents',
                      ),
                      onTap: () => Navigator.pop(context, 'device'),
                    ),
                    if (_pair == null)
                      ListTile(
                        leading: const Icon(Icons.archive_outlined),
                        title: const Text('Photo export'),
                        subtitle: const Text(
                          'Google Photos or Snapchat Memories · One-time import. Select all ZIP parts together, including the JSON metadata.',
                        ),
                        onTap: () => Navigator.pop(context, 'export'),
                      ),
                  ],
                ),
              ),
            ),
          );
    if (!mounted || choice == null) return;
    if (choice == 'export') {
      final selection = await widget.pickExport();
      if (!mounted || selection == null) return;
      final kind =
          selection.kind ??
          await showModalBottomSheet<ExportKind>(
            context: context,
            showDragHandle: true,
            builder: (context) => SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const ListTile(
                    title: Text('Which service created this export?'),
                    subtitle: Text(
                      'We couldn’t identify these files automatically.',
                    ),
                  ),
                  for (final source in ExportKind.values)
                    ListTile(
                      title: Text(source.label),
                      onTap: () => Navigator.pop(context, source),
                    ),
                ],
              ),
            ),
          );
      if (!mounted || kind == null) return;
      setState(() {
        _source = null;
        _libraryPermission = null;
        _export = selection;
        _kind = kind;
        _daily = false;
        _onNewPhotos = false;
        _removeAfterUpload = false;
      });
      return;
    }
    if (sync.ios) {
      final albums = await sync.photoAlbums();
      if (!mounted) return;
      selected = await showModalBottomSheet<DeviceFolder>(
        context: context,
        showDragHandle: true,
        builder: (context) => SafeArea(
          child: albums.isEmpty
              ? const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('No albums available'),
                )
              : ListView(
                  shrinkWrap: true,
                  children: [
                    for (final album in albums)
                      ListTile(
                        title: Text(album.name),
                        onTap: () => Navigator.pop(context, album),
                      ),
                  ],
                ),
        ),
      );
    } else if (choice == 'library') {
      selected = await sync.chooseLibrary();
    } else {
      selected = await sync.access.pick();
    }
    if (mounted && selected != null) {
      final permission = selected.kind == DeviceSourceKind.library
          ? await sync.libraryPermission()
          : null;
      if (mounted) {
        setState(() {
          _source = selected;
          _export = null;
          _kind = null;
          _removeAfterUpload = false;
          _libraryPermission = permission;
        });
      }
    }
  });

  /// Include and exclude patterns are for choosing files in a folder. A whole
  /// library is chosen by album or folder instead, so they are hidden there,
  /// unless the backup already has some, which must stay visible to be changed.
  bool get _showPatterns {
    final source = _source;
    final whole =
        source != null &&
        (source.kind == DeviceSourceKind.library || isCameraRoll(source.token));
    return !whole || _include.text.isNotEmpty || _exclude.text.isNotEmpty;
  }

  /// What the source is called: the library is not just "Phone".
  static String _sourceLabel(DeviceFolder source) =>
      source.kind == DeviceSourceKind.library
      ? 'All photos & videos'
      : source.name;

  Future<void> _save() => _perform(() async {
    final rules = SyncRules.patterns(_include.text, _exclude.text);
    if (_export != null) {
      Navigator.pop<ImportOptions>(context, (
        kind: _kind!,
        paths: _export!.paths,
        destination: _destination!,
        wifiOnly: _wifiOnly,
        trustNameSize: _trustNameSize,
        rules: rules,
      ));
      return;
    }
    final schedule = _daily
        ? BackupSchedule.forTime(
            _time.hour,
            _time.minute,
            previous: _pair?.schedule,
            onNewPhotos: sync.android && _onNewPhotos,
          )
        : null;
    await sync.add(
      _sourceLabel(_source!),
      _source!,
      _destination!,
      wifiOnly: _wifiOnly,
      trustNameSize: _trustNameSize,
      rules: rules,
      replacing: _pair,
      removeAfterUpload: _canTrash && _removeAfterUpload,
      schedule: schedule,
    );
    // A newly saved rule is appended by add(). Preview it before the first run.
    if (mounted) {
      Navigator.pop(
        context,
        widget.pair == null && sync.pairs.isNotEmpty ? sync.pairs.last : null,
      );
    }
  });

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(_pair == null ? 'New backup' : 'Edit backup'),
      actions: [
        TextButton(
          onPressed:
              _busy ||
                  _destination == null ||
                  _lowSpace ||
                  (_export == null &&
                      (_source == null ||
                          (sync.ios &&
                              _source!.kind != DeviceSourceKind.photoAlbum)))
              ? null
              : _save,
          child: Text(_export == null ? 'Save' : 'Prepare'),
        ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.all(20),
      children: [
        if (widget.suggestedAlbum != null && _source == null && _export == null)
          Text('Choose ${widget.suggestedAlbum} to back up just this album.'),
        if (_export case final selection?)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('${_kind!.label} import'),
            subtitle: Text(
              'One-time · ${selection.paths.length} selected · About ${formatSize(selection.bytes)} to unpack${selection.available == null ? '' : ' · ${formatSize(selection.available!)} free'}\n${_lowSpace
                  ? 'Free up space or select a smaller export.'
                  : sync.mediaLibrary
                  ? 'Dates and locations are embedded locally where supported. Standalone XMP files and album folders are not imported.'
                  : 'Dates and locations are restored locally. All files go directly into the chosen folder, without year or album folders.'}',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy ? null : _pick,
          )
        else
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              sync.ios && _pair != null ? 'Photos album' : 'What to back up',
            ),
            subtitle: Text(
              _source == null ? 'Choose source' : _sourceLabel(_source!),
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy ? null : _pick,
          ),
        if (sync.ios && _source != null && isCameraRoll(_source!.token))
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Albums in their own folders'),
            subtitle: Text(switch (albumsOf(_source!.token)!) {
              [] => 'None: everything in Camera Roll',
              final albums => albums.map((a) => a.name).join(', '),
            }),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy ? null : _chooseAlbums,
          ),
        if (sync.ios && _source != null && isCameraRoll(_source!.token))
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Leave out albums'),
            subtitle: Text(switch (excludedOf(_source!.token)) {
              [] => 'None',
              final albums => albums.map((a) => a.name).join(', '),
            }),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy ? null : _chooseExcluded,
          ),
        if (_source?.kind == DeviceSourceKind.library)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Leave out folders'),
            subtitle: Text(switch (DeviceFolder.excludedFolders(
              _source!.token,
            )) {
              [] => 'None',
              final paths => paths.map((p) => p.last).join(', '),
            }),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy ? null : _chooseExcludedFolders,
          ),
        if (_libraryPermission == LibraryPermission.partial)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'Only some of your photos are visible to ncloud. Allow all '
              'photos and videos in your phone\'s settings to back up '
              'everything.',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.tertiary,
              ),
            ),
          ),
        if (sync.mediaLibrary)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('${sync.serviceName} library'),
            subtitle: const Text(
              'Photos and videos only. The server chooses the upload folder and indexes each original. Device copies are kept.',
            ),
          )
        else
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Cloud destination'),
            subtitle: Text(
              _destination == null
                  ? 'Choose folder'
                  : '/${[..._destination!, if (_source != null) _source!.name].join('/')}',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy
                ? null
                : () => _perform(() async {
                    final selected = await chooseFolder(
                      context,
                      loadFolders: widget.controller.folderContents,
                      sources: const [],
                    );
                    if (mounted && selected != null) {
                      setState(() => _destination = selected);
                    }
                  }),
          ),
        const Divider(height: 24),
        if (_export == null && sync.scheduler.supported) ...[
          const SizedBox(height: 20),
          DropdownButtonFormField<bool>(
            initialValue: _daily,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Schedule'),
            items: const [
              DropdownMenuItem(value: false, child: Text('Manual')),
              DropdownMenuItem(value: true, child: Text('Daily')),
            ],
            onChanged: _busy
                ? null
                : (value) => setState(() => _daily = value!),
          ),
          if (_daily)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                sync.scheduler.notice ??
                    'Your phone may delay the backup to save battery.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (_daily && sync.android)
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('Also when new photos arrive'),
              subtitle: const Text(
                'Back up a minute or so after photos or videos are added, '
                'not only at the daily time.',
              ),
              value: _onNewPhotos,
              onChanged: _busy
                  ? null
                  : (value) => setState(() => _onNewPhotos = value),
            ),
          if (_daily)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Time'),
              subtitle: Text(_time.format(context)),
              trailing: const Icon(Icons.schedule),
              onTap: _busy
                  ? null
                  : () async {
                      final time = await showTimePicker(
                        context: context,
                        initialTime: _time,
                      );
                      if (context.mounted && time != null) {
                        setState(() => _time = time);
                      }
                    },
            ),
        ],
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('Wi-Fi only'),
          value: _wifiOnly,
          onChanged: _busy
              ? null
              : (value) => setState(() => _wifiOnly = value),
        ),
        if (_canTrash)
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('Remove from device after upload'),
            subtitle: Text(
              'After a successful backup, automatically move newly uploaded photos and videos, including favorites, to trash after verifying them on Nextcloud. Your phone may ask for confirmation.${sync.ios ? ' This also removes them from other albums and devices using iCloud Photos.' : ''}',
            ),
            value: _removeAfterUpload,
            onChanged: _busy
                ? null
                : (value) => setState(() => _removeAfterUpload = value),
          ),
        ExpansionTile(
          title: const Text('Advanced settings'),
          tilePadding: EdgeInsets.zero,
          initiallyExpanded:
              _trustNameSize ||
              _include.text.isNotEmpty ||
              _exclude.text.isNotEmpty,
          children: [
            if (_showPatterns) ...[
              TextField(
                controller: _include,
                enabled: !_busy,
                decoration: const InputDecoration(
                  labelText: 'Include patterns',
                  hintText: '*.jpg, *.mp4',
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _exclude,
                enabled: !_busy,
                decoration: const InputDecoration(
                  labelText: 'Exclude patterns',
                  hintText: 'Screenshots/**, *.tmp',
                ),
              ),
            ],
            if (!sync.mediaLibrary)
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: const Text('Trust matching name, size and date'),
                subtitle: const Text(
                  'Skip downloads when the name, size and modification time match in the same folder. Cleanup also trusts these matches, so a phone original can be removed without comparing contents. Different files can share these details. Off by default.',
                ),
                value: _trustNameSize,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _trustNameSize = value),
              ),
          ],
        ),
        if (_pair case final pair?)
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: _busy
                ? null
                : () => _perform(() async {
                    final confirmed = await showDialog<bool>(
                      context: context,
                      builder: (dialog) => AlertDialog(
                        title: const Text('Remove backup rule?'),
                        content: Text(
                          'This stops future backups and removes their history. Files stay on your phone and ${sync.serviceName}.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dialog, false),
                            child: const Text('Cancel'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(dialog, true),
                            child: const Text('Remove rule'),
                          ),
                        ],
                      ),
                    );
                    if (confirmed != true || !context.mounted) return;
                    await sync.forget(pair);
                    if (context.mounted) Navigator.pop(context);
                  }),
            child: const Text('Remove backup'),
          ),
      ],
    ),
  );
}
