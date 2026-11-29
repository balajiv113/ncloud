import 'package:material_ui/material_ui.dart';

import '../../app/app_controller.dart';
import 'login_screen.dart';

/// Signs in to another account while the app stays signed in to the current
/// one. The page closes itself once the new account is saved.
class AddAccountPage extends StatefulWidget {
  const AddAccountPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<AddAccountPage> createState() => _AddAccountPageState();
}

class _AddAccountPageState extends State<AddAccountPage> {
  late final int _before = widget.controller.savedAccounts.length;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_closeWhenAdded);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_closeWhenAdded);
    super.dispose();
  }

  void _closeWhenAdded() {
    if (!mounted || widget.controller.savedAccounts.length <= _before) return;
    // Notifications can arrive while the tree is building; leave after the frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // The sign-in may already have replaced this page; pop only if it is still
      // the current route.
      final route = ModalRoute.of(context);
      if (route != null && route.isCurrent) Navigator.of(context).pop();
    });
  }

  @override
  Widget build(BuildContext context) => LoginScreen(
    controller: widget.controller,
    adding: widget.controller.savedAccounts.isNotEmpty,
  );
}
