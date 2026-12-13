import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/app_controller.dart';
import '../../core/ui/messages.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key, required this.controller});
  final AppController controller;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _server = TextEditingController();
  final _user = TextEditingController();
  final _password = TextEditingController();
  bool _browser = true;
  bool _showPassword = false;

  void _connect() {
    if (widget.controller.signingIn) return;
    FocusScope.of(context).unfocus();
    _browser = true;
    widget.controller.browserLogin(
      _server.text.trim(),
      (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
    );
  }

  void _usePassword() {
    if (widget.controller.signingIn) return;
    FocusScope.of(context).unfocus();
    _browser = false;
    widget.controller.passwordLogin(
      _server.text.trim(),
      _user.text.trim(),
      _password.text,
    );
  }

  @override
  void dispose() {
    _server.dispose();
    _user.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.cloud_rounded,
                        color: theme.colorScheme.primary,
                        size: 38,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        'nCloud',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 32),
                  Semantics(
                    header: true,
                    child: Text(
                      'Sign in to Nextcloud',
                      style: theme.textTheme.headlineMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        letterSpacing: -.8,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Enter your server address, then approve access in your browser.',
                    style: theme.textTheme.bodyLarge?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 28),
                  if (c.error case final error?) ...[
                    Semantics(
                      liveRegion: true,
                      child: MessageCard(message: error, isError: true),
                    ),
                    const SizedBox(height: 16),
                  ],
                  TextField(
                    controller: _server,
                    enabled: !c.signingIn,
                    keyboardType: TextInputType.url,
                    textInputAction: TextInputAction.go,
                    onSubmitted: (_) => _connect(),
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: 'Server address',
                      hintText: 'https://cloud.example.com',
                      prefixIcon: Icon(Icons.lock_outline),
                    ),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: c.signingIn ? null : _connect,
                    iconAlignment: IconAlignment.end,
                    icon: const Icon(Icons.arrow_forward_rounded),
                    label: const Padding(
                      padding: EdgeInsets.all(14),
                      child: Text('Connect server'),
                    ),
                  ),
                  if (c.signingIn) ...[
                    const SizedBox(height: 16),
                    const LinearProgressIndicator(),
                    const SizedBox(height: 12),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        _browser && c.canCancelLogin
                            ? 'Approve access in your browser, then return here.'
                            : 'Signing in…',
                      ),
                    ),
                    if (c.notice case final notice?) ...[
                      const SizedBox(height: 8),
                      MessageCard(message: notice),
                    ],
                    TextButton(
                      onPressed: c.canCancelLogin ? c.cancelLogin : null,
                      child: const Text('Cancel sign-in'),
                    ),
                  ],
                  const SizedBox(height: 16),
                  ExpansionTile(
                    title: const Text('Use an app password instead'),
                    shape: const Border(),
                    tilePadding: EdgeInsets.zero,
                    children: [
                      const Text(
                        'Create an app password in your server’s security settings. Never use your main password.',
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _user,
                        textInputAction: TextInputAction.next,
                        enabled: !c.signingIn,
                        autocorrect: false,
                        decoration: const InputDecoration(
                          labelText: 'Username or login email',
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _password,
                        enabled: !c.signingIn,
                        obscureText: !_showPassword,
                        onSubmitted: (_) => _usePassword(),
                        autocorrect: false,
                        enableSuggestions: false,
                        decoration: InputDecoration(
                          labelText: 'App password',
                          suffixIcon: IconButton(
                            tooltip: _showPassword
                                ? 'Hide password'
                                : 'Show password',
                            icon: Icon(
                              _showPassword
                                  ? Icons.visibility_off_outlined
                                  : Icons.visibility_outlined,
                            ),
                            onPressed: () =>
                                setState(() => _showPassword = !_showPassword),
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: c.signingIn ? null : _usePassword,
                        child: const Text('Sign in with app password'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 24),
                  Text(
                    'Your files go directly to your Nextcloud server.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
