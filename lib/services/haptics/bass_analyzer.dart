import 'dart:math' as math;
import 'dart:typed_data';
import 'package:fftea/fftea.dart';

/// Per-frame spectral energy summary extracted by [BassAnalyzer].
class BassEnergyFrame {
  /// Center timestamp of this analysis window in milliseconds.
  final int timeMs;

  /// Summed energy in the target bass band (default 20–150 Hz).
  final double bassEnergy;

  /// Sub-bass portion (20–75 Hz) used to distinguish deep 808/kicks from upper bass.
  final double subBassEnergy;

  /// Total broadband energy up to Nyquist (used for bass-ratio filtering).
  final double totalEnergy;

  const BassEnergyFrame({
    required this.timeMs,
    required this.bassEnergy,
    required this.subBassEnergy,
    required this.totalEnergy,
  });

  /// Fraction of total frame energy concentrated in the bass band [0.0, 1.0].
  double get bassDominance => totalEnergy > 1e-12 ? (bassEnergy / totalEnergy).clamp(0.0, 1.0) : 0.0;
}

/// Pure-Dart DSP stage that splits mono PCM audio into overlapping Hann-windowed
/// frames and computes 20–150 Hz band energy via FFT (`fftea`).
///
/// Designed to run safely inside a background `Isolate` with zero Flutter bindings.
class BassAnalyzer {
  /// FFT window length in samples (~46 ms at 22,050 Hz, ~23 ms at 44,100 Hz).
  final int frameSize;

  /// Hop length between consecutive frames (default 50% overlap = 512 samples).
  final int hopSize;

  /// Lower bound of the bass frequency band in Hz.
  final double lowFreqHz;

  /// Upper bound of the bass frequency band in Hz.
  final double highFreqHz;

  /// Split point separating deep sub-bass (kicks/808s) from upper bass.
  final double subBassSplitHz;

  final FFT _fft;
  final Float64List _window;
  final double _windowEnergyNorm;

  BassAnalyzer({
    this.frameSize = 1024,
    this.hopSize = 512,
    this.lowFreqHz = 20.0,
    this.highFreqHz = 150.0,
    this.subBassSplitHz = 75.0,
  })  : assert(frameSize > 0 && (frameSize & (frameSize - 1)) == 0, 'frameSize must be a power of 2'),
        assert(hopSize > 0 && hopSize <= frameSize),
        _fft = FFT(frameSize),
        _window = Window.hanning(frameSize),
        _windowEnergyNorm = _computeWindowEnergyNorm(Window.hanning(frameSize));

  static double _computeWindowEnergyNorm(Float64List win) {
    // Parseval normalization factor so frame energy is independent of window scaling.
    double sumSq = 0.0;
    for (int i = 0; i < win.length; i++) {
      sumSq += win[i] * win[i];
    }
    return sumSq > 0 ? sumSq * win.length : 1.0;
  }

  /// Decodes raw signed 16-bit little-endian mono PCM bytes into normalized [-1, 1]
  /// samples and computes per-frame bass energy.
  List<BassEnergyFrame> analyzePcmInt16Bytes(Uint8List pcmBytes, int sampleRate) {
    final sampleCount = pcmBytes.lengthInBytes ~/ 2;
    if (sampleCount < frameSize || sampleRate <= 0) {
      return const <BassEnergyFrame>[];
    }

    final samples = Float64List(sampleCount);
    final byteData = ByteData.sublistView(pcmBytes);
    const invInt16Max = 1.0 / 32768.0;
    for (int i = 0; i < sampleCount; i++) {
      samples[i] = byteData.getInt16(i * 2, Endian.little) * invInt16Max;
    }

    return analyzeSamples(samples, sampleRate);
  }

  /// Computes per-frame 20–150 Hz energy over normalized mono [samples] in [-1.0, 1.0].
  List<BassEnergyFrame> analyzeSamples(Float64List samples, int sampleRate) {
    if (samples.length < frameSize || sampleRate <= 0) {
      return const <BassEnergyFrame>[];
    }

    final nyquistBin = frameSize ~/ 2;
    final hzPerBin = sampleRate / frameSize;

    // Bin 0 is DC offset (0 Hz), so always start at bin >= 1 to ignore DC drift.
    final minBassBin = math.max(1, (lowFreqHz / hzPerBin).floor());
    final maxBassBin = math.min(nyquistBin, (highFreqHz / hzPerBin).ceil());
    final subBassMaxBin = math.min(maxBassBin, math.max(minBassBin, (subBassSplitHz / hzPerBin).round()));

    // Reusable complex buffer avoids per-frame heap allocations inside the isolate.
    final complexFrame = Float64x2List(frameSize);
    final frameCount = ((samples.length - frameSize) ~/ hopSize) + 1;
    final frames = List<BassEnergyFrame>.filled(
      frameCount,
      const BassEnergyFrame(timeMs: 0, bassEnergy: 0, subBassEnergy: 0, totalEnergy: 0),
    );

    final halfWindowMs = (frameSize * 500.0) / sampleRate;

    for (int f = 0; f < frameCount; f++) {
      final startSample = f * hopSize;

      // Apply Hann window directly into the complex real lane (imag = 0).
      for (int i = 0; i < frameSize; i++) {
        complexFrame[i] = Float64x2(samples[startSample + i] * _window[i], 0.0);
      }

      _fft.inPlaceFft(complexFrame);

      double bassSum = 0.0;
      double subBassSum = 0.0;
      double totalSum = 0.0;

      // Only iterate the unique positive-frequency bins [1 .. nyquistBin].
      // Multiply interior bins by 2 (real-input conjugate symmetry) for true power conservation.
      for (int bin = 1; bin <= nyquistBin; bin++) {
        final z = complexFrame[bin];
        final magSq = z.x * z.x + z.y * z.y;
        final weightedPower = (bin < nyquistBin ? 2.0 * magSq : magSq) / _windowEnergyNorm;

        totalSum += weightedPower;
        if (bin >= minBassBin && bin <= maxBassBin) {
          bassSum += weightedPower;
          if (bin <= subBassMaxBin) {
            subBassSum += weightedPower;
          }
        }
      }

      final centerTimeMs = (((startSample * 1000.0) / sampleRate) + halfWindowMs).round();
      frames[f] = BassEnergyFrame(
        timeMs: centerTimeMs,
        bassEnergy: bassSum,
        subBassEnergy: subBassSum,
        totalEnergy: totalSum,
      );
    }

    return frames;
  }
}
