import 'dart:async';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import '../storage/storage_service.dart';
import '../music_sources/source_manager.dart';
import '../haptics/haptic_settings.dart';
import '../haptics/haptic_timeline_repository.dart';
import '../../models/track.dart';

class DownloadTask {
  final Track track;
  final double progress; // 0.0 to 1.0
  final String status; // 'pending', 'downloading', 'paused', 'completed', 'failed'
  final CancelToken cancelToken;

  DownloadTask({
    required this.track,
    this.progress = 0.0,
    this.status = 'pending',
    required this.cancelToken,
  });

  DownloadTask copyWith({
    double? progress,
    String? status,
  }) {
    return DownloadTask(
      track: track,
      progress: progress ?? this.progress,
      status: status ?? this.status,
      cancelToken: cancelToken,
    );
  }
}

class DownloadService extends ChangeNotifier {
  static final DownloadService instance = DownloadService._internal();
  DownloadService._internal();

  final Map<String, DownloadTask> _tasks = {};
  final Dio _dio = Dio();

  Map<String, DownloadTask> get tasks => _tasks;

  List<Track> getDownloadedTracksList() {
    if (kIsWeb) return [];
    return StorageService.getFullDownloadedTracks();
  }

  bool isDownloaded(String trackId) {
    if (kIsWeb) return false;
    return StorageService.isTrackDownloaded(trackId);
  }

  String? getLocalPath(String trackId) {
    if (kIsWeb) return null;
    return StorageService.getDownloadedTrackPath(trackId);
  }

  // ── Download Actions ────────────────────────────────────────

  Future<void> startDownload(Track track) async {
    if (isDownloaded(track.id)) return;
    if (_tasks.containsKey(track.id)) return;

    final cancelToken = CancelToken();
    final task = DownloadTask(track: track, status: 'downloading', cancelToken: cancelToken);
    _tasks[track.id] = task;
    notifyListeners();

    try {
      final dir = await getApplicationDocumentsDirectory();
      final folder = Directory('${dir.path}/downloads');
      if (!folder.existsSync()) {
        await folder.create(recursive: true);
      }

      final ext = track.isYouTube ? 'm4a' : 'mp4';
      final localPath = '${folder.path}/${track.id}.$ext';
      final artworkLocalPath = '${folder.path}/${track.id}_cover.jpg';

      // Download cover art image if URL is valid remote HTTP/HTTPS
      if (track.artworkUrl.isNotEmpty && (track.artworkUrl.startsWith('http://') || track.artworkUrl.startsWith('https://'))) {
        try {
          await _dio.download(
            track.artworkUrl,
            artworkLocalPath,
            cancelToken: cancelToken,
            options: Options(
              headers: {
                'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
              },
            ),
          );
        } catch (e) {
          print('[DOWNLOAD] Failed downloading cover art for "${track.title}": $e');
        }
      }

      // Download audio URL
      String url = track.audioUrl;
      if (url.isEmpty || url.startsWith('file://') || url.contains('saavncdn.com')) {
        try {
          final resolved = await SourceManager.instance.getStreamUrl(track);
          if (resolved != null && resolved.isNotEmpty) {
            url = resolved;
          }
        } catch (_) {}
      }

      if (url.isEmpty) {
        throw Exception('Audio URL not available');
      }

      await _dio.download(
        url,
        localPath,
        cancelToken: cancelToken,
        onReceiveProgress: (received, total) {
          if (total != -1) {
            final progress = (received / total).clamp(0.0, 1.0);
            _tasks[track.id] = task.copyWith(progress: progress);
            notifyListeners();
          }
        },
      );

      final String? artPath = File(artworkLocalPath).existsSync() && File(artworkLocalPath).lengthSync() > 0
          ? artworkLocalPath
          : null;

      // Register complete with full track metadata and local artwork path
      _tasks[track.id] = task.copyWith(status: 'completed', progress: 1.0);
      await StorageService.registerDownloadTrack(track, localPath, artworkLocalPath: artPath);
      notifyListeners();

      // Pre-analyze bass/beats in background when Music Haptics is enabled.
      unawaited(
        HapticSettings.load().then((settings) {
          if (settings.enabled) {
            return HapticTimelineRepository.instance.getOrAnalyze(track);
          }
          return null;
        }).catchError((_) => null),
      );
      
      // Remove from active task tracker after a delay
      Future.delayed(const Duration(seconds: 3), () {
        _tasks.remove(track.id);
        notifyListeners();
      });
    } catch (e) {
      if (e is DioException && CancelToken.isCancel(e)) {
        _tasks.remove(track.id);
      } else {
        print('[DOWNLOAD] Error downloading "${track.title}": $e');
        _tasks[track.id] = task.copyWith(status: 'failed');
      }
      notifyListeners();
    }
  }

  void cancelDownload(String trackId) {
    if (_tasks.containsKey(trackId)) {
      _tasks[trackId]!.cancelToken.cancel();
      _tasks.remove(trackId);
      notifyListeners();
    }
  }

  Future<void> deleteDownload(String trackId) async {
    final localPath = getLocalPath(trackId);
    if (localPath != null) {
      final file = File(localPath);
      if (file.existsSync()) {
        await file.delete();
      }
    }
    final artworkPath = StorageService.getDownloadedArtworkPath(trackId);
    if (artworkPath != null) {
      final artFile = File(artworkPath);
      if (artFile.existsSync()) {
        await artFile.delete();
      }
    }
    await StorageService.deleteDownloadRecord(trackId);
    notifyListeners();
  }

  Future<void> downloadPlaylist(List<Track> tracks, {Function(int completed, int total)? onProgress}) async {
    int completed = 0;
    final total = tracks.length;
    onProgress?.call(completed, total);

    for (final track in tracks) {
      if (!isDownloaded(track.id)) {
        await startDownload(track);
      }
      completed++;
      onProgress?.call(completed, total);
    }
  }
}
