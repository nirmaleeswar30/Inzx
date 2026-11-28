import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inzx/services/canvas/hls_rendition.dart';

void main() {
  final base = Uri.parse('https://cdn.example/canvas/default.m3u8');
  // Trimmed from an Apple Music canvas master playlist.
  const master = '''
#EXTM3U
#EXT-X-I-FRAME-STREAM-INF:AVERAGE-BANDWIDTH=89246,BANDWIDTH=90000,RESOLUTION=486x486,URI="iframe_486.m3u8"
#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=262623,BANDWIDTH=300000,RESOLUTION=360x360
https://cdn.example/a/360.m3u8
#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1559610,BANDWIDTH=1700000,RESOLUTION=768x768
https://cdn.example/a/768_low.m3u8
#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=2175278,BANDWIDTH=2400000,RESOLUTION=768x768
https://cdn.example/a/768_high.m3u8
#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=2926341,BANDWIDTH=3100000,RESOLUTION=960x960
https://cdn.example/a/960.m3u8
#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=6729719,BANDWIDTH=7000000,RESOLUTION=1080x1080
https://cdn.example/a/1080.m3u8
''';

  test('picks the best rendition that fits, by its BANDWIDTH', () {
    expect(
      pickRendition(base, master).toString(),
      'https://cdn.example/a/768_high.m3u8',
    );
    expect(
      pickRendition(base, master, maxSide: 500).toString(),
      'https://cdn.example/a/360.m3u8',
    );
  });

  test('falls back to the smallest when none fits', () {
    expect(
      pickRendition(base, master, maxSide: 100).toString(),
      'https://cdn.example/a/360.m3u8',
    );
  });

  test('resolves relative URIs and ignores I-frame renditions', () {
    const relative = '''
#EXTM3U
#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=1,RESOLUTION=100x100,URI="i.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=10,RESOLUTION=640x640
v/640.m3u8
''';
    expect(
      pickRendition(base, relative).toString(),
      'https://cdn.example/canvas/v/640.m3u8',
    );
  });

  test('a media playlist has no renditions', () {
    expect(pickRendition(base, '#EXTM3U\n#EXTINF:4,\nseg0.mp4\n'), isNull);
  });

  test('keeps the original URL when the playlist cannot be read', () async {
    final url = base.toString();
    expect(
      await pickHlsRendition(
        url,
        client: MockClient((_) async => http.Response('', 404)),
      ),
      url,
    );
    expect(
      await pickHlsRendition(
        url,
        client: MockClient((_) async => throw Exception('offline')),
      ),
      url,
    );
    expect(
      await pickHlsRendition(
        url,
        client: MockClient((_) async => http.Response(master, 200)),
      ),
      'https://cdn.example/a/768_high.m3u8',
    );
  });
}
