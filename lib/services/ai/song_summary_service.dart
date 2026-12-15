import 'dart:convert';
import 'package:flutter/foundation.dart';
import '../lyrics/lyrics_service.dart';
import '../storage/storage_service.dart';
import 'ai_service.dart';

class LyricLineExplanation {
  final String line;
  final String explanation;

  LyricLineExplanation({required this.line, required this.explanation});

  Map<String, dynamic> toJson() => {
    'line': line,
    'explanation': explanation,
  };

  factory LyricLineExplanation.fromJson(Map<String, dynamic> json) => LyricLineExplanation(
    line: json['line']?.toString() ?? '',
    explanation: json['explanation']?.toString() ?? '',
  );
}

class SongSummary {
  final String theme;
  final String emotions;
  final String message;
  final String culturalNotes;
  final String language;
  final List<LyricLineExplanation> lineByLineExplanations;
  final bool isFallback;
  final bool hasLyricsContext;

  SongSummary({
    required this.theme,
    required this.emotions,
    required this.message,
    this.culturalNotes = '',
    this.language = 'English',
    this.lineByLineExplanations = const [],
    this.isFallback = false,
    this.hasLyricsContext = false,
  });

  Map<String, dynamic> toJson() => {
    'theme': theme,
    'emotions': emotions,
    'message': message,
    'culturalNotes': culturalNotes,
    'language': language,
    'lineByLineExplanations': lineByLineExplanations.map((e) => e.toJson()).toList(),
    'isFallback': isFallback,
    'hasLyricsContext': hasLyricsContext,
    'generatedAt': DateTime.now().toIso8601String(),
  };

  factory SongSummary.fromJson(Map<String, dynamic> json) => SongSummary(
    theme: json['theme']?.toString() ?? '',
    emotions: json['emotions']?.toString() ?? '',
    message: json['message']?.toString() ?? '',
    culturalNotes: json['culturalNotes']?.toString() ?? '',
    language: json['language']?.toString() ?? 'English',
    lineByLineExplanations: json['lineByLineExplanations'] != null && json['lineByLineExplanations'] is List
        ? (json['lineByLineExplanations'] as List).map((e) => LyricLineExplanation.fromJson(Map<String, dynamic>.from(e as Map))).toList()
        : [],
    isFallback: json['isFallback'] == true,
    hasLyricsContext: json['hasLyricsContext'] == true,
  );
}

class SongSummaryService {
  static final SongSummaryService instance = SongSummaryService._internal();
  SongSummaryService._internal();

  bool _isPoisonedFallback(SongSummary s) {
    if (s.isFallback) return true;
    final themeLower = s.theme.toLowerCase();
    if (themeLower.contains('musical release by ') &&
        themeLower.contains('emotive vocal delivery')) {
      return true;
    }
    if (s.lineByLineExplanations.any((e) {
      final exp = e.explanation.toLowerCase();
      return exp.contains('now the author expresses the main message') ||
          exp.contains('author conveys emotional narrative') ||
          exp.contains('sets the scene, introducing the central mood');
    })) {
      return true;
    }
    return false;
  }

  /// Get song summary — returns cached AI version if available, otherwise fetches lyrics
  /// if missing and generates via AiService. Never caches fallback placeholder summaries.
  Future<SongSummary> getSummary({
    required String trackId,
    required String title,
    required String artist,
    required String album,
    required String genre,
    String? lyricsText,
    bool forceRefresh = false,
  }) async {
    final langCode = (StorageService.getSetting('summary_language', defaultValue: 'en') as String).toLowerCase();

    String summaryLangName = 'English';
    if (langCode == 'hi' || langCode == 'hindi') {
      summaryLangName = 'Hindi';
    } else if (langCode == 'hinglish' || langCode == 'hi_en') {
      summaryLangName = 'Hinglish (Casual conversational mix of Hindi and English written in Latin/English script, e.g., "Iss song mein singer apne heartbreak and feelings express kar raha hai...")';
    }

    // Ensure we have real lyrics before calling AI so summaries are accurate, not guessed.
    String? resolvedLyrics = lyricsText?.trim();
    if ((resolvedLyrics == null || resolvedLyrics.isEmpty) && trackId.isNotEmpty) {
      try {
        final lyricsRes = await LyricsService.instance
            .fetchLyrics(
              trackId: trackId,
              title: title,
              artist: artist,
              album: album,
              durationStr: '',
            )
            .timeout(const Duration(seconds: 4));
        if (lyricsRes.synced != null && lyricsRes.synced!.isNotEmpty) {
          resolvedLyrics = lyricsRes.synced!.map((l) => l.text).join('\n');
        } else if (lyricsRes.plain != null && lyricsRes.plain!.trim().isNotEmpty) {
          resolvedLyrics = lyricsRes.plain!.trim();
        }
      } catch (_) {}
    }
    final hasLyrics = resolvedLyrics != null && resolvedLyrics.isNotEmpty;
    final cacheKey = '${trackId}_$langCode';

    if (!forceRefresh) {
      final cached = StorageService.getSongSummary(cacheKey);
      if (cached != null) {
        final parsed = SongSummary.fromJson(cached);
        // Re-generate if cached item was an old fallback or was generated without lyrics
        // when real lyrics are now available.
        final shouldUpgradeWithLyrics = hasLyrics && !parsed.hasLyricsContext;
        if (parsed.theme.isNotEmpty && !_isPoisonedFallback(parsed) && !shouldUpgradeWithLyrics) {
          return parsed;
        }
      }
    }

    try {
      final summary = await _generateAISummary(
        title: title,
        artist: artist,
        album: album,
        genre: genre,
        lyricsText: resolvedLyrics,
        outputLanguage: summaryLangName,
      );

      if (summary != null && summary.theme.isNotEmpty && !summary.isFallback) {
        await StorageService.saveSongSummary(cacheKey, summary.toJson());
        return summary;
      }
    } catch (e) {
      debugPrint('[SongSummaryService] AI generation failed: $e');
    }

    // Never persist metadata fallbacks into Hive so retry/next open can succeed with AI.
    return _generateMetadataFallback(
      title: title,
      artist: artist,
      album: album,
      genre: genre,
      language: summaryLangName,
    );
  }

  /// Generate AI summary using unified AiService (Groq -> Gemini fallback)
  Future<SongSummary?> _generateAISummary({
    required String title,
    required String artist,
    required String album,
    required String genre,
    String? lyricsText,
    required String outputLanguage,
  }) async {
    final hasLyrics = lyricsText != null && lyricsText.trim().isNotEmpty;
    final String lyricsBlock = hasLyrics
        ? '\nFULL LYRICS OF THE SONG:\n$lyricsText\n'
        : '\n(No lyric text was found locally. Summarize ONLY based on verified knowledge of "$title" by $artist; do NOT invent fake lyrics or unrelated story details. If you do not recognize the exact song lyrics, focus accurately on its artist style, album/film context, and mood.)\n';

    final prompt = '''You are a master music critic and cultural storyteller.
Analyze the song "$title" by $artist (Album: "$album", Genre/Language: "$genre").
$lyricsBlock
Provide an accurate narrative summary of the song in $outputLanguage.

CRITICAL INSTRUCTIONS:
- Base your summary strictly on the provided lyrics (if given) and real facts about this song. Never invent fake plotlines or unrelated stories.
- Cover the progression from opening to chorus and ending in 4-6 clear, natural sentences.
- Do NOT output narrator meta-phrases like "the narrator said that" or "now the author expresses". Write naturally about what the song is about.
- If language is Hinglish, write naturally in casual Hinglish (Hindi in Latin/English script).

Format your response EXACTLY with these 4 headers (no extra intro/outro):
THEME: [4-6 sentence summary of the song]
EMOTIONS: [3-5 comma-separated emotion tags]
MESSAGE: [1-2 sentence core message]
CULTURAL: [1-2 sentence musical/cultural context]''';

    final (text, _) = await AiService.instance.generate(prompt);
    return _parseAIResponse(text, outputLanguage, hasLyricsContext: hasLyrics);
  }

  /// Parse structured AI response into SongSummary
  SongSummary? _parseAIResponse(
    String text,
    String language, {
    bool hasLyricsContext = false,
  }) {
    if (text.trim().isEmpty) return null;

    final cleanText = text
        .replaceAll('**', '')
        .replaceAll('##', '')
        .replaceAll(RegExp(r'^\s*\d+\.\s*', multiLine: true), '')
        .trim();

    String theme = '';
    String emotions = '';
    String message = '';
    String cultural = '';

    final themeMatch = RegExp(
      r'(?:THEME|SUMMARY)\s*[:\-]\s*([\s\S]*?)(?=(?:EMOTIONS|MESSAGE|CULTURAL)\s*[:\-]|$)',
      caseSensitive: false,
    ).firstMatch(cleanText);
    final emotionsMatch = RegExp(
      r'EMOTIONS\s*[:\-]\s*([\s\S]*?)(?=(?:MESSAGE|CULTURAL|THEME)\s*[:\-]|$)',
      caseSensitive: false,
    ).firstMatch(cleanText);
    final messageMatch = RegExp(
      r'MESSAGE\s*[:\-]\s*([\s\S]*?)(?=(?:CULTURAL|THEME|EMOTIONS)\s*[:\-]|$)',
      caseSensitive: false,
    ).firstMatch(cleanText);
    final culturalMatch = RegExp(
      r'CULTURAL(?:\s*NOTES)?\s*[:\-]\s*([\s\S]*?)(?=$)',
      caseSensitive: false,
    ).firstMatch(cleanText);

    if (themeMatch != null) theme = themeMatch.group(1)?.trim() ?? '';
    if (emotionsMatch != null) emotions = emotionsMatch.group(1)?.trim() ?? '';
    if (messageMatch != null) message = messageMatch.group(1)?.trim() ?? '';
    if (culturalMatch != null) cultural = culturalMatch.group(1)?.trim() ?? '';

    if (cultural.toLowerCase() == 'none') cultural = '';

    if (theme.isEmpty) {
      theme = cleanText;
    }

    if (theme.isEmpty) return null;

    return SongSummary(
      theme: theme,
      emotions: emotions,
      message: message,
      culturalNotes: cultural,
      language: language,
      hasLyricsContext: hasLyricsContext,
      isFallback: false,
    );
  }

  SongSummary _generateMetadataFallback({
    required String title,
    required String artist,
    required String album,
    required String genre,
    String language = 'English',
  }) {
    final artistClean = artist.split(',').first.trim();
    return SongSummary(
      theme: 'Could not reach AI summary for "$title" by $artistClean right now.',
      emotions: '',
      message: 'Tap refresh to try generating the AI summary again.',
      culturalNotes: album.isNotEmpty && album != 'Single' ? 'Album: $album' : '',
      language: language,
      lineByLineExplanations: const [],
      isFallback: true,
      hasLyricsContext: false,
    );
  }

  Future<void> clearCache(String trackId) async {
    final langCode = (StorageService.getSetting('summary_language', defaultValue: 'en') as String).toLowerCase();
    await StorageService.clearSongSummary('${trackId}_$langCode');
    await StorageService.clearSongSummary(trackId);
  }

  /// Generate line-by-line AI explanations for a list of lyric lines
  Future<Map<int, String>> getLineExplanations({
    required String title,
    required String artist,
    required List<String> lyricLines,
  }) async {
    if (lyricLines.isEmpty) return {};

    final cleanLines = lyricLines.take(30).toList();
    final langCode = (StorageService.getSetting('summary_language', defaultValue: 'en') as String).toLowerCase();
    String outputLang = 'English';
    if (langCode == 'hi' || langCode == 'hindi') {
      outputLang = 'Hindi';
    } else if (langCode == 'hinglish') {
      outputLang = 'Hinglish (casual Hindi written in Latin/English script)';
    }

    final prompt = '''You are a master music lyricist and cultural translator.
Analyze the song "$title" by $artist and provide short 1-sentence explanations for each of the following lyric lines in $outputLang.
Explain what the author/artist is expressing or implying in each line (hidden meaning, mood, or metaphor).

Lyric lines:
${cleanLines.asMap().entries.map((e) => '${e.key + 1}. ${e.value}').join('\n')}

Output format MUST be valid JSON array of objects:
[
  {"index": 1, "explanation": "Short 1-sentence explanation of what author means in line 1"}
]
OUTPUT ONLY JSON:''';

    try {
      final (response, _) = await AiService.instance.generate(prompt);
      final jsonStart = response.indexOf('[');
      final jsonEnd = response.lastIndexOf(']');
      if (jsonStart != -1 && jsonEnd != -1) {
        final cleanJson = response.substring(jsonStart, jsonEnd + 1);
        final List decoded = jsonDecode(cleanJson) as List;
        final Map<int, String> map = {};
        for (final item in decoded) {
          if (item is Map) {
            final idx = (int.tryParse(item['index']?.toString() ?? '') ?? 0) - 1;
            var exp = item['explanation']?.toString().trim() ?? '';
            final expLower = exp.toLowerCase();
            if (expLower.contains('understand the source') ||
                expLower.contains('gurmukhi script') ||
                expLower.contains('typical punjabi rap') ||
                expLower.contains('i need to translate') ||
                expLower.contains('i must maintain') ||
                expLower.startsWith('**understand')) {
              continue;
            }
            if (idx >= 0 && idx < lyricLines.length && exp.isNotEmpty) {
              map[idx] = exp;
            }
          }
        }
        if (map.isNotEmpty) return map;
      }
    } catch (e) {
      debugPrint('[SongSummaryService] line-by-line generation error: $e');
    }

    final Map<int, String> fallback = {};
    for (var i = 0; i < lyricLines.length; i++) {
      final line = lyricLines[i].trim();
      if (line.isNotEmpty) {
        fallback[i] = 'Author conveys emotional narrative and deep vocal expression in this line.';
      }
    }
    return fallback;
  }
}
