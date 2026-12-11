import 'dart:async';

import 'package:itaaleem/core/utils/youtube_remote_config.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// What a YouTube video resolves to: one [muxed] (audio+video) stream, or a
/// [video]-only + [audio]-only pair.
class YoutubeStreams {
  const YoutubeStreams.muxed(MuxedStreamInfo this.muxed, {this.clientName = ''})
    : video = null,
      audio = null;
  const YoutubeStreams.adaptive(
    VideoOnlyStreamInfo this.video,
    AudioOnlyStreamInfo this.audio, {
    this.clientName = '',
  }) : muxed = null;

  final MuxedStreamInfo? muxed;
  final VideoOnlyStreamInfo? video;
  final AudioOnlyStreamInfo? audio;

  /// The InnerTube client (settings name) that produced the streams.
  final String clientName;

  bool get isMuxed => muxed != null;

  int get height =>
      (muxed?.videoResolution ?? video!.videoResolution).height;

  String get describe => muxed != null
      ? 'muxed ${muxed!.tag} ${muxed!.qualityLabel} via $clientName'
      : 'video ${video!.tag} ${video!.qualityLabel} + audio ${audio!.tag} '
            'via $clientName';
}

class NoYoutubeStreamsException implements Exception {
  const NoYoutubeStreamsException(this.lastError);
  final Object? lastError;

  @override
  String toString() => 'No usable YouTube streams (last error: $lastError)';
}

/// Resolves a YouTube video into streams, trying the clients from
/// [YoutubeRemoteConfig.resolveClients] one at a time, in order; the first
/// client whose manifest has usable streams wins. A client that throws (bad
/// definition, 403, unplayable, timeout) is logged and skipped.
class YoutubeStreamResolver {
  const YoutubeStreamResolver._();

  static Future<YoutubeStreams> resolve(
    String videoId,
    YoutubeRemoteConfig config, {
    int? maxHeight,
    YoutubeDownloadMode? mode,
    Duration perClientTimeout = const Duration(seconds: 45),
    void Function(String message)? log,
  }) async {
    final height = maxHeight ?? config.maxQuality;
    final pickMode = mode ?? config.downloadMode;
    final clients = config.resolveClients(
      onSkip: (name, e) => log?.call('client $name skipped: $e'),
    );
    final explode = YoutubeExplode();
    Object? lastError;
    try {
      for (final c in clients) {
        try {
          final manifest = await explode.videos.streamsClient
              .getManifest(videoId, ytClients: [c.client])
              .timeout(perClientTimeout);
          final picked = pick(manifest, height, pickMode, clientName: c.name);
          log?.call(
            '$videoId via ${c.name}: muxed=${manifest.muxed.length} '
            'video=${manifest.videoOnly.length} audio=${manifest.audioOnly.length} '
            '-> ${picked?.describe ?? 'nothing usable (${pickMode.wire}, ≤${height}p)'}',
          );
          if (picked != null) return picked;
          lastError = 'no ${pickMode.wire} streams via ${c.name}';
        } catch (e) {
          log?.call('$videoId via ${c.name} failed: $e');
          lastError = e;
        }
      }
    } finally {
      explode.close();
    }
    throw NoYoutubeStreamsException(lastError);
  }

  /// - muxed: the tallest ≤ [maxHeight] (else the shortest).
  /// - adaptive: H.264-in-MP4 video (hardware decode everywhere; AV1/VP9
  ///   don't) tallest ≤ [maxHeight] (else the shortest) + the best MP4
  ///   (AAC) audio of the original-language track.
  /// - auto: muxed when it's at least as tall as the adaptive pick (or the
  ///   only option), else adaptive.
  static YoutubeStreams? pick(
    StreamManifest manifest,
    int maxHeight,
    YoutubeDownloadMode mode, {
    String clientName = '',
  }) {
    YoutubeStreams? muxed;
    if (mode != YoutubeDownloadMode.adaptiveOnly && manifest.muxed.isNotEmpty) {
      final best = _tallestUpTo(manifest.muxed.toList(), maxHeight);
      muxed = YoutubeStreams.muxed(best, clientName: clientName);
    }

    YoutubeStreams? adaptive;
    if (mode != YoutubeDownloadMode.muxedOnly) {
      final videos = manifest.videoOnly
          .where(
            (s) =>
                s.container == StreamContainer.mp4 &&
                s.codec.parameters['codecs']?.startsWith('avc1') == true,
          )
          .toList();
      final audios = manifest.audioOnly
          .where((s) => s.container == StreamContainer.mp4)
          .toList();
      if (videos.isNotEmpty && audios.isNotEmpty) {
        final defaults = audios
            .where((s) => s.audioTrack?.audioIsDefault ?? true)
            .toList();
        adaptive = YoutubeStreams.adaptive(
          _tallestUpTo(videos, maxHeight),
          (defaults.isNotEmpty ? defaults : audios).withHighestBitrate(),
          clientName: clientName,
        );
      }
    }

    if (muxed == null) return adaptive;
    if (adaptive == null) return muxed;
    return muxed.height >= adaptive.height ? muxed : adaptive;
  }

  static T _tallestUpTo<T extends VideoStreamInfo>(List<T> streams, int max) {
    final sorted = [...streams]
      ..sort(
        (a, b) => b.videoResolution.height.compareTo(a.videoResolution.height),
      );
    return sorted.firstWhere(
      (s) => s.videoResolution.height <= max,
      orElse: () => sorted.last,
    );
  }
}
