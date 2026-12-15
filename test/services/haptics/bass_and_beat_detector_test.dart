import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/haptic_event.dart';
import 'package:music_app/services/haptics/bass_analyzer.dart';
import 'package:music_app/services/haptics/beat_detector.dart';

void main() {
  const int sampleRate = 22050;

  Float64List generateSine(double freqHz, double durationSec, {double amplitude = 0.8}) {
    final count = (sampleRate * durationSec).round();
    final out = Float64List(count);
    for (int i = 0; i < count; i++) {
      out[i] = amplitude * math.sin(2.0 * math.pi * freqHz * i / sampleRate);
    }
    return out;
  }

  /// Generates synthetic kick drums (exponentially decaying 55 Hz sine burst)
  /// at each timestamp in [kickTimesSec].
  Float64List generateKickTrack({
    required double durationSec,
    required List<double> kickTimesSec,
    List<double>? kickAmplitudes,
    double backgroundTrebleAmp = 0.0,
  }) {
    final count = (sampleRate * durationSec).round();
    final out = Float64List(count);

    if (backgroundTrebleAmp > 0) {
      for (int i = 0; i < count; i++) {
        out[i] += backgroundTrebleAmp * math.sin(2.0 * math.pi * 3500.0 * i / sampleRate);
      }
    }

    for (int k = 0; k < kickTimesSec.length; k++) {
      final startSample = (kickTimesSec[k] * sampleRate).round();
      final amp = kickAmplitudes != null ? kickAmplitudes[k] : 0.9;
      final kickLen = (0.14 * sampleRate).round();
      for (int j = 0; j < kickLen && (startSample + j) < count; j++) {
        final t = j / sampleRate;
        // Pitch sweep 95 Hz -> 48 Hz with exponential amplitude decay (classic kick synth).
        final freq = 48.0 + 47.0 * math.exp(-t * 32.0);
        final env = math.exp(-t * 22.0);
        out[startSample + j] += amp * env * math.sin(2.0 * math.pi * freq * t);
      }
    }
    return out;
  }

  group('BassAnalyzer', () {
    test('captures 60 Hz bass energy and rejects 2500 Hz treble', () {
      final analyzer = BassAnalyzer(frameSize: 1024, hopSize: 512);
      final bassFrames = analyzer.analyzeSamples(generateSine(60.0, 1.0), sampleRate);
      final trebleFrames = analyzer.analyzeSamples(generateSine(2500.0, 1.0), sampleRate);

      expect(bassFrames, isNotEmpty);
      expect(trebleFrames, isNotEmpty);

      final avgBassInBass =
          bassFrames.map((f) => f.bassEnergy).reduce((a, b) => a + b) / bassFrames.length;
      final avgBassInTreble =
          trebleFrames.map((f) => f.bassEnergy).reduce((a, b) => a + b) / trebleFrames.length;

      expect(avgBassInBass, greaterThan(0.01));
      expect(avgBassInTreble, lessThan(avgBassInBass * 0.005));
      expect(bassFrames.first.bassDominance, greaterThan(0.85));
      expect(trebleFrames.first.bassDominance, lessThan(0.02));
    });

    test('analyzePcmInt16Bytes matches normalized Float64 analysis', () {
      final analyzer = BassAnalyzer(frameSize: 1024, hopSize: 512);
      final floatSamples = generateSine(70.0, 0.5, amplitude: 0.5);

      final byteData = ByteData(floatSamples.length * 2);
      for (int i = 0; i < floatSamples.length; i++) {
        byteData.setInt16(i * 2, (floatSamples[i] * 32767.0).round(), Endian.little);
      }

      final fromBytes = analyzer.analyzePcmInt16Bytes(byteData.buffer.asUint8List(), sampleRate);
      final fromFloat = analyzer.analyzeSamples(floatSamples, sampleRate);

      expect(fromBytes.length, equals(fromFloat.length));
      for (int i = 0; i < fromBytes.length; i++) {
        expect(fromBytes[i].bassEnergy, closeTo(fromFloat[i].bassEnergy, 1e-4));
      }
    });
  });

  group('BeatDetector', () {
    test('produces zero events on pure treble signal', () {
      final analyzer = BassAnalyzer(frameSize: 1024, hopSize: 512);
      const detector = BeatDetector();

      final treble = generateSine(3200.0, 3.0, amplitude: 0.85);
      final frames = analyzer.analyzeSamples(treble, sampleRate);
      final events = detector.detect(frames);

      expect(events, isEmpty);
    });

    test('accurately detects 120 BPM kick train without double triggers', () {
      final analyzer = BassAnalyzer(frameSize: 1024, hopSize: 512);
      const detector = BeatDetector(
        rollingWindowMs: 850,
        thresholdMultiplier: 1.45,
        minInterBeatMs: 110,
      );

      final kickTimesSec = [0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5];
      final samples = generateKickTrack(
        durationSec: 4.2,
        kickTimesSec: kickTimesSec,
        backgroundTrebleAmp: 0.25,
      );

      final frames = analyzer.analyzeSamples(samples, sampleRate);
      final events = detector.detect(frames);
      final transients = events.where((e) => e.type == HapticEventType.transient).toList();

      expect(transients.length, equals(kickTimesSec.length));
      for (int i = 0; i < kickTimesSec.length; i++) {
        final expectedMs = (kickTimesSec[i] * 1000).round();
        expect(
          (transients[i].timeMs - expectedMs).abs(),
          lessThanOrEqualTo(45),
          reason: 'Kick $i expected near $expectedMs ms, got ${transients[i].timeMs} ms',
        );
        expect(transients[i].intensity, inInclusiveRange(0.2, 1.0));
        expect(transients[i].durationMs, inInclusiveRange(16, 40));
      }
    });

    test('emits subtle continuous events for sustained low-frequency bass pads', () {
      final analyzer = BassAnalyzer(frameSize: 1024, hopSize: 512);
      const detector = BeatDetector(minContinuousDurationMs: 130);

      // 1.5s quiet, then 0.8s smooth 65 Hz sub-bass swell, then 1.0s quiet.
      final count = (sampleRate * 3.3).round();
      final samples = Float64List(count);
      final swellStart = (sampleRate * 1.5).round();
      final swellEnd = (sampleRate * 2.3).round();
      for (int i = swellStart; i < swellEnd; i++) {
        final localT = (i - swellStart) / (swellEnd - swellStart);
        // Smooth raised-cosine fade-in/out so there is no sharp transient attack spike.
        final env = 0.5 - 0.5 * math.cos(2.0 * math.pi * localT);
        samples[i] = 0.65 * env * math.sin(2.0 * math.pi * 65.0 * i / sampleRate);
      }

      final frames = analyzer.analyzeSamples(samples, sampleRate);
      final events = detector.detect(frames);
      final continuous = events.where((e) => e.type == HapticEventType.continuous).toList();

      expect(continuous, isNotEmpty);
      for (final ev in continuous) {
        expect(ev.intensity, lessThanOrEqualTo(0.46));
        expect(ev.timeMs, greaterThanOrEqualTo(1400));
        expect(ev.timeMs, lessThanOrEqualTo(2350));
      }
    });

    test('higher thresholdMultiplier filters out weaker ghost kicks', () {
      final analyzer = BassAnalyzer(frameSize: 1024, hopSize: 512);
      // Strong kicks at 0.5, 1.5, 2.5; very weak ghost kick at 2.0.
      final samples = generateKickTrack(
        durationSec: 3.2,
        kickTimesSec: [0.5, 1.5, 2.0, 2.5],
        kickAmplitudes: [0.95, 0.95, 0.25, 0.95],
      );
      final frames = analyzer.analyzeSamples(samples, sampleRate);

      const sensitiveDetector = BeatDetector(thresholdMultiplier: 1.25);
      const strictDetector = BeatDetector(thresholdMultiplier: 2.2);

      final sensitiveCount = sensitiveDetector
          .detect(frames)
          .where((e) => e.type == HapticEventType.transient)
          .length;
      final strictCount = strictDetector
          .detect(frames)
          .where((e) => e.type == HapticEventType.transient)
          .length;

      expect(sensitiveCount, greaterThanOrEqualTo(strictCount));
      expect(strictCount, greaterThanOrEqualTo(3));
    });
  });

  group('HapticTimeline serialization', () {
    test('round-trips JSON cleanly', () {
      final original = HapticTimeline(
        trackId: 'saavn_123',
        sampleRate: 22050,
        durationMs: 180000,
        analyzedAt: DateTime.utc(2026, 12, 15, 12, 0),
        events: const [
          HapticEvent(
            timeMs: 420,
            intensity: 0.812,
            durationMs: 28,
            type: HapticEventType.transient,
            sharpness: 0.22,
          ),
          HapticEvent(
            timeMs: 1200,
            intensity: 0.245,
            durationMs: 200,
            type: HapticEventType.continuous,
            sharpness: 0.14,
          ),
        ],
      );

      final decoded = HapticTimeline.fromJson(original.toJson());
      expect(decoded.trackId, equals('saavn_123'));
      expect(decoded.sampleRate, equals(22050));
      expect(decoded.durationMs, equals(180000));
      expect(decoded.events.length, equals(2));
      expect(decoded.events[0].type, equals(HapticEventType.transient));
      expect(decoded.events[0].timeMs, equals(420));
      expect(decoded.events[0].intensity, closeTo(0.812, 0.001));
      expect(decoded.events[1].type, equals(HapticEventType.continuous));
      expect(decoded.events[1].durationMs, equals(200));
    });
  });
}
