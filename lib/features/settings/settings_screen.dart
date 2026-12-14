import 'dart:io';
import 'package:material_ui/material_ui.dart';

import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../app/app_controller.dart';
import '../../app/provider_factory.dart';
import '../account/provider_icon.dart';
import '../../app/browse_target.dart';
import '../../core/cloud/cloud_backend.dart';
import '../../models.dart';
import '../../shared/ui/folder_picker.dart';
import '../backup/ui/backup_status.dart';
import '../account/login_screen.dart';
import '../../diagnostics.dart';
import '../backup/ui/folder_backup_screen.dart';
import '../phone/phone_photos_tile.dart';
import 'privacy_screen.dart';
import '../../core/ui/messages.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, required this.controller});
  final AppController controller;
  Future<void> _signOut(BuildContext context) async {
    final owner = controller.account;
    if (owner == null || controller.signingIn || controller.busy) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        scrollable: true,
        title: Text('Sign out of ${controller.serviceName}?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'This clears the login for ${owner.displayName}, backup rules, prepared imports and offline downloads from this device. Your phone originals and server files stay in place.',
            ),
            const SizedBox(height: 12),
            Text(
              'For server account deletion, open your ${controller.serviceName} account settings or contact the server administrator. Signing out here does not close a browser SSO session.',
              style: Theme.of(dialog).textTheme.bodySmall,
            ),
            TextButton.icon(
              onPressed: () async {
                try {
                  final server = normalizeServer(owner.serverLabel);
                  if (!await launchUrl(
                    server,
                    mode: LaunchMode.externalApplication,
                  )) {
                    throw const CloudException('Could not open your server.');
                  }
                } catch (error) {
                  if (dialog.mounted) showError(dialog, error);
                }
              },
              icon: const Icon(Icons.open_in_new, size: 18),
              label: const Text('Open server'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialog).colorScheme.error,
              foregroundColor: Theme.of(dialog).colorScheme.onError,
            ),
            child: const Text('Sign out'),
          ),
        ],
      ),
    );
    if (yes != true ||
        !context.mounted ||
        !identical(owner, controller.account)) {
      return;
    }
    await controller.signOut();
    if (context.mounted && !controller.connected) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) => Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          if (controller.account case final account?)
            _AccountCard(
              account: account,
              controller: controller,
              onSignOut: () => _signOut(context),
            ),
          if (controller.error case final error?)
            MessageCard(message: error, isError: true),
          const _GroupLabel('Library & storage'),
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
          if (controller.capabilities.files)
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
          const _GroupLabel('Preferences & support'),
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
              ],
            ),
          ),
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
          const AboutNcloud(),
          const SizedBox(height: 24),
        ],
      ),
    ),
  );
}

class _GroupLabel extends StatelessWidget {
  const _GroupLabel(this.title);
  final String title;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 24, 8, 6),
    child: Semantics(
      header: true,
      child: Text(
        title,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
          color: Theme.of(context).colorScheme.primary,
          fontWeight: FontWeight.w700,
        ),
      ),
    ),
  );
}

class _AccountCard extends StatelessWidget {
  const _AccountCard({
    required this.account,
    required this.controller,
    required this.onSignOut,
  });
  final Account account;
  final AppController controller;
  final VoidCallback onSignOut;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final disabled = controller.busy || controller.signingIn;
    return Card.outlined(
      margin: EdgeInsets.zero,
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: colors.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 20, 18, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                ProviderIcon(serviceFor(controller.client), size: 48),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        account.displayName,
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '${controller.serviceName} account',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Icon(Icons.dns_outlined, size: 18, color: colors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    account.serverLabel,
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
              ],
            ),
            if (controller.client case final CloudStorageInfo client)
              _ServerStatus(
                key: ObjectKey(account),
                account: account,
                client: client,
              ),
            const SizedBox(height: 14),
            const Divider(height: 1),
            const SizedBox(height: 4),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              children: [
                TextButton.icon(
                  onPressed: disabled
                      ? null
                      : () => reconnect(context, controller),
                  icon: const Icon(Icons.sync_rounded, size: 19),
                  label: const Text('Reconnect'),
                ),
                TextButton.icon(
                  onPressed: disabled ? null : onSignOut,
                  style: TextButton.styleFrom(foregroundColor: colors.error),
                  icon: const Icon(Icons.logout_rounded, size: 18),
                  label: const Text('Sign out'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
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
