import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:itaaleem/core/device/device_identity_service.dart'
    show appVersionParts;
import 'package:itaaleem/core/network/api_endpoints.dart';
import 'package:itaaleem/core/storage/secure_storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum YoutubeReportAction { download, play, probe }

/// One attempt with one YouTube client.
class YoutubeClientReport {
  const YoutubeClientReport.success({
    required this.client,
    required this.action,
    required this.configVersion,
  }) : ok = true,
       errorCode = null;

  const YoutubeClientReport.failure({
    required this.client,
    required this.action,
    required this.configVersion,
    required String this.errorCode,
  }) : ok = false;

  final String client;
  final YoutubeReportAction action;
  final bool ok;
  final String? errorCode;
  final int configVersion;

  /// The whole request body — nothing beyond the contract's six fields.
  Map<String, Object?> toJson(String appVersion) => {
    'client': client,
    'action': action.name,
    'ok': ok,
    'error_code': _clip(errorCode, 60),
    'app_version': _clip(appVersion, 40),
    'config_version': configVersion,
  };

  static String? _clip(String? s, int max) => s == null || s.isEmpty
      ? null
      : s.length > max
      ? s.substring(0, max)
      : s;
}

/// Sends [YoutubeClientReport]s to `POST /youtube/client-report` in the
/// background: [record] only queues (it's synchronous and never throws), and
/// the queue is sent one report after the other every [flushInterval].
///
/// Best effort by design: a report is sent at most once, whatever the
/// answer. Its own bare [Dio] keeps it away from the app client's
/// interceptors, which retry a 429 and log the student out on a 401.
class YoutubeClientReporter {
  YoutubeClientReporter({
    Dio? dio,
    Future<String?> Function()? readToken,
    Future<String> Function()? appVersion,
    DateTime Function()? now,
  }) : _dio = dio ?? _bareDio(),
       _readToken = readToken ?? SecureStorageService().readAuthToken,
       _appVersion =
           appVersion ?? (() async => (await appVersionParts()).version),
       _now = now ?? DateTime.now;

  static final instance = YoutubeClientReporter();

  static const maxQueue = 50;

  /// Below the server's 30/hour per device, so it never has to answer 429.
  static const maxPerHour = 25;
  static const flushInterval = Duration(minutes: 1);

  /// Device-level (the limits are per device): survives a logout.
  static const stateKey = 'youtube_client_reports_v1';

  static const _window = Duration(hours: 1);
  static const _maxBlock = Duration(hours: 24);

  final Dio _dio;
  final Future<String?> Function() _readToken;
  final Future<String> Function() _appVersion;
  final DateTime Function() _now;

  final Queue<YoutubeClientReport> _queue = Queue();
  List<DateTime> _sentAt = [];
  DateTime? _blockedUntil;
  bool _stateLoaded = false;
  bool _sending = false;
  Timer? _timer;

  /// The server refused a probe report (422) sent for this config version.
  void Function(int configVersion)? onProbeRejected;

  @visibleForTesting
  List<YoutubeClientReport> get pending => List.unmodifiable(_queue);

  static Dio _bareDio() => Dio(
    BaseOptions(
      baseUrl: ApiEndpoints.baseUrl,
      connectTimeout: const Duration(seconds: 10),
      sendTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      headers: const {'Accept': 'application/json'},
    ),
  );

  void record(YoutubeClientReport report) {
    while (_queue.length >= maxQueue) {
      _queue.removeFirst();
    }
    _queue.add(report);
    _schedule();
  }

  void _schedule() {
    if (_queue.isEmpty || _sending) return;
    _timer ??= Timer(flushInterval, () {
      _timer = null;
      unawaited(flush());
    });
  }

  /// Sends what the limits allow. Never throws.
  Future<void> flush() async {
    if (_sending || _queue.isEmpty) return;
    _sending = true;
    try {
      await _loadState();
      while (_queue.isNotEmpty && _maySend()) {
        final token = await _readToken();
        if (token == null || token.isEmpty) {
          // No student session (logged out / demo / guardian).
          _queue.clear();
          break;
        }
        if (_queue.isEmpty) break;
        final report = _queue.removeFirst();
        _sentAt.add(_now());
        await _saveState();
        if (!await _send(report, token)) break;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[YoutubeReports] flush failed: $e');
    } finally {
      _sending = false;
      _schedule();
    }
  }

  bool _maySend() {
    final now = _now();
    final blocked = _blockedUntil;
    if (blocked != null) {
      // Further away than any block we set = the device clock was changed.
      if (blocked.isAfter(now) && blocked.difference(now) <= _maxBlock) {
        return false;
      }
      _blockedUntil = null;
    }
    _sentAt.removeWhere((t) => t.isAfter(now) || now.difference(t) >= _window);
    return _sentAt.length < maxPerHour;
  }

  /// `false` = stop this round. [report] itself is gone either way.
  Future<bool> _send(YoutubeClientReport report, String token) async {
    final Response<Object?> response;
    try {
      response = await _dio.post<Object?>(
        ApiEndpoints.youtubeClientReport,
        data: report.toJson(await _appVersion()),
        options: Options(
          contentType: Headers.jsonContentType,
          headers: {'Authorization': 'Bearer $token'},
          validateStatus: (_) => true,
        ),
      );
    } on DioException {
      return false; // No network: leave the rest for the next round.
    }
    switch (response.statusCode) {
      case 401:
        _queue.clear();
        return false;
      case 422 when report.action == YoutubeReportAction.probe:
        _queue.removeWhere(
          (r) =>
              r.action == YoutubeReportAction.probe &&
              r.configVersion == report.configVersion,
        );
        onProbeRejected?.call(report.configVersion);
      case 429:
        _blockedUntil = _now().add(
          _retryAfter(response.headers.value('retry-after')),
        );
        await _saveState();
        return false;
    }
    return true;
  }

  /// Seconds or an HTTP date; a whole [_window] when absent or unreadable.
  Duration _retryAfter(String? header) {
    final value = header?.trim() ?? '';
    Duration? wait;
    final seconds = int.tryParse(value);
    if (seconds != null) {
      wait = Duration(seconds: seconds);
    } else if (value.isNotEmpty) {
      try {
        wait = HttpDate.parse(value).difference(_now());
      } catch (_) {}
    }
    if (wait == null || wait.isNegative) return _window;
    return wait > _maxBlock ? _maxBlock : wait;
  }

  Future<void> _loadState() async {
    if (_stateLoaded) return;
    _stateLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final json = jsonDecode(prefs.getString(stateKey) ?? '{}') as Map;
      _sentAt = [
        for (final ms in json['sent'] as List? ?? const [])
          DateTime.fromMillisecondsSinceEpoch(ms as int),
      ];
      final blocked = json['blocked_until'] as int?;
      if (blocked != null) {
        _blockedUntil = DateTime.fromMillisecondsSinceEpoch(blocked);
      }
    } catch (_) {}
  }

  Future<void> _saveState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        stateKey,
        jsonEncode({
          'sent': [for (final t in _sentAt) t.millisecondsSinceEpoch],
          'blocked_until': _blockedUntil?.millisecondsSinceEpoch,
        }),
      );
    } catch (_) {}
  }

  @visibleForTesting
  void dispose() {
    _timer?.cancel();
    _timer = null;
    _queue.clear();
  }
}
