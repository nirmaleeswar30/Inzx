import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Color;
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart' show LoopMode;
import 'package:rxdart/rxdart.dart'
    show BehaviorSubject, Rx, SwitchMapExtension;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/models.dart';
import '../services/services.dart';
import '../services/audio_player_service.dart' as player;
import '../services/inzx_connect_remote.dart';
import '../services/inzx_connect_service.dart';
import 'jams_provider.dart' show isInJamSessionProvider;
import '../core/providers/theme_provider.dart'
    show dynamicColorsEnabledProvider, staticAccentColorProvider;
import '../services/album_color_extractor.dart';
export '../services/album_color_extractor.dart' show AlbumColors;
import 'repository_providers.dart';
import 'ytmusic_providers.dart'
    show
        innerTubeServiceProvider,
        ytMusicAuthStateProvider,
        ytMusicLikedSongsProvider,
        ytMusicLikeActionProvider,
        ytMusicPlaylistProvider;
import '../../../core/services/result.dart';
import '../data/repositories/music_repository.dart'
    show CacheAnalytics, MusicRepository;
import '../data/sources/music_local_source.dart';
import '../core/services/cache/hive_service.dart';
import '../data/entities/color_cache_entity.dart';
import '../core/providers/settable_provider.dart';
import '../services/desktop/debug_control.dart';

/// Provider for the audio handler (initialized once)
final audioHandlerProvider = Provider<InzxAudioHandler?>((ref) {
  // Will be set after initialization in main.dart
  return null;
});

/// Provider for the audio handler initialization
final audioHandlerInitProvider = FutureProvider<InzxAudioHandler>((ref) async {
  return await initAudioService();
});

/// Provider for the audio player service
/// This is a singleton that gets the InnerTubeService injected
/// The InnerTubeService is shared so auth updates are reflected automatically
final audioPlayerServiceProvider = Provider<player.AudioPlayerService>((ref) {
  final innerTubeService = ref.watch(innerTubeServiceProvider);
  final playerService = player.AudioPlayerService();
  // Inject authenticated InnerTubeService for personalized radio
  playerService.setInnerTubeService(innerTubeService);
  unawaited(DebugControl.maybeStart(playerService));

  // Listen to auth state changes and refresh when auth changes
  // Use fireImmediately: false to prevent modification during initialization
  ref.listen(ytMusicAuthStateProvider, (previous, next) {
    if (previous?.isLoggedIn != next.isLoggedIn) {
      if (kDebugMode) {
        print('AudioPlayerService: Auth state changed, refreshing...');
      }
      playerService.refreshAuthState();
    }
  }, fireImmediately: false);

  return playerService;
});

final localCurrentTrackProvider = StreamProvider<Track?>((ref) {
  return ref
      .watch(audioPlayerServiceProvider)
      .stateStream
      .map((state) => state.currentTrack)
      .distinct();
});

typedef ConnectPeerPlayback = ({
  ConnectDevice device,
  ConnectPlayback playback,
});

final connectPlayingOnBothProvider = StreamProvider<bool>((ref) {
  final remote = InzxConnectRemote.instance;
  final updates = StreamController<bool>();
  void update() => updates.add(remote.isPlayingOnBoth);
  remote.addListener(update);
  update();
  ref.onDispose(() {
    remote.removeListener(update);
    unawaited(updates.close());
  });
  return updates.stream.distinct();
});

/// The paired device the player shows and controls. Phones follow a
/// computer that's playing; a computer follows the device its playback was
/// handed to (see [InzxConnectRemote.followedPlayback]).
final connectPeerPlaybackProvider = StreamProvider<ConnectPeerPlayback?>((ref) {
  final remote = InzxConnectRemote.instance;
  final updates = StreamController<ConnectPeerPlayback?>();
  void update() => updates.add(remote.followedPlayback);
  remote.addListener(update);
  update();
  ref.onDispose(() {
    remote.removeListener(update);
    unawaited(updates.close());
  });
  return updates.stream.distinct();
});

/// Current playback metadata. The progress bar uses [positionStreamProvider].
final playbackStateProvider = StreamProvider<player.PlaybackState>((ref) {
  final playerService = ref.watch(audioPlayerServiceProvider);
  // Keep the stream subscribed across Connect updates. Recreating it on
  // every report briefly puts Riverpod back into loading and unmounts the player.
  final followed = BehaviorSubject<ConnectPeerPlayback?>.seeded(
    ref.read(activeConnectPlaybackProvider),
  );
  ref.listen(activeConnectPlaybackProvider, (_, state) => followed.add(state));
  ref.onDispose(() => unawaited(followed.close()));

  return Rx.combineLatest2(playerService.stateStream, followed.stream, (
    local,
    peer,
  ) {
    if (peer == null || local.isPlaying || local.isLoading) return local;
    final remote = peer.playback;
    return player.PlaybackState(
      currentTrack: remote.track,
      queue: remote.queue,
      currentIndex: remote.currentIndex,
      queueRevision: remote.queueRevision,
      isPlaying: remote.isPlaying,
      isBuffering: remote.isBuffering,
      position: remote.position,
      duration: Duration(milliseconds: remote.durationMs),
      loopMode: remote.loopMode,
      shuffleEnabled: remote.shuffleEnabled,
      speed: remote.speed,
      queueTitle: peer.device.label,
      streamCacheWifiOnly: local.streamCacheWifiOnly,
      streamCacheSizeLimitMb: local.streamCacheSizeLimitMb,
      streamCacheMaxConcurrent: local.streamCacheMaxConcurrent,
      crossfadeDurationMs: local.crossfadeDurationMs,
      jioSaavnEnabled: local.jioSaavnEnabled,
      audioQuality: local.audioQuality,
    );
  }).distinct();
});

final activeConnectPlaybackProvider = Provider<ConnectPeerPlayback?>((ref) {
  final followed = ref.watch(connectPeerPlaybackProvider).value;
  if (followed == null || ref.watch(isInJamSessionProvider)) return null;
  final service = ref.watch(audioPlayerServiceProvider);
  final localPlaying =
      ref.watch(_localPlaybackActiveProvider).value ??
      (service.state.isPlaying || service.state.isLoading);
  return localPlaying ? null : followed;
});

final _localPlaybackActiveProvider = StreamProvider<bool>((ref) {
  return ref
      .watch(audioPlayerServiceProvider)
      .stateStream
      .map((state) => state.isPlaying || state.isLoading)
      .distinct();
});

/// Provider for position stream (for progress bars only)
/// Use this instead of playbackStateProvider when you only need position
final positionStreamProvider = StreamProvider<Duration>((ref) {
  final playerService = ref.watch(audioPlayerServiceProvider);
  final playback = activeConnectPlaybackProvider.select(
    (peer) => peer?.playback,
  );
  final samples = BehaviorSubject<ConnectPlayback?>.seeded(ref.read(playback));
  ref.listen(playback, (_, sample) => samples.add(sample));
  ref.onDispose(() => unawaited(samples.close()));

  return samples.switchMap((remote) {
    if (remote == null) return playerService.positionStream;
    return Stream<Duration>.multi((controller) {
      controller.add(remote.position);
      if (!remote.isPlaying || remote.isBuffering) {
        controller.close();
        return;
      }
      final timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
        controller.add(remote.position);
      });
      controller.onCancel = timer.cancel;
    });
  }).distinct();
});

/// Provider for buffered position stream
final bufferedPositionStreamProvider = StreamProvider<Duration>((ref) {
  if (ref.watch(activeConnectPlaybackProvider.select((peer) => peer != null))) {
    return Stream.value(Duration.zero);
  }
  final playerService = ref.watch(audioPlayerServiceProvider);
  return playerService.bufferedPositionStream;
});

final playbackTransportProvider = Provider<PlaybackTransport>((ref) {
  final service = ref.watch(audioPlayerServiceProvider);
  return PlaybackTransport(
    service,
    () => ref.read(activeConnectPlaybackProvider),
  );
});

/// Routes the on-screen transport to the device shown in the player.
class PlaybackTransport {
  PlaybackTransport(this._local, this._followed);

  final player.AudioPlayerService _local;
  final ConnectPeerPlayback? Function() _followed;
  InzxConnectRemote get _remote => InzxConnectRemote.instance;
  String? get _peer => _followed()?.device.id;

  Future<void> play() =>
      _onDevice(_local.play, (id) => _remote.setPlaying(id, true));
  Future<void> pause() =>
      _onDevice(_local.pause, (id) => _remote.setPlaying(id, false));
  Future<void> togglePlayPause() =>
      _onDevice(_local.togglePlayPause, _remote.togglePlay);
  Future<void> skipToPrevious() =>
      _onDevice(_local.skipToPrevious, _remote.previous);
  Future<void> skipToNext() => _onDevice(_local.skipToNext, _remote.next);
  Future<void> seek(Duration position) => _onDevice(
    () => _local.seek(position),
    (id) => _remote.seek(id, position),
  );
  Future<void> toggleShuffle() =>
      _onDevice(_local.toggleShuffle, _remote.toggleShuffle);
  Future<void> cycleLoopMode() =>
      _onDevice(_local.cycleLoopMode, _remote.cycleLoopMode);

  void skipToIndex(int index) {
    final id = _peer;
    if (id == null) {
      _local.skipToIndex(index);
    } else {
      unawaited(_remote.skipTo(id, index));
    }
  }

  Future<void> _onDevice(
    Future<void> Function() local,
    Future<void> Function(String) remote,
  ) {
    final id = _peer;
    return id == null ? local() : remote(id);
  }

  ({int positionMs, double sampledAtMs, bool advancing, int seeks})
  get playhead {
    final playback = _followed()?.playback;
    if (playback == null) return _local.playhead;
    return (
      positionMs: playback.positionMs,
      sampledAtMs: playback.receivedAt.microsecondsSinceEpoch / 1000,
      advancing: playback.isPlaying && !playback.isBuffering,
      seeks: playback.seeks,
    );
  }
}

/// Provider for current track ID only (very lightweight, for checking if a track is playing)
final currentTrackIdProvider = Provider<String?>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.currentTrack?.id);
});

/// Provider for current track (only updates when track changes)
final currentTrackProvider = Provider<Track?>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.currentTrack);
});

/// Provider for whether music is playing (only updates on play/pause)
final isPlayingProvider = Provider<bool>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.isPlaying) ?? false;
});

/// Provider for current queue
final queueProvider = Provider<List<Track>>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.queue) ?? [];
});

/// Provider for queue source ID (playlist/album/artist ID that started the queue)
final queueSourceIdProvider = Provider<String?>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.queueSourceId);
});

/// Provider for radio mode state (whether infinite queue is active)
final isRadioModeProvider = Provider<bool>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.isRadioMode) ?? false;
});

/// Provider for whether radio tracks are currently being fetched
final isFetchingRadioProvider = Provider<bool>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.isFetchingRadio) ?? false;
});

/// Provider for whether the current track is a live stream (radio/live).
final isLiveProvider = Provider<bool>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.isLive) ?? false;
});

/// Provider for Stats for nerds setting
final showNerdStatsProvider = Provider<bool>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.showNerdStats) ?? false;
});

/// Provider for JioSaavn source setting
final jioSaavnEnabledProvider = Provider<bool>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.jioSaavnEnabled) ?? true;
});

/// Colours from the playing song's artwork, always — what Now Playing (and
/// the lyrics sheet) are painted with, whatever the Dynamic colours setting.
final playerAlbumColorsProvider =
    NotifierProvider<AlbumColorsNotifier, AlbumColors>(AlbumColorsNotifier.new);

/// Colours for the rest of the app (home, mini player, settings...): the
/// artwork's when Dynamic colours is on, otherwise a neutral palette tinted
/// by the user's accent.
final albumColorsProvider = Provider<AlbumColors>((ref) {
  if (!ref.watch(dynamicColorsEnabledProvider)) {
    return AlbumColors.fromAccent(ref.watch(staticAccentColorProvider));
  }
  return ref.watch(playerAlbumColorsProvider);
});

/// Notifier for album colors extraction
class AlbumColorsNotifier extends Notifier<AlbumColors> {
  @override
  AlbumColors build() {
    // Follow track changes. fireImmediately: false, as a provider may not
    // change its own state while it is being built.
    ref.listen<Track?>(currentTrackProvider, (previous, next) {
      if (next != null &&
          (next.id != previous?.id ||
              next.thumbnailUrl != previous?.thumbnailUrl ||
              next.localFilePath != previous?.localFilePath)) {
        updateForTrack(next);
      }
    }, fireImmediately: false);

    // The current track's colours, once the provider is built.
    Future.microtask(() {
      if (!ref.mounted) return;
      final currentTrack = ref.read(currentTrackProvider);
      if (currentTrack != null) {
        updateForTrack(currentTrack);
      }
    });

    return AlbumColors.defaultColors();
  }

  /// [AlbumColors] equality looks at the accent and background only, so a
  /// palette that differs elsewhere still has to reach the screen.
  @override
  bool updateShouldNotify(AlbumColors previous, AlbumColors next) =>
      !identical(previous, next);

  Future<void> updateForTrack(Track track) async {
    // 1. If track has a local file path, check embedded artwork
    final localPath = track.localFilePath;
    if (localPath != null && localPath.isNotEmpty) {
      final fastColors = AlbumColorExtractor.getFast(localPath);
      if (fastColors != null) {
        state = fastColors;
        return;
      }
      final artBytes = await LocalArtworkService.getArtworkBytes(
        localPath,
        track: track,
      );
      if (artBytes != null && artBytes.isNotEmpty) {
        final colors = await AlbumColorExtractor.extractFromBytes(
          artBytes,
          cacheKey: localPath,
        );
        _apply(colors);
        return;
      }
    }

    final url = track.thumbnailUrl;
    if (url == null || url.isEmpty) {
      state = AlbumColors.defaultColors();
      return;
    }

    // 2. Fast synchronous lookup from RAM / Hive cache (0ms delay)
    final fastColors = AlbumColorExtractor.getFast(url);
    if (fastColors != null) {
      state = fastColors;
      return;
    }

    // 3. Async extraction fallback (cache miss)
    final colors = await AlbumColorExtractor.extractFromUrl(url);
    _apply(colors);
  }

  /// For results that arrive after an await: the notifier may have been
  /// disposed in the meantime.
  void _apply(AlbumColors colors) {
    if (!ref.mounted) return;
    state = colors;
  }

  void reset() {
    state = AlbumColors.defaultColors();
  }
}

/// Provider for per-track colors (used by shelf items)
/// Caches colors permanently since they don't change for a given image
final trackColorsProvider = FutureProvider.autoDispose
    .family<AlbumColors, String?>((ref, thumbnailUrl) async {
      if (thumbnailUrl == null) return AlbumColors.defaultColors();

      // Check cache first (permanent cache - colors don't change)
      try {
        final cached = HiveService.colorsBox.get(thumbnailUrl);
        if (cached != null) {
          CacheAnalytics.instance.recordCacheHit();
          return AlbumColors(
            accent: Color(cached.accent),
            accentLight: Color(cached.accentLight),
            accentDark: Color(cached.accentDark),
            backgroundPrimary: Color(cached.backgroundPrimary),
            backgroundSecondary: Color(cached.backgroundSecondary),
            surface: Color(cached.surface),
            onBackground: Color(cached.onBackground),
            onSurface: Color(cached.onSurface),
            isDefault: false,
          );
        }
      } catch (e) {
        if (kDebugMode) {
          print('trackColorsProvider: Cache load error: $e');
        }
      }

      // Extract from image (cache miss)
      CacheAnalytics.instance.recordCacheMiss();
      final colors = await AlbumColorExtractor.extractFromUrl(thumbnailUrl);

      // Save to cache (permanent)
      try {
        HiveService.colorsBox.put(
          thumbnailUrl,
          ColorCacheEntity(
            imageUrl: thumbnailUrl,
            accent: colors.accent.toARGB32(),
            accentLight: colors.accentLight.toARGB32(),
            accentDark: colors.accentDark.toARGB32(),
            backgroundPrimary: colors.backgroundPrimary.toARGB32(),
            backgroundSecondary: colors.backgroundSecondary.toARGB32(),
            surface: colors.surface.toARGB32(),
            onBackground: colors.onBackground.toARGB32(),
            onSurface: colors.onSurface.toARGB32(),
            cachedAt: DateTime.now(),
          ),
        );
      } catch (e) {
        if (kDebugMode) {
          print('trackColorsProvider: Cache save error: $e');
        }
      }

      return colors;
    });

/// Provider for search query
final searchQueryProvider = settableProvider<String>('');

/// Provider for search results
/// Now backed by MusicRepository with intelligent caching
final searchResultsProvider = FutureProvider.autoDispose<SearchResults>((
  ref,
) async {
  final query = ref.watch(searchQueryProvider);
  if (query.trim().isEmpty) {
    return SearchResults.empty('');
  }

  // Debounce search
  await Future.delayed(const Duration(milliseconds: 300));

  // Check if query changed during debounce
  if (ref.read(searchQueryProvider) != query) {
    throw Exception('Query changed');
  }

  final repo = ref.watch(musicRepositoryProvider);
  final result = await repo.search(query);
  return switch (result) {
    Success(:final data) => SearchResults(query: query, tracks: data),
    Failure(:final exception) => throw exception,
  };
});

/// Provider for search suggestions
final searchSuggestionsProvider = FutureProvider.autoDispose<List<String>>((
  ref,
) async {
  final query = ref.watch(searchQueryProvider);
  if (query.trim().isEmpty) {
    return [];
  }

  // Debounce
  await Future.delayed(const Duration(milliseconds: 150));

  if (ref.read(searchQueryProvider) != query) {
    throw Exception('Query changed');
  }

  final ytService = ref.read(innerTubeServiceProvider);
  return await ytService.getSearchSuggestions(query);
});

/// Provider for loading related tracks
final relatedTracksProvider = FutureProvider.autoDispose
    .family<List<Track>, String>((ref, videoId) async {
      final ytService = ref.read(innerTubeServiceProvider);
      return await ytService.getWatchPlaylist(videoId);
    });

/// Provider for loading a playlist
final playlistProvider = FutureProvider.autoDispose.family<Playlist?, String>((
  ref,
  playlistId,
) async {
  final ytService = ref.read(innerTubeServiceProvider);
  return await ytService.getPlaylist(playlistId);
});

/// Provider for loading an artist
final artistProvider = FutureProvider.autoDispose.family<Artist?, String>((
  ref,
  channelId,
) async {
  final ytService = ref.read(innerTubeServiceProvider);
  return await ytService.getArtist(channelId);
});

/// Provider for trending/discover music
/// Now backed by MusicRepository with intelligent caching
final trendingMusicProvider = FutureProvider<List<Track>>((ref) async {
  final repo = ref.watch(musicRepositoryProvider);
  final result = await repo.getTrendingTracks();
  return result.getOrDefault([]);
});

/// Provider for search history
final searchHistoryProvider =
    NotifierProvider<SearchHistoryNotifier, List<String>>(SearchHistoryNotifier.new);

/// Notifier for search history
class SearchHistoryNotifier extends Notifier<List<String>> {
  static const _maxHistory = 20;

  @override
  List<String> build() => [];

  void addSearch(String query) {
    if (query.trim().isEmpty) return;

    // Remove if already exists
    final newList = state.where((s) => s != query).toList();

    // Add to front
    newList.insert(0, query);

    // Limit size
    if (newList.length > _maxHistory) {
      newList.removeLast();
    }

    state = newList;
  }

  void removeSearch(String query) {
    state = state.where((s) => s != query).toList();
  }

  void clearHistory() {
    state = [];
  }
}

/// Provider for liked songs
final likedSongsProvider =
    NotifierProvider<LikedSongsNotifier, List<Track>>(LikedSongsNotifier.new);

/// Notifier for liked songs with persistence
class LikedSongsNotifier extends Notifier<List<Track>> {
  static const String _storageKey = 'local_liked_songs_v1';

  @override
  List<Track> build() {
    _loadFromStorage();
    return [];
  }

  Future<void> _loadFromStorage() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = prefs.getString(_storageKey);
      if (jsonStr != null && jsonStr.isNotEmpty) {
        final List<dynamic> list = jsonDecode(jsonStr);
        final tracks = list
            .map((j) => Track.fromJson(j as Map<String, dynamic>))
            .toList();
        state = tracks;
      }
    } catch (_) {}
  }

  Future<void> _saveToStorage() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = jsonEncode(state.map((t) => t.toJson()).toList());
      await prefs.setString(_storageKey, jsonStr);
    } catch (_) {}
  }

  void replaceAll(List<Track> tracks) {
    final seen = <String>{};
    final normalized = <Track>[];
    for (final track in tracks) {
      if (seen.add(track.id)) {
        normalized.add(track);
      }
    }
    state = normalized;
    _saveToStorage();
  }

  void toggleLike(Track track) {
    final isLiked = state.any((t) => t.id == track.id);
    if (isLiked) {
      state = state.where((t) => t.id != track.id).toList();
    } else {
      state = [track.copyWith(addedAt: DateTime.now()), ...state];
    }
    _saveToStorage();
  }

  /// Add a track to liked songs (if not already liked)
  void like(Track track) {
    final alreadyLiked = state.any((t) => t.id == track.id);
    if (!alreadyLiked) {
      state = [track.copyWith(addedAt: DateTime.now()), ...state];
      _saveToStorage();
    }
  }

  bool isLiked(String trackId) {
    return state.any((t) => t.id == trackId);
  }

  void unlike(String trackId) {
    state = state.where((t) => t.id != trackId).toList();
    _saveToStorage();
  }
}

/// Provider to track explicitly unliked songs (overrides YT Music cache until refresh)
final explicitlyUnlikedIdsProvider = settableProvider<Set<String>>({});

/// Check if a track is liked (from local state OR YT Music backend)
final isTrackLikedProvider = Provider.family<bool, String>((ref, trackId) {
  // First check if explicitly unliked (overrides everything)
  final explicitlyUnliked = ref.watch(explicitlyUnlikedIdsProvider);
  if (explicitlyUnliked.contains(trackId)) {
    return false;
  }

  // Check local liked songs
  final likedSongs = ref.watch(likedSongsProvider);
  if (likedSongs.any((t) => t.id == trackId)) {
    return true;
  }

  // Also check YT Music liked songs if logged in
  final authState = ref.watch(ytMusicAuthStateProvider);
  if (authState.isLoggedIn) {
    final ytLikedAsync = ref.watch(ytMusicLikedSongsProvider);

    // Check loading state
    if (ytLikedAsync.isLoading) {
      // Still loading - return false for now but will rebuild when data arrives
      return false;
    }

    final ytLikedSongs = ytLikedAsync.value ?? [];
    final isLiked = ytLikedSongs.any((t) => t.id == trackId);

    // Debug: Always log the check
    if (kDebugMode) {
      print(
        'isTrackLiked: "$trackId" -> found=$isLiked (total liked: ${ytLikedSongs.length})',
      );
    }

    return isLiked;
  }

  return false;
});

/// Centralized function to toggle like status of a track across local state,
/// YouTube Music backend, and the audio notification controls.
Future<void> toggleTrackLike({
  required dynamic ref,
  required Track track,
}) async {
  final isLiked = ref.read(isTrackLikedProvider(track.id)) as bool;
  if (isLiked) {
    ref.read(likedSongsProvider.notifier).unlike(track.id);
    ref
        .read(explicitlyUnlikedIdsProvider.notifier)
        .update((state) => {...(state as Set<String>), track.id});
  } else {
    ref.read(likedSongsProvider.notifier).like(track);
    ref
        .read(explicitlyUnlikedIdsProvider.notifier)
        .update(
          (state) =>
              (state as Set<String>).where((id) => id != track.id).toSet(),
        );
  }

  final authState = ref.read(ytMusicAuthStateProvider);
  if (authState.isLoggedIn) {
    final likeAction = ref.read(ytMusicLikeActionProvider);
    if (isLiked) {
      await likeAction.unlike(track.id);
    } else {
      await likeAction.like(track.id);
    }
    ref.invalidate(ytMusicLikedSongsProvider);
    ref.invalidate(ytMusicPlaylistProvider('LM'));
    ref.invalidate(ytMusicPlaylistProvider('VLLM'));
    ref.invalidate(ytMusicPlaylistProvider('liked'));
    try {
      HiveService.playlistsBox.delete('LM');
      HiveService.playlistsBox.delete('VLLM');
    } catch (_) {}
  } else {
    ref.invalidate(ytMusicPlaylistProvider('LM'));
    ref.invalidate(ytMusicPlaylistProvider('liked'));
  }

  // Update audioHandler notification if currently playing
  try {
    final handler = ref.read(audioHandlerProvider) as InzxAudioHandler?;
    handler?.updateLikeState(trackId: track.id, isLiked: !isLiked);
  } catch (_) {}
}

/// Provider for liked songs from YouTube Music backend
/// Returns cached liked songs with intelligent cache strategy
final likedSongsRepositoryProvider = FutureProvider<List<Track>>((ref) async {
  final repo = ref.watch(musicRepositoryProvider);
  final result = await repo.getLikedSongs();
  return result.getOrDefault([]);
});

/// Provider for recently played tracks
final recentlyPlayedProvider =
    NotifierProvider<RecentlyPlayedNotifier, List<Track>>(
      RecentlyPlayedNotifier.new,
    );

/// Notifier for recently played with local persistence for non-logged-in devices
class RecentlyPlayedNotifier extends Notifier<List<Track>> {
  static const String _storageKey = 'recently_played';
  static const int _maxRecent = 50;
  bool isLoggedIn = false;

  @override
  List<Track> build() {
    // Rebuilt, and emptied, whenever the user signs in or out.
    isLoggedIn = ref.watch(ytMusicAuthStateProvider).isLoggedIn;
    // Only non-logged-in devices persist local history,
    // as YouTube Music maintains its own cloud history when logged in.
    if (!isLoggedIn) {
      _loadFromStorage();
    }
    return [];
  }

  Future<void> _loadFromStorage() async {
    // Signing in while this loads rebuilds the provider; the local history
    // must not land in the signed-in list.
    final buildRef = ref;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!buildRef.mounted) return;
      final jsonList = prefs.getStringList(_storageKey);
      if (jsonList != null && jsonList.isNotEmpty) {
        final tracks = jsonList
            .map((j) => Track.fromJson(jsonDecode(j) as Map<String, dynamic>))
            .toList();
        state = tracks;
        return;
      }
      final jsonStr = prefs.getString(_storageKey);
      if (jsonStr != null && jsonStr.isNotEmpty) {
        final List<dynamic> list = jsonDecode(jsonStr);
        final tracks = list
            .map((j) => Track.fromJson(j as Map<String, dynamic>))
            .toList();
        state = tracks;
      }
    } catch (e) {
      if (kDebugMode) {
        print('Error loading recently played: $e');
      }
    }
  }

  Future<void> _saveToStorage() async {
    if (isLoggedIn) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonList = state.map((t) => jsonEncode(t.toJson())).toList();
      await prefs.setStringList(_storageKey, jsonList);
    } catch (e) {
      if (kDebugMode) {
        print('Error saving recently played: $e');
      }
    }
  }

  void replaceAll(List<Track> tracks) {
    final seen = <String>{};
    final normalized = <Track>[];
    for (final track in tracks) {
      if (seen.add(track.id)) {
        normalized.add(track);
      }
      if (normalized.length >= _maxRecent) break;
    }
    state = normalized;
    if (!isLoggedIn) {
      _saveToStorage();
    }
  }

  Future<void> addTrack(Track track) async {
    // Remove if already exists
    final newList = state.where((t) => t.id != track.id).toList();

    // Add to front
    newList.insert(0, track);

    // Limit size
    if (newList.length > _maxRecent) {
      newList.removeLast();
    }

    state = newList;
    if (!isLoggedIn) {
      await _saveToStorage();
    }
  }

  Future<void> removeTrack(String trackId) async {
    state = state.where((t) => t.id != trackId).toList();
    if (!isLoggedIn) {
      await _saveToStorage();
    }
  }

  Future<void> clearHistory() async {
    state = [];
    if (!isLoggedIn) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(_storageKey);
      } catch (_) {}
    }
  }
}

/// Provider for local playlists
final localPlaylistsProvider =
    NotifierProvider<LocalPlaylistsNotifier, List<Playlist>>(LocalPlaylistsNotifier.new);

/// Notifier for local playlists
class LocalPlaylistsNotifier extends Notifier<List<Playlist>> {
  @override
  List<Playlist> build() => [];

  void replaceAll(List<Playlist> playlists) {
    final seen = <String>{};
    final normalized = <Playlist>[];
    for (final playlist in playlists) {
      if (seen.add(playlist.id)) {
        normalized.add(playlist);
      }
    }
    state = normalized;
  }

  void createPlaylist(String name, {String? description}) {
    final playlist = Playlist(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      title: name,
      description: description,
      isLocal: true,
      tracks: [],
      trackCount: 0,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );
    state = [playlist, ...state];
  }

  void deletePlaylist(String playlistId) {
    state = state.where((p) => p.id != playlistId).toList();
  }

  void renamePlaylist(String playlistId, String newName) {
    state = state.map((p) {
      if (p.id == playlistId) {
        return p.copyWith(title: newName, updatedAt: DateTime.now());
      }
      return p;
    }).toList();
  }

  void addTrackToPlaylist(String playlistId, Track track) {
    state = state.map((p) {
      if (p.id == playlistId) {
        final List<Track> tracks = [...(p.tracks ?? <Track>[]), track];
        return p.copyWith(
          tracks: tracks,
          trackCount: tracks.length,
          updatedAt: DateTime.now(),
        );
      }
      return p;
    }).toList();
  }

  void removeTrackFromPlaylist(String playlistId, String trackId) {
    state = state.map((p) {
      if (p.id == playlistId) {
        final tracks = (p.tracks ?? []).where((t) => t.id != trackId).toList();
        return p.copyWith(
          tracks: tracks,
          trackCount: tracks.length,
          updatedAt: DateTime.now(),
        );
      }
      return p;
    }).toList();
  }
}

/// Provider for shuffle state
final shuffleEnabledProvider = Provider<bool>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.shuffleEnabled) ?? false;
});

/// Provider for repeat/loop mode
final loopModeProvider = Provider<LoopMode>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.loopMode) ?? LoopMode.off;
});

/// Provider for audio quality setting
final audioQualityProvider = Provider<AudioQuality>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.audioQuality) ?? AudioQuality.max;
});

/// Provider for "pre-cache on Wi-Fi only" setting
final streamCacheWifiOnlyProvider = Provider<bool>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.streamCacheWifiOnly) ?? false;
});

/// Provider for stream byte-cache size limit in MB
final streamCacheSizeLimitMbProvider = Provider<int>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.streamCacheSizeLimitMb) ??
      kDefaultStreamCacheSizeLimitMb;
});

/// Provider for max concurrent stream pre-cache downloads
final streamCacheMaxConcurrentProvider = Provider<int>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.streamCacheMaxConcurrent) ??
      player.kDefaultStreamCacheMaxConcurrent;
});

/// Provider for crossfade duration in milliseconds
final crossfadeDurationMsProvider = Provider<int>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.crossfadeDurationMs) ??
      player.kDefaultCrossfadeDurationMs;
});

/// Trigger provider to refresh cache usage reads
final streamAudioCacheRefreshProvider = settableProvider<int>(0);

/// Provider for current stream byte-cache usage (bytes)
final streamAudioCacheUsageBytesProvider = FutureProvider<int>((ref) async {
  ref.watch(streamAudioCacheRefreshProvider);
  final playerService = ref.watch(audioPlayerServiceProvider);
  return playerService.getStreamAudioCacheSizeBytes();
});

/// Provider for playback speed
final playbackSpeedProvider = Provider<double>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.speed) ?? 1.0;
});

/// Provider for current stream quality info
final streamQualityInfoProvider = Provider<String>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.qualityInfo) ?? '';
});

/// Provider for current playback data (stream info)
final currentPlaybackDataProvider = Provider<PlaybackData?>((ref) {
  final state = ref.watch(playbackStateProvider);
  return state.whenOrNull(data: (s) => s.currentPlaybackData);
});

/// Whether the playing track is being moved onto its lossless copy right
/// now (a copy was found and the mid-song hand-over is under way).
final losslessUpgradingProvider = StreamProvider<bool>((ref) {
  final playerService = ref.watch(audioPlayerServiceProvider);
  return Rx.combineLatest2<String?, player.PlaybackState, bool>(
    playerService.losslessUpgradingStream,
    playerService.stateStream,
    (id, state) => id != null && id == state.currentTrack?.id,
  ).distinct();
});

/// True while Auto is moving the song onto a lower-quality copy.
final qualityDowngradingProvider = StreamProvider<bool>((ref) {
  return ref.watch(audioPlayerServiceProvider).qualityDowngradingStream;
});

/// Provider for cache management operations
/// Use this to get cache stats, cleanup expired entries, or clear cache
final cacheManagementProvider = Provider<CacheManager>((ref) {
  final repo = ref.watch(musicRepositoryProvider);
  return CacheManager(repo);
});

/// Manager for cache operations
class CacheManager {
  final MusicRepository _repo;

  CacheManager(this._repo);

  /// Get current cache statistics
  Future<CacheStats> getCacheStats() async {
    final result = await _repo.getCacheStats();
    return result.getOrThrow();
  }

  /// Clean up expired cache entries (TTL-based)
  Future<void> cleanupExpiredCache() async {
    await _repo.cleanupExpiredCache();
  }

  /// Clear all cached data
  Future<void> clearAllCache() async {
    await _repo.clearAllCache();
  }
}
