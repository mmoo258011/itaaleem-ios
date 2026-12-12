import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:itaaleem/core/network/api_endpoints.dart';
import 'package:itaaleem/core/utils/youtube_error_code.dart';
import 'package:itaaleem/core/utils/youtube_remote_config.dart';
import 'package:itaaleem/core/utils/youtube_stream_resolver.dart';
import 'package:itaaleem/core/utils/youtube_utils.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' as yt_explode;
import 'package:itaaleem/features/auth/presentation/providers/auth_controller.dart';
import 'package:itaaleem/features/settings/data/youtube_client_reporter.dart';
import 'package:itaaleem/features/settings/data/youtube_config_store.dart';
import 'package:itaaleem/features/video/data/offline/encryption_manager.dart';
import 'package:itaaleem/core/storage/backup_exclusion.dart';
import 'package:itaaleem/features/video/data/offline/offline_database.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// One instantaneous speed sample, for the "المحمّلات" screen's live
/// "X MB/s" readout — everything else the UI needs (status, percentage,
/// bytes downloaded so far) is read straight off the reactive
/// `OfflineVideos` row via `OfflineDatabase.watchByLessonId`/`watchAll`.
typedef DownloadSpeedSample = ({int lessonId, double bytesPerSecond});

class InsufficientStorageException implements Exception {
  const InsufficientStorageException();

  @override
  String toString() => 'لا توجد مساحة كافية على الجهاز';
}

class DemoModeDownloadException implements Exception {
  const DemoModeDownloadException();

  @override
  String toString() => 'التحميل غير متاح في وضع العرض التجريبي';
}

/// Downloads a lecture's video for offline playback: resolves the lesson's
/// own `video_url` into a downloadable file URL (a YouTube link → its
/// progressive muxed stream via `youtube_explode_dart`, or — when YouTube
/// offers none — its video-only + audio-only streams as two files, see
/// [_downloadAdaptive]; any other URL is used as is — no `download-token`
/// endpoint involved), streams the bytes with
/// Dio, and encrypts them (AES-256-CTR, see [EncryptionManager]) in fixed-
/// size chunks on the way to disk — the plain video is never written
/// unencrypted anywhere.
///
/// Only one active transfer per lesson at a time; [pauseDownload] and
/// [cancelDownload] both cancel that transfer, distinguished only by
/// whether the lesson id is in [_pausing] at the moment the cancellation is
/// observed (so the right status/byte-offset gets persisted). A paused
/// download's `OfflineVideos.encryptedSize` is kept exactly equal to
/// however many *whole* chunks have been flushed to disk — the byte offset
/// [resumeDownload] later requests via `Range: bytes={offset}-` — which
/// only works because CTR-mode ciphertext is always exactly the same
/// length as the plaintext it came from, so that offset means the same
/// thing on both sides of the encryption.
class OfflineDownloadManager {
  OfflineDownloadManager({
    required EncryptionManager encryption,
    required OfflineDatabase db,
    required bool Function() isDemo,
    Future<YoutubeRemoteConfig> Function()? youtubeConfig,
    void Function(YoutubeClientReport report)? reportYoutubeClient,
    YoutubeManifestFetcher? fetchManifest,
  }) : _encryption = encryption,
       _db = db,
       _isDemo = isDemo,
       _reportYoutubeClient = reportYoutubeClient,
       _fetchManifest = fetchManifest,
       _youtubeConfig =
           youtubeConfig ?? (() async => YoutubeRemoteConfig.defaults);

  final EncryptionManager _encryption;
  final OfflineDatabase _db;
  final bool Function() _isDemo;

  /// `youtube` from /public/settings (clients, quality, mode, kill switch).
  final Future<YoutubeRemoteConfig> Function() _youtubeConfig;

  /// Gets one report per client tried — see [_YoutubeAttempt].
  final void Function(YoutubeClientReport report)? _reportYoutubeClient;

  /// Tests only; `null` = the real one.
  final YoutubeManifestFetcher? _fetchManifest;

  /// The admin's message when YouTube downloads are switched off
  /// (`youtube_offline_enabled = false`) and [sourceUrl] is a YouTube link;
  /// `null` when the download may start. Already-downloaded lessons keep
  /// playing either way.
  Future<String?> youtubeDownloadBlockedMessage(String sourceUrl) async {
    if (!isYouTubeUrl(sourceUrl)) return null;
    final config = await _youtubeConfig();
    return config.offlineEnabled ? null : config.offlineDisabledMessage;
  }

  Future<void> _ensureYoutubeAllowed(String sourceUrl) async {
    final message = await youtubeDownloadBlockedMessage(sourceUrl);
    if (message != null) throw YoutubeDownloadsDisabledException(message);
  }

  /// A separate, interceptor-free client for the raw video bytes — the
  /// download URL is often a different (CDN) host than the API, and it
  /// must never receive our API's bearer token; whatever auth it needs
  /// comes back as explicit `headers` on the download-token response.
  final Dio _streamDio = Dio();

  final Map<int, CancelToken> _activeCancelTokens = {};
  final Set<int> _pausing = {};

  final _speedController = StreamController<DownloadSpeedSample>.broadcast();
  Stream<DownloadSpeedSample> get downloadSpeedStream =>
      _speedController.stream;

  void dispose() {
    for (final token in _activeCancelTokens.values) {
      token.cancel('disposed');
    }
    _speedController.close();
  }

  Future<void> startDownload(
    int lessonId, {
    required String sourceUrl,
    String quality = '720p',
    String subjectName = '',
    String lessonTitle = '',
  }) async {
    if (_isDemo()) throw const DemoModeDownloadException();
    if (_activeCancelTokens.containsKey(lessonId)) return;
    await _ensureYoutubeAllowed(sourceUrl);

    final cancelToken = CancelToken();
    _activeCancelTokens[lessonId] = cancelToken;

    try {
      final path = await _filePathFor(lessonId);
      final iv = _encryption.generateIv();

      await _db.upsert(
        OfflineVideosCompanion.insert(
          lessonId: lessonId,
          subjectName: Value(subjectName),
          lessonTitle: Value(lessonTitle),
          sourceUrl: Value(sourceUrl),
          quality: Value(quality),
          localPath: Value(path),
          encryptionIv: Value(iv),
          downloadStatus: const Value('downloading'),
          downloadProgress: const Value(0),
          encryptedSize: const Value(0),
          lastError: const Value(null),
        ),
      );

      await _downloadFrom(
        lessonId: lessonId,
        sourceUrl: sourceUrl,
        iv: iv,
        path: path,
        resumeFromBytes: 0,
        cancelToken: cancelToken,
      );
    } catch (e, stackTrace) {
      if (e is DioException && CancelToken.isCancel(e)) return;
      if (kDebugMode) {
        debugPrint(
          '[OfflineDownloadManager] startDownload($lessonId) failed: ${_describe(e)}\n$stackTrace',
        );
      }
      await _db.updateByLessonId(
        lessonId,
        (base) => base.copyWith(
          downloadStatus: const Value('failed'),
          lastError: Value(_friendlyError(e)),
        ),
      );
    } finally {
      _activeCancelTokens.remove(lessonId);
      _pausing.remove(lessonId);
    }
  }

  /// The lesson is already downloaded: its row is `completed` and the
  /// encrypted file is on disk with the size recorded. A missing or short
  /// file means it has to be downloaded again.
  Future<bool> isFullyDownloaded(int lessonId) async {
    final row = await _db.getByLessonId(lessonId);
    if (row == null || row.downloadStatus != 'completed') return false;
    final file = File(row.localPath);
    if (!await file.exists()) return false;
    // An adaptive YouTube download records video + audio in encryptedSize.
    final audio = File(audioPathFor(row.localPath));
    final onDisk =
        await file.length() +
        (await audio.exists() ? await audio.length() : 0);
    return row.encryptedSize > 0 && onDisk >= row.encryptedSize;
  }

  Future<void> resumeDownload(int lessonId) async {
    if (_isDemo()) throw const DemoModeDownloadException();
    if (_activeCancelTokens.containsKey(lessonId)) return;
    final row = await _db.getByLessonId(lessonId);
    if (row == null || row.downloadStatus != 'paused') return;
    await _ensureYoutubeAllowed(row.sourceUrl);

    final cancelToken = CancelToken();
    _activeCancelTokens[lessonId] = cancelToken;

    try {
      await _db.updateByLessonId(
        lessonId,
        (base) => base.copyWith(downloadStatus: const Value('downloading')),
      );
      await _downloadFrom(
        lessonId: lessonId,
        sourceUrl: row.sourceUrl,
        iv: row.encryptionIv,
        path: row.localPath,
        resumeFromBytes: row.encryptedSize,
        cancelToken: cancelToken,
      );
    } catch (e, stackTrace) {
      if (e is DioException && CancelToken.isCancel(e)) return;
      if (kDebugMode) {
        debugPrint(
          '[OfflineDownloadManager] resumeDownload($lessonId) failed: ${_describe(e)}\n$stackTrace',
        );
      }
      await _db.updateByLessonId(
        lessonId,
        (base) => base.copyWith(
          downloadStatus: const Value('failed'),
          lastError: Value(_friendlyError(e)),
        ),
      );
    } finally {
      _activeCancelTokens.remove(lessonId);
      _pausing.remove(lessonId);
    }
  }

  void pauseDownload(int lessonId) {
    final token = _activeCancelTokens[lessonId];
    if (token == null) return;
    _pausing.add(lessonId);
    token.cancel('paused');
  }

  Future<void> cancelDownload(int lessonId) async {
    final token = _activeCancelTokens[lessonId];
    if (token != null) {
      _pausing.remove(lessonId);
      token.cancel('cancelled');
      return; // The rest is handled where the cancellation is observed.
    }
    // Nothing in flight (already paused/failed) — clean up right away.
    await _deleteFile(lessonId);
    await _db.updateByLessonId(
      lessonId,
      (base) => base.copyWith(
        downloadStatus: const Value('cancelled'),
        downloadProgress: const Value(0),
      ),
    );
  }

  Future<void> deleteDownload(int lessonId) async {
    final token = _activeCancelTokens[lessonId];
    token?.cancel('deleted');
    await _deleteFile(lessonId);
    await _db.deleteByLessonId(lessonId);
  }

  /// Logout: cancels every download, deletes every encrypted file and row,
  /// and the AES key itself — nothing of the previous account survives.
  Future<void> deleteAllForLogout() async {
    for (final token in _activeCancelTokens.values) {
      token.cancel('logout');
    }
    _activeCancelTokens.clear();
    _pausing.clear();
    try {
      final dir = await _offlineDir();
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
    for (final row in await _db.getAll()) {
      final path = row.localPath;
      if (path.isNotEmpty) {
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
      await _db.deleteByLessonId(row.lessonId);
    }
    await _encryption.deleteKey();
  }

  Future<void> retryDownload(int lessonId) async {
    if (_isDemo()) throw const DemoModeDownloadException();
    final row = await _db.getByLessonId(lessonId);
    if (row == null) return;
    // Before deleting anything: with YouTube downloads switched off the
    // retry must not throw away the partial file and then refuse.
    await _ensureYoutubeAllowed(row.sourceUrl);
    await _deleteFile(lessonId);
    await startDownload(
      lessonId,
      sourceUrl: row.sourceUrl,
      quality: row.quality,
      subjectName: row.subjectName,
      lessonTitle: row.lessonTitle,
    );
  }

  Future<List<OfflineVideo>> getDownloadedLessons() async {
    final all = await _db.getAll();
    return all.where((v) => v.downloadStatus == 'completed').toList();
  }

  Future<String?> getDownloadStatus(int lessonId) async {
    final row = await _db.getByLessonId(lessonId);
    return row?.downloadStatus;
  }

  Future<int> getStorageUsed() => _db.totalEncryptedSize();

  /// Best-effort free-space check: reserves [requiredBytes] via
  /// `RandomAccessFile.truncate` on a throwaway file in the same directory
  /// downloads are written to, which fails synchronously on most
  /// filesystems if there truly isn't room — there's no disk-free-space
  /// plugin in this project to ask more directly. With no [requiredBytes]
  /// given, checks a conservative flat 200 MB.
  Future<bool> checkStorage([int? requiredBytes]) async {
    try {
      final dir = await _offlineDir();
      final probe = File(p.join(dir.path, '.storage_probe'));
      final raf = await probe.open(mode: FileMode.write);
      await raf.truncate(requiredBytes ?? 200 * 1024 * 1024);
      await raf.close();
      await probe.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  // --- Internals ----------------------------------------------------------

  Future<void> _downloadFrom({
    required int lessonId,
    required String sourceUrl,
    required String iv,
    required String path,
    required int resumeFromBytes,
    required CancelToken cancelToken,
  }) async {
    if (sourceUrl.isEmpty) throw const _NoVideoSourceException();
    final resolved = isYouTubeUrl(sourceUrl)
        ? await _resolveYoutube(
            sourceUrl,
            lessonId,
            resuming: resumeFromBytes > 0,
          )
        : null;
    final youtube = resolved?.streams;
    final attempt = resolved?.attempt;
    final audioPath = audioPathFor(path);

    if (youtube != null && youtube.muxed == null) {
      return _downloadAdaptive(
        lessonId: lessonId,
        video: youtube.video!,
        audio: youtube.audio!,
        attempt: attempt!,
        iv: iv,
        path: path,
        audioPath: audioPath,
        resumeFromBytes: resumeFromBytes,
        cancelToken: cancelToken,
      );
    }

    // Single-file download (muxed YouTube stream or a direct URL). A
    // leftover audio file means the partial bytes came from an adaptive
    // download — they can't be continued as a single file.
    final audioFile = File(audioPath);
    if (await audioFile.exists()) {
      await audioFile.delete();
      resumeFromBytes = 0;
    }

    final muxed = youtube?.muxed;
    final source = muxed != null
        ? _ByteSource(
            stream: _youtubeChunks(
              muxed,
              resumeFromBytes,
              cancelToken,
              attempt!,
            ),
            total: muxed.size.totalBytes,
            honoredRange: true,
          )
        : await _openDirect(
            ApiEndpoints.mediaUrl(sourceUrl) ?? sourceUrl,
            resumeFromBytes,
            cancelToken,
          );

    if (resumeFromBytes > 0 && !source.honoredRange) {
      // The server ignored our Range request — restarting in place would
      // silently corrupt the file (full content appended after what's
      // already there), so start clean instead.
      if (kDebugMode) {
        debugPrint(
          '[OfflineDownloadManager] lesson $lessonId: server ignored Range '
          '— restarting from scratch',
        );
      }
      return _downloadFrom(
        lessonId: lessonId,
        sourceUrl: sourceUrl,
        iv: iv,
        path: path,
        resumeFromBytes: 0,
        cancelToken: cancelToken,
      );
    }

    final total = source.total;
    if (resumeFromBytes == 0 && total != null && !await checkStorage(total)) {
      throw const InsufficientStorageException();
    }

    final done = await _writePart(
      lessonId: lessonId,
      stream: source.stream,
      path: path,
      iv: iv,
      chunkBase: 0,
      partOffset: resumeFromBytes,
      doneBefore: 0,
      grandTotal: total,
    );
    if (done) await _markCompleted(lessonId, await File(path).length());
  }

  /// YouTube with no muxed stream (every client since Dec 2026): the
  /// video-only stream goes to [path] — the same file a muxed download
  /// would use, so `LocalRangeServer`'s video URL is unchanged — and the
  /// audio-only stream to [audioPath], played as an external audio track.
  ///
  /// Both are one logical download for progress/pause/resume:
  /// `encryptedSize` = video bytes flushed, then video size + audio bytes
  /// flushed. The audio file is created (empty) up front, so its presence
  /// tells a paused adaptive download apart from a paused single-file one.
  Future<void> _downloadAdaptive({
    required int lessonId,
    required yt_explode.VideoOnlyStreamInfo video,
    required yt_explode.AudioOnlyStreamInfo audio,
    required _YoutubeAttempt attempt,
    required String iv,
    required String path,
    required String audioPath,
    required int resumeFromBytes,
    required CancelToken cancelToken,
  }) async {
    final videoTotal = video.size.totalBytes;
    final grandTotal = videoTotal + audio.size.totalBytes;
    final videoFile = File(path);
    final audioFile = File(audioPath);

    var resume = resumeFromBytes;
    if (resume > 0 && !await audioFile.exists()) resume = 0;
    if (resume > 0 &&
        resume >= videoTotal &&
        (!await videoFile.exists() || await videoFile.length() != videoTotal)) {
      resume = 0; // Different stream than the paused one — start over.
    }
    if (resume == 0) {
      if (!await checkStorage(grandTotal)) {
        throw const InsufficientStorageException();
      }
      if (await videoFile.exists()) await videoFile.delete();
      if (await audioFile.exists()) await audioFile.delete();
      await audioFile.create(recursive: true);
    }

    if (resume < videoTotal) {
      final done = await _writePart(
        lessonId: lessonId,
        stream: _youtubeChunks(video, resume, cancelToken, attempt),
        path: path,
        iv: iv,
        chunkBase: 0,
        partOffset: resume,
        doneBefore: 0,
        grandTotal: grandTotal,
      );
      if (!done) return;
      resume = videoTotal;
    }

    final audioOffset = resume - videoTotal;
    final done = await _writePart(
      lessonId: lessonId,
      stream: _youtubeChunks(audio, audioOffset, cancelToken, attempt),
      path: audioPath,
      iv: iv,
      chunkBase: audioChunkBase,
      partOffset: audioOffset,
      doneBefore: videoTotal,
      grandTotal: grandTotal,
    );
    if (!done) return;
    await _markCompleted(
      lessonId,
      await videoFile.length() + await audioFile.length(),
    );
  }

  /// The audio file of an adaptive download, beside the video file.
  static String audioPathFor(String videoPath) => '$videoPath.audio';

  /// Audio chunks are encrypted with the same key and base IV as the video,
  /// but from 2^32 chunks further along the CTR counter — so the two files
  /// never share keystream, and no extra IV has to be stored.
  static const int audioChunkBase = 1 << 32;

  Future<void> _markCompleted(int lessonId, int finalSize) =>
      _db.updateByLessonId(
        lessonId,
        (base) => base.copyWith(
          downloadStatus: const Value('completed'),
          downloadProgress: const Value(1),
          downloadedAt: Value(DateTime.now()),
          encryptedSize: Value(finalSize),
          lastError: const Value(null),
        ),
      );

  /// Encrypts [stream] into [path] (appending when [partOffset] > 0),
  /// starting at chunk `chunkBase + partOffset / chunkSize`. Progress is
  /// persisted as `doneBefore + flushed` of [grandTotal]. Returns `true`
  /// when the stream completed, `false` when it was paused/cancelled (state
  /// already persisted).
  Future<bool> _writePart({
    required int lessonId,
    required Stream<List<int>> stream,
    required String path,
    required String iv,
    required int chunkBase,
    required int partOffset,
    required int doneBefore,
    required int? grandTotal,
  }) async {
    final file = File(path);
    if (partOffset == 0 && await file.exists()) await file.delete();
    final raf = await file.open(
      mode: partOffset > 0 ? FileMode.append : FileMode.write,
    );

    var chunkIndex = partOffset ~/ EncryptionManager.chunkSize;
    int flushed() => doneBefore + chunkIndex * EncryptionManager.chunkSize;
    double progressOf(int bytes) => grandTotal != null && grandTotal > 0
        ? (bytes / grandTotal).clamp(0.0, 1.0)
        : 0.0;
    final buffer = BytesBuilder(copy: false);
    var lastSample = DateTime.now();
    var bytesSinceLastSample = 0;

    try {
      await for (final data in stream) {
        buffer.add(data);
        bytesSinceLastSample += data.length;

        while (buffer.length >= EncryptionManager.chunkSize) {
          final pending = buffer.takeBytes();
          final chunkBytes = Uint8List.sublistView(
            pending,
            0,
            EncryptionManager.chunkSize,
          );
          final iv2 = _encryption
              .chunkIvFor(iv, chunkBase + chunkIndex)
              .base64;
          final encrypted = await _encryption.encryptChunk(chunkBytes, iv2);
          await raf.writeFrom(encrypted);
          chunkIndex++;
          final remainder = pending.length > EncryptionManager.chunkSize
              ? Uint8List.sublistView(pending, EncryptionManager.chunkSize)
              : null;
          if (remainder != null && remainder.isNotEmpty) buffer.add(remainder);
        }

        final now = DateTime.now();
        final elapsedMs = now.difference(lastSample).inMilliseconds;
        if (elapsedMs >= 500) {
          _speedController.add((
            lessonId: lessonId,
            bytesPerSecond: bytesSinceLastSample / (elapsedMs / 1000),
          ));
          bytesSinceLastSample = 0;
          lastSample = now;

          final bytes = flushed();
          await _db.updateByLessonId(
            lessonId,
            (base) => base.copyWith(
              encryptedSize: Value(bytes),
              downloadProgress: Value(progressOf(bytes)),
            ),
          );
        }
      }

      // The part's true final chunk, expected to be shorter than
      // [EncryptionManager.chunkSize] — only ever reached on a real
      // stream completion, never on pause/cancel.
      if (buffer.length > 0) {
        final tail = buffer.takeBytes();
        final iv2 = _encryption.chunkIvFor(iv, chunkBase + chunkIndex).base64;
        final encrypted = await _encryption.encryptChunk(tail, iv2);
        await raf.writeFrom(encrypted);
      }
      await raf.close();
      return true;
    } catch (e) {
      final cancelled = e is DioException && CancelToken.isCancel(e);
      await raf.close();
      if (!cancelled) rethrow;

      // Pause/cancel: only whole flushed chunks count as "downloaded" —
      // anything still sitting in [buffer] was never written to disk.
      final bytes = flushed();
      final wasPause = _pausing.remove(lessonId);
      await _db.updateByLessonId(
        lessonId,
        (base) => base.copyWith(
          downloadStatus: Value(wasPause ? 'paused' : 'cancelled'),
          encryptedSize: Value(bytes),
          downloadProgress: Value(progressOf(bytes)),
        ),
      );
      if (!wasPause) await _deleteFile(lessonId);
      return false;
    }
  }

  static const _userAgent =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Mobile Safari/537.36';

  /// Resolves a YouTube link into what to download — see
  /// [YoutubeStreamResolver] (clients, max quality and download mode from
  /// `youtube` in /public/settings). A fresh download records the picked
  /// height in the row's `quality`; a resume asks for that same height, so
  /// it continues the same stream even if the admin changed the max quality
  /// in between.
  Future<({YoutubeStreams streams, _YoutubeAttempt attempt})> _resolveYoutube(
    String sourceUrl,
    int lessonId, {
    required bool resuming,
  }) async {
    final youtubeId = extractYouTubeId(sourceUrl);
    if (youtubeId == null) throw const _NoVideoSourceException();
    final config = await _youtubeConfig();
    final row = await _db.getByLessonId(lessonId);
    final resumeHeight = resuming
        ? int.tryParse(RegExp(r'\d+').stringMatch(row?.quality ?? '') ?? '')
        : null;
    final picked = await YoutubeStreamResolver.resolve(
      youtubeId,
      config,
      maxHeight: resumeHeight ?? config.maxQuality,
      fetchManifest: _fetchManifest,
      onClientFailed: (client, errorCode) => _reportYoutubeClient?.call(
        YoutubeClientReport.failure(
          client: client,
          action: YoutubeReportAction.download,
          configVersion: config.version,
          errorCode: errorCode,
        ),
      ),
      log: kDebugMode
          ? (m) => debugPrint('[OfflineDownloadManager] $m')
          : null,
    );
    if (!resuming) {
      await _db.updateByLessonId(
        lessonId,
        (base) => base.copyWith(quality: Value('${picked.height}p')),
      );
    }
    return (
      streams: picked,
      attempt: _YoutubeAttempt(
        picked.clientName,
        config.version,
        _reportYoutubeClient,
      ),
    );
  }

  Future<_ByteSource> _openDirect(
    String url,
    int resumeFromBytes,
    CancelToken cancelToken,
  ) async {
    final response = await _streamDio.get<ResponseBody>(
      url,
      options: Options(
        responseType: ResponseType.stream,
        headers: {
          'User-Agent': _userAgent,
          if (resumeFromBytes > 0) 'Range': 'bytes=$resumeFromBytes-',
        },
      ),
      cancelToken: cancelToken,
    );
    return _ByteSource(
      stream: response.data!.stream,
      total: _parseTotalBytes(response, resumeFromBytes),
      honoredRange: resumeFromBytes == 0 || response.statusCode == 206,
    );
  }

  /// googlevideo URLs reject one big plain GET — `youtube_explode_dart`'s own
  /// downloader fetches them in ranged chunks (`range=from-to` as a *query
  /// parameter*, ~10 MB at a time when throttled) with browser-like headers,
  /// so this does the same (and, unlike its `streamsClient.get`, can start at
  /// an arbitrary byte offset to resume).
  Stream<List<int>> _youtubeChunks(
    yt_explode.StreamInfo info,
    int from,
    CancelToken cancelToken,
    _YoutubeAttempt attempt,
  ) async* {
    final url = info.url;
    final total = info.size.totalBytes;
    final isAndroidClient = url.queryParameters['c'] == 'ANDROID';
    var position = from;

    while (position < total) {
      final to = (info.isThrottled ? position + 10379935 : total) - 1;
      final last = to < total - 1 ? to : total - 1;
      var tries = 0;
      while (position <= last) {
        try {
          final requestUrl = isAndroidClient
              ? url
              : url.replace(
                  queryParameters: {
                    ...url.queryParameters,
                    'range': '$position-$last',
                  },
                );
          final response = await _streamDio.getUri<ResponseBody>(
            requestUrl,
            options: Options(
              responseType: ResponseType.stream,
              headers: {
                ..._youtubeHeaders,
                if (isAndroidClient) 'Range': 'bytes=$position-$last',
              },
            ),
            cancelToken: cancelToken,
          );
          await for (final data in response.data!.stream) {
            attempt.succeeded();
            position += data.length;
            yield data;
          }
        } on DioException catch (e) {
          if (CancelToken.isCancel(e)) rethrow;
          if (++tries > 3) {
            attempt.failed(e);
            rethrow;
          }
          await Future<void>.delayed(Duration(milliseconds: 500 * tries));
        }
      }
    }
  }

  static const _youtubeHeaders = {
    'user-agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/96.0.4664.18 Safari/537.36',
    'cookie': 'CONSENT=YES+cb',
    'accept-language': 'en-US,en;q=0.5',
  };

  /// Short, log-friendly description (a `DioException`'s own `toString` is
  /// huge).
  String _describe(Object error) {
    if (error is DioException) {
      return 'DioException(${error.type.name}, status=${error.response?.statusCode}, '
          'host=${error.requestOptions.uri.host}, message=${error.message})';
    }
    return error.toString();
  }

  String _friendlyError(Object error) {
    if (error is InsufficientStorageException) return error.toString();
    if (error is YoutubeDownloadsDisabledException) return error.message;
    if (error is _NoVideoSourceException)
      return 'لا يوجد فيديو قابل للتحميل لهذه المحاضرة';
    if (error is DioException) {
      return 'فشل التحميل';
    }
    return 'تعذر تحميل الفيديو — حاول مرة أخرى';
  }

  int? _parseTotalBytes(Response<ResponseBody> response, int resumeFromBytes) {
    if (response.statusCode == 206) {
      final range = response.headers.value('content-range');
      final match = range == null ? null : RegExp(r'/(\d+)$').firstMatch(range);
      if (match != null) return int.tryParse(match.group(1)!);
    }
    final len = response.headers.value('content-length');
    final contentLength = len == null ? null : int.tryParse(len);
    if (contentLength != null) return resumeFromBytes + contentLength;
    return null;
  }

  Future<void> _deleteFile(int lessonId) async {
    final row = await _db.getByLessonId(lessonId);
    final path = row?.localPath;
    if (path == null || path.isEmpty) return;
    final file = File(path);
    if (await file.exists()) await file.delete();
    final audio = File(audioPathFor(path));
    if (await audio.exists()) await audio.delete();
  }

  Future<Directory> _offlineDir() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'offline_videos'));
    if (!await dir.exists()) await dir.create(recursive: true);
    if (!_backupExcluded) {
      _backupExcluded = await excludeFromBackup(dir.path);
    }
    return dir;
  }

  bool _backupExcluded = false;

  Future<String> _filePathFor(int lessonId) async {
    final dir = await _offlineDir();
    return p.join(dir.path, 'lesson_$lessonId.enc');
  }
}

/// The client whose streams are being downloaded. A client can hand out a
/// manifest whose URLs then answer 403, so it counts as working only once
/// its first bytes arrive — reported once, either way.
class _YoutubeAttempt {
  _YoutubeAttempt(this._client, this._configVersion, this._report);

  final String _client;
  final int _configVersion;
  final void Function(YoutubeClientReport report)? _report;
  bool _reported = false;

  void succeeded() {
    if (_reported) return;
    _reported = true;
    _report?.call(
      YoutubeClientReport.success(
        client: _client,
        action: YoutubeReportAction.download,
        configVersion: _configVersion,
      ),
    );
  }

  void failed(Object error) {
    if (_reported) return;
    _reported = true;
    _report?.call(
      YoutubeClientReport.failure(
        client: _client,
        action: YoutubeReportAction.download,
        configVersion: _configVersion,
        errorCode: youtubeErrorCode(error),
      ),
    );
  }
}

class _ByteSource {
  const _ByteSource({
    required this.stream,
    required this.total,
    required this.honoredRange,
  });

  final Stream<List<int>> stream;

  /// Whole file size in bytes, if known.
  final int? total;

  /// False when a resume was requested but the server sent the whole file.
  final bool honoredRange;
}

/// `youtube_offline_enabled = false`: [message] is the admin's text.
class YoutubeDownloadsDisabledException implements Exception {
  const YoutubeDownloadsDisabledException(this.message);
  final String message;

  @override
  String toString() => message;
}

class _NoVideoSourceException implements Exception {
  const _NoVideoSourceException();
}

final offlineDownloadManagerProvider = Provider<OfflineDownloadManager>((ref) {
  final manager = OfflineDownloadManager(
    encryption: ref.watch(encryptionManagerProvider),
    db: ref.watch(offlineDatabaseProvider),
    isDemo: () => ref.read(authControllerProvider).valueOrNull?.isDemo ?? false,
    // Fresh before every download, so the kill switch and a new client
    // order apply right away; offline -> the cached config.
    youtubeConfig: () => YoutubeConfigStore.instance.refresh(),
    reportYoutubeClient: YoutubeClientReporter.instance.record,
  );
  ref.onDispose(manager.dispose);
  return manager;
});
