import 'dart:io';

import 'package:flutter/services.dart';

const MethodChannel kRawttyVaultChannel = MethodChannel(
  'io.nullhex.rawtty/vault',
);

/// An image from the native clipboard or photo picker, normalized, or a picked file as it is.
class NativeImagePayload {
  const NativeImagePayload({required this.name, required this.bytes});

  final String name;
  final Uint8List bytes;
}

/// Abstraction over platform-native secret storage (iOS Keychain / Android Keystore),
/// backup exclusion, app support directory, native QR scanning, and image paste/pick.
abstract class NativeVault {
  Future<String> getAppSupportDir();
  Future<void> excludeFromBackup(String path);
  Future<void> putSecret(String keyRef, String value);
  Future<String?> getSecret(String keyRef);
  Future<bool> hasSecret(String keyRef);
  Future<void> deleteSecret(String keyRef);
  Future<void> purgeAllSecrets();
  Future<String?> scanQrCode();
  Future<NativeImagePayload?> getClipboardImage();
  Future<NativeImagePayload?> pickImage();

  /// Any file from the system's file picker. Throws when it is empty or over 8 MB.
  Future<NativeImagePayload?> pickFile();
  Future<bool> openExternalUrl(String url);

  /// Shows a page from the host's tunnel inside the app, and completes when it has closed. True
  /// if it closed itself because the app went to the background.
  Future<bool> openHostPage(String url);
}

class MethodChannelNativeVault implements NativeVault {
  const MethodChannelNativeVault();

  /// Validates that [raw] is a safe `http://` or `https://` URL with a non-empty host.
  static Uri? parseSafeHttpUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') || uri.host.isEmpty) {
      return null;
    }
    return uri;
  }

  @override
  Future<String> getAppSupportDir() async {
    try {
      final path = await kRawttyVaultChannel.invokeMethod<String>(
        'getAppSupportDir',
      );
      if (path != null && path.isNotEmpty) return path;
    } on MissingPluginException {
      // Fall through to temp/home dir on Linux desktop or unit tests.
    }
    final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
    final dir = Directory('$home/.local/share/rawtty');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir.path;
  }

  @override
  Future<void> excludeFromBackup(String path) async {
    try {
      await kRawttyVaultChannel.invokeMethod<bool>('excludeFromBackup', {
        'path': path,
      });
    } on MissingPluginException {
      // No-op on platforms without cloud backup.
    } on PlatformException {
      // Ignore transient errors (e.g. .bak not yet created on first write).
    }
  }

  @override
  Future<void> putSecret(String keyRef, String value) async {
    try {
      await kRawttyVaultChannel.invokeMethod<bool>('putSecret', {
        'keyRef': keyRef,
        'value': value,
      });
    } on MissingPluginException {
      _fallbackSecrets[keyRef] = value;
    }
  }

  @override
  Future<String?> getSecret(String keyRef) async {
    try {
      return await kRawttyVaultChannel.invokeMethod<String>('getSecret', {
        'keyRef': keyRef,
      });
    } on MissingPluginException {
      return _fallbackSecrets[keyRef];
    }
  }

  @override
  Future<bool> hasSecret(String keyRef) async {
    try {
      return await kRawttyVaultChannel.invokeMethod<bool>('hasSecret', {
            'keyRef': keyRef,
          }) ??
          false;
    } on MissingPluginException {
      return _fallbackSecrets.containsKey(keyRef);
    }
  }

  @override
  Future<void> deleteSecret(String keyRef) async {
    try {
      await kRawttyVaultChannel.invokeMethod<bool>('deleteSecret', {
        'keyRef': keyRef,
      });
    } on MissingPluginException {
      _fallbackSecrets.remove(keyRef);
    }
  }

  @override
  Future<void> purgeAllSecrets() async {
    try {
      await kRawttyVaultChannel.invokeMethod<bool>('purgeAllSecrets');
    } on MissingPluginException {
      _fallbackSecrets.clear();
    }
  }

  @override
  Future<String?> scanQrCode() async {
    return kRawttyVaultChannel.invokeMethod<String>('scanQrCode');
  }

  @override
  Future<NativeImagePayload?> getClipboardImage() async {
    try {
      final raw = await kRawttyVaultChannel.invokeMapMethod<String, dynamic>(
        'getClipboardImage',
      );
      return _decodeImageMap(raw);
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<NativeImagePayload?> pickImage() async {
    try {
      final raw = await kRawttyVaultChannel.invokeMapMethod<String, dynamic>(
        'pickImage',
      );
      return _decodeImageMap(raw);
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<NativeImagePayload?> pickFile() async => _decodeImageMap(
    await kRawttyVaultChannel.invokeMapMethod<String, dynamic>('pickFile'),
  );

  @override
  Future<bool> openExternalUrl(String url) async {
    final safe = parseSafeHttpUrl(url);
    if (safe == null) return false;
    try {
      return await kRawttyVaultChannel.invokeMethod<bool>('openExternalUrl', {
            'url': safe.toString(),
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool> openHostPage(String url) async =>
      await kRawttyVaultChannel.invokeMethod<bool>('openHostPage', {
        'url': url,
      }) ??
      false;

  static NativeImagePayload? _decodeImageMap(Map<String, dynamic>? raw) {
    if (raw == null) return null;
    final bytes = raw['bytes'];
    if (bytes is! Uint8List || bytes.isEmpty) return null;
    final name = (raw['name'] as String?)?.trim();
    return NativeImagePayload(
      name: (name != null && name.isNotEmpty) ? name : 'paste.png',
      bytes: bytes,
    );
  }

  static final Map<String, String> _fallbackSecrets = {};
}

/// Deterministic in-memory vault for widget and storage unit tests.
class InMemoryNativeVault implements NativeVault {
  InMemoryNativeVault(this.dirPath);

  final String dirPath;
  final Map<String, String> secrets = {};
  final List<String> excludedPaths = [];
  final List<String> openedUrls = [];
  String? nextScanResult;
  NativeImagePayload? nextClipboardImage;
  NativeImagePayload? nextPickedImage;
  NativeImagePayload? nextPickedFile;

  @override
  Future<String> getAppSupportDir() async => dirPath;

  @override
  Future<void> excludeFromBackup(String path) async {
    excludedPaths.add(path);
  }

  @override
  Future<void> putSecret(String keyRef, String value) async {
    secrets[keyRef] = value;
  }

  @override
  Future<String?> getSecret(String keyRef) async => secrets[keyRef];

  @override
  Future<bool> hasSecret(String keyRef) async =>
      secrets[keyRef]?.isNotEmpty == true;

  @override
  Future<void> deleteSecret(String keyRef) async {
    secrets.remove(keyRef);
  }

  @override
  Future<void> purgeAllSecrets() async {
    secrets.clear();
  }

  @override
  Future<String?> scanQrCode() async => nextScanResult;

  @override
  Future<NativeImagePayload?> getClipboardImage() async => nextClipboardImage;

  @override
  Future<NativeImagePayload?> pickImage() async => nextPickedImage;

  @override
  Future<NativeImagePayload?> pickFile() async => nextPickedFile;

  @override
  Future<bool> openExternalUrl(String url) async {
    final safe = MethodChannelNativeVault.parseSafeHttpUrl(url);
    if (safe == null) return false;
    openedUrls.add(safe.toString());
    return true;
  }

  @override
  Future<bool> openHostPage(String url) async => false;
}
