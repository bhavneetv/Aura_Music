import 'dart:async';
import 'package:flutter/widgets.dart';
import '../../models/haptic_event.dart';
import '../../models/track.dart';
import '../audio/audio_handler.dart';
import 'haptic_output.dart';
import 'haptic_player.dart';
import 'haptic_settings.dart';
import 'haptic_timeline_repository.dart';

/// Current availability state of Music Haptics for the active track.
enum HapticTrackStatus {
  /// Feature disabled in settings.
  disabled,

  /// Device lacks vibration hardware.
  unsupportedDevice,

  /// Downloading/decoding/analyzing track in a background isolate.
  analyzing,

  /// Pre-computed timeline loaded and actively synced to playback.
  ready,

  /// Active track is from YouTube; Music Haptics supports JioSaavn & local songs.
  jioSaavnOnly,

  /// Analysis failed or stream format could not be decoded.
  unavailable,
}

class MusicHapticsStatusSnapshot {
  final HapticTrackStatus status;
  final String? trackId;
  final int eventCount;

  const MusicHapticsStatusSnapshot({
    required this.status,
    this.trackId,
    this.eventCount = 0,
  });
}

/// Coordinates [HapticTimelineRepository], [HapticPlayer], [PlatformHapticOutput],
/// and app lifecycle so haptics load smoothly in the background and fire with zero delay.
class MusicHapticsCoordinator with WidgetsBindingObserver {
  MusicHapticsCoordinator({
    required MyAudioHandler audioHandler,
    HapticTimelineRepository? repository,
    PlatformHapticOutput? output,
  })  : _audioHandler = audioHandler,
        _repository = repository ?? HapticTimelineRepository.instance,
        _output = output ?? PlatformHapticOutput() {
    _player = HapticPlayer(output: _output);
  }

  final MyAudioHandler _audioHandler;
  final HapticTimelineRepository _repository;
  final PlatformHapticOutput _output;
  late final HapticPlayer _player;

  StreamSubscription<HapticTimeline>? _readySub;
  Timer? _preloadTimer;
  Future<void>? _initFuture;
  bool _initialized = false;
  Track? _activeTrack;
  List<Track> _queue = const <Track>[];
  int _currentIndex = -1;
  bool _repeatAll = false;
  HapticSettings _settings = const HapticSettings();
  bool _isPlaying = false;
  bool _isAppForeground = true;
  double _playbackSpeed = 1.0;

  final StreamController<MusicHapticsStatusSnapshot> _statusController =
      StreamController<MusicHapticsStatusSnapshot>.broadcast();

  MusicHapticsStatusSnapshot _currentStatus = const MusicHapticsStatusSnapshot(
    status: HapticTrackStatus.disabled,
  );

  MusicHapticsStatusSnapshot get currentStatus => _currentStatus;
  Stream<MusicHapticsStatusSnapshot> get statusStream => _statusController.stream;

  Future<void> init(HapticSettings initialSettings) {
    if (_initialized && _initFuture != null) return _initFuture!;
    _initialized = true;
    _settings = initialSettings;

    WidgetsBinding.instance.addObserver(this);
    _player.updateSettings(initialSettings);
    _player.attachPositionStream(_audioHandler.activePositionStream);

    _readySub = _repository.timelineReadyStream.listen((timeline) {
      if (_activeTrack?.id == timeline.trackId && _settings.enabled) {
        _bindTimeline(timeline);
      }
    });

    _initFuture = _finishInit();
    return _initFuture!;
  }

  Future<void> _finishInit() async {
    await _output.init();
    _emitStatus(_computeIdleStatus());
    if (_settings.enabled && _output.isSupported && _activeTrack != null) {
      await onTrackChanged(_activeTrack);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isAppForeground = state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
    _player.setForeground(_isAppForeground || _settings.playInBackground);
  }

  Future<void> updateSettings(HapticSettings settings) async {
    final wasEnabled = _settings.enabled;
    _settings = settings;
    _player.updateSettings(settings);
    _player.setForeground(_isAppForeground || settings.playInBackground);

    if (_initFuture != null) {
      await _initFuture;
    }

    if (!settings.enabled) {
      _preloadTimer?.cancel();
      _emitStatus(const MusicHapticsStatusSnapshot(status: HapticTrackStatus.disabled));
      return;
    }

    if (!_output.isSupported) {
      _preloadTimer?.cancel();
      _emitStatus(const MusicHapticsStatusSnapshot(status: HapticTrackStatus.unsupportedDevice));
      return;
    }

    if (!wasEnabled && _activeTrack != null) {
      // Re-trigger load/analysis for the currently playing track when user turns it on.
      await onTrackChanged(_activeTrack);
      _schedulePreload();
    }
  }

  void updatePlaybackState({
    required bool isPlaying,
    required double playbackSpeed,
    Duration? currentPosition,
  }) {
    _isPlaying = isPlaying;
    _playbackSpeed = playbackSpeed;
    _player.updatePlaybackState(
      isPlaying: isPlaying,
      playbackSpeed: playbackSpeed,
      currentPosition: currentPosition,
    );
  }

  void onSeek(Duration position) {
    _player.onSeek(position);
  }

  /// Updates queue context so the next upcoming tracks are pre-analyzed in the background.
  void updateQueueContext({
    required List<Track> queue,
    required int currentIndex,
    required bool repeatAll,
  }) {
    _queue = queue;
    _currentIndex = currentIndex;
    _repeatAll = repeatAll;
    _schedulePreload();
  }

  /// Returns true when [track] can be analyzed cleanly for Music Haptics.
  /// Pure YouTube streams (`googlevideo` or unresolved `yt_*`) are excluded;
  /// JioSaavn tracks and local offline files are supported.
  static bool isTrackSupportedForHaptics(Track track) {
    final url = track.audioUrl.trim().toLowerCase();
    if (url.isNotEmpty && !url.startsWith('http://') && !url.startsWith('https://')) {
      return true;
    }
    if (track.isYouTube && !url.contains('saavncdn.com')) {
      return false;
    }
    return true;
  }

  /// Resolves the next [limit] distinct upcoming tracks in playback order.
  static List<Track> resolveUpcomingTracks({
    required List<Track> queue,
    required int currentIndex,
    required bool repeatAll,
    String? activeTrackId,
    int limit = 2,
  }) {
    if (queue.isEmpty || currentIndex < 0 || currentIndex >= queue.length || limit <= 0) {
      return const <Track>[];
    }

    final result = <Track>[];
    final seenIds = <String>{
      if (activeTrackId != null && activeTrackId.isNotEmpty) activeTrackId,
      if (queue[currentIndex].id.isNotEmpty) queue[currentIndex].id,
    };

    for (int offset = 1; offset <= queue.length && result.length < limit; offset++) {
      final rawIdx = currentIndex + offset;
      if (rawIdx >= queue.length && !repeatAll) break;
      final idx = rawIdx % queue.length;
      final candidate = queue[idx];
      if (candidate.id.isNotEmpty &&
          isTrackSupportedForHaptics(candidate) &&
          seenIds.add(candidate.id)) {
        result.add(candidate);
      }
    }
    return result;
  }

  void _schedulePreload() {
    _preloadTimer?.cancel();
    if (!_settings.enabled || !_output.isSupported || _queue.isEmpty) return;

    // Wait briefly so the active track finishes resolving/starting before preloading next.
    _preloadTimer = Timer(const Duration(milliseconds: 1200), () {
      if (!_settings.enabled || !_output.isSupported) return;
      final upcoming = resolveUpcomingTracks(
        queue: _queue,
        currentIndex: _currentIndex,
        repeatAll: _repeatAll,
        activeTrackId: _activeTrack?.id,
        limit: 2,
      );
      if (upcoming.isNotEmpty) {
        unawaited(_repository.preloadUpcoming(upcoming, maxLookahead: 2));
      }
    });
  }

  Future<void> onTrackChanged(Track? track) async {
    _activeTrack = track;

    if (_initFuture != null) {
      await _initFuture;
    }
    if (_activeTrack?.id != track?.id) return;

    if (track == null || track.id.isEmpty) {
      await _player.setTimeline(null);
      _emitStatus(_computeIdleStatus());
      return;
    }

    if (!_settings.enabled) {
      await _player.setTimeline(null);
      _emitStatus(const MusicHapticsStatusSnapshot(status: HapticTrackStatus.disabled));
      return;
    }

    if (!_output.isSupported) {
      _emitStatus(const MusicHapticsStatusSnapshot(status: HapticTrackStatus.unsupportedDevice));
      return;
    }

    if (!isTrackSupportedForHaptics(track)) {
      await _player.setTimeline(null);
      _emitStatus(MusicHapticsStatusSnapshot(
        status: HapticTrackStatus.jioSaavnOnly,
        trackId: track.id,
      ));
      _schedulePreload();
      return;
    }

    // 1. Instant hit from memory or disk JSON cache.
    final cached = await _repository.getCachedTimeline(track.id);
    if (_activeTrack?.id != track.id) return;

    if (cached != null) {
      await _bindTimeline(cached);
      _schedulePreload();
      return;
    }

    // 2. Analyze in background; enable haptics for this track as soon as ready.
    await _player.setTimeline(null);
    _emitStatus(MusicHapticsStatusSnapshot(
      status: HapticTrackStatus.analyzing,
      trackId: track.id,
    ));

    final analyzed = await _repository.getOrAnalyze(track, prioritize: true);
    if (_activeTrack?.id != track.id) return;

    if (analyzed != null && analyzed.isNotEmpty) {
      await _bindTimeline(analyzed);
      _schedulePreload();
    } else {
      _emitStatus(MusicHapticsStatusSnapshot(
        status: HapticTrackStatus.unavailable,
        trackId: track.id,
      ));
    }
  }

  Future<void> _bindTimeline(HapticTimeline timeline) async {
    if (!_settings.enabled || !_output.isSupported) return;
    // Avoid duplicate re-binding when both ready stream and getOrAnalyze resolve.
    if (_player.timeline?.trackId == timeline.trackId) return;

    final pos = _audioHandler.player.position;
    debugPrint(
      '[HAPTICS-COORD] Binding timeline for "${timeline.trackId}": '
      '${timeline.events.length} events, pos=${pos.inMilliseconds}ms, playing=$_isPlaying',
    );
    await _player.setTimeline(timeline, currentPosition: pos);
    _player.updatePlaybackState(
      isPlaying: _isPlaying,
      playbackSpeed: _playbackSpeed,
      currentPosition: pos,
    );
    _emitStatus(MusicHapticsStatusSnapshot(
      status: HapticTrackStatus.ready,
      trackId: timeline.trackId,
      eventCount: timeline.events.length,
    ));
  }

  MusicHapticsStatusSnapshot _computeIdleStatus() {
    if (!_settings.enabled) {
      return const MusicHapticsStatusSnapshot(status: HapticTrackStatus.disabled);
    }
    if (!_output.isSupported) {
      return const MusicHapticsStatusSnapshot(status: HapticTrackStatus.unsupportedDevice);
    }
    return const MusicHapticsStatusSnapshot(status: HapticTrackStatus.ready);
  }

  void _emitStatus(MusicHapticsStatusSnapshot snapshot) {
    _currentStatus = snapshot;
    if (!_statusController.isClosed) {
      _statusController.add(snapshot);
    }
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _preloadTimer?.cancel();
    _readySub?.cancel();
    _player.dispose();
    _statusController.close();
  }
}
