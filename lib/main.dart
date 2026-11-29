import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'app/app_controller.dart';
import 'app/browse_target.dart';
import 'app/combined_library.dart';
import 'app/device_services.dart';
import 'features/account/account_controllers.dart';
import 'core/storage/local_cache.dart';
import 'features/account/login_screen.dart';
import 'app/shell/app_shell.dart';
import 'features/timeline/warm_start_screen.dart';
import 'app/provider_factory.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Keep scrolled-past thumbnails decoded so returning to them is instant.
  PaintingBinding.instance.imageCache
    ..maximumSize = 3000
    ..maximumSizeBytes = 256 * 1024 * 1024;
  final client = createCloudBackend();
  late final AppController controller;
  // The phone library and the backup engine belong to the device, so they are
  // created once here and shared by every account's controller.
  final services = DeviceServices(
    client: client,
    activeAccount: () => controller.account,
    signedInAccounts: () => controller.savedAccounts,
  );
  controller = AppController(
    store: SecureSessionStore(),
    client: client,
    cache: LocalCache.platform(),
    pathlessTimeline: true,
    services: services,
  );
  runApp(NcloudApp(controller: controller));
}

class NcloudApp extends StatefulWidget {
  const NcloudApp({super.key, required this.controller});
  final AppController controller;

  @override
  State<NcloudApp> createState() => _NcloudAppState();
}

class _NcloudAppState extends State<NcloudApp> with WidgetsBindingObserver {
  /// One controller per signed-in account, and the combined timeline over them.
  /// Built only while more than one account is saved on the device.
  AccountControllers? _accounts;
  CombinedLibrary? _combined;
  final Set<AppController> _loaded = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_refreshAccounts);
    widget.controller.initialize();
  }

  void _refreshAccounts() {
    final primary = widget.controller;
    final active = primary.account;
    if (active == null || primary.savedAccounts.length < 2) {
      _accounts?.dispose();
      _accounts = null;
      _combined = null;
      return;
    }
    final set = _accounts ??= AccountControllers(
      registry: primary.accountRegistry,
      build: (_) => AppController(
        store: primary.store,
        client: createCloudBackend(),
        pathlessTimeline: true,
        services: primary.deviceServices,
      ),
    );
    set.adopt(active.storageKey, primary);
    set.sync();
    for (final (_, controller) in set.entries) {
      if (identical(controller, primary) || !_loaded.add(controller)) continue;
      controller.target = const TimelineTarget();
      unawaited(controller.load());
    }
    _combined = CombinedLibrary(set);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    widget.controller.setBrowsingActive(state == AppLifecycleState.resumed);
    widget.controller.setSyncForeground(state == AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_refreshAccounts);
    _accounts?.dispose();
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'ncloud',
    debugShowCheckedModeBanner: false,
    theme: _theme(Brightness.light),
    darkTheme: _theme(Brightness.dark),
    home: ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        if (widget.controller.starting) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        if (widget.controller.warmUp.warming) {
          return WarmStartScreen(controller: widget.controller);
        }
        return widget.controller.connected
            ? AppShell(controller: widget.controller, combined: _combined)
            : LoginScreen(controller: widget.controller);
      },
    ),
  );
}

ThemeData _theme(Brightness brightness) {
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF0082C9),
    brightness: brightness,
  );
  return ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    scaffoldBackgroundColor: brightness == Brightness.light
        ? const Color(0xFFF8FBFF)
        : const Color(0xFF101418),
    appBarTheme: const AppBarTheme(
      centerTitle: false,
      elevation: 0,
      scrolledUnderElevation: 0,
    ),
    chipTheme: ChipThemeData(
      shape: const StadiumBorder(),
      side: BorderSide(color: scheme.outlineVariant),
      selectedColor: scheme.primaryContainer,
      showCheckmark: false,
    ),
    navigationBarTheme: NavigationBarThemeData(
      height: 72,
      backgroundColor: scheme.surface,
      indicatorColor: scheme.primaryContainer,
      labelTextStyle: WidgetStateProperty.all(
        const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainerLow,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: BorderSide.none,
      ),
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
    ),
  );
}
