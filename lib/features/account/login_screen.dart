import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import '../settings/privacy_screen.dart';

import '../../app/app_controller.dart';
import '../../core/ui/messages.dart';

Future<void> reconnect(BuildContext context, AppController controller) async {
  final previous = controller.account;
  if (previous == null || controller.signingIn) return;
  await Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (_) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          if (!controller.signingIn &&
              !identical(controller.account, previous)) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (context.mounted &&
                  ModalRoute.of(context)?.isCurrent == true) {
                Navigator.pop(context);
              }
            });
          }
          return PopScope(
            canPop: !controller.signingIn,
            child: LoginScreen(controller: controller, reconnecting: true),
          );
        },
      ),
    ),
  );
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({
    super.key,
    required this.controller,
    this.reconnecting = false,
    this.onSwitch,
  });
  final VoidCallback? onSwitch;
  final AppController controller;
  final bool reconnecting;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  late final _server = TextEditingController(
    text: widget.reconnecting ? widget.controller.account?.serverLabel : null,
  );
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
      appBar: widget.reconnecting
          ? AppBar(automaticallyImplyLeading: !c.signingIn)
          : null,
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
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      Image.asset(
                        'assets/ncloud.png',
                        width: 48,
                        height: 48,
                        excludeFromSemantics: true,
                      ),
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
                      widget.reconnecting
                          ? 'Reconnect ${c.serviceName}'
                          : 'Sign in to ${c.serviceName}',
                      style: theme.textTheme.headlineMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        letterSpacing: -.8,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    widget.reconnecting
                        ? 'Sign in again as ${c.account?.displayName}. Your backups, photo source and offline files stay on this device.'
                        : c.mediaLibrary
                        ? 'Enter your LibrePhotos server address and sign in with your username and password.'
                        : 'Enter your server address, then approve access in your browser.',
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
                    readOnly: widget.reconnecting,
                    maxLines: widget.reconnecting ? null : 1,
                    enabled: !c.signingIn,
                    keyboardType: TextInputType.url,
                    textInputAction: c.mediaLibrary
                        ? TextInputAction.next
                        : TextInputAction.go,
                    onSubmitted: c.mediaLibrary ? null : (_) => _connect(),
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: 'Server address',
                      hintText: 'HTTPS address of your ${c.serviceName} server',
                      prefixIcon: const Icon(Icons.lock_outline),
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (c.mediaLibrary) ...[
                    TextField(
                      controller: _user,
                      enabled: !c.signingIn,
                      autocorrect: false,
                      textInputAction: TextInputAction.next,
                      autofillHints: const [AutofillHints.username],
                      decoration: const InputDecoration(labelText: 'Username'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _password,
                      enabled: !c.signingIn,
                      obscureText: !_showPassword,
                      enableSuggestions: false,
                      autocorrect: false,
                      autofillHints: const [AutofillHints.password],
                      onSubmitted: (_) => _usePassword(),
                      decoration: InputDecoration(
                        labelText: 'Password',
                        suffixIcon: IconButton(
                          tooltip: _showPassword
                              ? 'Hide password'
                              : 'Show password',
                          icon: Icon(
                            _showPassword
                                ? Icons.visibility_off
                                : Icons.visibility,
                          ),
                          onPressed: () =>
                              setState(() => _showPassword = !_showPassword),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: c.signingIn ? null : _usePassword,
                      child: const Text('Sign in'),
                    ),
                  ] else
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
                  if (!c.mediaLibrary)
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
                              onPressed: () => setState(
                                () => _showPassword = !_showPassword,
                              ),
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: c.signingIn ? null : _usePassword,
                          child: const Text('Sign in with app password'),
                        ),
                      ],
                    ),
                  if (widget.onSwitch != null && !widget.reconnecting)
                    OutlinedButton.icon(
                      onPressed: c.signingIn ? null : widget.onSwitch,
                      icon: const Icon(Icons.swap_horiz),
                      label: Text(
                        c.mediaLibrary ? 'Use Nextcloud' : 'Use LibrePhotos',
                      ),
                    ),
                  const SizedBox(height: 24),
                  Text(
                    'Your files go directly to your ${c.serviceName} server.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  TextButton(
                    onPressed: () => PrivacyScreen.open(context),
                    child: const Text('Privacy policy'),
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
