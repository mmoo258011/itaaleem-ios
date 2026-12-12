import 'dart:convert';

import 'package:itaaleem/core/utils/youtube_clients.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// `youtube` from `GET /public/settings` (docs/youtube-remote-config.md on
/// the server): how the app resolves YouTube streams, so a YouTube change
/// can be fixed from the admin panel without an app update.
///
/// Every field is validated on its own: a missing / wrongly-typed /
/// out-of-contract value falls back to that field's default only. Unknown
/// keys are ignored. Pure Dart (no Flutter) — `tool/` scripts use it too.
class YoutubeRemoteConfig {
  const YoutubeRemoteConfig({
    this.version = 1,
    this.clients = defaultClients,
    this.definitions = const [],
    this.maxQuality = 720,
    this.downloadMode = YoutubeDownloadMode.auto,
    this.offlineEnabled = true,
    this.offlineDisabledMessage = defaultOfflineDisabledMessage,
    this.playerOrder = defaultPlayerOrder,
    this.probeInterval = defaultProbeInterval,
  });

  static const defaults = YoutubeRemoteConfig();

  static const List<String> defaultClients = YoutubeClients.defaultOrder;

  /// Chewie is left out of the app's own default: it plays muxed streams
  /// only, and YouTube currently serves none (see [YoutubeClients.visionOs]).
  /// The server can still list it.
  static const List<String> defaultPlayerOrder = ['webview', 'media_kit'];
  static const knownPlayers = {'webview', 'media_kit', 'chewie'};
  static const allowedQualities = {360, 480, 720, 1080};
  static const defaultProbeInterval = Duration(minutes: 60);
  static const defaultOfflineDisabledMessage =
      'تحميل فيديوهات YouTube للمشاهدة أوفلاين متوقف مؤقتاً. تقدر تتفرج على '
      'الفيديو أونلاين، وجرّب التحميل تاني بعد شوية.';

  final int version;

  /// Client names in the order to try them (built-in or a definition name).
  final List<String> clients;
  final List<YoutubeClientDefinition> definitions;
  final int maxQuality;
  final YoutubeDownloadMode downloadMode;

  /// Kill switch for starting YouTube downloads (playback is unaffected).
  final bool offlineEnabled;
  final String offlineDisabledMessage;

  /// Online players in the order to try them: webview | media_kit | chewie.
  final List<String> playerOrder;

  /// How often the clients are probed while [offlineEnabled] is false
  /// (`youtube_probe_interval_minutes`, 15–360).
  final Duration probeInterval;

  static final _namePattern = RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,39}$');

  /// [json] is the `youtube` object (null when the server has none).
  /// [legacyClients] is the pre-contract `settings.youtube_clients`, used
  /// only when `youtube.youtube_clients` is missing or invalid.
  factory YoutubeRemoteConfig.fromJson(
    Map<String, dynamic>? json, {
    Object? legacyClients,
  }) {
    final j = json ?? const <String, dynamic>{};

    final version = j['youtube_config_version'];

    final definitions = <YoutubeClientDefinition>[];
    final rawDefs = j['youtube_client_definitions'];
    if (rawDefs is List) {
      for (final raw in rawDefs.take(10)) {
        final def = raw is Map
            ? YoutubeClientDefinition.fromJson(Map<String, dynamic>.from(raw))
            : null;
        if (def != null &&
            !definitions.any(
              (d) => d.name.toLowerCase() == def.name.toLowerCase(),
            )) {
          definitions.add(def);
        }
      }
    }

    final quality = j['youtube_download_max_quality'];
    final mode = YoutubeDownloadMode.values
        .where((m) => m.wire == j['youtube_download_mode'])
        .firstOrNull;
    final enabled = j['youtube_offline_enabled'];
    final message = j['youtube_offline_disabled_message'];
    final probeMinutes = j['youtube_probe_interval_minutes'];
    final players = _stringList(j['youtube_player_order'], max: 3)
        ?.where(knownPlayers.contains)
        .toList();

    return YoutubeRemoteConfig(
      version: version is int && version >= 1 ? version : 1,
      clients:
          _clientNames(j['youtube_clients']) ??
          YoutubeClients.parse(legacyClients) ??
          defaultClients,
      definitions: List.unmodifiable(definitions),
      maxQuality: quality is int && allowedQualities.contains(quality)
          ? quality
          : 720,
      downloadMode: mode ?? YoutubeDownloadMode.auto,
      offlineEnabled: enabled is bool ? enabled : true,
      offlineDisabledMessage:
          message is String &&
              message.trim().isNotEmpty &&
              message.length <= 300
          ? message.trim()
          : defaultOfflineDisabledMessage,
      playerOrder: players == null || players.isEmpty
          ? defaultPlayerOrder
          : List.unmodifiable(players),
      probeInterval:
          probeMinutes is int && probeMinutes >= 15 && probeMinutes <= 360
          ? Duration(minutes: probeMinutes)
          : defaultProbeInterval,
    );
  }

  /// Contract shape — what the local cache stores.
  Map<String, dynamic> toJson() => {
    'youtube_config_version': version,
    'youtube_clients': clients,
    'youtube_client_definitions': [for (final d in definitions) d.toJson()],
    'youtube_download_max_quality': maxQuality,
    'youtube_download_mode': downloadMode.wire,
    'youtube_offline_enabled': offlineEnabled,
    'youtube_offline_disabled_message': offlineDisabledMessage,
    'youtube_player_order': playerOrder,
    'youtube_probe_interval_minutes': probeInterval.inMinutes,
  };

  /// The clients to try, in order. An enabled definition replaces the
  /// built-in client of the same name; a disabled one is ignored (so the
  /// built-in, if any, is used). Unknown names are skipped; a definition
  /// that fails to build is skipped. Never empty: falls back to the
  /// built-in default order.
  List<({String name, YoutubeApiClient client})> resolveClients({
    void Function(String name, Object error)? onSkip,
  }) {
    List<({String name, YoutubeApiClient client})> resolve(List<String> names) {
      final out = <({String name, YoutubeApiClient client})>[];
      for (final name in names) {
        final def = definitions
            .where((d) => d.enabled && d.name.toLowerCase() == name.toLowerCase())
            .firstOrNull;
        try {
          final client = def != null
              ? def.buildClient()
              : YoutubeClients.byName[name.toLowerCase()];
          if (client == null) {
            onSkip?.call(name, 'unknown client');
            continue;
          }
          out.add((name: name, client: client));
        } catch (e) {
          onSkip?.call(name, e);
        }
      }
      return out;
    }

    final resolved = resolve(clients);
    return resolved.isNotEmpty ? resolved : resolve(defaultClients);
  }

  static List<String>? _clientNames(Object? raw) {
    final names = _stringList(raw, max: 10);
    if (names == null) return null;
    final seen = <String>{};
    final out = [
      for (final n in names)
        if (_namePattern.hasMatch(n) && seen.add(n.toLowerCase())) n,
    ];
    return out.isEmpty ? null : List.unmodifiable(out);
  }

  static List<String>? _stringList(Object? raw, {required int max}) {
    if (raw is! List || raw.isEmpty) return null;
    final out = <String>[];
    for (final item in raw) {
      if (item is! String) continue;
      final s = item.trim();
      if (s.isNotEmpty && !out.contains(s)) out.add(s);
      if (out.length == max) break;
    }
    return out.isEmpty ? null : out;
  }
}

enum YoutubeDownloadMode {
  auto('auto'),
  muxedOnly('muxed_only'),
  adaptiveOnly('adaptive_only');

  const YoutubeDownloadMode(this.wire);
  final String wire;
}

/// One `youtube_client_definitions[]` element.
class YoutubeClientDefinition {
  const YoutubeClientDefinition({
    required this.name,
    required this.clientName,
    required this.clientVersion,
    this.userAgent,
    this.osName,
    this.osVersion,
    this.deviceMake,
    this.deviceModel,
    this.platform,
    this.apiKey,
    this.headers = const {},
    this.clientExtra = const {},
    this.contextExtra = const {},
    this.apiUrl,
    this.enabled = true,
    this.notes,
  });

  static const defaultApiUrl = 'https://www.youtube.com/youtubei/v1/player';

  final String name;
  final String clientName;
  final String clientVersion;
  final String? userAgent;
  final String? osName;
  final String? osVersion;
  final String? deviceMake;
  final String? deviceModel;
  final String? platform;
  final String? apiKey;
  final Map<String, String> headers;
  final Map<String, dynamic> clientExtra;
  final Map<String, dynamic> contextExtra;
  final String? apiUrl;
  final bool enabled;
  final String? notes;

  /// `null` when the element breaks the contract (it's then skipped as a
  /// whole — a half-valid client could send a malformed request).
  static YoutubeClientDefinition? fromJson(Map<String, dynamic> j) {
    String? req(String k) {
      final v = j[k];
      return v is String && v.trim().isNotEmpty ? v.trim() : null;
    }

    String? opt(String k) {
      final v = j[k];
      return v is String && v.trim().isNotEmpty ? v.trim() : null;
    }

    final name = req('name');
    final clientName = req('clientName');
    final clientVersion = req('clientVersion');
    if (name == null ||
        !YoutubeRemoteConfig._namePattern.hasMatch(name) ||
        clientName == null ||
        clientVersion == null) {
      return null;
    }

    final rawHeaders = j['headers'] ?? const {};
    if (rawHeaders is! Map) return null;
    final headers = <String, String>{};
    for (final e in rawHeaders.entries) {
      final k = e.key, v = e.value;
      if (k is! String || v is! String) return null;
      if ('$k$v'.contains('\n') || '$k$v'.contains('\r')) return null;
      headers[k] = v;
    }

    final clientExtra = j['client_extra'] ?? const {};
    final contextExtra = j['context_extra'] ?? const {};
    if (clientExtra is! Map || contextExtra is! Map) return null;
    const reserved = {
      'clientname',
      'clientversion',
      'useragent',
      'osname',
      'osversion',
      'devicemake',
      'devicemodel',
      'platform',
    };
    if (clientExtra.keys.any(
      (k) => k is! String || reserved.contains(k.toLowerCase()),
    )) {
      return null;
    }
    if (contextExtra.keys.any((k) => k is! String || k == 'client')) {
      return null;
    }

    final apiUrl = opt('api_url');
    if (apiUrl != null && !isAllowedApiUrl(apiUrl)) return null;

    final enabled = j['enabled'];
    return YoutubeClientDefinition(
      name: name,
      clientName: clientName,
      clientVersion: clientVersion,
      userAgent: opt('userAgent'),
      osName: opt('osName'),
      osVersion: opt('osVersion'),
      deviceMake: opt('deviceMake'),
      deviceModel: opt('deviceModel'),
      platform: opt('platform'),
      apiKey: opt('apiKey'),
      headers: Map.unmodifiable(headers),
      clientExtra: Map.unmodifiable(Map<String, dynamic>.from(clientExtra)),
      contextExtra: Map.unmodifiable(Map<String, dynamic>.from(contextExtra)),
      apiUrl: apiUrl,
      enabled: enabled is bool ? enabled : true,
      notes: opt('notes'),
    );
  }

  /// https only, host youtube.com / googleapis.com or a subdomain, no
  /// user info or port — same rule the server enforces.
  static bool isAllowedApiUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.hasPort) return false;
    if (uri.userInfo.isNotEmpty) return false;
    final host = uri.host.toLowerCase();
    return host == 'youtube.com' ||
        host.endsWith('.youtube.com') ||
        host == 'googleapis.com' ||
        host.endsWith('.googleapis.com');
  }

  /// Every key, in the contract's order.
  Map<String, dynamic> toJson() => {
    'name': name,
    'clientName': clientName,
    'clientVersion': clientVersion,
    'userAgent': userAgent,
    'osName': osName,
    'osVersion': osVersion,
    'deviceMake': deviceMake,
    'deviceModel': deviceModel,
    'platform': platform,
    'apiKey': apiKey,
    'headers': headers,
    'client_extra': clientExtra,
    'context_extra': contextExtra,
    'api_url': apiUrl,
    'enabled': enabled,
    'notes': notes,
  };

  /// The player request URL: `(api_url ?? default)?prettyPrint=false[&key=]`.
  Uri get playerUrl {
    final base = Uri.parse(apiUrl ?? defaultApiUrl);
    return base.replace(
      queryParameters: {
        ...base.queryParameters,
        'prettyPrint': 'false',
        if (apiKey != null) 'key': apiKey!,
      },
    );
  }

  /// The JSON body minus `videoId` (youtube_explode adds that): the
  /// contract's `context` + `contentCheckOk` / `racyCheckOk`.
  ///
  /// One deliberate addition: for `clientName == "IOS"` the userAgent is
  /// also put in `context.client` — youtube_explode reads it from there to
  /// fetch the iOS visitorData and fails without it.
  Map<String, dynamic> get payload {
    final client = <String, dynamic>{
      'clientName': clientName,
      'clientVersion': clientVersion,
      'osName': ?osName,
      'osVersion': ?osVersion,
      'deviceMake': ?deviceMake,
      'deviceModel': ?deviceModel,
      'platform': ?platform,
      if (clientName == 'IOS') 'userAgent': ?userAgent,
      ..._deepCopy(clientExtra),
    };
    return {
      'context': {..._deepCopy(contextExtra), 'client': client},
      'contentCheckOk': true,
      'racyCheckOk': true,
    };
  }

  /// `User-Agent` (if any), then [headers], which win.
  Map<String, String> get requestHeaders => {
    'Content-Type': 'application/json',
    'User-Agent': ?userAgent,
    ...headers,
  };

  YoutubeApiClient buildClient() =>
      YoutubeApiClient(payload, playerUrl.toString(), headers: requestHeaders);

  /// A built-in client in the contract's element shape, for pasting into
  /// the admin panel ("لصق تعريف JSON").
  static YoutubeClientDefinition fromBuiltIn(
    String name,
    YoutubeApiClient client, {
    String? notes,
  }) {
    final context = Map<String, dynamic>.from(client.payload['context'] as Map);
    final c = Map<String, dynamic>.from(context.remove('client') as Map);
    // Empty text counts as null in the contract (the server does the same).
    String? take(String k) {
      final v = c.remove(k)?.toString().trim();
      return v == null || v.isEmpty ? null : v;
    }

    final clientName = take('clientName')!;
    final clientVersion = take('clientVersion')!;
    final userAgent = take('userAgent');
    final osName = take('osName');
    final osVersion = take('osVersion');
    final deviceMake = take('deviceMake');
    final deviceModel = take('deviceModel');
    final platform = take('platform');

    final url = Uri.parse(client.apiUrl);
    final query = Map<String, String>.from(url.queryParameters)
      ..remove('prettyPrint');
    final key = query.remove('key');
    final baseUrl = Uri(
      scheme: url.scheme,
      host: url.host,
      path: url.path,
      queryParameters: query.isEmpty ? null : query,
    ).toString();

    // Top-level payload keys besides context (e.g. TV's thirdParty sits in
    // context already; anything else can't be expressed and is dropped).
    return YoutubeClientDefinition(
      name: name,
      clientName: clientName,
      clientVersion: clientVersion,
      userAgent: userAgent,
      osName: osName,
      osVersion: osVersion,
      deviceMake: deviceMake,
      deviceModel: deviceModel,
      platform: platform,
      apiKey: key,
      headers: {
        for (final e in client.headers.entries) e.key: e.value.toString(),
      },
      clientExtra: c,
      contextExtra: context,
      apiUrl: baseUrl == defaultApiUrl ? null : baseUrl,
      notes: notes,
    );
  }

  static Map<String, dynamic> _deepCopy(Map<String, dynamic> m) =>
      jsonDecode(jsonEncode(m)) as Map<String, dynamic>;
}
