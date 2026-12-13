import 'dart:io';
import 'package:material_ui/material_ui.dart';

import 'package:flutter/services.dart';
import '../../app/app_controller.dart';
import '../../app/browse_target.dart';
import '../../core/cloud/cloud_backend.dart';
import '../../models.dart';
import '../../shared/ui/folder_picker.dart';
import '../backup/ui/backup_status.dart';
import '../account/login_screen.dart';
import '../../diagnostics.dart';
import '../backup/ui/folder_backup_screen.dart';
import '../phone/phone_photos_tile.dart';
import '../../core/ui/messages.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, required this.controller});
  final AppController controller;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) => Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Nextcloud account'),
                  const SizedBox(height: 16),
                  Text(
                    controller.account?.displayName ?? 'Disconnected',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 8),
                  Text(controller.account?.serverLabel ?? ''),
                  if (controller.account case final account?)
                    if (controller.client case final CloudStorageInfo client)
                      _ServerStatus(
                        key: ObjectKey(account),
                        account: account,
                        client: client,
                      ),
                  TextButton.icon(
                    onPressed: controller.busy || controller.signingIn
                        ? null
                        : () => reconnect(context, controller),
                    icon: const Icon(Icons.sync),
                    label: const Text('Reconnect'),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (Platform.isAndroid || Platform.isIOS)
            ListTile(
              leading: const Icon(Icons.cloud_upload_outlined),
              title: const Text('Backup'),
              subtitle: Text(
                Platform.isIOS
                    ? 'Choose Photos albums'
                    : 'Choose device folders',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => FolderBackupScreen(controller: controller),
                ),
              ),
            ),
          if (Platform.isAndroid || Platform.isIOS)
            PhonePhotosTile(controller: controller),
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Photo source'),
            subtitle: Text('/${controller.photoRoot.join('/')}'),
            trailing: const Icon(Icons.chevron_right),
            onTap: controller.busy
                ? null
                : () async {
                    final path = await chooseFolder(
                      context,
                      loadFolders: controller.folderContents,
                      sources: const [],
                    );
                    if (path != null && context.mounted) {
                      await controller.setPhotoRoot(path);
                    }
                  },
          ),
          ListTile(
            leading: const Icon(Icons.offline_pin_outlined),
            title: const Text('Offline files'),
            trailing: const Icon(Icons.chevron_right),
            onTap: controller.busy
                ? null
                : () {
                    controller.select(Destination.offline);
                    Navigator.pop(context);
                  },
          ),
          _CacheTile(controller: controller),
          const Divider(height: 28),
          ListenableBuilder(
            listenable: controller.preferences,
            builder: (context, _) => Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.contrast),
                  title: const Text('Appearance'),
                  trailing: DropdownButton<ThemeMode>(
                    value: controller.preferences.theme,
                    items: const [
                      DropdownMenuItem(
                        value: ThemeMode.system,
                        child: Text('System'),
                      ),
                      DropdownMenuItem(
                        value: ThemeMode.light,
                        child: Text('Light'),
                      ),
                      DropdownMenuItem(
                        value: ThemeMode.dark,
                        child: Text('Dark'),
                      ),
                    ],
                    onChanged: (v) => controller.preferences.update(theme: v),
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.grid_view_rounded),
                  title: const Text('Photos per row'),
                  trailing: DropdownButton<int>(
                    value: controller.preferences.density,
                    items: [
                      for (var n = 2; n <= 6; n++)
                        DropdownMenuItem(value: n, child: Text('$n')),
                    ],
                    onChanged: (n) => controller.preferences.update(density: n),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 28),
          ListTile(
            leading: const Icon(Icons.bug_report_outlined),
            title: const Text('Support diagnostics'),
            subtitle: const Text('Review this session before sharing.'),
            onTap: () => showDialog<void>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('Support diagnostics'),
                content: SingleChildScrollView(
                  child: SelectableText(
                    'No account details, filenames, URLs or credentials. Nothing is sent automatically.\n\n${Diagnostics.session.report()}',
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () async {
                      try {
                        await Clipboard.setData(
                          ClipboardData(text: Diagnostics.session.report()),
                        );
                        if (context.mounted) Navigator.pop(context);
                      } catch (error) {
                        if (context.mounted) showError(context, error);
                      }
                    },
                    child: const Text('Copy'),
                  ),
                  TextButton(
                    onPressed: () {
                      Diagnostics.session.clear();
                      Navigator.pop(context);
                    },
                    child: const Text('Clear'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Close'),
                  ),
                ],
              ),
            ),
          ),
          if (controller.error case final error?)
            MessageCard(message: error, isError: true),
          const SizedBox(height: 24),
          OutlinedButton.icon(
            icon: const Icon(Icons.logout),
            label: const Text('Sign out'),
            onPressed: controller.busy
                ? null
                : () async {
                    final yes = await showDialog<bool>(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: const Text('Sign out of Nextcloud?'),
                        content: const Text(
                          'This removes saved logins, backup settings and downloaded files from this device. Your phone photos and files on Nextcloud stay in place.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(context, false),
                            child: const Text('Cancel'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(context, true),
                            child: const Text('Sign out'),
                          ),
                        ],
                      ),
                    );
                    if (yes == true) {
                      await controller.signOut();
                      if (context.mounted && !controller.connected) {
                        Navigator.of(
                          context,
                        ).popUntil((route) => route.isFirst);
                      }
                    }
                  },
          ),
        ],
      ),
    ),
  );
}

class _ServerStatus extends StatefulWidget {
  const _ServerStatus({super.key, required this.account, required this.client});
  final Account account;
  final CloudStorageInfo client;
  @override
  State<_ServerStatus> createState() => _ServerStatusState();
}

class _ServerStatusState extends State<_ServerStatus> {
  late Future<StorageUsage> _usage = widget.client.storageUsage(widget.account);
  @override
  Widget build(BuildContext context) => FutureBuilder<StorageUsage>(
    future: _usage,
    builder: (context, state) {
      final used = state.data?.used;
      final total = state.data?.total;
      final error = state.error;
      final label = state.connectionState != ConnectionState.done
          ? 'Checking connection…'
          : error is CloudException && error.statusCode == 401
          ? 'Sign-in expired'
          : error != null
          ? 'Could not reach Nextcloud'
          : used == null
          ? 'Connected'
          : total == null
          ? 'Connected · ${formatSize(used)} used'
          : '${formatSize(used)} of ${formatSize(total)} used';
      return Column(
        children: [
          Row(
            children: [
              Expanded(child: Text(label)),
              IconButton(
                tooltip: 'Check connection',
                onPressed: state.connectionState == ConnectionState.waiting
                    ? null
                    : () => setState(
                        () =>
                            _usage = widget.client.storageUsage(widget.account),
                      ),
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          if (used != null && total != null && total > 0)
            LinearProgressIndicator(
              value: (used / total).clamp(0, 1),
              semanticsLabel: 'Nextcloud storage',
            ),
        ],
      );
    },
  );
}

class _CacheTile extends StatefulWidget {
  const _CacheTile({required this.controller});
  final AppController controller;
  @override
  State<_CacheTile> createState() => _CacheTileState();
}

class _CacheTileState extends State<_CacheTile> {
  late Future<int> _size = widget.controller.cacheSize();

  String _format(int bytes) => bytes < 1024 * 1024
      ? '${(bytes / 1024).toStringAsFixed(0)} KB'
      : bytes < 1024 * 1024 * 1024
      ? '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB'
      : '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';

  @override
  Widget build(BuildContext context) => FutureBuilder<int>(
    future: _size,
    builder: (context, snapshot) => ListTile(
      leading: const Icon(Icons.offline_bolt_outlined),
      title: const Text('Offline cache'),
      subtitle: Text(
        '${snapshot.hasData ? _format(snapshot.data!) : 'Measuring…'} · '
        'Clearing previews keeps your offline files.',
      ),
      trailing: TextButton(
        onPressed: () async {
          try {
            await widget.controller.clearCache();
            if (mounted) setState(() => _size = widget.controller.cacheSize());
          } catch (e) {
            if (context.mounted) showError(context, e);
          }
        },
        child: const Text('Clear'),
      ),
    ),
  );
}
