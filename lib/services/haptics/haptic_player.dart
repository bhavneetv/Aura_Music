import 'dart:async';
import 'dart:math' as math;
import '../../models/haptic_event.dart';
import 'haptic_output.dart';
import 'haptic_settings.dart';

/// Synchronizes a pre-computed [HapticTimeline] with `just_audio` playback.
///
/// Key timing & performance properties:
/// - Uses an advancing `_pointerIndex` (O(1) per event, O(log N) binary search on seek).
/// - Combines `positionStream` updates with a monotonic wall-clock anchor and a
///   single exact-delay `Timer` for the next upcoming event, eliminating the
///   ~200 ms quantization jitter of `positionStream` alone.
/// - Handles seek, pause, resume, track changes, playback speed changes, and
///   user-adjustable Bluetooth latency offset (-300 to +300 ms).
class HapticPlayer {
  HapticPlayer({
    required HapticOutputSink output,
    Duration Function()? clockProvider,
  })  : _output = output,
        _clockProvider = clockProvider;

  final HapticOutputSink _output;
  final Duration Function()? _clockProvider;
  final Stopwatch _stopwatch = Stopwatch()..start();

  StreamSubscription<Duration>? _positionSub;
  Timer? _nextEventTimer;

  HapticTimeline? _timeline;
  HapticSettings _settings = const HapticSettings();

  bool _isPlaying = false;
  bool _isForeground = true;
  double _playbackSpeed = 1.0;

  /// Monotonic pointer into `_timeline.events` (always points to the next event
  /// that has not yet been fired or skipped).
  int _pointerIndex = 0;

  /// Last anchored audio position (raw player ms) and monotonic wall-clock ms.
  int _anchorPlayerPosMs = 0;
  int _anchorClockMs = 0;
  bool _hasAnchor = false;

  /// Tolerance window for firing an event when `positionStream` ticks slightly past it.
  static const int _catchUpWindowMs = 45;

  /// Threshold beyond which a position jump is treated as a seek rather than drift.
  static const int _seekJumpThresholdMs = 350;

  /// Current pointer index (exposed for testing and diagnostics).
  int get pointerIndex => _pointerIndex;

  HapticTimeline? get timeline => _timeline;

  int _nowClockMs() => (_clockProvider?.call() ?? _stopwatch.elapsed).inMilliseconds;

  /// Attaches to `just_audio`'s `positionStream`.
  void attachPositionStream(Stream<Duration> positionStream) {
    _positionSub?.cancel();
    _positionSub = positionStream.listen(onPositionUpdate);
  }

  /// Loads a new track's timeline and aligns the pointer to [currentPosition].
  Future<void> setTimeline(
    HapticTimeline? timeline, {
    Duration currentPosition = Duration.zero,
  }) async {
    _cancelTimer();
    _output.stop();
    _timeline = timeline;

    if (timeline != null && _settings.enabled && _isForeground) {
      await _output.prepare();
    }

    _updateAnchor(currentPosition.inMilliseconds);
    _realignPointer(_effectiveTimelinePosMs(currentPosition.inMilliseconds));
    _scheduleNextEvent();
  }

  /// Updates user settings (enabled, intensity, bass sensitivity, sync offset).
  void updateSettings(HapticSettings nextSettings) {
    final offsetChanged = nextSettings.syncOffsetMs != _settings.syncOffsetMs;
    final enabledChanged = nextSettings.enabled != _settings.enabled;
    _settings = nextSettings;

    if (!_settings.enabled) {
      _cancelTimer();
      _output.stop();
      return;
    }

    if (enabledChanged && _isForeground) {
      _output.prepare();
    }

    if (enabledChanged || offsetChanged) {
      final estRawMs = _estimatedPlayerPosMs();
      _realignPointer(_effectiveTimelinePosMs(estRawMs));
    }
    _scheduleNextEvent();
  }

  /// Updates playback state (play/pause) and speed.
  void updatePlaybackState({
    required bool isPlaying,
    required double playbackSpeed,
    Duration? currentPosition,
  }) {
    final safeSpeed = playbackSpeed.clamp(0.25, 3.0);
    final wasPlaying = _isPlaying;
    final speedChanged = (safeSpeed - _playbackSpeed).abs() > 0.001;

    if (currentPosition != null) {
      _updateAnchor(currentPosition.inMilliseconds);
    } else if (_hasAnchor && _isPlaying) {
      // Freeze the anchor at the exact instant of pause or speed change.
      _updateAnchor(_estimatedPlayerPosMs());
    }

    _isPlaying = isPlaying;
    _playbackSpeed = safeSpeed;

    if (!isPlaying) {
      _cancelTimer();
      _output.stop();
      return;
    }

    if (!wasPlaying || speedChanged) {
      if (_settings.enabled && _isForeground) {
        _output.prepare();
      }
      _realignPointer(_effectiveTimelinePosMs(_estimatedPlayerPosMs()));
    }
    _scheduleNextEvent();
  }

  /// Pauses/resumes haptic actuation when the app moves between foreground and background.
  void setForeground(bool isForeground) {
    if (_isForeground == isForeground) return;
    _isForeground = isForeground;

    if (!isForeground) {
      _cancelTimer();
      _output.stop();
      return;
    }

    if (_isPlaying && _settings.enabled) {
      _output.prepare();
      _realignPointer(_effectiveTimelinePosMs(_estimatedPlayerPosMs()));
      _scheduleNextEvent();
    }
  }

  /// Explicit seek notification (can also be called directly before `positionStream` ticks).
  void onSeek(Duration position) {
    _cancelTimer();
    _output.stop();
    _updateAnchor(position.inMilliseconds);
    _realignPointer(_effectiveTimelinePosMs(position.inMilliseconds));
    _scheduleNextEvent();
  }

  /// Processes a `positionStream` tick from `just_audio`.
  void onPositionUpdate(Duration position) {
    final rawPosMs = position.inMilliseconds;
    final estimatedMs = _estimatedPlayerPosMs();
    final bool isJump = !_hasAnchor || (rawPosMs - estimatedMs).abs() > _seekJumpThresholdMs;

    _updateAnchor(rawPosMs);

    final timeline = _timeline;
    if (timeline == null || timeline.events.isEmpty || !_settings.enabled || !_isPlaying || !_isForeground) {
      if (isJump) {
        _realignPointer(_effectiveTimelinePosMs(rawPosMs));
      }
      return;
    }

    final effectivePosMs = _effectiveTimelinePosMs(rawPosMs);

    if (isJump) {
      // Seek forward/backward or stream start: jump pointer via binary search without bursting.
      _cancelTimer();
      _output.stop();
      _realignPointer(effectivePosMs);
      _scheduleNextEvent();
      return;
    }

    // Normal progression: advance pointer past events we have just passed.
    final events = timeline.events;
    while (_pointerIndex < events.length && events[_pointerIndex].timeMs <= effectivePosMs) {
      final ev = events[_pointerIndex];
      _pointerIndex++;

      // Only fire events within the tight catch-up window so stale ticks never stack.
      if ((effectivePosMs - ev.timeMs) <= _catchUpWindowMs) {
        _fireIfPassesGate(ev);
      }
    }

    _scheduleNextEvent();
  }

  /// Converts raw player position to timeline coordinate using Bluetooth latency offset.
  /// Positive `syncOffsetMs` delays haptics (player reaches `event.timeMs + offset` first).
  int _effectiveTimelinePosMs(int rawPlayerPosMs) {
    return rawPlayerPosMs - _settings.syncOffsetMs;
  }

  void _updateAnchor(int rawPlayerPosMs) {
    _anchorPlayerPosMs = math.max(0, rawPlayerPosMs);
    _anchorClockMs = _nowClockMs();
    _hasAnchor = true;
  }

  int _estimatedPlayerPosMs() {
    if (!_hasAnchor) return 0;
    if (!_isPlaying) return _anchorPlayerPosMs;
    final wallElapsedMs = math.max(0, _nowClockMs() - _anchorClockMs);
    return _anchorPlayerPosMs + (wallElapsedMs * _playbackSpeed).round();
  }

  /// Binary searches for the first event with `timeMs >= effectivePosMs`.
  void _realignPointer(int effectivePosMs) {
    final events = _timeline?.events;
    if (events == null || events.isEmpty) {
      _pointerIndex = 0;
      return;
    }

    int lo = 0;
    int hi = events.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (events[mid].timeMs < effectivePosMs) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    _pointerIndex = lo;
  }

  /// Schedules a single high-precision timer for the exact timestamp of `_pointerIndex`.
  void _scheduleNextEvent() {
    _cancelTimer();

    final events = _timeline?.events;
    if (events == null ||
        events.isEmpty ||
        !_settings.enabled ||
        !_isPlaying ||
        !_isForeground ||
        _pointerIndex >= events.length) {
      return;
    }

    final effectiveNowMs = _effectiveTimelinePosMs(_estimatedPlayerPosMs());
    final nextEvent = events[_pointerIndex];
    final deltaTimelineMs = nextEvent.timeMs - effectiveNowMs;

    if (deltaTimelineMs <= 2) {
      _pointerIndex++;
      if (deltaTimelineMs >= -_catchUpWindowMs) {
        _fireIfPassesGate(nextEvent);
      }
      // Schedule the subsequent event immediately if still within reach.
      _scheduleNextEvent();
      return;
    }

    // Scale wait duration by playback speed (e.g. 1.5x speed -> shorter wall wait).
    final wallDelayMs = math.max(1, (deltaTimelineMs / _playbackSpeed).round());

    // Cap timer horizon to 10s; positionStream ticks will keep re-calibrating anyway.
    if (wallDelayMs > 10000) return;

    _nextEventTimer = Timer(Duration(milliseconds: wallDelayMs), _onPrecisionTimerFired);
  }

  void _onPrecisionTimerFired() {
    _nextEventTimer = null;

    final events = _timeline?.events;
    if (events == null ||
        !_settings.enabled ||
        !_isPlaying ||
        !_isForeground ||
        _pointerIndex >= events.length) {
      return;
    }

    final effectiveNowMs = _effectiveTimelinePosMs(_estimatedPlayerPosMs());
    while (_pointerIndex < events.length && events[_pointerIndex].timeMs <= effectiveNowMs + 4) {
      final ev = events[_pointerIndex];
      _pointerIndex++;
      if ((effectiveNowMs - ev.timeMs) <= _catchUpWindowMs) {
        _fireIfPassesGate(ev);
      }
    }

    _scheduleNextEvent();
  }

  void _fireIfPassesGate(HapticEvent event) {
    final sens = _settings.bassSensitivity;
    final gate = event.type == HapticEventType.transient
        ? (0.22 - (sens - 1.0) * 0.14).clamp(0.08, 0.44)
        : (0.16 - (sens - 1.0) * 0.08).clamp(0.08, 0.32);

    if (event.intensity < gate) return;

    final sensitivityBoost = (1.0 + (sens - 1.0) * 0.28).clamp(0.70, 1.35);
    final adjustedIntensity = (event.intensity * sensitivityBoost).clamp(0.0, 1.0);

    _output.playEvent(
      HapticEvent(
        timeMs: event.timeMs,
        intensity: adjustedIntensity,
        durationMs: event.durationMs,
        type: event.type,
        sharpness: event.sharpness,
      ),
      userIntensity: _settings.intensity,
    );
  }

  void _cancelTimer() {
    _nextEventTimer?.cancel();
    _nextEventTimer = null;
  }

  void dispose() {
    _cancelTimer();
    _positionSub?.cancel();
    _positionSub = null;
    _output.stop();
  }
}
