import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:music_app/models/haptic_event.dart';
import 'package:music_app/services/haptics/haptic_output.dart';
import 'package:music_app/services/haptics/haptic_player.dart';
import 'package:music_app/services/haptics/haptic_settings.dart';

class _RecordedCall {
  final HapticEvent event;
  final double userIntensity;
  const _RecordedCall(this.event, this.userIntensity);
}

class _FakeHapticOutput implements HapticOutputSink {
  final List<_RecordedCall> played = [];
  int stopCount = 0;
  int prepareCount = 0;

  @override
  Future<void> init() async {}

  @override
  Future<void> prepare() async {
    prepareCount++;
  }

  @override
  void playEvent(HapticEvent event, {required double userIntensity}) {
    played.add(_RecordedCall(event, userIntensity));
  }

  @override
  void stop() {
    stopCount++;
  }
}

void main() {
  HapticTimeline makeTimeline(List<int> timestampsMs, {double intensity = 0.8}) {
    return HapticTimeline(
      trackId: 'track_1',
      sampleRate: 22050,
      durationMs: 5000,
      analyzedAt: DateTime.utc(2026, 12, 15),
      events: timestampsMs
          .map(
            (t) => HapticEvent(
              timeMs: t,
              intensity: intensity,
              durationMs: 24,
              type: HapticEventType.transient,
            ),
          )
          .toList(),
    );
  }

  group('HapticPlayer', () {
    test('advances pointer index in order without scanning or duplicating', () async {
      final fakeOutput = _FakeHapticOutput();
      Duration fakeClock = Duration.zero;
      final player = HapticPlayer(
        output: fakeOutput,
        clockProvider: () => fakeClock,
      );

      player.updateSettings(const HapticSettings(enabled: true, intensity: 0.75));
      await player.setTimeline(makeTimeline([200, 500, 900]));
      player.updatePlaybackState(isPlaying: true, playbackSpeed: 1.0, currentPosition: Duration.zero);

      fakeClock = const Duration(milliseconds: 210);
      player.onPositionUpdate(const Duration(milliseconds: 210));
      expect(fakeOutput.played.map((c) => c.event.timeMs).toList(), equals([200]));
      expect(player.pointerIndex, equals(1));

      fakeClock = const Duration(milliseconds: 515);
      player.onPositionUpdate(const Duration(milliseconds: 515));
      expect(fakeOutput.played.map((c) => c.event.timeMs).toList(), equals([200, 500]));
      expect(player.pointerIndex, equals(2));

      fakeClock = const Duration(milliseconds: 910);
      player.onPositionUpdate(const Duration(milliseconds: 910));
      expect(fakeOutput.played.map((c) => c.event.timeMs).toList(), equals([200, 500, 900]));
      expect(player.pointerIndex, equals(3));

      player.dispose();
    });

    test('binary-searches pointer on forward and backward seek without bursting', () async {
      final fakeOutput = _FakeHapticOutput();
      Duration fakeClock = Duration.zero;
      final player = HapticPlayer(
        output: fakeOutput,
        clockProvider: () => fakeClock,
      );

      player.updateSettings(const HapticSettings(enabled: true, intensity: 0.75));
      await player.setTimeline(makeTimeline([200, 500, 900, 1400, 2000]));
      player.updatePlaybackState(isPlaying: true, playbackSpeed: 1.0, currentPosition: Duration.zero);

      // Jump straight to 1300 ms -> skips 200, 500, 900 without firing them!
      fakeClock = const Duration(milliseconds: 100);
      player.onPositionUpdate(const Duration(milliseconds: 1300));
      expect(fakeOutput.played, isEmpty);
      expect(player.pointerIndex, equals(3)); // index of 1400 ms

      // Advance past 1400 ms
      fakeClock = const Duration(milliseconds: 210);
      player.onPositionUpdate(const Duration(milliseconds: 1410));
      expect(fakeOutput.played.map((c) => c.event.timeMs).toList(), equals([1400]));
      expect(player.pointerIndex, equals(4));

      // Seek backward to 450 ms -> pointer rewinds to 500 ms (index 1)
      fakeClock = const Duration(milliseconds: 300);
      player.onPositionUpdate(const Duration(milliseconds: 450));
      expect(player.pointerIndex, equals(1));

      player.dispose();
    });

    test('applies Bluetooth syncOffsetMs (-300 to +300 ms) accurately', () async {
      final fakeOutput = _FakeHapticOutput();
      Duration fakeClock = Duration.zero;
      final player = HapticPlayer(
        output: fakeOutput,
        clockProvider: () => fakeClock,
      );

      // +200 ms offset delays haptic until player reaches 500 + 200 = 700 ms.
      player.updateSettings(const HapticSettings(enabled: true, intensity: 0.8, syncOffsetMs: 200));
      await player.setTimeline(makeTimeline([500]));
      player.updatePlaybackState(isPlaying: true, playbackSpeed: 1.0, currentPosition: Duration.zero);

      fakeClock = const Duration(milliseconds: 510);
      player.onPositionUpdate(const Duration(milliseconds: 510));
      expect(fakeOutput.played, isEmpty);

      fakeClock = const Duration(milliseconds: 710);
      player.onPositionUpdate(const Duration(milliseconds: 710));
      expect(fakeOutput.played.length, equals(1));
      expect(fakeOutput.played.first.event.timeMs, equals(500));

      // -100 ms offset fires a 500 ms event when player reaches 400 ms.
      fakeOutput.played.clear();
      player.updateSettings(const HapticSettings(enabled: true, intensity: 0.8, syncOffsetMs: -100));
      player.onSeek(Duration.zero);

      fakeClock = const Duration(milliseconds: 1120);
      player.onPositionUpdate(const Duration(milliseconds: 410));
      expect(fakeOutput.played.length, equals(1));

      player.dispose();
    });

    test('stops output on pause and respects positionStream integration', () async {
      final fakeOutput = _FakeHapticOutput();
      Duration fakeClock = Duration.zero;
      final streamCtrl = StreamController<Duration>();
      final player = HapticPlayer(
        output: fakeOutput,
        clockProvider: () => fakeClock,
      );

      player.attachPositionStream(streamCtrl.stream);
      player.updateSettings(const HapticSettings(enabled: true, intensity: 0.7));
      await player.setTimeline(makeTimeline([300, 600]));
      player.updatePlaybackState(isPlaying: true, playbackSpeed: 1.0, currentPosition: Duration.zero);

      fakeClock = const Duration(milliseconds: 310);
      streamCtrl.add(const Duration(milliseconds: 310));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(fakeOutput.played.length, equals(1));

      // Pause suppresses subsequent ticks
      player.updatePlaybackState(isPlaying: false, playbackSpeed: 1.0);
      expect(fakeOutput.stopCount, greaterThanOrEqualTo(1));

      fakeClock = const Duration(milliseconds: 610);
      streamCtrl.add(const Duration(milliseconds: 610));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(fakeOutput.played.length, equals(1));

      await streamCtrl.close();
      player.dispose();
    });

    test('passes light-to-medium kicks at default sensitivity without over-attenuation', () async {
      final fakeOutput = _FakeHapticOutput();
      Duration fakeClock = Duration.zero;
      final player = HapticPlayer(
        output: fakeOutput,
        clockProvider: () => fakeClock,
      );

      player.updateSettings(const HapticSettings(enabled: true, intensity: 0.68, bassSensitivity: 1.0));
      await player.setTimeline(makeTimeline([250], intensity: 0.30));
      player.updatePlaybackState(isPlaying: true, playbackSpeed: 1.0, currentPosition: Duration.zero);

      fakeClock = const Duration(milliseconds: 260);
      player.onPositionUpdate(const Duration(milliseconds: 260));

      expect(fakeOutput.played.length, equals(1));
      expect(fakeOutput.played.first.event.intensity, closeTo(0.30, 0.001));
      player.dispose();
    });

    test('HapticSettingsNotifier.resetDefaults restores optimal best config', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(hapticSettingsProvider);
      final notifier = container.read(hapticSettingsProvider.notifier);
      await notifier.setEnabled(false);
      await notifier.setIntensity(0.25);
      await notifier.setBassSensitivity(1.8);
      await notifier.setSyncOffsetMs(180);
      await notifier.setPlayInBackground(true);

      await notifier.resetDefaults();
      final state = container.read(hapticSettingsProvider);
      expect(state.enabled, isTrue);
      expect(state.intensity, closeTo(0.68, 0.001));
      expect(state.bassSensitivity, closeTo(1.0, 0.001));
      expect(state.syncOffsetMs, equals(0));
      expect(state.playInBackground, isFalse);
    });
  });
}
