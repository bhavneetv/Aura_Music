import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../../models/haptic_event.dart';
import '../../models/track.dart';
import 'audio_decoder.dart';
import 'bass_analyzer.dart';
import 'beat_detector.dart';

/// Top-level isolate entrypoint: reads raw 16-bit mono PCM from disk, runs
/// overlapping Hann-windowed FFT (`BassAnalyzer`), and extracts kicks/swells
/// (`BeatDetector`). Runs completely off the UI thread.
HapticTimeline _analyzePcmFileInIsolate(_IsolateAnalysisRequest req) {
  final file = File(req.pcmFilePath);
  final pcmBytes = file.readAsBytesSync();

  final analyzer = BassAnalyzer(
    frameSize: 1024,
    hopSize: 512,
    lowFreqHz: 20.0,
    highFreqHz: 150.0,
  );
  final frames = analyzer.analyzePcmInt16Bytes(pcmBytes, req.sampleRate);

  const detector = BeatDetector(
    rollingWindowMs: 850,
    thresholdMultiplier: 1.45,
    minInterBeatMs: 110,
  );
  final events = detector.detect(frames);

  return HapticTimeline(
    trackId: req.trackId,
    sampleRate: req.sampleRate,
    durationMs: req.durationMs,
    events: events,
    analyzedAt: DateTime.now().toUtc(),
  );
}

class _IsolateAnalysisRequest {
  final String trackId;
  final String pcmFilePath;
  final int sampleRate;
  final int durationMs;

  const _IsolateAnalysisRequest({
    required this.trackId,
    required this.pcmFilePath,
    required this.sampleRate,
    required this.durationMs,
  });
}

class _QueuedAnalysisJob {
  final Track track;
  final Completer<HapticTimeline?> completer;
  final bool isPreload;

  _QueuedAnalysisJob({
    required this.track,
    required this.completer,
    this.isPreload = false,
  });
}

/// Manages background song analysis and persistent per-track [HapticTimeline] JSON caching.
///
/// Each song ID is analyzed once; subsequent plays load instantaneously from an
/// in-memory LRU cache or JSON on disk.
class HapticTimelineRepository {
  HapticTimelineRepository._({AudioDecoder? decoder})
      : _decoder = decoder ?? AudioDecoder();

  static final HapticTimelineRepository instance = HapticTimelineRepository._();

  static const int _maxMemoryEntries = 24;

  final AudioDecoder _decoder;
  final LinkedHashMap<String, HapticTimeline> _memoryCache = LinkedHashMap();
  final Map<String, Future<HapticTimeline?>> _inFlight = {};
  final List<_QueuedAnalysisJob> _queue = [];
  bool _isProcessingQueue = false;

  Directory? _cacheDir;

  final StreamController<HapticTimeline> _timelineReadyController =
      StreamController<HapticTimeline>.broadcast();

  /// Fires whenever a background analysis completes and caches a timeline.
  Stream<HapticTimeline> get timelineReadyStream => _timelineReadyController.stream;

  /// Synchronously returns a memory-cached timeline if already loaded.
  HapticTimeline? getFromMemory(String trackId) {
    final hit = _memoryCache.remove(trackId);
    if (hit != null) {
      _memoryCache[trackId] = hit; // refresh LRU order
    }
    return hit;
  }

  /// Checks in-memory cache first, then disk JSON cache. Never triggers analysis.
  Future<HapticTimeline?> getCachedTimeline(String trackId) async {
    if (trackId.isEmpty) return null;

    final memHit = getFromMemory(trackId);
    if (memHit != null) return memHit;

    try {
      final file = await _timelineFileFor(trackId);
      if (!await file.exists()) return null;

      final raw = await file.readAsString();
      if (raw.isEmpty) return null;

      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;

      final timeline = HapticTimeline.fromJson(decoded);
      if (timeline.version != HapticTimeline.currentSchemaVersion) {
        return null;
      }

      _putInMemory(trackId, timeline);
      return timeline;
    } catch (e) {
      debugPrint('[HAPTICS-REPO] Failed reading cache for $trackId: $e');
      return null;
    }
  }

  /// Returns whether a timeline is already cached (memory or disk) for [trackId].
  Future<bool> hasTimeline(String trackId) async {
    if (_memoryCache.containsKey(trackId)) return true;
    final file = await _timelineFileFor(trackId);
    return file.exists();
  }

  /// Ensures [track] is analyzed in the background if not already cached.
  /// Set [prioritize] to `true` for the currently playing track so it jumps
  /// ahead of queued downloads and clears stale background preloads.
  Future<HapticTimeline?> getOrAnalyze(
    Track track, {
    bool prioritize = false,
    bool isPreload = false,
  }) async {
    if (track.id.isEmpty) return null;

    final cached = await getCachedTimeline(track.id);
    if (cached != null) return cached;

    if (_inFlight.containsKey(track.id)) {
      if (prioritize) {
        _promoteQueuedJob(track.id);
      }
      return _inFlight[track.id];
    }

    if (prioritize) {
      _pruneQueuedPreloads(exceptTrackId: track.id);
    }

    final completer = Completer<HapticTimeline?>();
    final job = _QueuedAnalysisJob(
      track: track,
      completer: completer,
      isPreload: isPreload,
    );
    if (prioritize) {
      _queue.insert(0, job);
    } else {
      _queue.add(job);
    }

    _inFlight[track.id] = completer.future;
    _drainQueue();
    return completer.future;
  }

  /// Warms memory cache from disk or pre-analyzes upcoming [tracks] at low priority
  /// so skipping or auto-advancing starts haptics instantaneously (0 ms wait).
  Future<void> preloadUpcoming(List<Track> tracks, {int maxLookahead = 2}) async {
    int scheduled = 0;
    for (final track in tracks) {
      if (scheduled >= maxLookahead) break;
      if (track.id.isEmpty) continue;

      // 1. If already on disk, calling getCachedTimeline warms the in-memory LRU cache.
      final cached = await getCachedTimeline(track.id);
      if (cached != null) {
        scheduled++;
        continue;
      }

      // 2. Skip if already analyzing/queued; otherwise enqueue low-priority preload.
      if (!_inFlight.containsKey(track.id)) {
        unawaited(getOrAnalyze(track, prioritize: false, isPreload: true));
      }
      scheduled++;
    }
  }

  void _pruneQueuedPreloads({required String exceptTrackId}) {
    _queue.removeWhere((job) {
      if (job.isPreload && job.track.id != exceptTrackId) {
        _inFlight.remove(job.track.id);
        if (!job.completer.isCompleted) {
          job.completer.complete(null);
        }
        return true;
      }
      return false;
    });
  }

  void _promoteQueuedJob(String trackId) {
    final idx = _queue.indexWhere((j) => j.track.id == trackId);
    if (idx > 0) {
      final job = _queue.removeAt(idx);
      _queue.insert(0, job);
    }
  }

  Future<void> _drainQueue() async {
    if (_isProcessingQueue) return;
    _isProcessingQueue = true;

    try {
      while (_queue.isNotEmpty) {
        final job = _queue.removeAt(0);
        try {
          final timeline = await _runSingleAnalysis(job.track);
          if (timeline != null) {
            _putInMemory(job.track.id, timeline);
            await _writeToDisk(timeline);
            _timelineReadyController.add(timeline);
          }
          job.completer.complete(timeline);
        } catch (e) {
          debugPrint('[HAPTICS-REPO] Analysis failed for "${job.track.title}": $e');
          job.completer.complete(null);
        } finally {
          _inFlight.remove(job.track.id);
        }
      }
    } finally {
      _isProcessingQueue = false;
    }
  }

  Future<HapticTimeline?> _runSingleAnalysis(Track track) async {
    // Re-check cache in case another call finished while queued.
    final cached = await getCachedTimeline(track.id);
    if (cached != null) return cached;

    DecodedPcmAudio? decoded;
    try {
      decoded = await _decoder.decodeTrackToMonoPcm(track);
      if (decoded == null) return null;

      final req = _IsolateAnalysisRequest(
        trackId: track.id,
        pcmFilePath: decoded.pcmFilePath,
        sampleRate: decoded.sampleRate,
        durationMs: decoded.durationMs,
      );

      final timeline = await Isolate.run(() => _analyzePcmFileInIsolate(req));
      debugPrint(
        '[HAPTICS-REPO] Analyzed "${track.title}": ${timeline.events.length} haptic events '
        '(${timeline.durationMs} ms @ ${timeline.sampleRate} Hz)',
      );
      return timeline;
    } finally {
      await decoded?.cleanup();
    }
  }

  Future<void> _writeToDisk(HapticTimeline timeline) async {
    try {
      final file = await _timelineFileFor(timeline.trackId);
      await file.writeAsString(jsonEncode(timeline.toJson()), flush: true);
    } catch (e) {
      debugPrint('[HAPTICS-REPO] Failed writing cache for ${timeline.trackId}: $e');
    }
  }

  void _putInMemory(String trackId, HapticTimeline timeline) {
    _memoryCache.remove(trackId);
    _memoryCache[trackId] = timeline;
    while (_memoryCache.length > _maxMemoryEntries) {
      _memoryCache.remove(_memoryCache.keys.first);
    }
  }

  Future<File> _timelineFileFor(String trackId) async {
    _cacheDir ??= await _resolveCacheDirectory();
    final safeId = trackId.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    return File('${_cacheDir!.path}/$safeId.json');
  }

  Future<Directory> _resolveCacheDirectory() async {
    final supportDir = await getApplicationSupportDirectory();
    final dir = Directory('${supportDir.path}/haptic_timelines');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Clears all cached haptic timelines (e.g. from Storage settings).
  Future<void> clearAll() async {
    _memoryCache.clear();
    try {
      _cacheDir ??= await _resolveCacheDirectory();
      if (await _cacheDir!.exists()) {
        await for (final entity in _cacheDir!.list()) {
          if (entity is File && entity.path.endsWith('.json')) {
            await entity.delete();
          }
        }
      }
    } catch (e) {
      debugPrint('[HAPTICS-REPO] Failed clearing timelines: $e');
    }
  }
}
