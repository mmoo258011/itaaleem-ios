import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:itaaleem/core/storage/secure_storage_service.dart';
import 'package:itaaleem/core/utils/youtube_remote_config.dart';
import 'package:itaaleem/core/utils/youtube_stream_resolver.dart';
import 'package:itaaleem/core/utils/youtube_utils.dart';
import 'package:itaaleem/features/courses/presentation/widgets/players/playback_failure.dart'
    show isDeviceOffline;
import 'package:itaaleem/features/settings/data/youtube_client_reporter.dart';
import 'package:itaaleem/features/settings/data/youtube_config_store.dart';
import 'package:itaaleem/features/subjects/data/datasources/subjects_remote_data_source.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// While YouTube downloads are switched off (`youtube_offline_enabled =
/// false`), checks every `youtube_probe_interval_minutes` whether a client
/// works again: resolves one lecture's streams — exactly the step before a
/// download, with the same mode and quality, and nothing is downloaded —
/// client by client until the first success, and reports each attempt.
///
/// Foreground only ([start] / [stop]). Never throws.
class YoutubeProbe {
  YoutubeProbe({
    required YoutubeClientReporter reporter,
    required YoutubeRemoteConfig Function() currentConfig,
    required Future<YoutubeRemoteConfig> Function() refreshConfig,
    required Future<bool> Function() canReport,
    Future<String?> Function()? findVideoId,
    YoutubeManifestFetcher? fetchManifest,
    DateTime Function()? now,
  }) : _reporter = reporter,
       _currentConfig = currentConfig,
       _refreshConfig = refreshConfig,
       _canReport = canReport,
       _findVideoId = findVideoId ?? YoutubeProbeVideo.find,
       _fetchManifest = fetchManifest,
       _now = now ?? DateTime.now {
    _reporter.onProbeRejected = _block;
  }

  /// Device-level (one probe per interval per device): survives a logout.
  static const stateKey = 'youtube_probe_v1';
  static const _tickEvery = Duration(minutes: 1);

  final YoutubeClientReporter _reporter;
  final YoutubeRemoteConfig Function() _currentConfig;
  final Future<YoutubeRemoteConfig> Function() _refreshConfig;
  final Future<bool> Function() _canReport;
  final Future<String?> Function() _findVideoId;
  final YoutubeManifestFetcher? _fetchManifest;
  final DateTime Function() _now;

  Timer? _timer;
  bool _running = false;

  /// Bumped by [stop], so an attempt the app was backgrounded in the middle
  /// of (the OS may have cut its connection) is never reported.
  int _session = 0;

  DateTime? _lastRun;

  /// The server answered 422 to probes of this config version: no more
  /// until the version changes.
  int? _blockedVersion;
  bool _stateLoaded = false;

  void start() => _timer ??= Timer.periodic(_tickEvery, (_) => tick());

  void stop() {
    _timer?.cancel();
    _timer = null;
    _session++;
  }

  Future<void> tick() async {
    if (_timer == null || _running) return;
    if (_currentConfig().offlineEnabled) return;
    _running = true;
    try {
      await _run(_session);
    } catch (e) {
      if (kDebugMode) debugPrint('[YoutubeProbe] failed: $e');
    } finally {
      _running = false;
    }
  }

  Future<void> _run(int session) async {
    await _loadState();
    if (!_isDue(_currentConfig().probeInterval)) return;
    if (!await _canReport()) return;
    final videoId = await _findVideoId();
    if (videoId == null) return;

    final config = await _refreshConfig();
    if (session != _session || config.offlineEnabled) return;
    _lastRun = _now();
    await _saveState();
    if (_blockedVersion == config.version) return;

    void report(YoutubeClientReport r) {
      if (session == _session) _reporter.record(r);
    }

    void onClientFailed(String client, String errorCode) => report(
      YoutubeClientReport.failure(
        client: client,
        action: YoutubeReportAction.probe,
        configVersion: config.version,
        errorCode: errorCode,
      ),
    );
    void log(String m) {
      if (kDebugMode) debugPrint('[YoutubeProbe] $m');
    }

    try {
      final streams = await YoutubeStreamResolver.resolve(
        videoId,
        config,
        log: log,
        onClientFailed: onClientFailed,
        keepGoing: () => session == _session,
        fetchManifest: _fetchManifest,
      );
      report(
        YoutubeClientReport.success(
          client: streams.clientName,
          action: YoutubeReportAction.probe,
          configVersion: config.version,
        ),
      );
    } on NoYoutubeStreamsException {
      // Every client failed — each one is already reported.
    }
  }

  bool _isDue(Duration interval) {
    final last = _lastRun;
    if (last == null) return true;
    final now = _now();
    // In the future = the device clock was moved back.
    return last.isAfter(now) || now.difference(last) >= interval;
  }

  void _block(int configVersion) {
    _blockedVersion = configVersion;
    unawaited(_saveState());
  }

  Future<void> _loadState() async {
    if (_stateLoaded) return;
    _stateLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final json = jsonDecode(prefs.getString(stateKey) ?? '{}') as Map;
      final last = json['last_run'] as int?;
      if (last != null) {
        _lastRun ??= DateTime.fromMillisecondsSinceEpoch(last);
      }
      _blockedVersion ??= json['blocked_version'] as int?;
    } catch (_) {}
  }

  Future<void> _saveState() async {
    await _loadState();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        stateKey,
        jsonEncode({
          'last_run': _lastRun?.millisecondsSinceEpoch,
          'blocked_version': _blockedVersion,
        }),
      );
    } catch (_) {}
  }
}

/// The lecture to probe with: the last YouTube one the student opened, else
/// any from the cached subjects. Both belong to the account and go with it
/// on logout.
class YoutubeProbeVideo {
  const YoutubeProbeVideo._();

  static const _lastOpenedKey = 'youtube_last_video_id';

  static Future<void> rememberOpened(String rawIdOrUrl) async {
    final id = extractYouTubeId(rawIdOrUrl);
    if (id == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_lastOpenedKey, id);
    } catch (_) {}
  }

  static Future<String?> find() async {
    final prefs = await SharedPreferences.getInstance();
    final opened = prefs.getString(_lastOpenedKey);
    if (opened != null) return opened;
    for (final cached in await SubjectsCache.loadAll()) {
      final id = _firstIn(cached);
      if (id != null) return id;
    }
    return null;
  }

  static String? _firstIn(Object? json) {
    if (json is String) {
      return isYouTubeUrl(json) ? extractYouTubeId(json) : null;
    }
    final Iterable<Object?> children = switch (json) {
      final Map<Object?, Object?> m => m.values,
      final List<Object?> l => l,
      _ => const [],
    };
    for (final child in children) {
      final id = _firstIn(child);
      if (id != null) return id;
    }
    return null;
  }
}

/// Kept alive by `App`: runs the probe only while the app is on screen.
final youtubeProbeLifecycleProvider = Provider<void>((ref) {
  final store = YoutubeConfigStore.instance;
  final storage = ref.read(secureStorageServiceProvider);
  final probe = YoutubeProbe(
    reporter: YoutubeClientReporter.instance,
    currentConfig: () => store.current,
    refreshConfig: store.refresh,
    canReport: () async =>
        (await storage.readAuthToken())?.isNotEmpty == true &&
        !await isDeviceOffline(),
  );
  // iOS can launch the app in the background (a silent push).
  final state = WidgetsBinding.instance.lifecycleState;
  if (state == null || state == AppLifecycleState.resumed) probe.start();
  final listener = AppLifecycleListener(
    onResume: probe.start,
    onHide: probe.stop,
  );
  ref.onDispose(() {
    listener.dispose();
    probe.stop();
  });
});
