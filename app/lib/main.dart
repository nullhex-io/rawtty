import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'core/deep_link_router.dart';
import 'push/push_service.dart';
import 'state/host_controller.dart';
import 'storage/app_state_store.dart';
import 'storage/native_vault.dart';
import 'theme/rawtty_theme.dart';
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

  bool _keepScreenOn = false;

  /// Tells the platform when the "Keep Screen On" setting changes. Both platforms apply
  /// it only while the app is in front.
  void _syncKeepScreenOn() {
    final on = _store.prefs.keepScreenOn;
    if (on == _keepScreenOn) return;
    _keepScreenOn = on;
    unawaited(
      kRawttyVaultChannel
          .invokeMethod<void>('setKeepScreenOn', {'on': on})
          .catchError((_) {}),
    );
  }

  @override
  void initState() {
    super.initState();
    unawaited(_pushService.init());
    _store.addListener(_syncKeepScreenOn);
    _syncKeepScreenOn();
  }

  @override
  void dispose() {
    _store.removeListener(_syncKeepScreenOn);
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
    return ListenableBuilder(
      listenable: _store,
      builder: (context, _) {
        final themePreset = RawttyThemePreset.byId(_store.prefs.themeId);
        return MaterialApp(
          title: 'rawtty',
          debugShowCheckedModeBanner: false,
          theme: themePreset.toMaterialTheme(),
          home: RawttyShell(
            store: _store,
            controller: _controller,
            pushService: _pushService,
            deepLinkRouter: _deepLinkRouter,
          ),
        );
      },
    );
  }
}
