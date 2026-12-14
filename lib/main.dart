import 'package:material_ui/material_ui.dart';

import 'app/app_controller.dart';
import 'features/account/login_screen.dart';
import 'core/storage/local_cache.dart';
import 'app/shell/app_shell.dart';
import 'features/timeline/warm_start_screen.dart';
import 'app/provider_factory.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Keep scrolled-past thumbnails decoded so returning to them is instant.
  PaintingBinding.instance.imageCache
    ..maximumSize = 3000
    ..maximumSizeBytes = 256 * 1024 * 1024;
  final store = SecureSessionStore();
  runApp(ProviderApp(store: store, initial: await savedProvider(store)));
}

class ProviderApp extends StatefulWidget {
  const ProviderApp({super.key, required this.store, required this.initial});
  final SessionStore store;
  final CloudService initial;
  @override
  State<ProviderApp> createState() => _ProviderAppState();
}

class _ProviderAppState extends State<ProviderApp> {
  late CloudService service = widget.initial;
  late AppController controller = _create();
  AppController _create() => AppController(
    store: widget.store,
    client: createCloudBackend(service: service, store: widget.store),
    cache: LocalCache.platform(),
    pathlessTimeline: true,
  );
  @override
  Widget build(BuildContext context) => NcloudApp(
    key: ValueKey(service),
    controller: controller,
    onSwitch: (next) {
      if (next == service ||
          controller.connected ||
          controller.signingIn ||
          controller.starting) {
        return;
      }
      setState(() {
        service = next;
        controller = _create();
      });
    },
  );
}

class NcloudApp extends StatefulWidget {
  const NcloudApp({super.key, required this.controller, this.onSwitch});
  final ValueChanged<CloudService>? onSwitch;
  final AppController controller;

  @override
  State<NcloudApp> createState() => _NcloudAppState();
}

class _NcloudAppState extends State<NcloudApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.initialize();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    widget.controller.setBrowsingActive(state == AppLifecycleState.resumed);
    // A permission sheet or notification shade takes focus without hiding
    // the app. Only leaving the foreground should interrupt a transfer.
    if (state != AppLifecycleState.inactive) {
      widget.controller.setSyncForeground(state == AppLifecycleState.resumed);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller.preferences,
    builder: (context, _) => MaterialApp(
      themeMode: widget.controller.preferences.theme,
      title: 'nCloud',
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
          if (!widget.controller.connected) {
            return LoginScreen(
              controller: widget.controller,
              onSwitch: widget.onSwitch,
            );
          }
          if (widget.controller.warmUp.warming) {
            return WarmStartScreen(controller: widget.controller);
          }
          return AppShell(controller: widget.controller);
        },
      ),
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
