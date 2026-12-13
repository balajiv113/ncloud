import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../backup/platform/folder_access.dart';

class PrivacyScreen extends StatelessWidget {
  const PrivacyScreen({super.key});

  static Future<void> open(BuildContext context) => Navigator.of(
    context,
  ).push<void>(MaterialPageRoute(builder: (_) => const PrivacyScreen()));

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Privacy policy')),
    body: SafeArea(
      child: FutureBuilder<String>(
        future: rootBundle.loadString('docs/PRIVACY.txt'),
        builder: (_, snapshot) {
          if (snapshot.hasError) {
            return const Center(
              child: Text('Unable to open the bundled policy.'),
            );
          }
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          return SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: SelectableText(snapshot.data!),
          );
        },
      ),
    ),
  );
}

class AboutNcloud extends StatelessWidget {
  const AboutNcloud({super.key});
  @override
  Widget build(BuildContext context) => ListTile(
    leading: const Icon(Icons.info_outline),
    title: const Text('About nCloud'),
    onTap: () async {
      String? version;
      try {
        version = await NativeFolderAccess.channel.invokeMethod<String>(
          'appVersion',
        );
      } on Exception {
        /* Desktop and test hosts. */
      }
      if (!context.mounted) return;
      showAboutDialog(
        context: context,
        applicationName: 'nCloud',
        applicationVersion: version,
        applicationIcon: Image.asset(
          'assets/ncloud.png',
          width: 44,
          height: 44,
        ),
        children: [
          const Text(
            'For help, include your app version, device and steps to reproduce. You can copy a session summary from Settings → Support diagnostics.',
          ),
          TextButton(
            onPressed: () => PrivacyScreen.open(context),
            child: const Text('Privacy policy'),
          ),
        ],
      );
    },
  );
}
