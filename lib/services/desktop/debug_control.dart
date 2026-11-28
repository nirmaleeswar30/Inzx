import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../audio_player_service.dart';
import '../automix/automix_service.dart';

/// A loopback control port for driving the player from scripts while
/// debugging: the same calls the UI makes, and the state they lead to.
///
/// Debug builds only, and only with `INZX_DEBUG_CONTROL=1`; the port is
/// `INZX_DEBUG_CONTROL_PORT` (default 47321), on 127.0.0.1.
///
///   GET /state
///   GET /do?cmd=skip_to&index=3 | next | previous | play | pause
///         | seek&ms=120000 | toggle
class DebugControl {
  static HttpServer? _server;

  static Future<void> maybeStart(AudioPlayerService player) async {
    if (!kDebugMode || _server != null) return;
    final env = Platform.environment;
    if (env['INZX_DEBUG_CONTROL'] != '1') return;
    final port = int.tryParse(env['INZX_DEBUG_CONTROL_PORT'] ?? '') ?? 47321;
    try {
      final server = _server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      debugPrint('DebugControl: listening on 127.0.0.1:$port');
      server.listen((request) => _handle(request, player));
    } catch (e) {
      debugPrint('DebugControl: could not start: $e');
    }
  }

  static Map<String, Object?> _state(AudioPlayerService player) {
    final s = player.state;
    return {
      'track': s.currentTrack?.title,
      'trackId': s.currentTrack?.id,
      'index': s.currentIndex,
      'serviceIndex': player.currentIndex,
      'queue': [
        for (final (i, t) in player.queue.indexed) '$i ${t.title}',
      ],
      'isPlaying': s.isPlaying,
      'isLoading': s.isLoading,
      'isBuffering': s.isBuffering,
      'statePositionMs': s.position.inMilliseconds,
      'playerPositionMs': player.currentPosition.inMilliseconds,
      'durationMs': s.duration?.inMilliseconds,
      'automixFlags': player.debugAutomixFlags,
      'automixEngine': AutomixService.instance.desktopEngine?.mixState(),
    };
  }

  static Future<void> _handle(
    HttpRequest request,
    AudioPlayerService player,
  ) async {
    final q = request.uri.queryParameters;
    Object? result;
    try {
      switch (request.uri.path) {
        case '/state':
          result = _state(player);
        case '/do':
          switch (q['cmd']) {
            case 'skip_to':
              player.skipToIndex(int.parse(q['index']!));
            case 'next':
              await player.skipToNext();
            case 'previous':
              await player.skipToPrevious();
            case 'play':
              await player.play();
            case 'pause':
              await player.pause();
            case 'toggle':
              await player.togglePlayPause();
            case 'seek':
              await player.seek(Duration(milliseconds: int.parse(q['ms']!)));
            default:
              throw ArgumentError('unknown cmd ${q['cmd']}');
          }
          result = {'ok': true};
        default:
          request.response.statusCode = 404;
      }
    } catch (e) {
      request.response.statusCode = 500;
      result = {'error': '$e'};
    }
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      JsonEncoder.withIndent('  ', (o) => '$o').convert(result),
    );
    await request.response.close();
  }
}
