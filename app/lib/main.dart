import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'core/deep_link_router.dart';
import 'push/push_service.dart';
import 'ui/connect_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const RawttyApp());
}

class RawttyApp extends StatefulWidget {
  const RawttyApp({
    super.key,
    this.deepLinkRouter,
    this.pushService,
    this.smokeCheckFn,
  });

  final DeepLinkRouter? deepLinkRouter;
  final PushService? pushService;
  final Future<String> Function()? smokeCheckFn;

  @override
  State<RawttyApp> createState() => _RawttyAppState();
}

class _RawttyAppState extends State<RawttyApp> {
  late final DeepLinkRouter _deepLinkRouter;
  late final PushService _pushService;
  late final bool _ownsRouter;
  late final bool _ownsPushService;

  @override
  void initState() {
    super.initState();
    _ownsRouter = widget.deepLinkRouter == null && widget.pushService == null;
    _ownsPushService = widget.pushService == null;
    _deepLinkRouter = widget.deepLinkRouter ??
        widget.pushService?.deepLinkRouter ??
        DeepLinkRouter();
    _pushService =
        widget.pushService ?? PushService(deepLinkRouter: _deepLinkRouter);
    unawaited(_pushService.init().catchError((Object _) {}));
  }

  @override
  void dispose() {
    if (_ownsPushService) {
      _pushService.dispose();
    }
    if (_ownsRouter) {
      _deepLinkRouter.dispose();
    }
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
          surface: Color(0xFF151922),
        ),
      ),
      home: ConnectScreen(
        deepLinkRouter: _deepLinkRouter,
        pushService: _pushService,
        smokeCheckFn: widget.smokeCheckFn,
      ),
    );
  }
}
