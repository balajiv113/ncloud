import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/app_controller.dart';
import '../../app/provider_factory.dart';
import '../../core/ui/messages.dart';
import '../../core/cloud/cloud_backend.dart';
import '../../models.dart' show normalizeServer;
import 'provider_icon.dart';
import '../settings/privacy_screen.dart';

Future<void> reconnect(BuildContext context, AppController controller) async {
  final previous = controller.account;
  if (previous == null || controller.signingIn || controller.busy) return;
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
  if (!context.mounted) return;
  final current = controller.account;
  if (current != null &&
      !identical(previous, current) &&
      current.sameOwner(previous)) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Reconnected to ${controller.serviceName}')),
    );
  }
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({
    super.key,
    required this.controller,
    this.reconnecting = false,
    this.onSwitch,
  });
  final AppController controller;
  final bool reconnecting;
  final ValueChanged<CloudService>? onSwitch;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  AppController get c => widget.controller;
  late final _server = TextEditingController(
    text: widget.reconnecting ? c.account?.serverLabel : null,
  );
  late final _user = TextEditingController(
    text: widget.reconnecting ? c.account?.loginHint : null,
  );
  final _password = TextEditingController();
  bool _showPassword = false;
  bool _appPassword = false;
  bool get _passwordLogin => serviceFor(c.client).login == LoginMethod.password;
  SignInOptions? _options;
  Uri? _checkedServer;
  String? _discoveryError;
  bool _checking = false;
  bool _local = false;
  bool get _discover => c.client is ServerSignIn;
  bool get _credentials =>
      _appPassword || (_passwordLogin && (!_discover || _local));

  @override
  void initState() {
    super.initState();
    if (widget.reconnecting && _discover) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _checkServer();
      });
    }
  }

  Future<void> _checkServer() async {
    if (_checking || c.signingIn) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _checking = true;
      _discoveryError = null;
    });
    try {
      final server = normalizeServer(_server.text);
      final options = await (c.client as ServerSignIn)
          .signInOptions(server)
          .timeout(const Duration(seconds: 15));
      if (!mounted) return;
      _options = options;
      _checkedServer = server;
      _local = options.providers.isEmpty && !options.webOnly;
    } on FormatException catch (error) {
      _discoveryError = error.message;
    } on Object {
      _discoveryError =
          'Could not load sign-in options. Check the HTTPS server address and try again.';
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<Uri?> _openBrowser(Uri login, String scheme) async {
    try {
      String? browser;
      if (Platform.isAndroid) {
        browser = await const MethodChannel(
          'app.ncloud/auth_browser',
        ).invokeMethod<String>('authTabPackage');
        if (browser == null) {
          throw const CloudException(
            'Install or update a browser with Android Auth Tab support, such as Chrome, to use single sign-on.',
          );
        }
        if (!mounted || !c.signingIn) return null;
      }
      return Uri.parse(
        await FlutterWebAuth2.authenticate(
          url: login.toString(),
          callbackUrlScheme: scheme,
          options: FlutterWebAuth2Options(
            preferAuthTabs: true,
            customTabsPackageOrder: browser == null ? null : [browser],
          ),
        ),
      );
    } on PlatformException catch (error) {
      if (error.code == 'CANCELED' || error.code == 'CANCELLED') return null;
      throw const CloudException(
        'Could not open the browser for single sign-on.',
      );
    }
  }

  void _selectMethod(bool local) {
    setState(() {
      _local = local;
      _password.clear();
      _showPassword = false;
      _discoveryError = null;
    });
  }

  void _submit() {
    if (c.signingIn) return;
    FocusScope.of(context).unfocus();
    final server = _server.text.trim();
    if (_discover && !_local) {
      if (_options == null) _checkServer();
    } else if (_credentials) {
      c.passwordLogin(server, _user.text.trim(), _password.text);
    } else {
      c.browserLogin(
        server,
        (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
      );
    }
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
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final reconnecting = widget.reconnecting;
    final provider = serviceFor(c.client);
    final shape = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: colors.outlineVariant),
    );
    InputDecoration field(
      String label,
      IconData icon, {
      String? hint,
      Widget? trailing,
    }) => InputDecoration(
      labelText: label,
      hintText: hint,
      prefixIcon: Icon(icon, size: 21),
      suffixIcon: trailing,
      fillColor: colors.surface,
      enabledBorder: shape,
      focusedBorder: shape.copyWith(
        borderSide: BorderSide(color: colors.primary, width: 1.8),
      ),
    );
    final action = _discover && !_local
        ? 'Continue'
        : _passwordLogin
        ? 'Sign in'
        : _appPassword
        ? 'Sign in with app password'
        : 'Connect server';
    return Scaffold(
      appBar: reconnecting
          ? AppBar(automaticallyImplyLeading: !c.signingIn)
          : null,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) => Align(
            alignment: reconnecting ? Alignment.center : Alignment.topCenter,
            child: SingleChildScrollView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: EdgeInsets.fromLTRB(
                24,
                reconnecting
                    ? 28
                    : ((box.maxHeight - 660) / 2).clamp(28.0, 160.0),
                24,
                28,
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: AutofillGroup(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (reconnecting)
                        Center(child: ProviderIcon(provider, size: 56))
                      else
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Image.asset(
                              'assets/ncloud.png',
                              width: 44,
                              height: 44,
                              excludeFromSemantics: true,
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                'nCloud',
                                style: theme.textTheme.headlineSmall?.copyWith(
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -.7,
                                ),
                              ),
                            ),
                          ],
                        ),
                      const SizedBox(height: 30),
                      if (!reconnecting && widget.onSwitch != null) ...[
                        _ProviderChoice(
                          current: provider,
                          onChanged: c.signingIn ? null : widget.onSwitch,
                        ),
                        const SizedBox(height: 28),
                      ],
                      Semantics(
                        header: true,
                        child: Text(
                          reconnecting
                              ? 'Reconnect ${c.serviceName}'
                              : 'Sign in to ${c.serviceName}',
                          style: theme.textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            letterSpacing: -.6,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        reconnecting
                            ? 'Sign in again as ${c.account?.displayName}. Your offline files and backup settings will stay on this device.'
                            : _passwordLogin
                            ? _local
                                  ? 'Use your local ${provider.label} password, not your identity provider password.'
                                  : _options == null
                                  ? 'Enter your server address to find available sign-in methods.'
                                  : 'Choose how to sign in to your server.'
                            : _appPassword
                            ? 'Create an app password in ${provider.label} security settings. Don’t use your main password.'
                            : 'Enter your server address, then approve access in your browser.',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          height: 1.45,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 22),
                      if (_discoveryError ?? c.error case final error?) ...[
                        Semantics(
                          liveRegion: true,
                          child: MessageCard(message: error, isError: true),
                        ),
                        const SizedBox(height: 16),
                      ],
                      TextField(
                        controller: _server,
                        readOnly: reconnecting,
                        maxLines: reconnecting ? null : 1,
                        enabled: !c.signingIn && !_checking,
                        onChanged: (_) {
                          if (!_discover ||
                              (_options == null &&
                                  _discoveryError == null &&
                                  !_local)) {
                            return;
                          }
                          setState(() {
                            _options = null;
                            _checkedServer = null;
                            _local = false;
                            _password.clear();
                            _user.clear();
                            _discoveryError = null;
                          });
                        },
                        keyboardType: TextInputType.url,
                        textInputAction: _credentials
                            ? TextInputAction.next
                            : TextInputAction.go,
                        onSubmitted: _credentials ? null : (_) => _submit(),
                        autocorrect: false,
                        enableSuggestions: false,
                        decoration: field(
                          'Server address',
                          reconnecting
                              ? Icons.lock_outline
                              : Icons.dns_outlined,
                          hint: 'https://',
                        ),
                      ),
                      if (_credentials) ...[
                        const SizedBox(height: 14),
                        TextField(
                          controller: _user,
                          enabled: !c.signingIn,
                          autocorrect: false,
                          textInputAction: TextInputAction.next,
                          autofillHints: const [AutofillHints.username],
                          decoration: field(
                            _passwordLogin
                                ? 'Username'
                                : 'Username or login email',
                            Icons.person_outline,
                          ),
                        ),
                        const SizedBox(height: 14),
                        TextField(
                          controller: _password,
                          enabled: !c.signingIn,
                          obscureText: !_showPassword,
                          autocorrect: false,
                          enableSuggestions: false,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submit(),
                          autofillHints: _passwordLogin
                              ? const [AutofillHints.password]
                              : null,
                          decoration: field(
                            _passwordLogin ? 'Password' : 'App password',
                            Icons.lock_outline,
                            trailing: IconButton(
                              tooltip: _showPassword
                                  ? 'Hide password'
                                  : 'Show password',
                              onPressed: () => setState(
                                () => _showPassword = !_showPassword,
                              ),
                              icon: Icon(
                                _showPassword
                                    ? Icons.visibility_off_outlined
                                    : Icons.visibility_outlined,
                                size: 21,
                              ),
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 20),
                      if (_checking)
                        const LinearProgressIndicator(
                          semanticsLabel: 'Checking sign-in options',
                        )
                      else if (_options != null && !_local) ...[
                        if (_options!.webOnly)
                          const Text(
                            'This server supports web SSO only. Mobile sign-in needs LibrePhotos 1.9 or later with nCloud enabled. Ask your administrator or use a local LibrePhotos password.',
                          ),
                        for (final entry in _options!.providers)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: FilledButton.icon(
                              icon: const Icon(Icons.open_in_browser),
                              label: Text('Continue with ${entry.name}'),
                              style: FilledButton.styleFrom(
                                minimumSize: const Size.fromHeight(52),
                              ),
                              onPressed: c.signingIn
                                  ? null
                                  : () => c.singleSignOn(
                                      _checkedServer!,
                                      entry,
                                      _openBrowser,
                                    ),
                            ),
                          ),
                        if (_options!.providers.isNotEmpty)
                          const Text(
                            'Your browser will open. If it doesn’t return, ask your administrator to allow app.ncloud.ncloud://login in MOBILE_SSO_REDIRECTS.',
                            textAlign: TextAlign.center,
                          ),
                      ] else
                        FilledButton.icon(
                          onPressed: c.signingIn ? null : _submit,
                          style: FilledButton.styleFrom(
                            minimumSize: const Size.fromHeight(52),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(15),
                            ),
                          ),
                          iconAlignment: IconAlignment.end,
                          icon: const Icon(
                            Icons.arrow_forward_rounded,
                            size: 20,
                          ),
                          label: Text(action, textAlign: TextAlign.center),
                        ),
                      if (c.signingIn) ...[
                        const SizedBox(height: 18),
                        const LinearProgressIndicator(),
                        const SizedBox(height: 12),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            !_credentials && c.canCancelLogin
                                ? 'Approve access in your browser, then return here.'
                                : 'Signing in…',
                            textAlign: TextAlign.center,
                          ),
                        ),
                        if (c.notice case final notice?)
                          MessageCard(message: notice),
                        TextButton(
                          onPressed: c.canCancelLogin ? c.cancelLogin : null,
                          child: const Text('Cancel sign-in'),
                        ),
                      ] else if (_discover &&
                          !_checking &&
                          (_options?.webOnly == true ||
                              _options?.providers.isNotEmpty == true ||
                              _discoveryError != null ||
                              (_local && _options == null)))
                        TextButton(
                          onPressed: () => _selectMethod(!_local),
                          child: Text(
                            _local
                                ? 'Use single sign-on'
                                : 'Use a local LibrePhotos password',
                          ),
                        )
                      else if (!_passwordLogin)
                        TextButton(
                          onPressed: () {
                            FocusScope.of(context).unfocus();
                            setState(() {
                              _password.clear();
                              _showPassword = false;
                              _appPassword = !_appPassword;
                            });
                          },
                          child: Text(
                            _appPassword
                                ? 'Use browser sign-in instead'
                                : 'Use an app password instead',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      if (!reconnecting) ...[
                        const SizedBox(height: 22),
                        Text(
                          'Your files go directly to your ${c.serviceName} server.',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                        TextButton(
                          onPressed: () => PrivacyScreen.open(context),
                          child: const Text('Privacy policy'),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ProviderChoice extends StatelessWidget {
  const _ProviderChoice({required this.current, required this.onChanged});
  final CloudService current;
  final ValueChanged<CloudService>? onChanged;

  Future<void> _choose(BuildContext context) async {
    FocusScope.of(context).unfocus();
    final selected = await showModalBottomSheet<CloudService>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
              child: Text(
                'Choose a provider',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            for (final provider in CloudService.values)
              ListTile(
                leading: ProviderIcon(provider),
                title: Text(provider.label),
                selected: current == provider,
                trailing: current == provider ? const Icon(Icons.check) : null,
                onTap: () => Navigator.pop(context, provider),
              ),
          ],
        ),
      ),
    );
    if (context.mounted && selected != null && selected != current) {
      onChanged?.call(selected);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    Widget tile(CloudService provider) {
      final selected = provider == current;
      final accent = selected ? colors.primary : colors.onSurfaceVariant;
      return Semantics(
        selected: selected,
        inMutuallyExclusiveGroup: true,
        button: true,
        child: Material(
          color: selected
              ? colors.primaryContainer.withValues(alpha: .55)
              : colors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(
              width: selected ? 1.6 : 1,
              color: selected ? colors.primary : colors.outlineVariant,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onChanged == null
                ? null
                : () {
                    if (!selected) {
                      FocusScope.of(context).unfocus();
                      onChanged!(provider);
                    }
                  },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ProviderIcon(provider),
                  const SizedBox(height: 6),
                  Text(
                    provider.label,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (_, box) {
        if (CloudService.values.length > 2 ||
            box.maxWidth < MediaQuery.textScalerOf(context).scale(14) * 20) {
          return Card.outlined(
            margin: EdgeInsets.zero,
            child: ListTile(
              leading: ProviderIcon(current),
              title: Text(current.label),
              subtitle: const Text('Change provider'),
              trailing: const Icon(Icons.expand_more),
              onTap: onChanged == null ? null : () => _choose(context),
            ),
          );
        }
        return Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            for (final provider in CloudService.values)
              SizedBox(width: (box.maxWidth - 12) / 2, child: tile(provider)),
          ],
        );
      },
    );
  }
}
