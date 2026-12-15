import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/services/audio/equalizer_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.example.music_app/audio_routing');
  final List<MethodCall> recordedCalls = [];

  setUp(() async {
    recordedCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall call) async {
      recordedCalls.add(call);
      return true;
    });
    await EqualizerService.reset();
    await EqualizerService.setEnabled(false);
    recordedCalls.clear();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('applyPreset updates bands, bass boost, loudness, and invokes native EQ', () async {
    await EqualizerService.applyPreset('Punjabi & Hip-Hop');

    expect(EqualizerService.isEnabled, isTrue);
    expect(EqualizerService.selectedPreset, equals('Punjabi & Hip-Hop'));
    expect(EqualizerService.bandGains, equals([6.0, 3.5, 1.0, 2.5, 3.5]));
    expect(EqualizerService.bassBoost, closeTo(0.50, 0.001));
    expect(EqualizerService.loudnessGainDb, closeTo(2.0, 0.001));

    expect(recordedCalls.last.method, equals('setEqualizerParams'));
    final args = Map<String, dynamic>.from(recordedCalls.last.arguments as Map);
    expect(args['enabled'], isTrue);
    expect(args['bassBoostStrength'], closeTo(0.50, 0.001));
    expect(args['loudnessGainDb'], closeTo(2.0, 0.001));
  });

  test('setBandGain clamps out-of-range values and switches preset to Custom', () async {
    await EqualizerService.setBandGain(0, 20.0);
    await EqualizerService.setBandGain(4, -25.0);

    expect(EqualizerService.isEnabled, isTrue);
    expect(EqualizerService.selectedPreset, equals('Custom'));
    expect(EqualizerService.bandGains[0], equals(12.0));
    expect(EqualizerService.bandGains[4], equals(-12.0));
  });

  test('saveCustomPreset and deleteCustomPreset manage user curves cleanly', () async {
    await EqualizerService.setBandGain(1, 5.5);
    await EqualizerService.saveCustomPreset('Car Bass');

    expect(EqualizerService.selectedPreset, equals('Car Bass'));
    expect(EqualizerService.customPresets['Car Bass'], equals([0.0, 5.5, 0.0, 0.0, 0.0]));

    await EqualizerService.deleteCustomPreset('Car Bass');
    expect(EqualizerService.customPresets.containsKey('Car Bass'), isFalse);
    expect(EqualizerService.selectedPreset, equals('Custom'));
  });

  test('reset restores Flat curve, zero bass boost, and zero loudness gain', () async {
    await EqualizerService.applyPreset('Bass Boost');
    await EqualizerService.reset();

    expect(EqualizerService.selectedPreset, equals('Flat'));
    expect(EqualizerService.bandGains, equals([0.0, 0.0, 0.0, 0.0, 0.0]));
    expect(EqualizerService.bassBoost, equals(0.0));
    expect(EqualizerService.loudnessGainDb, equals(0.0));
  });
}
