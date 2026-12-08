import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'core/deep_link_router.dart';
import 'push/push_service.dart';
import 'state/host_controller.dart';
import 'storage/app_state_store.dart';
import 'ui/rawtty_shell.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const RawttyApp());
}

class RawttyApp extends StatefulWidget {
  const RawttyApp({super.key, this.stateStore});

  final AppStateStore? stateStore;

  @override
  State<RawttyApp> createState() => _RawttyAppState();
}

class _RawttyAppState extends State<RawttyApp> {
  final DeepLinkRouter _deepLinkRouter = DeepLinkRouter();
  late final PushService _pushService = PushService(
    deepLinkRouter: _deepLinkRouter,
  );
  late final AppStateStore _store = widget.stateStore ?? AppStateStore();
  late final HostController _controller = HostController(
    store: _store,
    pushService: _pushService,
  );

  @override
  void initState() {
    super.initState();
    unawaited(_pushService.init());
  }

  @override
  void dispose() {
    _controller.dispose();
    if (widget.stateStore == null) {
      _store.dispose();
    }
    _pushService.dispose();
    _deepLinkRouter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'rawtty',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF0C0E12),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF38BDF8),
          secondary: Color(0xFF4ADE80),
          surface: Color(0xFF131822),
          error: Color(0xFFF43F5E),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFF131822),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: Color(0xFF263042)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: Color(0xFF263042)),
          ),
        ),
      ),
      home: RawttyShell(
        store: _store,
        controller: _controller,
        pushService: _pushService,
        deepLinkRouter: _deepLinkRouter,
      ),
    );
  }
}
