import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../main.dart';
import '../../models/track.dart';
import '../../providers/playback_provider.dart';
import '../services/audio/audio_handler.dart';
import '../services/haptics/haptic_settings.dart';
import '../services/haptics/music_haptics_coordinator.dart';

/// Singleton coordinator wired into Riverpod playback & settings state.
final musicHapticsCoordinatorProvider = Provider<MusicHapticsCoordinator>((ref) {
  final handler = ref.watch(audioHandlerProvider) as MyAudioHandler;
  final initialSettings = ref.read(hapticSettingsProvider);

  final coordinator = MusicHapticsCoordinator(audioHandler: handler);
  coordinator.init(initialSettings);

  // Sync settings changes immediately.
  ref.listen<HapticSettings>(hapticSettingsProvider, (_, next) {
    coordinator.updateSettings(next);
  });

  // Sync track changes.
  ref.listen<Track?>(
    playbackProvider.select((s) => s.currentTrack),
    (_, nextTrack) {
      coordinator.onTrackChanged(nextTrack);
    },
    fireImmediately: true,
  );

  // Preload upcoming tracks in queue so next/skip transitions have 0 ms haptic delay.
  ref.listen<({List<Track> queue, int currentIndex, RepeatMode repeatMode})>(
    playbackProvider.select(
      (s) => (queue: s.queue, currentIndex: s.currentIndex, repeatMode: s.repeatMode),
    ),
    (_, next) {
      coordinator.updateQueueContext(
        queue: next.queue,
        currentIndex: next.currentIndex,
        repeatAll: next.repeatMode == RepeatMode.all,
      );
    },
    fireImmediately: true,
  );

  // Sync play/pause & speed changes.
  ref.listen<({bool isPlaying, double speed})>(
    playbackProvider.select((s) => (isPlaying: s.isPlaying, speed: s.playbackSpeed)),
    (_, next) {
      coordinator.updatePlaybackState(
        isPlaying: next.isPlaying,
        playbackSpeed: next.speed,
        currentPosition: handler.player.position,
      );
    },
    fireImmediately: true,
  );

  ref.onDispose(coordinator.dispose);
  return coordinator;
});

/// Stream of live [MusicHapticsStatusSnapshot] for UI indicators (Settings & Now Playing).
final musicHapticsStatusProvider = StreamProvider<MusicHapticsStatusSnapshot>((ref) async* {
  final coordinator = ref.watch(musicHapticsCoordinatorProvider);
  yield coordinator.currentStatus;
  yield* coordinator.statusStream;
});
