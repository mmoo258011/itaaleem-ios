import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// The InnerTube clients used to resolve YouTube streams on the device, and
/// the order they're tried in.
///
/// The order comes from `GET /public/settings` → `youtube_clients` (a list
/// of names, or one comma-separated string — e.g.
/// `["visionOs", "androidSdkless", "tv"]`) so that when YouTube breaks a
/// client again it can be reordered from the admin panel without an app
/// update. Missing/empty/unknown → [defaultOrder].
class YoutubeClients {
  const YoutubeClients._();

  /// Apple Vision Pro. Since early December 2026 the stream URLs of every
  /// client built into youtube_explode_dart 3.1.0 answer 403 (they now need a
  /// PO token); VISIONOS is still served without one and needs no JS
  /// challenge solving. Mirrors yt-dlp's VISIONOS client. It only offers
  /// adaptive (separate video/audio) streams — no muxed ones.
  static const visionOs = YoutubeApiClient({
    'context': {
      'client': {
        'clientName': 'VISIONOS',
        'clientVersion': '1.02',
        'deviceMake': 'Apple',
        'deviceModel': 'RealityDevice17,1',
        'osName': 'visionOS',
        'osVersion': '26.5.23O471',
        'userAgent':
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 '
            '(KHTML, like Gecko) Version/26.0 Safari/605.1.15',
        'hl': 'en',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      },
    },
  }, 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false');

  /// Every name the server may use (matched case-insensitively).
  static final Map<String, YoutubeApiClient> byName = {
    'visionos': visionOs,
    'androidsdkless': YoutubeApiClient.androidSdkless,
    'android': YoutubeApiClient.android,
    'androidvr': YoutubeApiClient.androidVr,
    'androidmusic': YoutubeApiClient.androidMusic,
    'ios': YoutubeApiClient.ios,
    'safari': YoutubeApiClient.safari,
    'tv': YoutubeApiClient.tv,
    'mweb': YoutubeApiClient.mweb,
    'mediaconnect': YoutubeApiClient.mediaConnect,
  };

  static const List<String> defaultOrder = ['visionOs', 'androidSdkless', 'tv'];

  /// Normalizes the raw `youtube_clients` setting into known names, in
  /// order, without duplicates. `null` when absent or nothing usable.
  static List<String>? parse(Object? raw) {
    final Iterable<Object?> items = switch (raw) {
      final String s => s.split(','),
      final List<Object?> l => l,
      _ => const [],
    };
    final names = <String>[];
    for (final item in items) {
      if (item is! String) continue;
      final name = item.trim();
      if (byName.containsKey(name.toLowerCase()) &&
          !names.any((n) => n.toLowerCase() == name.toLowerCase())) {
        names.add(name);
      }
    }
    return names.isEmpty ? null : names;
  }

  /// [names] (from settings) as clients; [defaultOrder] when null/empty.
  static List<YoutubeApiClient> resolve(List<String>? names) {
    final picked = [
      for (final n in names ?? const <String>[])
        ?byName[n.toLowerCase()],
    ];
    if (picked.isNotEmpty) return picked;
    return [for (final n in defaultOrder) byName[n.toLowerCase()]!];
  }

  static String nameOf(YoutubeApiClient client) {
    final context = client.payload['context'];
    final inner = context is Map ? context['client'] : null;
    return (inner is Map ? inner['clientName'] : null)?.toString() ?? '?';
  }
}
