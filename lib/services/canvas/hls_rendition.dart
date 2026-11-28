import 'package:http/http.dart' as http;

/// The largest canvas side worth decoding. Linux decodes canvases in software
/// and copies every frame through Dart, and the art is not shown much larger
/// than this, so a 960 or 1080 rendition costs nearly twice as much for
/// nothing visible.
const kCanvasMaxSide = 768;

/// One rendition's playlist URL out of an HLS master playlist, or [url] itself
/// when it is not a master playlist or cannot be read.
///
/// Apple Music canvases are master playlists with about twenty renditions.
/// FFmpeg's HLS demuxer, under libmpv, opens every one of them before it
/// plays, one request after another: that outlasts the canvas timeout, and a
/// single rendition that fails to open fails the whole stream.
Future<String> pickHlsRendition(
  String url, {
  int maxSide = kCanvasMaxSide,
  http.Client? client,
}) async {
  final uri = Uri.tryParse(url);
  if (uri == null) return url;
  final c = client ?? http.Client();
  try {
    final response = await c.get(uri).timeout(const Duration(seconds: 5));
    if (response.statusCode != 200) return url;
    return pickRendition(uri, response.body, maxSide: maxSide)?.toString() ??
        url;
  } catch (_) {
    return url;
  } finally {
    if (client == null) c.close();
  }
}

/// The rendition in [playlist] (fetched from [base]) to play: the largest no
/// bigger than [maxSide] on either side, the highest bitrate of those, else
/// the smallest. Null when [playlist] lists no renditions.
Uri? pickRendition(Uri base, String playlist, {int maxSide = kCanvasMaxSide}) {
  final renditions = <({int side, int bandwidth, Uri uri})>[];
  final lines = playlist.split(RegExp(r'\r?\n')).map((l) => l.trim()).toList();
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    // I-frame-only renditions (#EXT-X-I-FRAME-STREAM-INF) are not for playing.
    if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
    final next = lines
        .skip(i + 1)
        .firstWhere(
          (l) => l.isNotEmpty && !l.startsWith('#'),
          orElse: () => '',
        );
    if (next.isEmpty) continue;
    final resolution = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(line);
    final bandwidth = RegExp(r'[:,]BANDWIDTH=(\d+)').firstMatch(line);
    final side = resolution == null
        ? 0
        : [
            int.parse(resolution[1]!),
            int.parse(resolution[2]!),
          ].reduce((a, b) => a > b ? a : b);
    renditions.add((
      side: side,
      bandwidth: int.tryParse(bandwidth?[1] ?? '') ?? 0,
      uri: base.resolve(next),
    ));
  }
  if (renditions.isEmpty) return null;
  int byQuality(
    ({int side, int bandwidth, Uri uri}) a,
    ({int side, int bandwidth, Uri uri}) b,
  ) => a.side != b.side ? a.side - b.side : a.bandwidth - b.bandwidth;
  final fitting = renditions.where((r) => r.side <= maxSide).toList()
    ..sort(byQuality);
  if (fitting.isNotEmpty) return fitting.last.uri;
  renditions.sort((a, b) => a.side - b.side);
  return renditions.first.uri;
}
