import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';

class _ProxyEntry {
  final String url;
  final String mimeType;
  int? contentLength;

  _ProxyEntry({
    required this.url,
    required this.mimeType,
    this.contentLength,
  });
}

/// Local loopback HTTP proxy that translates open-ended `Range: bytes=start-`
/// and full `GET` requests from ExoPlayer / AVPlayer into bounded 512 KB chunk
/// range requests (`Range: bytes=start-end`) required by `googlevideo.com` CDN.
class YouTubeStreamProxy {
  YouTubeStreamProxy._();
  static final YouTubeStreamProxy instance = YouTubeStreamProxy._();

  static const int _chunkSize = 512 * 1024;
  static const int _maxEntries = 24;

  HttpServer? _server;
  Future<void>? _starting;
  final HttpClient _httpClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6);
  final LinkedHashMap<String, _ProxyEntry> _entries =
      LinkedHashMap<String, _ProxyEntry>();
  int _tokenSeq = 0;

  /// Returns `true` when [url] is a direct YouTube `googlevideo.com` media URL
  /// that rejects open-ended HTTP range requests and benefits from chunked proxying.
  static bool needsProxy(String url) {
    if (kIsWeb) return false;
    final lower = url.toLowerCase();
    return lower.startsWith('http') && lower.contains('googlevideo.com');
  }

  /// Registers [remoteUrl] with the local proxy and returns a `http://127.0.0.1:<port>/yt/<token>` URL.
  /// Non-`googlevideo.com` URLs and web builds are returned unchanged.
  Future<String> getPlayableUrl(String remoteUrl) async {
    if (!needsProxy(remoteUrl)) return remoteUrl;

    await _ensureStarted();
    final port = _server?.port;
    if (port == null) return remoteUrl;

    // Reuse existing token if identical URL was already registered.
    for (final entry in _entries.entries) {
      if (entry.value.url == remoteUrl) {
        return 'http://127.0.0.1:$port/yt/${entry.key}';
      }
    }

    final uri = Uri.tryParse(remoteUrl);
    final clen = int.tryParse(uri?.queryParameters['clen'] ?? '');
    final rawMime = uri?.queryParameters['mime'] ?? '';
    final mimeType = rawMime.contains('audio/')
        ? rawMime.split(';').first.trim()
        : 'audio/mp4';

    final token = '${++_tokenSeq}_${DateTime.now().millisecondsSinceEpoch}';
    _entries[token] = _ProxyEntry(
      url: remoteUrl,
      mimeType: mimeType,
      contentLength: (clen != null && clen > 0) ? clen : null,
    );

    while (_entries.length > _maxEntries) {
      _entries.remove(_entries.keys.first);
    }

    return 'http://127.0.0.1:$port/yt/$token';
  }

  Future<void> _ensureStarted() async {
    if (_server != null) return;
    if (_starting != null) {
      await _starting;
      return;
    }

    final completer = Completer<void>();
    _starting = completer.future;
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      server.listen(_handleRequest, onError: (_) {});
      debugPrint('[AURA-YT-PROXY] Listening on http://127.0.0.1:${server.port}');
      completer.complete();
    } catch (e) {
      debugPrint('[AURA-YT-PROXY] Failed to bind loopback proxy: $e');
      completer.complete();
    } finally {
      _starting = null;
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      final segments = request.uri.pathSegments;
      if (segments.length != 2 || segments[0] != 'yt') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      final entry = _entries[segments[1]];
      if (entry == null) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      int? totalLength = entry.contentLength;
      if (totalLength == null || totalLength <= 0) {
        totalLength = await _probeContentLength(entry.url);
        if (totalLength != null && totalLength > 0) {
          entry.contentLength = totalLength;
        }
      }

      if (totalLength == null || totalLength <= 0) {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
        return;
      }

      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      int start = 0;
      int end = totalLength - 1;
      bool hasRange = false;

      if (rangeHeader != null) {
        final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
        if (match != null) {
          hasRange = true;
          start = int.parse(match.group(1)!);
          final endGroup = match.group(2);
          if (endGroup != null && endGroup.isNotEmpty) {
            end = math.min(int.parse(endGroup), totalLength - 1);
          }
        }
      }

      if (start < 0 || start >= totalLength || start > end) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        request.response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes */$totalLength');
        await request.response.close();
        return;
      }

      final contentLength = end - start + 1;
      request.response.statusCode =
          hasRange ? HttpStatus.partialContent : HttpStatus.ok;
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      request.response.headers.set(HttpHeaders.contentTypeHeader, entry.mimeType);
      request.response.headers
          .set(HttpHeaders.contentLengthHeader, contentLength.toString());
      if (hasRange) {
        request.response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalLength');
      }

      if (request.method.toUpperCase() == 'HEAD') {
        await request.response.close();
        return;
      }

      await _streamChunks(entry.url, start, end, request.response);
    } catch (e) {
      debugPrint('[AURA-YT-PROXY] Request handling notice: $e');
    } finally {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<int?> _probeContentLength(String url) async {
    try {
      final req = await _httpClient.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
      final res = await req.close().timeout(const Duration(seconds: 5));
      await res.drain<void>();
      if (res.statusCode == 206) {
        final cr = res.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        final slashIdx = cr.lastIndexOf('/');
        if (slashIdx != -1) {
          return int.tryParse(cr.substring(slashIdx + 1).trim());
        }
      }
      if (res.statusCode == 200 && res.contentLength > 0) {
        return res.contentLength;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _streamChunks(
    String url,
    int start,
    int end,
    HttpResponse downstream,
  ) async {
    bool closed = false;
    downstream.done.then((_) => closed = true, onError: (_) => closed = true);

    int offset = start;
    while (offset <= end && !closed) {
      final chunkEnd = math.min(offset + _chunkSize - 1, end);
      HttpClientRequest? upstreamReq;
      try {
        upstreamReq = await _httpClient.getUrl(Uri.parse(url));
        upstreamReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-$chunkEnd');
        final upstreamRes =
            await upstreamReq.close().timeout(const Duration(seconds: 8));

        if (upstreamRes.statusCode != 200 && upstreamRes.statusCode != 206) {
          await upstreamRes.drain<void>();
          debugPrint(
            '[AURA-YT-PROXY] Upstream chunk HTTP ${upstreamRes.statusCode} for bytes=$offset-$chunkEnd',
          );
          break;
        }

        await for (final data in upstreamRes) {
          if (closed) {
            upstreamReq.abort();
            return;
          }
          try {
            downstream.add(data);
          } catch (_) {
            closed = true;
            upstreamReq.abort();
            return;
          }
        }
        await downstream.flush();
        offset = chunkEnd + 1;
      } catch (e) {
        upstreamReq?.abort();
        if (!closed) {
          debugPrint('[AURA-YT-PROXY] Chunk stream error at $offset: $e');
        }
        break;
      }
    }
  }

  /// Shuts down the loopback proxy server (for tests/teardown).
  Future<void> dispose() async {
    await _server?.close(force: true);
    _server = null;
    _entries.clear();
  }
}
