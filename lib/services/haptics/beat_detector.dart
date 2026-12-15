import 'dart:math' as math;
import '../../models/haptic_event.dart';
import 'bass_analyzer.dart';

/// Converts per-frame 20–150 Hz energy into a musical [HapticEvent] timeline.
///
/// Design goals for an Apple Music-style tactile feel:
/// 1. Kick drums and low-end attacks trigger crisp `transient` pulses aligned to
///    local energy peaks, using an adaptive rolling average + standard deviation gate.
/// 2. Sustained low frequencies (808 holds, bass pads) produce gentle `continuous`
///    events only when no kick transient just fired, keeping feedback subtle.
/// 3. Pure treble/mid signals (e.g. hi-hats, vocals without bass) stay silent.
class BeatDetector {
  /// Duration of the rolling baseline window in milliseconds.
  final int rollingWindowMs;

  /// Minimum ratio over the local rolling average required to trigger a kick.
  final double thresholdMultiplier;

  /// Minimum time between consecutive transient kick events to prevent motor rattle.
  final int minInterBeatMs;

  /// Minimum bass energy floor (prevents triggering on digital silence / quiet hiss).
  final double noiseFloorEnergy;

  /// Minimum duration of sustained sub-bass energy before emitting a continuous swell.
  final int minContinuousDurationMs;

  /// Maximum duration of a single continuous haptic segment before re-chunking.
  final int maxContinuousDurationMs;

  const BeatDetector({
    this.rollingWindowMs = 850,
    this.thresholdMultiplier = 1.48,
    this.minInterBeatMs = 110,
    this.noiseFloorEnergy = 1e-5,
    this.minContinuousDurationMs = 130,
    this.maxContinuousDurationMs = 340,
  });

  /// Detects transient kicks and sustained low-frequency segments from [frames].
  List<HapticEvent> detect(List<BassEnergyFrame> frames) {
    if (frames.length < 3) return const <HapticEvent>[];

    // Estimate average frame spacing (e.g. ~23.2 ms at 22,050 Hz / 512 hop).
    final int frameStepMs = _estimateFrameStepMs(frames);
    final int halfWindowFrames = math.max(4, (rollingWindowMs / (2.0 * frameStepMs)).round());

    // Compute a robust song-level dynamic ceiling (95th percentile of active bass frames)
    // so normalization isn't crushed by a single loud spike.
    final activeEnergies = frames
        .map((f) => f.bassEnergy)
        .where((e) => e > noiseFloorEnergy)
        .toList(growable: false)
      ..sort();

    if (activeEnergies.isEmpty) {
      return const <HapticEvent>[];
    }

    final p95Index = ((activeEnergies.length - 1) * 0.95).round();
    final referenceCeiling = math.max(activeEnergies[p95Index], noiseFloorEnergy * 4.0);
    final sustainThreshold = math.max(
      noiseFloorEnergy * 2.5,
      activeEnergies[((activeEnergies.length - 1) * 0.45).round()] * 0.95,
    );

    final events = <HapticEvent>[];
    int lastTransientMs = -minInterBeatMs * 2;

    // State for tracking sustained low-frequency passages between kicks.
    int? continuousStartMs;
    double continuousEnergyAcc = 0.0;
    int continuousFrameCount = 0;

    void flushContinuous(int endMs) {
      if (continuousStartMs == null || continuousFrameCount == 0) return;
      final durationMs = endMs - continuousStartMs!;
      if (durationMs >= minContinuousDurationMs) {
        final avgEnergy = continuousEnergyAcc / continuousFrameCount;
        final norm = _softCompressIntensity(avgEnergy / referenceCeiling);
        // Keep continuous swells subtle (0.14..0.44) so they never overpower transient kicks.
        final subtleIntensity = (0.12 + norm * 0.34).clamp(0.12, 0.46);
        events.add(
          HapticEvent(
            timeMs: continuousStartMs!,
            intensity: subtleIntensity,
            durationMs: durationMs.clamp(minContinuousDurationMs, maxContinuousDurationMs),
            type: HapticEventType.continuous,
            sharpness: 0.14,
          ),
        );
      }
      continuousStartMs = null;
      continuousEnergyAcc = 0.0;
      continuousFrameCount = 0;
    }

    for (int i = 0; i < frames.length; i++) {
      final frame = frames[i];
      final energy = frame.bassEnergy;

      // Symmetric local rolling window around frame `i`.
      // Blending the 40th-percentile baseline with the rolling mean keeps steady
      // 4-on-the-floor kick/dhol grooves from inflating the baseline and masking beats.
      final winStart = math.max(0, i - halfWindowFrames);
      final winEnd = math.min(frames.length - 1, i + halfWindowFrames);

      double sum = 0.0;
      double sumSq = 0.0;
      final count = winEnd - winStart + 1;
      final windowVals = List<double>.filled(count, 0.0);
      for (int j = winStart; j <= winEnd; j++) {
        final e = frames[j].bassEnergy;
        windowVals[j - winStart] = e;
        sum += e;
        sumSq += e * e;
      }
      windowVals.sort();
      final lowerMedian = windowVals[((count - 1) * 0.40).round()];
      final rollingMean = sum / count;
      final baseline = (0.60 * lowerMedian) + (0.40 * rollingMean);
      final variance = math.max(0.0, (sumSq / count) - (rollingMean * rollingMean));
      final stdDev = math.sqrt(variance);

      // Adaptive gate combines multiplicative contrast over the baseline with local variance margin.
      final adaptiveThreshold = math.max(
        noiseFloorEnergy,
        math.max(
          baseline * thresholdMultiplier,
          baseline + (0.45 * stdDev),
        ),
      );

      final prevEnergy = i > 0 ? frames[i - 1].bassEnergy : 0.0;
      final nextEnergy = i + 1 < frames.length ? frames[i + 1].bassEnergy : 0.0;
      final isLocalPeak = energy >= prevEnergy && energy > nextEnergy;

      // Spectral bass focus check: ensures bright treble-heavy crashes with minor low bleed
      // don't register as full-strength bass kicks.
      final hasBassFocus = frame.bassDominance >= 0.10 || energy > rollingMean * (thresholdMultiplier * 1.35);

      final bool isTransientHit = isLocalPeak &&
          energy > adaptiveThreshold &&
          hasBassFocus &&
          (frame.timeMs - lastTransientMs) >= minInterBeatMs;

      if (isTransientHit) {
        // Close any active sustained swell cleanly before a punchy kick.
        flushContinuous(frame.timeMs);

        // Blend relative prominence above baseline with overall track loudness.
        final levelNorm = _softCompressIntensity(energy / referenceCeiling);
        final contrastNorm = ((energy / math.max(rollingMean, noiseFloorEnergy)) - 1.0).clamp(0.0, 2.5) / 2.5;
        final combinedIntensity = (0.68 * levelNorm + 0.32 * contrastNorm).clamp(0.18, 1.0);

        // Sub-bass ratio hints whether this kick is a deep thud (lower sharpness) or punchy mid-bass.
        final subRatio = energy > 1e-12 ? (frame.subBassEnergy / energy).clamp(0.0, 1.0) : 0.5;
        final sharpness = (0.34 - (subRatio * 0.18)).clamp(0.14, 0.38);

        // Short, tight transient duration (18–34 ms) avoids muddy motor buzz.
        final transientDurationMs = (18 + (combinedIntensity * 16)).round();

        events.add(
          HapticEvent(
            timeMs: frame.timeMs,
            intensity: combinedIntensity,
            durationMs: transientDurationMs,
            type: HapticEventType.transient,
            sharpness: sharpness,
          ),
        );
        lastTransientMs = frame.timeMs;
        continue;
      }

      // Sustained low-frequency detection (only outside the kick attack tail).
      final outsideKickTail = (frame.timeMs - lastTransientMs) >= (minInterBeatMs + 25);
      final isSustainedLow = outsideKickTail &&
          energy >= sustainThreshold &&
          frame.bassDominance >= 0.20;

      if (isSustainedLow) {
        continuousStartMs ??= frame.timeMs;
        continuousEnergyAcc += energy;
        continuousFrameCount++;

        if ((frame.timeMs - continuousStartMs!) >= maxContinuousDurationMs) {
          flushContinuous(frame.timeMs + frameStepMs);
        }
      } else {
        flushContinuous(frame.timeMs);
      }
    }

    flushContinuous(frames.last.timeMs + frameStepMs);
    events.sort((a, b) => a.timeMs.compareTo(b.timeMs));
    return events;
  }

  int _estimateFrameStepMs(List<BassEnergyFrame> frames) {
    if (frames.length < 2) return 23;
    final totalSpan = frames.last.timeMs - frames.first.timeMs;
    final avg = (totalSpan / (frames.length - 1)).round();
    return math.max(5, avg);
  }

  /// Soft-knee compression curve: preserves subtle dynamics without crushing hits at 1.0.
  double _softCompressIntensity(double linearRatio) {
    final clamped = linearRatio.clamp(0.0, 1.4);
    if (clamped <= 0.0) return 0.0;
    // Smooth saturation tanh-like curve: gentle at low end, asymptotic near 1.0.
    return (clamped / (0.35 + clamped)).clamp(0.0, 1.0) * 1.25 > 1.0
        ? 1.0
        : (clamped / (0.35 + clamped)) * 1.25;
  }
}
