import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:flutter/material.dart';
import 'package:itaaleem/core/utils/youtube_remote_config.dart';
import 'package:itaaleem/core/utils/youtube_stream_resolver.dart';
import 'package:itaaleem/core/utils/youtube_utils.dart';
import 'package:itaaleem/features/courses/presentation/widgets/players/lecture_playback_handle.dart';
import 'package:itaaleem/features/courses/presentation/widgets/players/lecture_player_chooser.dart';
import 'package:itaaleem/features/courses/presentation/widgets/players/playback_progress_reporter.dart';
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
  });

  final String rawIdOrUrl;
  final Duration startAt;
  final ValueChanged<LecturePlaybackHandle> onReady;
  final VoidCallback onEnded;
  final ValueChanged<bool> onFullscreenChanged;
  final ProgressReporter? progressReporter;
  final VoidCallback? onFailed;

  @override
  State<YoutubeStreamMediaKitPlayer> createState() =>
      _YoutubeStreamMediaKitPlayerState();
}

class _YoutubeStreamMediaKitPlayerState
    extends State<YoutubeStreamMediaKitPlayer> {
  YoutubeStreams? _streams;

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
      final streams = await YoutubeStreamResolver.resolve(
        id,
        config,
        // Online: whatever plays best — the download mode doesn't apply.
        mode: YoutubeDownloadMode.auto,
        log: kDebugMode ? (m) => debugPrint('>>> YT media_kit: $m') : null,
      );
      if (mounted) setState(() => _streams = streams);
    } catch (e) {
      _fail(e);
    }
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
      onReady: widget.onReady,
      onEnded: widget.onEnded,
      onFullscreenChanged: widget.onFullscreenChanged,
      progressReporter: widget.progressReporter,
    );
  }
}
