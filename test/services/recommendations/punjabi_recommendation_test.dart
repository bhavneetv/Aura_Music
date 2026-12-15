import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:music_app/models/track.dart';
import 'package:music_app/services/recommendation/recommendation_engine.dart';
import 'package:music_app/services/storage/storage_service.dart';

Track _track({
  required String id,
  required String title,
  required String artist,
  required String genre,
}) =>
    Track(
      id: id,
      title: title,
      artist: artist,
      album: 'Album',
      duration: '3:20',
      artworkUrl: '',
      audioUrl: 'https://example.com/$id.mp4',
      genre: genre,
    );

void main() {
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('rec_test_hive_');
    Hive.init(tempDir.path);
    for (final boxName in [
      'settings_box',
      'profile_box',
      'playlists_box',
      'favorites_box',
      'history_box',
      'downloads_box',
      'queue_box',
      'affinity_box',
      'song_summaries_box',
      'lyrics_box',
      'waveform_box',
    ]) {
      await Hive.openBox(boxName);
    }
  });

  tearDownAll(() async {
    await Hive.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('Punjabi current track ranks Punjabi music far above English poems even with English preference', () async {
    await StorageService.savePreferredLanguages(['English', 'Hindi']);

    final current = _track(
      id: 'p1',
      title: 'Yaar Beli',
      artist: 'Guri',
      genre: 'PUNJABI',
    );
    final punjabiCandidate = _track(
      id: 'p2',
      title: 'Softly',
      artist: 'Karan Aujla',
      genre: 'PUNJABI',
    );
    final englishPoem = _track(
      id: 'e1',
      title: 'Rainy Night Poem',
      artist: 'Spoken Poet',
      genre: 'ENGLISH',
    );
    final englishPop = _track(
      id: 'e2',
      title: 'Midnight Pop',
      artist: 'Pop Star',
      genre: 'ENGLISH',
    );

    final ranked = RecommendationEngine.instance.rankRecommendations(
      [englishPoem, englishPop, punjabiCandidate],
      currentTrack: current,
    );

    expect(ranked.first.id, equals('p2'));
    final punjabiScore = RecommendationEngine.instance.calculateAffinityScore(
      punjabiCandidate,
      currentTrack: current,
    );
    final poemScore = RecommendationEngine.instance.calculateAffinityScore(
      englishPoem,
      currentTrack: current,
    );
    expect(punjabiScore, greaterThan(poemScore + 1000));
  });
}
