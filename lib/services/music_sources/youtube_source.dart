import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';
import '../../models/track.dart';
import '../storage/storage_service.dart';
import 'music_source.dart';
import 'jamendo_source.dart';
import '../audio/audio_url_resolver.dart';

class _CachedStream {
  final String url;
  final DateTime expiry;
  final DateTime created;

  _CachedStream({required this.url, required this.expiry})
      : created = DateTime.now();

  bool get isExpired => DateTime.now().isAfter(expiry);

  /// Returns true if the cached URL is "stale" — older than the given duration.
  /// Even if not technically expired, stale URLs are risky for playback.
  bool isOlderThan(Duration duration) =>
      DateTime.now().difference(created) > duration;
}

class YouTubeSource implements MusicSource {
  static final YouTubeSource instance = YouTubeSource._();
  YouTubeSource._();
  factory YouTubeSource() => instance;

  static YoutubeExplode? _client;
  static YoutubeExplode get _yt => _client ??= YoutubeExplode();

  static void resetClient() {
    try {
      _client?.close();
    } catch (_) {}
    _client = null;
  }

  // Stream URL cache with 30-minute TTL (YouTube streaming URLs expire unpredictably,
  // and stale URLs cause 403 Forbidden errors on ExoPlayer)
  final Map<String, _CachedStream> _streamCache = {};

  @override
  String get name => 'YouTube';

  // Keyword blacklist to avoid non-music videos (PRD §8.3)
  static const List<String> _blacklistedKeywords = [
    'tutorial',
    'reaction',
    'review',
    'how to',
    'unboxing',
    'vlog',
    'gameplay',
    '1 hour',
    '10 hours',
    '1 hr',
    'podcast',
    'interview',
    'talk show',
    'audiobook',
    'speed build',
    'full episode',
    'poem',
    'poetry',
    'recitation',
    'shayari',
    'speech',
  ];

  static const List<String> _invidiousMirrors = [
    'https://invidious.f5.si',
    'https://inv.nadeko.net',
    'https://invidious.nerdvpn.de',
    'https://invidious.drgns.space',
  ];

  @override
  Future<List<Track>> searchTracks(String query, {String? genreOverride}) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return getTrendingTracks();

    if (kIsWeb) {
      return await _searchTracksWeb(trimmed, genreOverride: genreOverride);
    }

    print('[AURA-YT] Searching YouTube for: "$trimmed"');

    // Primary strategy: fast InnerTube WEB search (~300ms, avoids HTML scraping timeouts)
    try {
      final innerTubeTracks = await _searchInnerTube(trimmed, genreOverride: genreOverride);
      if (innerTubeTracks.isNotEmpty) {
        print('[AURA-YT] InnerTube search found ${innerTubeTracks.length} tracks for: "$trimmed"');
        return innerTubeTracks;
      }
    } catch (e) {
      print('[AURA-YT] InnerTube search notice for "$trimmed": $e');
    }

    // Secondary fallback: youtube_explode_dart HTML search
    try {
      final searchResults = await _yt.search
          .search(trimmed)
          .timeout(const Duration(seconds: 6));

      final tracks = <Track>[];
      for (final video in searchResults) {
        if (_shouldSkipVideo(video, trimmed)) continue;

        final track = _videoToTrack(video, genreOverride: genreOverride);
        if (track != null) {
          tracks.add(track);
          if (tracks.length >= 25) break;
        }
      }

      print('[AURA-YT] Fallback search found ${tracks.length} music tracks for: "$trimmed"');
      return tracks;
    } catch (e) {
      print('[AURA-YT] Search error for "$trimmed": $e');
      return [];
    }
  }

  Future<List<Track>> _searchInnerTube(String query, {String? genreOverride}) async {
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 5),
      receiveTimeout: const Duration(seconds: 5),
    ));
    final response = await dio.post(
      'https://www.youtube.com/youtubei/v1/search?prettyPrint=false',
      data: {
        'context': {
          'client': {
            'clientName': 'WEB',
            'clientVersion': '2.20250312.04.00',
            'hl': 'en',
            'gl': 'IN',
          }
        },
        'query': query,
      },
      options: Options(headers: const {'Content-Type': 'application/json'}),
    );
    if (response.statusCode != 200 || response.data is! Map) return [];

    final contents = response.data['contents']?['twoColumnSearchResultsRenderer']
            ?['primaryContents']?['sectionListRenderer']?['contents'] as List? ??
        [];
    final tracks = <Track>[];
    final seenIds = <String>{};
    final queryLower = query.toLowerCase();

    for (final sec in contents) {
      final items = sec?['itemSectionRenderer']?['contents'] as List? ?? [];
      for (final item in items) {
        final vr = item?['videoRenderer'];
        if (vr is! Map) continue;
        final videoId = vr['videoId']?.toString() ?? '';
        if (videoId.isEmpty || !seenIds.add(videoId)) continue;

        final titleRuns = vr['title']?['runs'] as List?;
        final rawTitle = titleRuns?.map((r) => r['text']?.toString() ?? '').join() ?? '';
        final ownerRuns = vr['ownerText']?['runs'] as List?;
        final author = ownerRuns?.map((r) => r['text']?.toString() ?? '').join() ?? 'YouTube';
        final lengthText = vr['lengthText']?['simpleText']?.toString() ?? '';
        if (rawTitle.isEmpty || lengthText.isEmpty) continue; // skip live streams/channels

        final durationSec = _parseDurationText(lengthText);
        if (durationSec != null && (durationSec < 45 || durationSec > 900)) continue;

        final titleLower = rawTitle.toLowerCase();
        bool blacklisted = false;
        for (final kw in _blacklistedKeywords) {
          if (titleLower.contains(kw) && !queryLower.contains(kw)) {
            blacklisted = true;
            break;
          }
        }
        if (blacklisted) continue;

        final parsed = _parseTitleAndArtist(rawTitle, author);
        tracks.add(Track(
          id: 'yt_$videoId',
          title: parsed.title,
          artist: parsed.artist,
          album: 'YouTube',
          duration: durationSec != null ? _formatDuration(durationSec) : '3:30',
          artworkUrl: 'https://i.ytimg.com/vi/$videoId/hqdefault.jpg',
          audioUrl: '',
          genre: (genreOverride != null && genreOverride.isNotEmpty) ? genreOverride : 'YouTube',
          source: 'youtube',
          youtubeVideoId: videoId,
        ));
        if (tracks.length >= 25) return tracks;
      }
    }
    return tracks;
  }

  int? _parseDurationText(String text) {
    final parts = text.trim().split(':').map(int.tryParse).toList();
    if (parts.any((p) => p == null)) return null;
    if (parts.length == 2) return (parts[0]! * 60) + parts[1]!;
    if (parts.length == 3) return (parts[0]! * 3600) + (parts[1]! * 60) + parts[2]!;
    return null;
  }

  Future<List<Track>> _searchTracksWeb(String query, {String? genreOverride}) async {
    print('[AURA-YT-WEB] Searching via CORS API for: "$query"');
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 5),
      receiveTimeout: const Duration(seconds: 5),
    ));

    for (final mirror in _invidiousMirrors) {
      try {
        final url = '$mirror/api/v1/search?q=${Uri.encodeComponent(query)}&type=video';
        final response = await dio.get(url);
        if (response.statusCode == 200 && response.data is List) {
          final list = response.data as List;
          final tracks = <Track>[];
          for (final item in list) {
            if (item is! Map) continue;
            final videoId = item['videoId']?.toString() ?? '';
            final rawTitle = item['title']?.toString() ?? '';
            final author = item['author']?.toString() ?? '';
            final lengthSeconds = item['lengthSeconds'] as int? ?? 210;

            if (videoId.isEmpty || rawTitle.isEmpty) continue;
            final parsed = _parseTitleAndArtist(rawTitle, author);

            tracks.add(Track(
              id: 'yt_$videoId',
              title: parsed.title,
              artist: parsed.artist,
              album: 'YouTube',
              duration: _formatDuration(lengthSeconds),
              artworkUrl: 'https://i.ytimg.com/vi/$videoId/hqdefault.jpg',
              audioUrl: '',
              genre: (genreOverride != null && genreOverride.isNotEmpty) ? genreOverride : 'YouTube',
              source: 'youtube',
              youtubeVideoId: videoId,
            ));
            if (tracks.length >= 25) break;
          }
          if (tracks.isNotEmpty) {
            print('[AURA-YT-WEB] Found ${tracks.length} tracks via $mirror');
            return tracks;
          }
        }
      } catch (e) {
        print('[AURA-YT-WEB] Mirror $mirror search notice: $e');
      }
    }

    // Fallback: search via JioSaavn which has full CORS support on web
    print('[AURA-YT-WEB] Invidious mirrors unavailable, falling back to JioSaavn for: "$query"');
    try {
      return await JamendoSource().searchTracks(query);
    } catch (_) {
      return [];
    }
  }

  @override
  Future<List<Track>> getTrendingTracks() async {
    try {
      final preferredLangs = StorageService.getPreferredLanguages();
      String query = 'latest trending songs';
      String? genreOverride;
      if (preferredLangs.isNotEmpty) {
        genreOverride = preferredLangs.first.toUpperCase();
        query = 'latest ${preferredLangs.first} songs';
      }
      return await searchTracks(query, genreOverride: genreOverride);
    } catch (e) {
      print('[AURA-YT] getTrendingTracks error: $e');
      return [];
    }
  }

  @override
  Future<List<Track>> getTracksByGenre(String genre) async {
    try {
      final clean = genre.replaceAll(RegExp(r'\bhits\b', caseSensitive: false), '').trim();
      final effective = clean.isNotEmpty ? clean : genre.trim();
      final overrideGenre = (effective.toLowerCase() == 'all' || effective.isEmpty)
          ? null
          : effective.toUpperCase();
      final query = overrideGenre == null
          ? 'latest trending songs'
          : 'latest $effective songs';
      return await searchTracks(query, genreOverride: overrideGenre);
    } catch (e) {
      print('[AURA-YT] getTracksByGenre error: $e');
      return [];
    }
  }

  @override
  Future<List<Track>> getDynamicRecommendations() async {
    try {
      final sessionCtx = StorageService.getSessionContext();
      final sessionGenre = (sessionCtx['genre'] ?? '').trim();
      final sessionArtist = (sessionCtx['artist'] ?? '').trim();
      if (sessionGenre.isNotEmpty && sessionGenre != 'INDIAN' && sessionGenre != 'YOUTUBE') {
        final query = sessionArtist.isNotEmpty
            ? '$sessionArtist $sessionGenre songs'
            : 'latest $sessionGenre songs';
        return await searchTracks(query, genreOverride: sessionGenre.toUpperCase());
      }
      final history = StorageService.getListeningHistory();
      if (history.isNotEmpty) {
        final last = history.first;
        final artist = last['artist']?.toString() ?? '';
        final genre = last['genre']?.toString() ?? '';
        final cleanGenre = genre.toUpperCase();
        if (artist.isNotEmpty && cleanGenre.isNotEmpty && cleanGenre != 'YOUTUBE') {
          return await searchTracks('$artist $genre songs', genreOverride: cleanGenre);
        } else if (artist.isNotEmpty) {
          return await searchTracks('$artist latest songs');
        } else if (genre.isNotEmpty) {
          return await searchTracks('latest $genre songs', genreOverride: cleanGenre);
        }
      }
      return await getTrendingTracks();
    } catch (e) {
      print('[AURA-YT] getDynamicRecommendations error: $e');
      return [];
    }
  }

  @override
  Future<List<Track>> getContextualRecommendations(Track currentTrack) async {
    final cleanGenre = currentTrack.genre.trim().toUpperCase();
    final hasLang = cleanGenre.isNotEmpty &&
        cleanGenre != 'YOUTUBE' &&
        cleanGenre != 'INDIAN' &&
        cleanGenre != 'UNKNOWN';
    final genreOverride = hasLang ? cleanGenre : null;
    final artist = currentTrack.artist.split(',').first.trim();

    if (kIsWeb) {
      final query = artist.isNotEmpty && artist != 'Unknown Artist'
          ? (hasLang ? '$artist $cleanGenre songs' : '$artist latest songs')
          : (hasLang ? 'latest $cleanGenre hits' : '${currentTrack.title} similar songs');
      return await searchTracks(query, genreOverride: genreOverride);
    }
    try {
      // Search by artist & language/genre preserving active track language (~300ms via InnerTube).
      final query = artist.isNotEmpty && artist != 'Unknown Artist'
          ? (hasLang ? '$artist $cleanGenre songs' : '$artist latest songs')
          : (hasLang ? 'latest $cleanGenre hits' : '${currentTrack.title} similar songs');
      return await searchTracks(query, genreOverride: genreOverride);
    } catch (e) {
      print('[AURA-YT] getContextualRecommendations error: $e');
      return [];
    }
  }

  @override
  Future<String?> getStreamUrl(Track track) async {
    final videoIdStr = track.youtubeVideoId ?? _extractVideoIdFromTrackId(track.id);
    if (videoIdStr == null || videoIdStr.isEmpty) {
      print('[AURA-YT] getStreamUrl: No YouTube video ID found for track "${track.title}"');
      return null;
    }

    // Check cache — only use if fresh (< 20 minutes old)
    final cached = _streamCache[videoIdStr];
    if (cached != null && !cached.isExpired && !cached.isOlderThan(const Duration(minutes: 20))) {
      print('[AURA-YT] getStreamUrl: Cache HIT for video $videoIdStr (age: ${DateTime.now().difference(cached.created).inMinutes}m)');
      return cached.url;
    }

    // Cache is stale or missing — resolve fresh
    if (cached != null) {
      print('[AURA-YT] getStreamUrl: Cache STALE for video $videoIdStr (age: ${DateTime.now().difference(cached.created).inMinutes}m), refreshing...');
      _streamCache.remove(videoIdStr);
    }

    print('[AURA-YT] Resolving fresh audio stream for video: $videoIdStr ("${track.title}")');
    try {
      return await _fetchStreamWithRetry(videoIdStr, track: track);
    } catch (e) {
      print('[AURA-YT] Failed to resolve stream for $videoIdStr: $e');
      // Reset client in case of corrupted connection
      resetClient();
      return null;
    }
  }

  /// Always resolves a fresh stream URL, bypassing any cache.
  /// Use this for immediate playback to avoid 403 errors from stale URLs.
  Future<String?> getFreshStreamUrl(Track track) async {
    final videoIdStr = track.youtubeVideoId ?? _extractVideoIdFromTrackId(track.id);
    if (videoIdStr == null || videoIdStr.isEmpty) return null;

    // Invalidate any existing cache entry
    _streamCache.remove(videoIdStr);

    print('[AURA-YT] getFreshStreamUrl: Force-resolving stream for $videoIdStr ("${track.title}")');
    try {
      return await _fetchStreamWithRetry(videoIdStr, track: track);
    } catch (e) {
      print('[AURA-YT] getFreshStreamUrl failed for $videoIdStr: $e');
      resetClient();
      return null;
    }
  }

  void invalidateCache(String videoId) {
    _streamCache.remove(videoId);
  }

  void clearAllCache() {
    _streamCache.clear();
  }

  static const String _iosInnerTubeUa =
      'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)';

  Future<String?> _fetchStreamInnerTubeIos(String videoIdStr) async {
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 5),
      receiveTimeout: const Duration(seconds: 5),
      validateStatus: (_) => true,
    ));

    try {
      final res = await dio.post(
        'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
        data: {
          'context': {
            'client': {
              'clientName': 'IOS',
              'clientVersion': '20.10.4',
              'deviceMake': 'Apple',
              'deviceModel': 'iPhone16,2',
              'userAgent': _iosInnerTubeUa,
              'hl': 'en',
              'gl': 'US',
              'osName': 'iOS',
              'osVersion': '18.3.2.22D82',
            }
          },
          'videoId': videoIdStr,
          'contentCheckOk': true,
          'racyCheckOk': true,
        },
        options: Options(headers: const {
          'User-Agent': _iosInnerTubeUa,
          'Content-Type': 'application/json',
        }),
      );

      if (res.statusCode != 200 || res.data is! Map) return null;
      final data = res.data as Map;
      final status = data['playabilityStatus']?['status']?.toString();
      if (status != 'OK') {
        print('[AURA-YT] InnerTube IOS playability=$status for $videoIdStr');
        return null;
      }

      final sd = data['streamingData'] as Map?;
      if (sd == null) return null;
      final adaptive = (sd['adaptiveFormats'] as List? ?? []).whereType<Map>().toList();
      final muxed = (sd['formats'] as List? ?? []).whereType<Map>().toList();

      final candidates = <Map>[];
      // Prefer itag 140 (128kbps AAC-LC in audio/mp4 — playable on Android & iOS)
      final itag140 = adaptive.where((f) => f['itag'] == 140).firstOrNull;
      if (itag140 != null) candidates.add(itag140);
      // Other audio/mp4 streams
      candidates.addAll(
        adaptive.where((f) {
          final mime = f['mimeType']?.toString().toLowerCase() ?? '';
          return f['itag'] != 140 && mime.startsWith('audio/mp4');
        }),
      );
      // Progressive itag 18 muxed MP4
      final itag18 = muxed.where((f) => f['itag'] == 18).firstOrNull;
      if (itag18 != null) candidates.add(itag18);
      // Last-resort Opus WebM audio
      candidates.addAll(
        adaptive.where((f) {
          final mime = f['mimeType']?.toString().toLowerCase() ?? '';
          return mime.startsWith('audio/webm');
        }),
      );

      for (final f in candidates) {
        final streamUrl = f['url']?.toString();
        if (streamUrl == null || streamUrl.isEmpty) continue;
        // Verify with bounded byte-range probe (googlevideo blocks plain/open-ended GET with 403)
        final probe = await dio.get(
          streamUrl,
          options: Options(
            responseType: ResponseType.bytes,
            headers: const {'Range': 'bytes=0-64'},
          ),
        );
        if (probe.statusCode == 200 || probe.statusCode == 206) {
          _streamCache[videoIdStr] = _CachedStream(
            url: streamUrl,
            expiry: DateTime.now().add(const Duration(minutes: 30)),
          );
          print('[AURA-YT] InnerTube IOS resolved itag=${f['itag']} (${f['mimeType']}) for $videoIdStr');
          return streamUrl;
        }
      }
    } catch (e) {
      print('[AURA-YT] InnerTube IOS error for $videoIdStr: $e');
    }
    return null;
  }

  Future<String?> _fetchStreamWithRetry(String videoIdStr, {int retryCount = 0, Track? track}) async {
    if (kIsWeb) {
      return await _fetchStreamWeb(videoIdStr, track: track);
    }

    // 1. Primary fast path: Direct InnerTube IOS client + chunked-range verified URL.
    final innerTubeUrl = await _fetchStreamInnerTubeIos(videoIdStr);
    if (innerTubeUrl != null && innerTubeUrl.isNotEmpty) {
      return innerTubeUrl;
    }

    // 2. Secondary fallback: youtube_explode_dart tv/androidSdkless clients.
    for (int attempt = 0; attempt <= retryCount; attempt++) {
      try {
        final videoId = VideoId(videoIdStr);
        final manifest = await _yt.videos.streamsClient
            .getManifest(videoId, ytClients: [YoutubeApiClient.tv, YoutubeApiClient.androidSdkless])
            .timeout(const Duration(seconds: 5));

        final progressiveStreams = manifest.muxed.toList();
        if (progressiveStreams.isNotEmpty) {
          final itag18 = progressiveStreams.where((s) => s.tag == 18).firstOrNull;
          final selected = itag18 ?? (progressiveStreams..sort((a, b) => a.bitrate.compareTo(b.bitrate))).first;
          final streamUrl = selected.url.toString();

          _streamCache[videoIdStr] = _CachedStream(
            url: streamUrl,
            expiry: DateTime.now().add(const Duration(minutes: 30)),
          );

          print('[AURA-YT] Resolved progressive stream (itag ${selected.tag}) for $videoIdStr');
          return streamUrl;
        }

        final audioStreams = manifest.audioOnly;
        if (audioStreams.isNotEmpty) {
          final mp4Streams = audioStreams.where((s) => s.container.name.toLowerCase() == 'mp4').toList();
          final bestAudio = mp4Streams.isNotEmpty
              ? mp4Streams.withHighestBitrate()
              : audioStreams.withHighestBitrate();
          final streamUrl = bestAudio.url.toString();

          _streamCache[videoIdStr] = _CachedStream(
            url: streamUrl,
            expiry: DateTime.now().add(const Duration(minutes: 30)),
          );

          print('[AURA-YT] Resolved fallback audio stream (${bestAudio.container.name}, ${bestAudio.bitrate}) for $videoIdStr');
          return streamUrl;
        }
      } catch (e) {
        print('[AURA-YT] Stream attempt $attempt failed for $videoIdStr: $e');
        if (attempt < retryCount) {
          resetClient();
          await Future.delayed(const Duration(milliseconds: 300));
        }
      }
    }

    // 3. Tertiary fallback: parallel Invidious mirrors + JioSaavn title/artist resolution
    resetClient();
    return await _fetchStreamWeb(videoIdStr, track: track);
  }

  Future<String?> _fetchStreamWeb(String videoIdStr, {Track? track}) async {
    print('[AURA-YT-WEB] Resolving stream for video $videoIdStr');
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 3),
      receiveTimeout: const Duration(seconds: 3),
    ));

    // Query mirrors concurrently so dead mirrors do not stall playback.
    final mirrorResults = await Future.wait(
      _invidiousMirrors.map((mirror) async {
        try {
          final url = '$mirror/api/v1/videos/$videoIdStr';
          final response = await dio.get(url);
          if (response.statusCode == 200 && response.data is Map) {
            final data = response.data as Map;
            final adaptive = data['adaptiveFormats'] as List? ?? [];

            String? chosenUrl;
            int highestBitrate = 0;

            for (final f in adaptive) {
              if (f is! Map) continue;
              final type = f['type']?.toString().toLowerCase() ?? '';
              final fUrl = f['url']?.toString() ?? '';
              final bitrate = int.tryParse(f['bitrate']?.toString() ?? '') ?? 0;

              if (type.contains('audio') && fUrl.isNotEmpty) {
                if (chosenUrl == null || bitrate > highestBitrate) {
                  chosenUrl = fUrl;
                  highestBitrate = bitrate;
                }
              }
            }

            if (chosenUrl != null && chosenUrl.isNotEmpty) {
              print('[AURA-YT-WEB] Resolved audio stream from $mirror');
              return chosenUrl;
            }
          }
        } catch (e) {
          print('[AURA-YT-WEB] Mirror $mirror stream notice: $e');
        }
        return null;
      }),
    );

    final mirrorUrl = mirrorResults.whereType<String>().firstOrNull;
    if (mirrorUrl != null && mirrorUrl.isNotEmpty) {
      _streamCache[videoIdStr] = _CachedStream(
        url: mirrorUrl,
        expiry: DateTime.now().add(const Duration(minutes: 20)),
      );
      return mirrorUrl;
    }

    // Fallback: resolve via JioSaavn CDN by title/artist if available
    if (track != null && track.title.isNotEmpty) {
      print('[AURA-YT-WEB] Invidious mirrors failed, resolving via AudioUrlResolver for "${track.title}"');
      final fallbackUrl = await AudioUrlResolver.instance.resolveAudioUrl(
        track.copyWith(id: '', source: 'jiosaavn', audioUrl: ''),
        forceFresh: true,
      );
      if (fallbackUrl != null && fallbackUrl.isNotEmpty) {
        return fallbackUrl;
      }
    }

    return null;
  }

  bool _shouldSkipVideo(Video video, String searchQuery) {
    // Skip live streams
    if (video.isLive) return true;

    // Video duration filter (PRD §8.3): 45s to 900s (15 mins)
    final dur = video.duration;
    if (dur != null) {
      if (dur.inSeconds < 45 || dur.inSeconds > 900) {
        return true;
      }
    }

    final titleLower = video.title.toLowerCase();
    final queryLower = searchQuery.toLowerCase();

    // Blacklist filter (skip if query doesn't explicitly look for it)
    for (final keyword in _blacklistedKeywords) {
      if (titleLower.contains(keyword) && !queryLower.contains(keyword)) {
        return true;
      }
    }

    return false;
  }

  Track? _videoToTrack(Video video, {String? genreOverride}) {
    final videoId = video.id.value;
    if (videoId.isEmpty) return null;

    final parsed = _parseTitleAndArtist(video.title, video.author);

    // Thumbnail selection
    String artwork = '';
    try {
      final thumbs = video.thumbnails;
      artwork = thumbs.highResUrl.isNotEmpty
          ? thumbs.highResUrl
          : (thumbs.mediumResUrl.isNotEmpty
              ? thumbs.mediumResUrl
              : thumbs.lowResUrl);
    } catch (_) {}
    if (artwork.isEmpty) {
      artwork = 'https://i.ytimg.com/vi/$videoId/hqdefault.jpg';
    }

    final durationSeconds = video.duration?.inSeconds ?? 210;
    final durationStr = _formatDuration(durationSeconds);

    return Track(
      id: 'yt_$videoId',
      title: parsed.title,
      artist: parsed.artist,
      album: 'YouTube',
      duration: durationStr,
      artworkUrl: artwork,
      audioUrl: '', // lazily resolved on stream
      genre: (genreOverride != null && genreOverride.isNotEmpty) ? genreOverride : 'YouTube',
      source: 'youtube',
      youtubeVideoId: videoId,
    );
  }

  _TitleArtist _parseTitleAndArtist(String rawTitle, String channelName) {
    String cleanTitle = _cleanVideoTitle(rawTitle);
    String artist = channelName;

    // Check if title is formatted as "Artist - Title" or "Artist – Title"
    final hyphenDelimiters = [' - ', ' – ', ' — ', ' // '];
    for (final delimiter in hyphenDelimiters) {
      if (cleanTitle.contains(delimiter)) {
        final parts = cleanTitle.split(delimiter);
        if (parts.length >= 2) {
          final possibleArtist = parts[0].trim();
          final possibleTitle = parts.sublist(1).join(delimiter).trim();
          if (possibleArtist.isNotEmpty && possibleTitle.isNotEmpty) {
            artist = possibleArtist;
            cleanTitle = possibleTitle;
            break;
          }
        }
      }
    }

    // Clean channel name clutter (e.g. " - Topic", "VEVO")
    artist = artist
        .replaceAll(RegExp(r'\s*-\s*Topic$', caseSensitive: false), '')
        .replaceAll(RegExp(r'VEVO$', caseSensitive: false), '')
        .trim();

    if (artist.isEmpty) artist = channelName;
    if (cleanTitle.isEmpty) cleanTitle = rawTitle;

    return _TitleArtist(title: cleanTitle, artist: artist);
  }

  String _cleanVideoTitle(String title) {
    String cleaned = title;

    // Remove bracketed/parenthesized noise (Official Video, Lyrics, etc.)
    final noisePatterns = [
      RegExp(
        r'\s*[\(\[]\s*(official\s*(music\s*)?video|official\s*audio|music\s*video|lyric\s*video|lyrics|audio|visualizer|4k|hd|hq|extended|clean|explicit|prod\.[^\)\]]*)\s*[\)\]]',
        caseSensitive: false,
      ),
      RegExp(
        r'\s*\|\s*(official\s*(music\s*)?video|full\s*song|official\s*audio|audio\s*song).*$',
        caseSensitive: false,
      ),
      RegExp(r'^\s*official\s*audio\s*:\s*', caseSensitive: false),
    ];

    for (final pattern in noisePatterns) {
      cleaned = cleaned.replaceAll(pattern, '');
    }

    return cleaned.trim();
  }

  String? _extractVideoIdFromTrackId(String trackId) {
    if (trackId.startsWith('yt_')) {
      return trackId.substring(3);
    }
    return null;
  }

  String _formatDuration(int seconds) {
    final minutes = seconds ~/ 60;
    final remainingSeconds = seconds % 60;
    return '$minutes:${remainingSeconds.toString().padLeft(2, '0')}';
  }
}

class _TitleArtist {
  final String title;
  final String artist;
  _TitleArtist({required this.title, required this.artist});
}
