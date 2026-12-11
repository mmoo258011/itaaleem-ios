import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:itaaleem/core/network/api_endpoints.dart';
import 'package:itaaleem/core/utils/youtube_remote_config.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The app's current [YoutubeRemoteConfig] (`youtube` in
/// `GET /public/settings`), with a local cache of the last valid one so it
/// also applies offline.
///
/// - [load] at startup: the cached config (or the defaults).
/// - [applyResponse]: every `/public/settings` body the app fetches
///   (`SettingsRemoteDataSource`, on app open) goes through here.
/// - [refresh] / [refreshIfStale]: an own, token-less fetch — before a
///   download starts (so the kill switch applies right away) and when a
///   YouTube player opens (the "periodic reload").
///
/// Never throws: any failure keeps the current config.
class YoutubeConfigStore {
  YoutubeConfigStore._();

  static final instance = YoutubeConfigStore._();

  static const cacheKey = 'youtube_remote_config_v1';
  static const staleAfter = Duration(minutes: 10);

  YoutubeRemoteConfig _current = YoutubeRemoteConfig.defaults;
  DateTime? _fetchedAt;
  Future<void>? _loading;
  Future<void>? _refreshing;

  /// Synchronous read — defaults until [load] finished or a fetch arrived.
  YoutubeRemoteConfig get current => _current;

  @visibleForTesting
  Dio? dioOverride;

  @visibleForTesting
  void resetForTest() {
    _current = YoutubeRemoteConfig.defaults;
    _fetchedAt = null;
    _loading = null;
    _refreshing = null;
    dioOverride = null;
  }

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(cacheKey);
      if (raw == null || _fetchedAt != null) return;
      final json = jsonDecode(raw);
      if (json is Map<String, dynamic>) {
        _current = YoutubeRemoteConfig.fromJson(json);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[YoutubeConfig] cache unreadable: $e');
    }
  }

  /// A whole `/public/settings` response body. `youtube` is read from the
  /// top level (beside `settings`/`rate_app`) or under `data`;
  /// `settings.youtube_clients` is the pre-contract fallback for the client
  /// order. A body with no `youtube` at all (older server) means defaults,
  /// and the cache is dropped.
  Future<void> applyResponse(Object? body) async {
    if (body is! Map) return;
    final data = body['data'] is Map ? body['data'] as Map : body;
    final youtube = body['youtube'] ?? data['youtube'];
    final settings = data['settings'] is Map ? data['settings'] as Map : data;
    final config = YoutubeRemoteConfig.fromJson(
      youtube is Map ? Map<String, dynamic>.from(youtube) : null,
      legacyClients: settings['youtube_clients'],
    );
    _current = config;
    _fetchedAt = DateTime.now();
    if (kDebugMode) {
      debugPrint(
        '[YoutubeConfig] v${config.version} clients=${config.clients} '
        'defs=${config.definitions.map((d) => d.name).toList()} '
        'max=${config.maxQuality} mode=${config.downloadMode.wire} '
        'offline=${config.offlineEnabled} players=${config.playerOrder}',
      );
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      if (youtube is Map || settings['youtube_clients'] != null) {
        await prefs.setString(cacheKey, jsonEncode(config.toJson()));
      } else {
        await prefs.remove(cacheKey);
      }
    } catch (_) {}
  }

  /// Fetches `/public/settings` now (≤ [timeout]); on failure the current
  /// (cached) config stays.
  Future<YoutubeRemoteConfig> refresh({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    await load();
    try {
      await (_refreshing ??= _fetch(timeout).whenComplete(() {
        _refreshing = null;
      }));
    } catch (e) {
      if (kDebugMode) debugPrint('[YoutubeConfig] refresh failed: $e');
    }
    return _current;
  }

  Future<YoutubeRemoteConfig> refreshIfStale() async {
    await load();
    final at = _fetchedAt;
    if (at == null || DateTime.now().difference(at) > staleAfter) {
      return refresh();
    }
    return _current;
  }

  Future<void> _fetch(Duration timeout) async {
    final dio =
        dioOverride ??
        Dio(
          BaseOptions(
            baseUrl: ApiEndpoints.baseUrl,
            connectTimeout: timeout,
            receiveTimeout: timeout,
            headers: const {'Accept': 'application/json'},
          ),
        );
    try {
      final response = await dio
          .get<Object?>(ApiEndpoints.publicSettings)
          .timeout(timeout);
      await applyResponse(response.data);
    } finally {
      if (dioOverride == null) dio.close();
    }
  }
}
