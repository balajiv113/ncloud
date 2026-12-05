import 'package:material_ui/material_ui.dart';

import '../../../app/app_controller.dart';

/// Asks once, when a scan finds phone photos the cloud already has, whether to
/// continue the sync from there, so they count as backed up.
class ExistingCopyPrompt extends StatefulWidget {
  const ExistingCopyPrompt({
    super.key,
    required this.controller,
    required this.child,
  });

  final AppController controller;
  final Widget child;

  @override
  State<ExistingCopyPrompt> createState() => _ExistingCopyPromptState();
}

class _ExistingCopyPromptState extends State<ExistingCopyPrompt> {
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_check);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_check);
    super.dispose();
  }

  void _check() {
    if (!mounted || _asking || !widget.controller.existingPromptPending) {
      return;
    }
    _asking = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final count = widget.controller.existingMatches.length;
      final accept = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Existing backup found'),
          content: Text(
            '$count photos on this phone are already in your cloud. Continue '
            'sync from here, so they count as backed up?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Not now'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Continue'),
            ),
          ],
        ),
      );
      _asking = false;
      if (!mounted) return;
      await widget.controller.resolveExisting(accept: accept ?? false);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
