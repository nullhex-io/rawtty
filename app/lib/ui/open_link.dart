import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../state/host_controller.dart';
import '../storage/app_state_store.dart';
import '../theme/rawtty_theme.dart';

/// The address if [raw] is a page served on the host itself, which only a tunnel can reach.
/// Any other link belongs in the browser.
Uri? hostPageUri(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.scheme != 'http' || uri.userInfo.isNotEmpty) {
    return null;
  }
  if (!const {'localhost', '127.0.0.1', '::1'}.contains(uri.host)) return null;
  if (!uri.hasPort || uri.port < 1024 || uri.port > 65535) return null;
  return uri;
}

/// For a link shown as a label, which hides where it goes: shows the address and asks first.
Future<void> confirmTappedLink(
  BuildContext context, {
  required AppStateStore store,
  required HostController controller,
  required String url,
}) async {
  // A page on the host asks by itself, with the address.
  if (hostPageUri(url) == null) {
    final theme = RawttyThemePreset.byId(store.prefs.themeId);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: theme.surfaceBg,
        title: Text(
          'Open link?',
          style: TextStyle(fontSize: 16, color: theme.textPrimary),
        ),
        content: SelectableText(
          url,
          style: TextStyle(fontSize: 13, color: theme.textMuted),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Open'),
          ),
        ],
      ),
    );
    if (ok != true) return;
  }
  if (!context.mounted) return;
  await openTappedLink(context, store: store, controller: controller, url: url);
}

/// Opens a link tapped in a session: a page of a dev server on the host after a question, in the
/// app; everything else in the browser.
Future<void> openTappedLink(
  BuildContext context, {
  required AppStateStore store,
  required HostController controller,
  required String url,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  void show(String message, Duration duration) => messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(duration: duration, content: Text(message)));

  final page = hostPageUri(url);
  final host = controller.activeHost;
  if (page == null || host == null) {
    if (!await store.vault.openExternalUrl(url)) {
      show('Could not open link: $url', const Duration(seconds: 2));
    }
    return;
  }

  final navigator = Navigator.of(context, rootNavigator: true);
  final theme = RawttyThemePreset.byId(store.prefs.themeId);
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: theme.surfaceBg,
      scrollable: true,
      title: Text(
        'Open port ${page.port} on ${host.name}?',
        style: TextStyle(fontSize: 16, color: theme.textPrimary),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(
            '$page',
            style: TextStyle(fontSize: 13, color: theme.textPrimary),
          ),
          const SizedBox(height: 12),
          Text(
            'Other apps on this phone can reach this port while the page is open.',
            style: TextStyle(fontSize: 13, color: theme.textMuted),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Open'),
        ),
      ],
    ),
  );
  if (ok != true || !navigator.mounted) return;

  final progress = DialogRoute<void>(
    context: navigator.context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      backgroundColor: theme.surfaceBg,
      content: Row(
        children: [
          const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Text(
              'Connecting to port ${page.port}...',
              style: TextStyle(fontSize: 14, color: theme.textPrimary),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('Cancel'),
        ),
      ],
    ),
  );
  void closeProgress() {
    if (progress.isActive) navigator.removeRoute(progress);
  }

  // Cancel and the system's back both end the attempt; it does nothing once the page is up.
  unawaited(
    navigator.push(progress).then((_) => controller.cancelHostPageOpening()),
  );
  try {
    await controller.openHostPage(page, onReady: closeProgress);
  } catch (e) {
    show('$e', const Duration(seconds: 5));
  } finally {
    closeProgress();
  }
}
