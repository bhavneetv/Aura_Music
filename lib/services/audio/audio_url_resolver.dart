import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import '../../models/track.dart';
import 'des_cipher.dart';

/// Multi-strategy audio URL resolver.
/// Primary strategy: Direct JioSaavn API song details lookup + DES decryption
/// with key 38346591 which yields live 200 OK CDN URLs.
class AudioUrlResolver {
  static final AudioUrlResolver instance = AudioUrlResolver._();
  AudioUrlResolver._();

  static const String _jiosaavnDesKey = '38346591';

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 4),
    receiveTimeout: const Duration(seconds: 4),
    sendTimeout: const Duration(seconds: 3),
    headers: kIsWeb
        ? null
        : {
            'User-Agent':
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/121.0.0.0 Safari/537.36',
          },
  ));

  // Search API mirrors for re-search fallback (excludes saavn-api search which returns static Hindi songs)
  static const List<String> _searchMirrors = [
    'https://saavn.sumit.co/api',
    'https://jiosaavn-api-beta.vercel.app',
    'https://jiosaavn-api-unofficial.vercel.app',
  ];

  /// Resolves a working audio URL for the given track.
  Future<String?> resolveAudioUrl(Track track, {bool forceFresh = false}) async {
    print('[AURA-RESOLVER] resolveAudioUrl for: "${track.title}" (id: ${track.id}) forceFresh=$forceFresh');

    // Strategy 1: Direct Song ID lookup on official JioSaavn API with DES decryption
    if (track.id.isNotEmpty && !track.id.startsWith('yt_')) {
      final songByIdUrl = await _tryGetSongById(track.id);
      if (songByIdUrl != null) {
        print('[AURA-RESOLVER] Strategy 1 SUCCESS: Got live decrypted URL from song ID lookup');
        return songByIdUrl;
      }
    }

    // Strategy 2: Original URL if it's already a direct CDN link and not forceFresh
    if (!forceFresh && _isDirectCdnLink(track.audioUrl)) {
      print('[AURA-RESOLVER] Strategy 2: Checking existing CDN link');
      String url = track.audioUrl;
      if (url.contains('saavncdn.com') && url.contains('_320.')) {
        url = url.replaceAll('_320.', '_160.');
      }
      if (await _isUrlPlayable(url)) {
        return url;
      }
    }

    // Strategy 3: Re-search by title+artist on official JioSaavn API & mirrors
    final candidates = await _collectCandidateUrls(track);
    if (candidates.isNotEmpty) {
      final validUrl = await _findFirstPlayableUrl(candidates);
      if (validUrl != null) {
        print('[AURA-RESOLVER] Strategy 3 SUCCESS: Got validated URL from re-search');
        return validUrl;
      }
    }

    // Strategy 4: Return original URL as last resort if not forceFresh
    if (!forceFresh && track.audioUrl.startsWith('http')) {
      print('[AURA-RESOLVER] Returning original URL as last resort');
      String url = track.audioUrl;
      if (url.contains('saavncdn.com') && url.contains('_320.')) {
        url = url.replaceAll('_320.', '_160.');
      }
      return url;
    }

    print('[AURA-RESOLVER] ALL strategies FAILED for: "${track.title}"');
    return null;
  }

  /// Resolves audio URLs for a list of tracks in bounded parallel batches.
  Future<List<Track>> resolveAll(List<Track> tracks, {int concurrency = 4}) async {
    if (tracks.isEmpty) return [];
    final List<Track> resolved = List<Track>.from(tracks);
    for (int start = 0; start < tracks.length; start += concurrency) {
      final end = (start + concurrency < tracks.length) ? start + concurrency : tracks.length;
      await Future.wait(
        List.generate(end - start, (offset) async {
          final i = start + offset;
          final track = tracks[i];
          if (_isDirectCdnLink(track.audioUrl) && !track.audioUrl.contains('_320.')) {
            return;
          }
          try {
            final url = await resolveAudioUrl(track).timeout(const Duration(seconds: 6));
            if (url != null && url.isNotEmpty) {
              resolved[i] = track.copyWith(audioUrl: url);
            }
          } catch (_) {}
        }),
      );
    }
    return resolved;
  }

  // ── Strategy 1: Direct JioSaavn API Song ID Lookup + DES Decryption ──────────────

  Future<String?> _tryGetSongById(String trackId) async {
    // 1. Primary: Direct JioSaavn official API + DES Decryption (skip on web due to CORS)
    if (!kIsWeb) {
      try {
        final directUrl = 'https://www.jiosaavn.com/api.php?__call=song.getDetails&pids=${Uri.encodeComponent(trackId)}&_format=json&_marker=0&api_version=4';
        print('[AURA-RESOLVER] Trying direct JioSaavn API: $directUrl');
        final response = await _dio.get(directUrl);
        if (response.statusCode == 200 && response.data != null) {
          dynamic data = response.data;
          if (data is String) {
            try { data = jsonDecode(data); } catch (_) {}
          }
          final cdnUrl = _extractAndDecryptFromJioSaavnData(data, trackId);
          if (cdnUrl != null && cdnUrl.isNotEmpty) {
            if (await _isUrlPlayable(cdnUrl)) {
              print('[AURA-RESOLVER] ✓ Official JioSaavn DES Decrypted URL verified: $cdnUrl');
              return cdnUrl;
            }
          }
        }
      } catch (e) {
        print('[AURA-RESOLVER] Direct JioSaavn API error: $e');
      }
    }

    // 2. Secondary: Fallback Vercel API mirrors (CORS enabled)
    final endpoints = [
      'https://saavn.sumit.co/api/songs?ids=$trackId',
      'https://jiosaavn-api-beta.vercel.app/songs?id=$trackId',
      'https://jiosaavn-api-unofficial.vercel.app/songs?id=$trackId',
    ];

    for (final url in endpoints) {
      try {
        print('[AURA-RESOLVER] Trying mirror song ID lookup: $url');
        final response = await _dio.get(url);
        if (response.statusCode == 200 && response.data != null) {
          final cdnUrl = _extractCdnUrlFromData(response.data);
          if (cdnUrl != null && _isDirectCdnLink(cdnUrl)) {
            if (await _isUrlPlayable(cdnUrl)) {
              return cdnUrl;
            } else {
              print('[AURA-RESOLVER] Mirror CDN link expired (404/403): $cdnUrl');
            }
          }
        }
      } catch (_) {}
    }
    return null;
  }

  /// Helper to extract encrypted_media_url from official JioSaavn json response and decrypt it.
  String? _extractAndDecryptFromJioSaavnData(dynamic data, String trackId) {
    if (data is Map) {
      final songObj = data[trackId] ?? (data['songs'] is List && (data['songs'] as List).isNotEmpty ? data['songs'][0] : null);
      if (songObj is Map) {
        final moreInfo = songObj['more_info'];
        if (moreInfo is Map && moreInfo['encrypted_media_url'] != null) {
          final encUrl = moreInfo['encrypted_media_url'].toString();
          final decrypted = DesCipher.decryptEcb(encUrl, _jiosaavnDesKey);
          if (decrypted != null && decrypted.startsWith('http')) {
            // Upgrade 96kbps to 160kbps for optimal audio quality
            if (decrypted.contains('_96.')) {
              return decrypted.replaceAll('_96.', '_160.');
            }
            return decrypted;
          }
        }
      }
    }
    return null;
  }

  // ── Strategy 3: Collect & validate candidate URLs ───────────────

  Future<List<String>> _collectCandidateUrls(Track track) async {
    final List<String> candidates = [];
    final query = '${track.title} ${track.artist}'.trim();
    if (query.isEmpty) return candidates;

    final queries = [query];
    if (track.artist.isNotEmpty) {
      queries.add(track.title.trim());
    }

    // 1. Try official JioSaavn autocomplete search first (skip on web due to CORS)
    if (!kIsWeb) {
      for (final q in queries) {
        try {
          final autoUrl = 'https://www.jiosaavn.com/api.php?__call=autocomplete.get&query=${Uri.encodeComponent(q)}&_format=json&_marker=0';
          print('[AURA-RESOLVER] Searching official JioSaavn API for "$q"');
          final response = await _dio.get(autoUrl);
          if (response.statusCode == 200 && response.data != null) {
            dynamic data = response.data;
            if (data is String) {
              try { data = jsonDecode(data); } catch (_) {}
            }
            if (data is Map && data['songs'] is Map && data['songs']['data'] is List) {
              final songList = data['songs']['data'] as List;
              final targetTitle = track.title.trim().toLowerCase();
              final targetWords = _extractWords(targetTitle);
              for (final item in songList) {
                if (item is Map && item['id'] != null) {
                  final itemName = (item['title']?.toString() ?? item['name']?.toString() ?? '').toLowerCase();
                  if (itemName.isNotEmpty && !_titlesMatch(targetTitle, targetWords, itemName)) {
                    continue;
                  }
                  final matchedId = item['id'].toString();
                  final url = await _tryGetSongById(matchedId);
                  if (url != null && !candidates.contains(url)) {
                    candidates.add(url);
                  }
                }
                if (candidates.length >= 3) break;
              }
            }
          }
        } catch (e) {
          print('[AURA-RESOLVER] Official JioSaavn autocomplete search error: $e');
        }
        if (candidates.isNotEmpty) return candidates;
      }
    }

    // 2. Fallback to Vercel API mirrors if official autocomplete returned nothing
    for (final mirror in _searchMirrors) {
      for (final q in queries) {
        try {
          print('[AURA-RESOLVER] Searching $mirror for "$q"');
          final response = await _dio.get(
            '$mirror/search/songs?query=${Uri.encodeComponent(q)}',
          );
          if (response.statusCode == 200 && response.data != null) {
            final urls = _extractMatchingUrls(response.data, track);
            for (final url in urls) {
              if (!candidates.contains(url)) candidates.add(url);
            }
          }
          if (candidates.length >= 6) break;
        } catch (_) {}
      }
      if (candidates.length >= 6) break;
    }

    return candidates;
  }

  // ── URL Validation Helpers ─────────────────────────────────────

  Future<String?> _findFirstPlayableUrl(List<String> urls) async {
    for (final url in urls) {
      if (await _isUrlPlayable(url)) {
        print('[AURA-RESOLVER] ✓ URL validated: ${url.length > 80 ? '${url.substring(0, 80)}...' : url}');
        return url;
      }
    }
    return null;
  }

  static const Map<String, String> _cdnHeaders = {
    'User-Agent': 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
    'Referer': 'https://www.jiosaavn.com/',
  };

  Future<bool> _isUrlPlayable(String url) async {
    if (kIsWeb) {
      // In browsers, XHR/Dio cannot make cross-origin requests to saavncdn.com without CORS headers,
      // and cannot set forbidden headers ('User-Agent', 'Referer'). The browser's native HTML5 <audio>
      // element streams cross-origin media directly without these restrictions.
      return url.isNotEmpty && (url.startsWith('http://') || url.startsWith('https://'));
    }

    try {
      final response = await _dio.head(
        url,
        options: Options(
          receiveTimeout: const Duration(seconds: 3),
          followRedirects: true,
          headers: _cdnHeaders,
          validateStatus: (status) => status != null && status < 400,
        ),
      );
      return response.statusCode != null && response.statusCode! < 400;
    } catch (_) {
      try {
        final response = await _dio.get(
          url,
          options: Options(
            receiveTimeout: const Duration(seconds: 3),
            headers: {..._cdnHeaders, 'Range': 'bytes=0-512'},
            responseType: ResponseType.bytes,
            followRedirects: true,
            validateStatus: (status) => status != null && status < 400,
          ),
        );
        return response.statusCode != null && response.statusCode! < 400;
      } catch (_) {
        return false;
      }
    }
  }

  // ── Data Extraction Helpers ────────────────────────────────────

  String? _extractCdnUrlFromData(dynamic data) {
    if (data is Map) {
      // Check direct 'url' field (saavn-api.vercel.app returns direct CDN URL here)
      if (data['url'] != null) {
        final url = data['url'].toString();
        if (_isDirectCdnLink(url)) return url;
      }
      // Check nested under 'data'
      if (data['data'] != null) {
        final nested = _extractCdnUrlFromData(data['data']);
        if (nested != null) return nested;
      }
      return _extractCdnUrlFromItem(data);
    } else if (data is List && data.isNotEmpty) {
      for (final item in data) {
        final url = _extractCdnUrlFromData(item);
        if (url != null) return url;
      }
    }
    return null;
  }

  List<String> _extractMatchingUrls(dynamic data, Track originalTrack) {
    final results = _extractResultsList(data);
    if (results == null || results.isEmpty) return [];

    final targetTitle = originalTrack.title.trim().toLowerCase();
    final targetArtist = originalTrack.artist.trim().toLowerCase();
    final targetWords = _extractWords(targetTitle);
    final urls = <String>[];

    for (final item in results) {
      if (item is! Map) continue;
      final name = (item['name']?.toString() ?? item['title']?.toString() ?? '').toLowerCase();
      final artist = (item['artists']?.toString() ?? item['primaryArtists']?.toString() ?? '').toLowerCase();

      if (_titlesMatch(targetTitle, targetWords, name)) {
        if (targetArtist.isEmpty || _fuzzyContains(artist, targetArtist)) {
          final itemUrl = _extractCdnUrlFromItem(item);
          if (itemUrl != null && !urls.contains(itemUrl)) {
            urls.add(itemUrl);
          }
        }
      }
    }
    return urls;
  }

  String? _extractCdnUrlFromItem(Map item) {
    for (final key in ['downloadUrl', 'download_url']) {
      final val = item[key];
      if (val is List && val.isNotEmpty) {
        // 1. Prefer 160kbps link for 100% CDN reliability (prevents 404 errors)
        for (final d in val) {
          String link = '';
          String quality = '';
          if (d is Map) {
            link = d['url']?.toString() ?? d['link']?.toString() ?? '';
            quality = (d['quality'] ?? '').toString();
          } else if (d is String) {
            link = d;
          }
          if (link.isNotEmpty && _isDirectCdnLink(link) && (quality.contains('160') || link.contains('_160.'))) {
            return link;
          }
        }
        // 2. Fallback to any valid direct audio link
        for (final d in val) {
          String link = '';
          if (d is Map) {
            link = d['url']?.toString() ?? d['link']?.toString() ?? '';
          } else if (d is String) {
            link = d;
          }
          if (link.isNotEmpty && _isDirectCdnLink(link)) {
            return link;
          }
        }
      } else if (val is String && _isDirectCdnLink(val)) {
        return val;
      }
    }
    if (item['url'] != null) {
      final url = item['url'].toString();
      if (_isDirectCdnLink(url)) return url;
    }
    return null;
  }

  List? _extractResultsList(dynamic data) {
    if (data is List) return data;
    if (data is Map) {
      if (data['data'] is Map && data['data']['results'] is List) {
        return data['data']['results'];
      } else if (data['data'] is List) {
        return data['data'];
      } else if (data['results'] is List) {
        return data['results'];
      }
    }
    return null;
  }

  bool _titlesMatch(String target, Set<String> targetWords, String candidate) {
    if (target == candidate) return true;
    if (target.isNotEmpty && candidate.isNotEmpty) {
      if (candidate.contains(target) || target.contains(candidate)) return true;
      if (targetWords.length >= 2) {
        final candidateWords = _extractWords(candidate);
        final overlap = targetWords.intersection(candidateWords).length;
        final ratio = overlap / targetWords.length;
        if (ratio >= 0.6) return true;
      }
    }
    return false;
  }

  bool _fuzzyContains(String haystack, String needle) {
    if (haystack.contains(needle) || needle.contains(haystack)) return true;
    final needleWords = _extractWords(needle);
    final haystackWords = _extractWords(haystack);
    if (needleWords.isEmpty) return true;
    final overlap = needleWords.intersection(haystackWords).length;
    return overlap / needleWords.length >= 0.5;
  }

  Set<String> _extractWords(String text) {
    return text
        .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
        .split(RegExp(r'\s+'))
        .where((w) => w.length > 1)
        .toSet();
  }

  bool _isDirectCdnLink(String url) {
    if (url.isEmpty) return false;
    if (url.contains('saavn-api.vercel.app/song') ||
        url.contains('jiosaavn-api-beta.vercel.app/search')) {
      return false;
    }
    return url.contains('saavncdn.com') ||
        url.contains('sndsaavn.com') ||
        url.contains('jamendo.com') ||
        url.contains('soundhelix.com') ||
        url.contains('googlevideo.com') ||
        (url.startsWith('http') && (url.contains('.mp3') || url.contains('.mp4') || url.contains('.m4a') || url.contains('cdn')));
  }
}
