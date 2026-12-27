import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'native_vault.dart';

const int kCurrentSchemaVersion = 1;

enum SessionFilterMode { agents, terminals, all }

enum SessionSortMode { attention, busy, recent, name }

enum SessionViewMode { vt, chat }

class SavedHost {
  const SavedHost({
    required this.id,
    required this.name,
    required this.routes,
    required this.username,
    required this.hostKeyPins,
    required this.remoteCommand,
    required this.sshKeyRef,
    this.deviceId = '',
    this.pushEnrolled = false,
    this.needsRepair = false,
    this.extra = const {},
  });

  final String id;
  final String name;
  final List<String> routes;
  final String username;

  /// Comma-separated or list of SHA256:... server host key pins.
  final List<String> hostKeyPins;
  final String remoteCommand;
  final String sshKeyRef;
  final String deviceId;
  final bool pushEnrolled;

  /// Runtime-only reconciliation flag when Keychain/Keystore secret is missing.
  final bool needsRepair;

  /// Preserves unknown future JSON keys across read/write cycles.
  final Map<String, dynamic> extra;

  SavedHost copyWith({
    String? name,
    List<String>? routes,
    String? username,
    List<String>? hostKeyPins,
    String? remoteCommand,
    String? sshKeyRef,
    String? deviceId,
    bool? pushEnrolled,
    bool? needsRepair,
  }) {
    return SavedHost(
      id: id,
      name: name ?? this.name,
      routes: routes ?? this.routes,
      username: username ?? this.username,
      hostKeyPins: hostKeyPins ?? this.hostKeyPins,
      remoteCommand: remoteCommand ?? this.remoteCommand,
      sshKeyRef: sshKeyRef ?? this.sshKeyRef,
      deviceId: deviceId ?? this.deviceId,
      pushEnrolled: pushEnrolled ?? this.pushEnrolled,
      needsRepair: needsRepair ?? this.needsRepair,
      extra: extra,
    );
  }

  Map<String, dynamic> toJson() => {
    ...extra,
    'id': id,
    'name': name,
    'routes': routes,
    'username': username,
    'host_key_pins': hostKeyPins,
    'remote_command': remoteCommand,
    'ssh_key_ref': sshKeyRef,
    'device_id': deviceId,
    'push_enrolled': pushEnrolled,
  };

  static SavedHost fromJson(Map<String, dynamic> json) {
    const known = {
      'id',
      'name',
      'routes',
      'username',
      'host_key_pins',
      'remote_command',
      'ssh_key_ref',
      'device_id',
      'push_enrolled',
    };
    final extra = <String, dynamic>{};
    for (final entry in json.entries) {
      if (!known.contains(entry.key)) {
        extra[entry.key] = entry.value;
      }
    }
    return SavedHost(
      id: (json['id'] as String?) ?? '',
      name: (json['name'] as String?) ?? 'Host',
      routes: ((json['routes'] as List?) ?? const [])
          .whereType<String>()
          .toList(),
      username: (json['username'] as String?) ?? '',
      hostKeyPins: ((json['host_key_pins'] as List?) ?? const [])
          .whereType<String>()
          .toList(),
      remoteCommand:
          (json['remote_command'] as String?) ?? '~/.local/bin/herdr-core connect',
      sshKeyRef: (json['ssh_key_ref'] as String?) ?? '',
      deviceId: (json['device_id'] as String?) ?? '',
      pushEnrolled: (json['push_enrolled'] as bool?) ?? false,
      extra: extra,
    );
  }
}

class AppPreferences {
  const AppPreferences({
    this.filterMode = SessionFilterMode.all,
    this.showSpaces = true,
    this.sortMode = SessionSortMode.attention,
    this.viewMode = SessionViewMode.vt,
    this.sidebarWidth = 280.0,
    this.fontSize = 11.5,
    this.fontId = 'system',
    this.lineHeight = 1.15,
    this.themeId = 'midnight',
    this.backdropId = 'solid',
    this.backgroundDim = 0.78,
    this.customBackgroundFile,
    this.cursorStyle = 'auto',
    this.showKeybar = true,
    this.keybarKeys,
    this.showDuoRail = true,
    this.hapticsEnabled = true,
    this.keepScreenOn = false,
    this.watchFirst = false,
    this.keyboardAutocorrect = 'chat',
    this.liveActivityEnabled = true,
    this.liveActivityScope = 'needs_input',
    this.liveActivityShowDetails = true,
    this.agentDefaultView = 'remember',
    this.lastHostId,
    this.lastTerminalId,
    this.collapsedSpaces = const {},
    this.pinnedTerminals = const {},
    this.hiddenUsageProviders = const {},
    this.extra = const {},
  });

  final SessionFilterMode filterMode;
  final bool showSpaces;
  final SessionSortMode sortMode;
  final SessionViewMode viewMode;
  final double sidebarWidth;
  final double fontSize;
  final String fontId;
  final double lineHeight;
  final String themeId;
  final String backdropId;
  final double backgroundDim;

  /// Basename inside appSupportDir (never an absolute path, so iOS container UUID upgrades never break it).
  final String? customBackgroundFile;
  final String cursorStyle;
  final bool showKeybar;

  /// Ids of the key bar's keys in order, or null for the default ones. See `KeybarKey`.
  final List<String>? keybarKeys;
  final bool showDuoRail;
  final bool hapticsEnabled;
  final bool keepScreenOn;

  /// Open sessions watch-only, so the terminal keeps the size another device gave it.
  final bool watchFirst;
  final String keyboardAutocorrect;
  final bool liveActivityEnabled;
  final String liveActivityScope;
  final bool liveActivityShowDetails;
  final String agentDefaultView;
  final String? lastHostId;
  final String? lastTerminalId;
  final Set<String> collapsedSpaces;
  final Set<String> pinnedTerminals;

  /// Ids of usage providers left out of the sidebar's quota row and the rail's peak figure.
  final Set<String> hiddenUsageProviders;
  final Map<String, dynamic> extra;

  AppPreferences copyWith({
    SessionFilterMode? filterMode,
    bool? showSpaces,
    SessionSortMode? sortMode,
    SessionViewMode? viewMode,
    double? sidebarWidth,
    double? fontSize,
    String? fontId,
    double? lineHeight,
    String? themeId,
    String? backdropId,
    double? backgroundDim,
    String? customBackgroundFile,
    bool clearCustomBackgroundFile = false,
    String? cursorStyle,
    bool? showKeybar,
    List<String>? keybarKeys,
    bool clearKeybarKeys = false,
    bool? showDuoRail,
    bool? hapticsEnabled,
    bool? keepScreenOn,
    bool? watchFirst,
    String? keyboardAutocorrect,
    bool? liveActivityEnabled,
    String? liveActivityScope,
    bool? liveActivityShowDetails,
    String? agentDefaultView,
    String? lastHostId,
    bool clearLastHostId = false,
    String? lastTerminalId,
    bool clearLastTerminalId = false,
    Set<String>? collapsedSpaces,
    Set<String>? pinnedTerminals,
    Set<String>? hiddenUsageProviders,
  }) {
    return AppPreferences(
      filterMode: filterMode ?? this.filterMode,
      showSpaces: showSpaces ?? this.showSpaces,
      sortMode: sortMode ?? this.sortMode,
      viewMode: viewMode ?? this.viewMode,
      sidebarWidth: sidebarWidth ?? this.sidebarWidth,
      fontSize: fontSize ?? this.fontSize,
      fontId: fontId ?? this.fontId,
      lineHeight: lineHeight ?? this.lineHeight,
      themeId: themeId ?? this.themeId,
      backdropId: backdropId ?? this.backdropId,
      backgroundDim: backgroundDim ?? this.backgroundDim,
      customBackgroundFile: clearCustomBackgroundFile
          ? null
          : (customBackgroundFile ?? this.customBackgroundFile),
      cursorStyle: cursorStyle ?? this.cursorStyle,
      showKeybar: showKeybar ?? this.showKeybar,
      keybarKeys: clearKeybarKeys ? null : (keybarKeys ?? this.keybarKeys),
      showDuoRail: showDuoRail ?? this.showDuoRail,
      hapticsEnabled: hapticsEnabled ?? this.hapticsEnabled,
      keepScreenOn: keepScreenOn ?? this.keepScreenOn,
      watchFirst: watchFirst ?? this.watchFirst,
      keyboardAutocorrect: keyboardAutocorrect ?? this.keyboardAutocorrect,
      liveActivityEnabled: liveActivityEnabled ?? this.liveActivityEnabled,
      liveActivityScope: liveActivityScope ?? this.liveActivityScope,
      liveActivityShowDetails:
          liveActivityShowDetails ?? this.liveActivityShowDetails,
      agentDefaultView: agentDefaultView ?? this.agentDefaultView,
      lastHostId: clearLastHostId ? null : (lastHostId ?? this.lastHostId),
      lastTerminalId: clearLastTerminalId
          ? null
          : (lastTerminalId ?? this.lastTerminalId),
      collapsedSpaces: collapsedSpaces ?? this.collapsedSpaces,
      pinnedTerminals: pinnedTerminals ?? this.pinnedTerminals,
      hiddenUsageProviders: hiddenUsageProviders ?? this.hiddenUsageProviders,
      extra: extra,
    );
  }

  Map<String, dynamic> toJson() => {
    ...extra,
    'schema_version': kCurrentSchemaVersion,
    'filter_mode': filterMode.name,
    'show_spaces': showSpaces,
    'sort_mode': sortMode.name,
    'view_mode': viewMode.name,
    'sidebar_width': sidebarWidth,
    'font_size': fontSize,
    'font_id': fontId,
    'line_height': lineHeight,
    'theme_id': themeId,
    'backdrop_id': backdropId,
    'background_dim': backgroundDim,
    'custom_background_file': customBackgroundFile,
    'cursor_style': cursorStyle,
    'show_keybar': showKeybar,
    'keybar_keys': keybarKeys,
    'show_duo_rail': showDuoRail,
    'haptics_enabled': hapticsEnabled,
    'keep_screen_on': keepScreenOn,
    'watch_first': watchFirst,
    'keyboard_autocorrect': keyboardAutocorrect,
    'live_activity_enabled': liveActivityEnabled,
    'live_activity_scope': liveActivityScope,
    'live_activity_show_details': liveActivityShowDetails,
    'agent_default_view': agentDefaultView,
    'last_host_id': lastHostId,
    'last_terminal_id': lastTerminalId,
    'collapsed_spaces': collapsedSpaces.toList()..sort(),
    'pinned_terminals': pinnedTerminals.toList()..sort(),
    'hidden_usage_providers': hiddenUsageProviders.toList()..sort(),
  };

  static String? _sanitizeBgFile(Object? raw) {
    if (raw is! String) return null;
    final trimmed = raw.trim();
    if (!RegExp(r'^wallpaper_\d+\.(png|jpg)$').hasMatch(trimmed)) return null;
    return trimmed;
  }

  static AppPreferences fromJson(Map<String, dynamic> json) {
    const known = {
      'schema_version',
      'filter_mode',
      'show_spaces',
      'sort_mode',
      'view_mode',
      'sidebar_width',
      'font_size',
      'font_id',
      'line_height',
      'theme_id',
      'backdrop_id',
      'background_dim',
      'custom_background_file',
      'cursor_style',
      'show_keybar',
      'keybar_keys',
      'show_duo_rail',
      'haptics_enabled',
      'keyboard_autocorrect',
      'live_activity_enabled',
      'live_activity_scope',
      'live_activity_show_details',
      'agent_default_view',
      'last_host_id',
      'last_terminal_id',
      'collapsed_spaces',
      'pinned_terminals',
      'hidden_usage_providers',
    };
    final extra = <String, dynamic>{};
    for (final e in json.entries) {
      if (!known.contains(e.key)) extra[e.key] = e.value;
    }
    T parseEnum<T extends Enum>(List<T> values, Object? raw, T fallback) {
      if (raw is String) {
        for (final v in values) {
          if (v.name == raw) return v;
        }
      }
      return fallback;
    }

    String parseChoice(Object? raw, Set<String> allowed, String fallback) {
      if (raw is String && allowed.contains(raw)) return raw;
      return fallback;
    }

    return AppPreferences(
      filterMode: parseEnum(
        SessionFilterMode.values,
        json['filter_mode'],
        SessionFilterMode.all,
      ),
      showSpaces: (json['show_spaces'] as bool?) ?? true,
      sortMode: parseEnum(
        SessionSortMode.values,
        json['sort_mode'],
        SessionSortMode.attention,
      ),
      viewMode: parseEnum(
        SessionViewMode.values,
        json['view_mode'],
        SessionViewMode.vt,
      ),
      sidebarWidth: ((json['sidebar_width'] as num?)?.toDouble() ?? 280.0)
          .clamp(210.0, 420.0),
      fontSize: ((json['font_size'] as num?)?.toDouble() ?? 11.5).clamp(
        8.0,
        24.0,
      ),
      fontId: (json['font_id'] as String?)?.trim().isNotEmpty == true
          ? (json['font_id'] as String).trim()
          : 'system',
      lineHeight: ((json['line_height'] as num?)?.toDouble() ?? 1.15).clamp(
        1.0,
        1.45,
      ),
      themeId: (json['theme_id'] as String?)?.trim().isNotEmpty == true
          ? (json['theme_id'] as String).trim()
          : 'midnight',
      backdropId: (json['backdrop_id'] as String?)?.trim().isNotEmpty == true
          ? (json['backdrop_id'] as String).trim()
          : 'solid',
      backgroundDim: ((json['background_dim'] as num?)?.toDouble() ?? 0.78)
          .clamp(0.35, 0.95),
      customBackgroundFile: _sanitizeBgFile(json['custom_background_file']),
      cursorStyle: parseChoice(
        json['cursor_style'],
        const {'auto', 'block', 'bar', 'underline'},
        'auto',
      ),
      showKeybar: (json['show_keybar'] as bool?) ?? true,
      keybarKeys: (json['keybar_keys'] as List?)?.whereType<String>().toList(),
      showDuoRail: (json['show_duo_rail'] as bool?) ?? true,
      hapticsEnabled: (json['haptics_enabled'] as bool?) ?? true,
      keepScreenOn: (json['keep_screen_on'] as bool?) ?? false,
      watchFirst: (json['watch_first'] as bool?) ?? false,
      keyboardAutocorrect: parseChoice(
        json['keyboard_autocorrect'],
        const {'off', 'chat', 'all'},
        'chat',
      ),
      liveActivityEnabled: (json['live_activity_enabled'] as bool?) ?? true,
      liveActivityScope: parseChoice(
        json['live_activity_scope'],
        const {'needs_input', 'alerts', 'all', 'pinned'},
        'needs_input',
      ),
      liveActivityShowDetails:
          (json['live_activity_show_details'] as bool?) ?? true,
      agentDefaultView: parseChoice(
        json['agent_default_view'],
        const {'remember', 'vt', 'chat'},
        'remember',
      ),
      lastHostId: json['last_host_id'] as String?,
      lastTerminalId: json['last_terminal_id'] as String?,
      collapsedSpaces: ((json['collapsed_spaces'] as List?) ?? const [])
          .whereType<String>()
          .toSet(),
      pinnedTerminals: ((json['pinned_terminals'] as List?) ?? const [])
          .whereType<String>()
          .toSet(),
      hiddenUsageProviders: ((json['hidden_usage_providers'] as List?) ?? const [])
          .whereType<String>()
          .toSet(),
      extra: extra,
    );
  }
}

/// Serialized, backup-safe state store managing split `hosts.json` (excluded from backup)
/// and `prefs.json` with atomic rename + `.bak` recovery + Keychain/Keystore reconciliation.
class AppStateStore extends ChangeNotifier {
  AppStateStore({NativeVault? vault})
    : _vault = vault ?? const MethodChannelNativeVault();

  final NativeVault _vault;
  NativeVault get vault => _vault;

  String _dirPath = '';
  String _installId = '';
  List<SavedHost> _hosts = const [];
  AppPreferences _prefs = const AppPreferences();
  bool _loaded = false;
  bool _customBackgroundExists = false;
  bool _readOnlyHigherSchema = false;
  bool _readOnlyPrefsSchema = false;
  String? _loadWarning;

  Timer? _prefsDebounce;
  Future<void>? _writeChain;

  List<SavedHost> get hosts => List.unmodifiable(_hosts);
  AppPreferences get prefs => _prefs;
  bool get loaded => _loaded;
  String? get loadWarning => _loadWarning;

  SavedHost? hostById(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final h in _hosts) {
      if (h.id == id) return h;
    }
    return null;
  }

  Future<void> load() async {
    if (_loaded) return;
    _dirPath = await _vault.getAppSupportDir();
    final dir = Directory(_dirPath);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }

    final hostsFile = File('$_dirPath/hosts.json');
    final hostsBak = File('$_dirPath/hosts.json.bak');
    final prefsFile = File('$_dirPath/prefs.json');
    final prefsBak = File('$_dirPath/prefs.json.bak');

    // Fresh install check: only purge orphaned iOS Keychain items if neither hosts.json,
    // hosts.json.bak, nor any quarantined hosts.json.corrupt.* file exists!
    final hasQuarantinedHosts = dir
        .listSync()
        .any((e) => e.path.contains('/hosts.json.corrupt.'));
    if (!hostsFile.existsSync() && !hostsBak.existsSync() && !hasQuarantinedHosts) {
      await _vault.purgeAllSecrets();
      _installId = _randomId();
      _hosts = const [];
      try {
        await _saveHostsNow();
      } catch (_) {
        // A full disk must not keep the app from starting.
      }
    } else if (!hostsFile.existsSync() && !hostsBak.existsSync() && hasQuarantinedHosts) {
      _loadWarning =
          'Saved hosts file was quarantined after corruption. Re-pair or restore to continue.';
      _installId = _randomId();
      _hosts = const [];
    } else {
      final loadedHosts = _readJsonWithFallback(hostsFile, hostsBak);
      if (loadedHosts != null) {
        final ver = (loadedHosts['schema_version'] as num?)?.toInt() ?? 1;
        if (ver > kCurrentSchemaVersion) {
          _readOnlyHigherSchema = true;
          _loadWarning =
              'Saved state uses newer schema v$ver; running read-only.';
        }
        _installId = (loadedHosts['install_id'] as String?) ?? _randomId();
        final rawList = (loadedHosts['hosts'] as List?) ?? const [];
        final parsed = rawList
            .whereType<Map<String, dynamic>>()
            .map(SavedHost.fromJson)
            .where((h) => h.id.isNotEmpty)
            .toList();

        // Reconcile every saved host against Keychain/Keystore (flag missing keys cleanly).
        final reconciled = <SavedHost>[];
        for (final h in parsed) {
          final hasKey =
              h.sshKeyRef.isNotEmpty && await _vault.hasSecret(h.sshKeyRef);
          reconciled.add(h.copyWith(needsRepair: !hasKey));
        }
        _hosts = reconciled;
      } else {
        _loadWarning =
            'Saved hosts file was unreadable and quarantined aside. Re-pair to restore.';
        _installId = _randomId();
        _hosts = const [];
      }
    }

    final loadedPrefs = _readJsonWithFallback(prefsFile, prefsBak);
    if (loadedPrefs != null) {
      final ver = (loadedPrefs['schema_version'] as num?)?.toInt() ?? 1;
      if (ver <= kCurrentSchemaVersion) {
        _prefs = AppPreferences.fromJson(loadedPrefs);
      } else {
        _readOnlyPrefsSchema = true;
        _loadWarning ??=
            'Saved preferences use newer schema v$ver; preferences are read-only.';
      }
    }

    _refreshCustomBackgroundCache();
    _loaded = true;
    notifyListeners();
  }

  Future<void> upsertHost(SavedHost host, {String? sshPrivateKeyPem}) async {
    if (_readOnlyHigherSchema) {
      throw StateError(
        'Cannot save host: saved state uses a newer schema version (read-only).',
      );
    }
    if (sshPrivateKeyPem != null && sshPrivateKeyPem.isNotEmpty) {
      await _vault.putSecret(host.sshKeyRef, sshPrivateKeyPem);
    }
    final hasKey =
        host.sshKeyRef.isNotEmpty && await _vault.hasSecret(host.sshKeyRef);
    final cleanHost = host.copyWith(needsRepair: !hasKey);
    final previous = _hosts;
    final next = List<SavedHost>.from(previous);
    final idx = next.indexWhere((h) => h.id == cleanHost.id);
    if (idx >= 0) {
      next[idx] = cleanHost;
    } else {
      next.add(cleanHost);
    }
    _hosts = next;
    notifyListeners();
    try {
      await _saveHostsNow();
    } catch (_) {
      if (identical(_hosts, next)) _hosts = previous;
      notifyListeners();
      rethrow;
    }
  }

  /// Changes only this flag, on the host as it is now. Does nothing for a removed host.
  Future<void> markPushEnrolled(String hostId) {
    _hosts = [
      for (final h in _hosts) h.id == hostId ? h.copyWith(pushEnrolled: true) : h,
    ];
    notifyListeners();
    return _saveHostsNow();
  }

  Future<void> deleteHost(String hostId) async {
    if (_readOnlyHigherSchema) {
      throw StateError(
        'Cannot remove host: saved state uses a newer schema version (read-only).',
      );
    }
    Object? keyError;
    final existing = hostById(hostId);
    if (existing != null && existing.sshKeyRef.isNotEmpty) {
      try {
        await _vault.deleteSecret(existing.sshKeyRef);
      } catch (e) {
        // The host still goes; the caller is told about the key at the end.
        keyError = e;
      }
    }
    _hosts = _hosts.where((h) => h.id != hostId).toList();
    final prefix = '$hostId::';
    final prunedPins =
        _prefs.pinnedTerminals.where((k) => !k.startsWith(prefix)).toSet();
    final pinsChanged = prunedPins.length != _prefs.pinnedTerminals.length;
    if (_prefs.lastHostId == hostId || pinsChanged) {
      _prefs = _prefs.copyWith(
        clearLastHostId: _prefs.lastHostId == hostId,
        clearLastTerminalId: _prefs.lastHostId == hostId,
        pinnedTerminals: prunedPins,
      );
      _schedulePrefsSave();
    }
    notifyListeners();
    await _saveHostsNow();
    if (keyError != null) throw keyError;
  }

  Future<String?> loadHostPrivateKey(SavedHost host) async {
    if (host.sshKeyRef.isEmpty) return null;
    final key = await _vault.getSecret(host.sshKeyRef);
    if (key == null || key.isEmpty) {
      if (!host.needsRepair) {
        _hosts = _hosts
            .map((h) => h.id == host.id ? h.copyWith(needsRepair: true) : h)
            .toList();
        notifyListeners();
      }
      return null;
    }
    return key;
  }

  void updatePrefs(AppPreferences Function(AppPreferences current) transform) {
    final next = transform(_prefs);
    _prefs = next;
    notifyListeners();
    _schedulePrefsSave();
  }

  bool get hasCustomBackground => _customBackgroundExists && customBackgroundPath != null;

  /// Resolves the active custom background photo inside `appSupportDir` (safe across iOS container upgrades).
  String? get customBackgroundPath {
    final f = _prefs.customBackgroundFile;
    if (f == null || f.isEmpty || _dirPath.isEmpty) return null;
    return '$_dirPath/$f';
  }

  void _refreshCustomBackgroundCache() {
    final p = customBackgroundPath;
    _customBackgroundExists = p != null && File(p).existsSync();
    if (!_customBackgroundExists && _prefs.backdropId == 'image') {
      _prefs = _prefs.copyWith(backdropId: 'solid', clearCustomBackgroundFile: true);
    }
  }

  /// Saves a user-chosen terminal wallpaper image locally in `appSupportDir` (excluded from backup)
  /// with a unique timestamped filename so Flutter's `FileImage` cache refreshes cleanly.
  Future<String> saveCustomBackground(Uint8List bytes, {String ext = 'jpg'}) async {
    if (_dirPath.isEmpty) {
      _dirPath = await _vault.getAppSupportDir();
    }
    if (bytes.isEmpty || bytes.length > 8 * 1024 * 1024) {
      throw ArgumentError('Background image must be 1 byte to 8 MiB');
    }
    final safeExt = (ext.toLowerCase() == 'png') ? 'png' : 'jpg';
    final fileName = 'wallpaper_${DateTime.now().millisecondsSinceEpoch}.$safeExt';
    final fullPath = '$_dirPath/$fileName';
    final tmpPath = '$fullPath.tmp';
    final oldFile = _prefs.customBackgroundFile;

    await File(tmpPath).writeAsBytes(bytes, flush: true);
    await File(tmpPath).rename(fullPath);
    await _vault.excludeFromBackup(fullPath);

    _customBackgroundExists = true;
    updatePrefs(
      (p) => p.copyWith(
        backdropId: 'image',
        customBackgroundFile: fileName,
      ),
    );
    await flushNow();

    if (oldFile != null && oldFile != fileName) {
      try {
        final f = File('$_dirPath/$oldFile');
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    return fullPath;
  }

  Future<void> clearCustomBackground() async {
    final oldFile = _prefs.customBackgroundFile;
    _customBackgroundExists = false;
    updatePrefs(
      (p) => p.copyWith(
        backdropId: p.backdropId == 'image' ? 'solid' : p.backdropId,
        clearCustomBackgroundFile: true,
      ),
    );
    await flushNow();
    if (oldFile != null && _dirPath.isNotEmpty) {
      try {
        final f = File('$_dirPath/$oldFile');
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  Future<void> resetAppearanceDefaults() async {
    final oldFile = _prefs.customBackgroundFile;
    _customBackgroundExists = false;
    updatePrefs(
      (p) => p.copyWith(
        fontSize: 11.5,
        fontId: 'system',
        lineHeight: 1.15,
        themeId: 'midnight',
        backdropId: 'solid',
        backgroundDim: 0.78,
        clearCustomBackgroundFile: true,
        cursorStyle: 'auto',
        showKeybar: true,
        showDuoRail: true,
        hapticsEnabled: true,
        keyboardAutocorrect: 'chat',
        agentDefaultView: 'remember',
      ),
    );
    await flushNow();
    if (oldFile != null && _dirPath.isNotEmpty) {
      try {
        final f = File('$_dirPath/$oldFile');
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  Future<void> flushNow() async {
    _prefsDebounce?.cancel();
    _prefsDebounce = null;
    await _savePrefsNow();
    await (_writeChain ?? Future<void>.value());
  }

  void _schedulePrefsSave() {
    _prefsDebounce?.cancel();
    _prefsDebounce = Timer(const Duration(milliseconds: 500), () {
      unawaited(_savePrefsNow());
    });
  }

  Future<void> _saveHostsNow() {
    if (_readOnlyHigherSchema || _dirPath.isEmpty) return Future.value();
    final payload = jsonEncode({
      'schema_version': kCurrentSchemaVersion,
      'install_id': _installId,
      'hosts': _hosts.map((h) => h.toJson()).toList(),
    });
    final prev = (_writeChain ?? Future<void>.value()).catchError((_) {});
    final next = prev.then((_) async {
      final path = '$_dirPath/hosts.json';
      await _atomicWriteFile(path, payload);
      await _vault.excludeFromBackup(path);
      if (File('$path.bak').existsSync()) {
        await _vault.excludeFromBackup('$path.bak');
      }
    });
    // Whoever saved the hosts gets the error; a later flush does not.
    _writeChain = next.catchError((_) {});
    return next;
  }

  Future<void> _savePrefsNow() {
    if (_readOnlyHigherSchema || _readOnlyPrefsSchema || _dirPath.isEmpty) {
      return Future.value();
    }
    final payload = jsonEncode(_prefs.toJson());
    final prev = (_writeChain ?? Future<void>.value()).catchError((_) {});
    final next = prev.then((_) async {
      try {
        await _atomicWriteFile('$_dirPath/prefs.json', payload);
      } catch (_) {
        // The settings stay as they are in memory; the next change writes them again.
      }
    });
    _writeChain = next;
    return next;
  }

  Future<void> _atomicWriteFile(String path, String content) async {
    final target = File(path);
    final bak = File('$path.bak');
    final tmp = File('$path.tmp');
    try {
      if (target.existsSync()) {
        final existing = await target.readAsBytes();
        await bak.writeAsBytes(existing, flush: true);
      }
      await tmp.writeAsString(content, flush: true);
      await tmp.rename(path);
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }

  Map<String, dynamic>? _readJsonWithFallback(File primary, File bak) {
    for (final candidate in [primary, bak]) {
      if (!candidate.existsSync()) continue;
      try {
        final raw = candidate.readAsStringSync();
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          return decoded;
        }
      } catch (_) {
        if (candidate.path == primary.path) {
          // Quarantine corrupt primary file without silently resetting.
          try {
            primary.renameSync(
              '${primary.path}.corrupt.${DateTime.now().millisecondsSinceEpoch}',
            );
          } catch (_) {}
        }
      }
    }
    return null;
  }

  static String _randomId() {
    final rng = Random.secure();
    final bytes = List<int>.generate(12, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  @override
  void dispose() {
    _prefsDebounce?.cancel();
    super.dispose();
  }
}
