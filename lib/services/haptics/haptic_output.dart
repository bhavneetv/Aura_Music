import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:vibration/vibration.dart';
import '../../models/haptic_event.dart';

/// Abstract output sink for firing musical haptics, allowing deterministic mocking in tests.
abstract class HapticOutputSink {
  Future<void> init();
  Future<void> prepare();
  void playEvent(HapticEvent event, {required double userIntensity});
  void stop();
}

/// Platform-adaptive haptic actuator with motor-protection throttling and refined
/// perceptual intensity shaping ("not too hard", Apple Music-like feel).
///
/// - **iOS**: Core Haptics (`CHHapticEngine`) via Swift platform channel for both
///   transient kicks and smooth parameter-curved continuous bass swells.
/// - **Android**:
///   - API 30+/31+: `VibrationEffect.Composition` (`PRIMITIVE_THUD` / `PRIMITIVE_LOW_TICK`)
///     via Kotlin platform channel when supported by hardware.
///   - API 26+: `vibration` package with scaled amplitude control (`1..255`).
///   - Legacy / no amplitude control: short crisp duration pulses with graceful fallback.
class PlatformHapticOutput implements HapticOutputSink {
  PlatformHapticOutput({
    this.minTransientIntervalMs = 55,
    this.minContinuousIntervalMs = 110,
  });

  static const MethodChannel _channel = MethodChannel('com.example.music_app/music_haptics');

  final int minTransientIntervalMs;
  final int minContinuousIntervalMs;

  bool _initialized = false;
  bool _hasVibrator = false;
  bool _hasAmplitudeControl = false;
  bool _supportsComposition = false;
  bool _supportsCoreHaptics = false;

  int _lastTransientDispatchMs = -10000;
  int _lastContinuousDispatchMs = -10000;
  final Stopwatch _throttleClock = Stopwatch()..start();

  bool get isSupported => _hasVibrator;
  bool get hasAmplitudeControl => _hasAmplitudeControl;

  @override
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) {
      return;
    }

    try {
      final caps = await _channel.invokeMapMethod<String, dynamic>('getCapabilities');
      if (caps != null) {
        _hasVibrator = caps['hasVibrator'] as bool? ?? false;
        _hasAmplitudeControl = caps['hasAmplitudeControl'] as bool? ?? false;
        _supportsComposition = caps['supportsComposition'] as bool? ?? false;
        _supportsCoreHaptics = caps['supportsCoreHaptics'] as bool? ?? false;
      }

      if (Platform.isAndroid) {
        // Cross-check with `vibration` plugin capabilities for API <30 fallback paths.
        final vibHas = await Vibration.hasVibrator();
        final vibAmp = await Vibration.hasAmplitudeControl();
        _hasVibrator = _hasVibrator || vibHas;
        _hasAmplitudeControl = _hasAmplitudeControl || vibAmp;
      }
      debugPrint(
        '[HAPTICS-OUT] Initialized: hasVibrator=$_hasVibrator, '
        'hasAmplitudeControl=$_hasAmplitudeControl, '
        'supportsComposition=$_supportsComposition, '
        'supportsCoreHaptics=$_supportsCoreHaptics',
      );
    } catch (e) {
      debugPrint('[HAPTICS-OUT] Capability probe failed: $e');
    }
  }

  @override
  Future<void> prepare() async {
    if (!_initialized) await init();
    if (!_hasVibrator) return;
    try {
      await _channel.invokeMethod<bool>('prepare');
    } catch (_) {}
  }

  @override
  void playEvent(HapticEvent event, {required double userIntensity}) {
    if (!_hasVibrator || userIntensity <= 0.01) return;

    final nowMs = _throttleClock.elapsedMilliseconds;

    // Non-linear perceptual curve so haptics scale smoothly and never slam harshly.
    final scaledStrength = _shapePerceptualStrength(event.intensity, userIntensity);
    if (scaledStrength <= 0.02) return;

    if (event.type == HapticEventType.transient) {
      final cooldownMs = (!_hasAmplitudeControl && Platform.isAndroid)
          ? math.max(minTransientIntervalMs, 80)
          : minTransientIntervalMs;
      if ((nowMs - _lastTransientDispatchMs) < cooldownMs) {
        return; // Throttle rapid double-hits to protect the motor and preserve ERM gap.
      }
      _lastTransientDispatchMs = nowMs;
      _dispatchTransient(scaledStrength, event.sharpness, event.durationMs);
    } else {
      final contCooldown = (!_hasAmplitudeControl && Platform.isAndroid)
          ? math.max(minContinuousIntervalMs, 170)
          : minContinuousIntervalMs;
      // Never start a continuous hum right on top of a fresh transient kick.
      if ((nowMs - _lastTransientDispatchMs) < 85 ||
          (nowMs - _lastContinuousDispatchMs) < contCooldown) {
        return;
      }
      _lastContinuousDispatchMs = nowMs;
      _dispatchContinuous(scaledStrength, event.durationMs, event.sharpness);
    }
  }

  void _dispatchTransient(double strength, double sharpness, int durationMs) {
    if (Platform.isIOS) {
      if (_supportsCoreHaptics) {
        _channel.invokeMethod<bool>('playTransient', <String, dynamic>{
          'intensity': strength,
          'sharpness': sharpness,
        }).catchError((_) => false);
      } else {
        // Fallback for older/unsupported iOS devices.
        HapticFeedback.lightImpact();
      }
      return;
    }

    if (Platform.isAndroid) {
      if (_supportsComposition) {
        _channel.invokeMethod<bool>('playCompositionTransient', <String, dynamic>{
          'intensity': strength,
          'sharpness': sharpness,
        }).then((handled) {
          if (handled != true) {
            _vibrateAndroidFallback(strength, durationMs);
          }
        }).catchError((_) {
          _vibrateAndroidFallback(strength, durationMs);
        });
      } else {
        _vibrateAndroidFallback(strength, durationMs);
      }
    }
  }

  void _dispatchContinuous(double strength, int durationMs, double sharpness) {
    if (Platform.isIOS) {
      if (_supportsCoreHaptics) {
        _channel.invokeMethod<bool>('playContinuous', <String, dynamic>{
          'intensity': strength,
          'durationMs': durationMs,
          'sharpness': sharpness,
        }).catchError((_) => false);
      }
      return;
    }

    if (Platform.isAndroid) {
      if (_hasAmplitudeControl) {
        _channel.invokeMethod<bool>('playCompositionContinuous', <String, dynamic>{
          'intensity': strength,
          'durationMs': durationMs,
        }).then((handled) {
          if (handled != true) {
            final amp = (18 + (strength * 64)).round().clamp(14, 90);
            Vibration.vibrate(duration: durationMs.clamp(40, 260), amplitude: amp);
          }
        }).catchError((_) {});
      } else if (strength >= 0.20) {
        // Subtle short pulse on ERM motors for strong sustained sub-bass swells.
        final ermMs = (22 + (strength * 14)).round().clamp(22, 34);
        _channel.invokeMethod<bool>('playOneShotMedia', <String, dynamic>{
          'durationMs': ermMs,
          'amplitude': -1,
        }).catchError((_) => false);
      }
    }
  }

  void _vibrateAndroidFallback(double strength, int durationMs) {
    if (_hasAmplitudeControl) {
      // Keep amplitude in a refined, musical band [28 .. 190] out of 255.
      final amplitude = (28 + (strength * 162)).round().clamp(22, 195);
      final crispDuration = durationMs.clamp(16, 32);
      Vibration.vibrate(duration: crispDuration, amplitude: amplitude);
    } else {
      // Timed-output / ERM motors without amplitude control need ~30–56 ms to spin up
      // and feel crisp without being invisible or rattling.
      if (strength >= 0.12) {
        final ermDuration = (30 + (strength * 26)).round().clamp(30, 56);
        _channel.invokeMethod<bool>('playOneShotMedia', <String, dynamic>{
          'durationMs': ermDuration,
          'amplitude': -1,
        }).then((handled) {
          if (handled != true) {
            Vibration.vibrate(duration: ermDuration);
          }
        }).catchError((_) {
          Vibration.vibrate(duration: ermDuration);
        });
      }
    }
  }

  /// Shapes raw [0..1] event intensity * user [0..1] slider with a gentle exponent
  /// so light hits stay subtle and peak hits feel punchy without rattling.
  double _shapePerceptualStrength(double eventIntensity, double userIntensity) {
    final combined = (eventIntensity * userIntensity).clamp(0.0, 1.0);
    return math.pow(combined, 1.2).toDouble().clamp(0.0, 1.0);
  }

  @override
  void stop() {
    if (!_hasVibrator) return;
    try {
      _channel.invokeMethod<void>('stop').catchError((_) {});
      if (Platform.isAndroid) {
        Vibration.cancel().catchError((_) {});
      }
    } catch (_) {}
  }
}
