import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/track.dart';
import 'package:music_app/services/haptics/music_haptics_coordinator.dart';

Track _track(String id) => Track(
      id: id,
      title: 'Track $id',
      artist: 'Artist',
      album: 'Album',
      duration: '3:20',
      artworkUrl: '',
      audioUrl: 'https://example.com/$id.mp4',
      genre: 'Pop',
    );

void main() {
  group('MusicHapticsCoordinator.resolveUpcomingTracks', () {
    test('returns next N upcoming tracks in sequential queue', () {
      final queue = [_track('a'), _track('b'), _track('c'), _track('d')];

      final upcoming = MusicHapticsCoordinator.resolveUpcomingTracks(
        queue: queue,
        currentIndex: 1,
        repeatAll: false,
        activeTrackId: 'b',
        limit: 2,
      );

      expect(upcoming.map((t) => t.id).toList(), equals(['c', 'd']));
    });

    test('wraps around when repeatAll is enabled', () {
      final queue = [_track('a'), _track('b'), _track('c')];

      final upcoming = MusicHapticsCoordinator.resolveUpcomingTracks(
        queue: queue,
        currentIndex: 2,
        repeatAll: true,
        activeTrackId: 'c',
        limit: 2,
      );

      expect(upcoming.map((t) => t.id).toList(), equals(['a', 'b']));
    });

    test('stops at queue end when repeatAll is disabled', () {
      final queue = [_track('a'), _track('b'), _track('c')];

      final upcoming = MusicHapticsCoordinator.resolveUpcomingTracks(
        queue: queue,
        currentIndex: 2,
        repeatAll: false,
        activeTrackId: 'c',
        limit: 2,
      );

      expect(upcoming, isEmpty);
    });

    test('deduplicates repeated track IDs and current active track', () {
      final queue = [_track('a'), _track('b'), _track('b'), _track('c'), _track('a')];

      final upcoming = MusicHapticsCoordinator.resolveUpcomingTracks(
        queue: queue,
        currentIndex: 1,
        repeatAll: true,
        activeTrackId: 'b',
        limit: 2,
      );

      expect(upcoming.map((t) => t.id).toList(), equals(['c', 'a']));
    });

    test('skips YouTube tracks when checking haptics support and preloading', () {
      final ytTrack = Track(
        id: 'yt_abc123',
        title: 'YT Track',
        artist: 'Artist',
        album: 'YouTube',
        duration: '3:00',
        artworkUrl: '',
        audioUrl: 'https://rr1.googlevideo.com/videoplayback?itag=140',
        genre: 'YouTube',
        source: 'youtube',
        youtubeVideoId: 'abc123',
      );
      final saavnTrack = _track('saavn_1');

      expect(MusicHapticsCoordinator.isTrackSupportedForHaptics(ytTrack), isFalse);
      expect(MusicHapticsCoordinator.isTrackSupportedForHaptics(saavnTrack), isTrue);

      final queue = [_track('cur'), ytTrack, saavnTrack];
      final upcoming = MusicHapticsCoordinator.resolveUpcomingTracks(
        queue: queue,
        currentIndex: 0,
        repeatAll: false,
        activeTrackId: 'cur',
        limit: 2,
      );
      expect(upcoming.map((t) => t.id).toList(), equals(['saavn_1']));
    });
  });
}
