import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/services/audio/youtube_stream_proxy.dart';

void main() {
  test('YouTubeStreamProxy translates open-ended Range and full GET into bounded chunks', () async {
    const int totalSize = 1200 * 1024; // ~1.2 MB (> 2x 512KB chunk size)
    final Uint8List sourceData = Uint8List.fromList(
      List<int>.generate(totalSize, (i) => i % 251),
    );

    // Mock upstream simulating googlevideo.com: 403 on plain GET or open-ended bytes=start-
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));

    upstream.listen((req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      final match = range != null
          ? RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)
          : null;
      if (match == null) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      final start = int.parse(match.group(1)!);
      final end = math.min(int.parse(match.group(2)!), totalSize - 1);
      if (end - start + 1 > 512 * 1024) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalSize');
      req.response.headers.set(HttpHeaders.contentLengthHeader, (end - start + 1).toString());
      req.response.add(sourceData.sublist(start, end + 1));
      await req.response.close();
    });

    final fakeGoogleVideoUrl =
        'http://127.0.0.1:${upstream.port}/videoplayback?host=googlevideo.com&clen=$totalSize&mime=audio%2Fmp4';

    expect(YouTubeStreamProxy.needsProxy(fakeGoogleVideoUrl), isTrue);
    final proxiedUrl = await YouTubeStreamProxy.instance.getPlayableUrl(fakeGoogleVideoUrl);
    expect(proxiedUrl, startsWith('http://127.0.0.1:'));
    addTearDown(() => YouTubeStreamProxy.instance.dispose());

    final client = HttpClient();
    addTearDown(client.close);

    // 1. Open-ended range GET (what ExoPlayer / AVPlayer sends)
    const int offset = 700000;
    final req1 = await client.getUrl(Uri.parse(proxiedUrl));
    req1.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
    final res1 = await req1.close();
    expect(res1.statusCode, equals(HttpStatus.partialContent));
    expect(res1.headers.value(HttpHeaders.contentRangeHeader),
        equals('bytes $offset-${totalSize - 1}/$totalSize'));

    final bytes1 = <int>[];
    await for (final chunk in res1) {
      bytes1.addAll(chunk);
    }
    expect(bytes1.length, equals(totalSize - offset));
    expect(bytes1, equals(sourceData.sublist(offset)));

    // 2. Full GET without Range header
    final req2 = await client.getUrl(Uri.parse(proxiedUrl));
    final res2 = await req2.close();
    expect(res2.statusCode, equals(HttpStatus.ok));
    final bytes2 = <int>[];
    await for (final chunk in res2) {
      bytes2.addAll(chunk);
    }
    expect(bytes2.length, equals(totalSize));
    expect(bytes2, equals(sourceData));
  });
}
