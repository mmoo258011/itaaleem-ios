import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:flutter/material.dart';
import 'package:itaaleem/core/utils/youtube_remote_config.dart';
import 'package:itaaleem/core/utils/youtube_stream_resolver.dart';
import 'package:itaaleem/core/utils/youtube_utils.dart';
import 'package:itaaleem/features/courses/presentation/widgets/players/lecture_playback_handle.dart';
import 'package:itaaleem/features/courses/presentation/widgets/players/lecture_player_chooser.dart';
import 'package:itaaleem/features/courses/presentation/widgets/players/playback_failure.dart';
import 'package:itaaleem/features/courses/presentation/widgets/players/playback_progress_reporter.dart';
import 'package:itaaleem/features/settings/data/youtube_client_reporter.dart';
import 'package:itaaleem/features/settings/data/youtube_config_store.dart';

/// `media_kit` in `youtube_player_order`: resolves the video on the device
/// with the remote-config clients ([YoutubeStreamResolver] — muxed, or
/// video-only + audio-only) and plays it with the app's own media_kit
/// player ([LecturePlayerChooser] → `AdvancedDirectPlayer`, which attaches
/// the audio as an external track). [onFailed] fires when no client yields
/// playable streams.
class YoutubeStreamMediaKitPlayer extends StatefulWidget {
  const YoutubeStreamMediaKitPlayer({
    super.key,
    required this.rawIdOrUrl,
    required this.startAt,
    required this.onReady,
    required this.onEnded,
    required this.onFullscreenChanged,
    this.progressReporter,
    this.onFailed,
    this.reportClients = true,
  });

  final String rawIdOrUrl;
  final Duration startAt;
  final ValueChanged<LecturePlaybackHandle> onReady;
  final VoidCallback onEnded;
  final ValueChanged<bool> onFullscreenChanged;
  final ProgressReporter? progressReporter;
  final VoidCallback? onFailed;

  /// Report which client worked ([YoutubeClientReporter]).
  final bool reportClients;

  @override
  State<YoutubeStreamMediaKitPlayer> createState() =>
      _YoutubeStreamMediaKitPlayerState();
}

class _YoutubeStreamMediaKitPlayerState
    extends State<YoutubeStreamMediaKitPlayer> {
  YoutubeStreams? _streams;
  int _configVersion = 1;

  /// The resolved client's outcome is reported once: playing, or not.
  bool _outcomeReported = false;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  Future<void> _resolve() async {
    final id = extractYouTubeId(widget.rawIdOrUrl);
    if (id == null) return _fail('no video id');
    try {
      final config = await YoutubeConfigStore.instance.refreshIfStale();
      _configVersion = config.version;
      final streams = await YoutubeStreamResolver.resolve(
        id,
        config,
        // Online: whatever plays best — the download mode doesn't apply.
        mode: YoutubeDownloadMode.auto,
        onClientFailed: _reportFailure,
        log: kDebugMode ? (m) => debugPrint('>>> YT media_kit: $m') : null,
      );
      if (mounted) setState(() => _streams = streams);
    } catch (e) {
      _fail(e);
    }
  }

  void _reportFailure(String client, String errorCode) {
    if (!widget.reportClients) return;
    YoutubeClientReporter.instance.record(
      YoutubeClientReport.failure(
        client: client,
        action: YoutubeReportAction.play,
        configVersion: _configVersion,
        errorCode: errorCode,
      ),
    );
  }

  void _onReady(LecturePlaybackHandle handle) {
    if (!_outcomeReported && widget.reportClients) {
      _outcomeReported = true;
      YoutubeClientReporter.instance.record(
        YoutubeClientReport.success(
          client: _streams!.clientName,
          action: YoutubeReportAction.play,
          configVersion: _configVersion,
        ),
      );
    }
    widget.onReady(handle);
  }

  void _onPlaybackFailure(PlaybackFailure failure) {
    if (_outcomeReported) return;
    _outcomeReported = true;
    _reportFailure(_streams!.clientName, switch (failure) {
      PlaybackFailure.expired => 'HTTP_403',
      PlaybackFailure.unavailable => 'HTTP_404',
      PlaybackFailure.network => 'SocketException',
      PlaybackFailure.server => 'PLAYBACK_FAILED',
    });
  }

  void _fail(Object reason) {
    if (kDebugMode) debugPrint('>>> YT media_kit: failed: $reason');
    if (mounted) widget.onFailed?.call();
  }

  @override
  Widget build(BuildContext context) {
    final streams = _streams;
    if (streams == null) {
      return const AspectRatio(
        aspectRatio: 16 / 9,
        child: ColoredBox(
          color: Colors.black,
          child: Center(child: CircularProgressIndicator(color: Colors.white)),
        ),
      );
    }
    return LecturePlayerChooser(
      videoUrl: (streams.muxed ?? streams.video!).url.toString(),
      audioUrl: streams.audio?.url.toString(),
      startAt: widget.startAt,
      onReady: _onReady,
      onFailure: _onPlaybackFailure,
      onEnded: widget.onEnded,
      onFullscreenChanged: widget.onFullscreenChanged,
      progressReporter: widget.progressReporter,
    );
  }
}
