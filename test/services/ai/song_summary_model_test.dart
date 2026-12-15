import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/services/ai/song_summary_service.dart';

void main() {
  group('SongSummary model', () {
    test('preserves isFallback and hasLyricsContext across JSON round-trip', () {
      final summary = SongSummary(
        theme: 'A celebration of friendship and loyalty.',
        emotions: 'Energetic, Proud, Joyful',
        message: 'True friends stand by you.',
        culturalNotes: 'Modern Punjabi pop.',
        language: 'English',
        isFallback: false,
        hasLyricsContext: true,
      );

      final roundTrip = SongSummary.fromJson(summary.toJson());
      expect(roundTrip.theme, equals(summary.theme));
      expect(roundTrip.isFallback, isFalse);
      expect(roundTrip.hasLyricsContext, isTrue);

      final fallback = SongSummary(
        theme: 'Unavailable',
        emotions: '',
        message: 'Retry',
        isFallback: true,
      );
      expect(SongSummary.fromJson(fallback.toJson()).isFallback, isTrue);
    });
  });
}
