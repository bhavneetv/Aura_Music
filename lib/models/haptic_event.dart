/// Type of haptic event generated from audio analysis.
enum HapticEventType {
  /// Short, punchy impulse aligned to kick drums and low-end transients.
  transient,

  /// Subtle sustained vibration for prolonged sub-bass notes and 808 swells.
  continuous,
}

/// A single timestamped haptic event in a pre-analyzed track timeline.
class HapticEvent {
  /// Timestamp in milliseconds from the start of the track.
  final int timeMs;

  /// Normalized haptic strength in [0.0, 1.0].
  final double intensity;

  /// Event duration in milliseconds (short for transient, longer for continuous).
  final int durationMs;

  /// Whether this event is a transient kick or a sustained low-frequency swell.
  final HapticEventType type;

  /// Spectral sharpness hint in [0.0, 1.0] (lower = deeper, warmer thump).
  final double sharpness;

  const HapticEvent({
    required this.timeMs,
    required this.intensity,
    required this.durationMs,
    required this.type,
    this.sharpness = 0.25,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        't': timeMs,
        'i': double.parse(intensity.toStringAsFixed(3)),
        'd': durationMs,
        'k': type == HapticEventType.transient ? 0 : 1,
        's': double.parse(sharpness.toStringAsFixed(2)),
      };

  factory HapticEvent.fromJson(Map<String, dynamic> json) {
    final rawType = json['k'] ?? json['type'];
    final HapticEventType parsedType;
    if (rawType is int) {
      parsedType = rawType == 0 ? HapticEventType.transient : HapticEventType.continuous;
    } else if (rawType is String) {
      parsedType = rawType == 'continuous'
          ? HapticEventType.continuous
          : HapticEventType.transient;
    } else {
      parsedType = HapticEventType.transient;
    }

    return HapticEvent(
      timeMs: (json['t'] ?? json['timeMs'] as num).toInt(),
      intensity: ((json['i'] ?? json['intensity'] as num).toDouble()).clamp(0.0, 1.0),
      durationMs: (json['d'] ?? json['durationMs'] as num).toInt(),
      type: parsedType,
      sharpness: ((json['s'] ?? json['sharpness'] ?? (parsedType == HapticEventType.transient ? 0.25 : 0.14)) as num)
          .toDouble()
          .clamp(0.0, 1.0),
    );
  }
}

/// Pre-computed haptic timeline cached per track ID.
class HapticTimeline {
  static const int currentSchemaVersion = 2;

  final int version;
  final String trackId;
  final int sampleRate;
  final int durationMs;
  final List<HapticEvent> events;
  final DateTime analyzedAt;

  const HapticTimeline({
    this.version = currentSchemaVersion,
    required this.trackId,
    required this.sampleRate,
    required this.durationMs,
    required this.events,
    required this.analyzedAt,
  });

  bool get isEmpty => events.isEmpty;
  bool get isNotEmpty => events.isNotEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'version': version,
        'trackId': trackId,
        'sampleRate': sampleRate,
        'durationMs': durationMs,
        'analyzedAt': analyzedAt.toIso8601String(),
        'events': events.map((e) => e.toJson()).toList(growable: false),
      };

  factory HapticTimeline.fromJson(Map<String, dynamic> json) {
    final rawEvents = (json['events'] as List<dynamic>? ?? const <dynamic>[]);
    final events = rawEvents
        .whereType<Map<String, dynamic>>()
        .map(HapticEvent.fromJson)
        .toList(growable: false);

    return HapticTimeline(
      version: (json['version'] as num?)?.toInt() ?? 1,
      trackId: json['trackId']?.toString() ?? '',
      sampleRate: (json['sampleRate'] as num?)?.toInt() ?? 22050,
      durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
      events: events,
      analyzedAt: DateTime.tryParse(json['analyzedAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}
