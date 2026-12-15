import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import '../../models/track.dart';
import '../audio/youtube_stream_proxy.dart';
import '../music_sources/source_manager.dart';
import '../storage/storage_service.dart';

/// Handle to a decoded mono 16-bit little-endian PCM file ready for isolate DSP.
class DecodedPcmAudio {
  final String pcmFilePath;
  final int sampleRate;
  final int sampleCount;
  final int durationMs;
  final List<String> _tempPathsToDelete;

  const DecodedPcmAudio({
    required this.pcmFilePath,
    required this.sampleRate,
    required this.sampleCount,
    required this.durationMs,
    List<String> tempPathsToDelete = const <String>[],
  }) : _tempPathsToDelete = tempPathsToDelete;

  /// Removes temporary audio and PCM files created during analysis.
  Future<void> cleanup() async {
    for (final path in _tempPathsToDelete) {
      try {
        final f = File(path);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }
  }
}

/// Resolves a [Track]'s audio source (local download or temporary stream download)
/// and decodes it to mono 16-bit PCM using the lightweight native platform codec
/// (`MediaExtractor`/`MediaCodec` on Android, `AVAssetReader` on iOS).
class AudioDecoder {
  static const MethodChannel _channel = MethodChannel('com.example.music_app/music_haptics');
  static const String _browserUserAgent =
      'Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';

  final Dio _dio;
  final int targetSampleRate;

  AudioDecoder({
    Dio? dio,
    this.targetSampleRate = 22050,
  }) : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 10),
                receiveTimeout: const Duration(seconds: 45),
              ),
            );

  /// Downloads (if remote) and decodes [track] to a mono 16-bit PCM temp file.
  /// Returns `null` if decoding is unsupported on the current platform (e.g. web/desktop)
  /// or if the track audio cannot be resolved.
  Future<DecodedPcmAudio?> decodeTrackToMonoPcm(
    Track track, {
    CancelToken? cancelToken,
  }) async {
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) {
      return null;
    }

    final safeId = _sanitizeFileName(track.id);
    final tempDir = await getTemporaryDirectory();
    final workDir = Directory('${tempDir.path}/haptic_decode_tmp');
    if (!await workDir.exists()) {
      await workDir.create(recursive: true);
    }

    final tempFilesToDelete = <String>[];
    String? inputPath = await _resolveExistingLocalPath(track);

    if (inputPath == null) {
      final streamUrl = await _resolveRemoteUrl(track);
      if (streamUrl == null || streamUrl.isEmpty) {
        return null;
      }

      final downloadUrl = YouTubeStreamProxy.needsProxy(streamUrl)
          ? await YouTubeStreamProxy.instance.getPlayableUrl(streamUrl)
          : streamUrl;

      final ext = _inferAudioExtension(streamUrl);
      final tempAudioPath = '${workDir.path}/${safeId}_${DateTime.now().millisecondsSinceEpoch}$ext';
      tempFilesToDelete.add(tempAudioPath);

      final headers = <String, String>{
        'User-Agent': _browserUserAgent,
        if (streamUrl.contains('saavncdn.com') || streamUrl.contains('jiosaavn.com'))
          'Referer': 'https://www.jiosaavn.com/',
      };

      await _dio.download(
        downloadUrl,
        tempAudioPath,
        cancelToken: cancelToken,
        options: Options(headers: headers),
      );

      final downloaded = File(tempAudioPath);
      if (!await downloaded.exists() || await downloaded.length() < 1024) {
        await _deletePaths(tempFilesToDelete);
        return null;
      }
      inputPath = tempAudioPath;
    }

    final outputPcmPath = '${workDir.path}/${safeId}_${DateTime.now().millisecondsSinceEpoch}.pcm';
    tempFilesToDelete.add(outputPcmPath);

    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'decodeToMonoPcm',
        <String, dynamic>{
          'inputPath': inputPath,
          'outputPath': outputPcmPath,
          'targetSampleRate': targetSampleRate,
        },
      );

      if (result == null) {
        await _deletePaths(tempFilesToDelete);
        return null;
      }

      final pcmFile = File(outputPcmPath);
      if (!await pcmFile.exists() || await pcmFile.length() == 0) {
        await _deletePaths(tempFilesToDelete);
        return null;
      }

      return DecodedPcmAudio(
        pcmFilePath: outputPcmPath,
        sampleRate: (result['sampleRate'] as num?)?.toInt() ?? targetSampleRate,
        sampleCount: (result['sampleCount'] as num?)?.toInt() ?? 0,
        durationMs: (result['durationMs'] as num?)?.toInt() ?? 0,
        tempPathsToDelete: tempFilesToDelete,
      );
    } catch (e) {
      debugPrint('[HAPTICS-DECODE] Failed decoding "${track.title}": $e');
      await _deletePaths(tempFilesToDelete);
      return null;
    }
  }

  Future<String?> _resolveExistingLocalPath(Track track) async {
    final downloadedPath = StorageService.getDownloadedTrackPath(track.id);
    if (downloadedPath != null && downloadedPath.isNotEmpty) {
      final f = File(downloadedPath);
      if (await f.exists() && await f.length() > 1024) {
        return downloadedPath;
      }
    }

    final rawUrl = track.audioUrl.trim();
    if (rawUrl.isNotEmpty && !rawUrl.startsWith('http://') && !rawUrl.startsWith('https://')) {
      final normalized = rawUrl.startsWith('file://') ? Uri.parse(rawUrl).toFilePath() : rawUrl;
      final f = File(normalized);
      if (await f.exists() && await f.length() > 1024) {
        return normalized;
      }
    }
    return null;
  }

  Future<String?> _resolveRemoteUrl(Track track) async {
    final current = track.audioUrl.trim();
    if (current.startsWith('http://') || current.startsWith('https://')) {
      return current;
    }
    try {
      final resolved = await SourceManager.instance.getStreamUrl(track);
      if (resolved != null && (resolved.startsWith('http://') || resolved.startsWith('https://'))) {
        return resolved;
      }
    } catch (_) {}
    return null;
  }

  static String _inferAudioExtension(String url) {
    final lower = url.toLowerCase();
    for (final ext in const ['.m4a', '.mp4', '.mp3', '.aac', '.wav', '.ogg', '.flac']) {
      if (lower.contains(ext)) return ext;
    }
    return '.m4a';
  }

  static String _sanitizeFileName(String raw) {
    return raw.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  }

  Future<void> _deletePaths(List<String> paths) async {
    for (final p in paths) {
      try {
        final f = File(p);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }
  }
}
