import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persistent user configuration for Apple Music-style Music Haptics.
class HapticSettings {
  static const String _keyEnabled = 'music_haptics_enabled';
  static const String _keyIntensity = 'music_haptics_intensity';
  static const String _keyBassSensitivity = 'music_haptics_bass_sensitivity';
  static const String _keySyncOffsetMs = 'music_haptics_sync_offset_ms';
  static const String _keyPlayInBackground = 'music_haptics_play_in_background';

  /// Master on/off toggle for music-synced haptics.
  final bool enabled;

  /// Overall haptic strength multiplier in [0.0, 1.0].
  /// Default is 0.68 so haptics feel crisp and refined rather than harsh.
  final double intensity;

  /// Bass kick sensitivity in [0.5, 2.0].
  /// Higher values allow lighter bass grooves through; lower values isolate big kicks.
  final double bassSensitivity;

  /// User-adjustable latency compensation in [-300, +300] ms.
  /// Positive values delay haptics to match Bluetooth A2DP audio latency.
  final int syncOffsetMs;

  /// Whether to continue playing haptics while the app is minimized / screen is off (Android).
  /// Increases battery power consumption.
  final bool playInBackground;

  const HapticSettings({
    this.enabled = false,
    this.intensity = 0.68,
    this.bassSensitivity = 1.0,
    this.syncOffsetMs = 0,
    this.playInBackground = false,
  });

  HapticSettings copyWith({
    bool? enabled,
    double? intensity,
    double? bassSensitivity,
    int? syncOffsetMs,
    bool? playInBackground,
  }) {
    return HapticSettings(
      enabled: enabled ?? this.enabled,
      intensity: (intensity ?? this.intensity).clamp(0.0, 1.0),
      bassSensitivity: (bassSensitivity ?? this.bassSensitivity).clamp(0.5, 2.0),
      syncOffsetMs: (syncOffsetMs ?? this.syncOffsetMs).clamp(-300, 300),
      playInBackground: playInBackground ?? this.playInBackground,
    );
  }

  static Future<HapticSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    return HapticSettings(
      enabled: prefs.getBool(_keyEnabled) ?? false,
      intensity: (prefs.getDouble(_keyIntensity) ?? 0.68).clamp(0.0, 1.0),
      bassSensitivity: (prefs.getDouble(_keyBassSensitivity) ?? 1.0).clamp(0.5, 2.0),
      syncOffsetMs: (prefs.getInt(_keySyncOffsetMs) ?? 0).clamp(-300, 300),
      playInBackground: prefs.getBool(_keyPlayInBackground) ?? false,
    );
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setBool(_keyEnabled, enabled),
      prefs.setDouble(_keyIntensity, intensity),
      prefs.setDouble(_keyBassSensitivity, bassSensitivity),
      prefs.setInt(_keySyncOffsetMs, syncOffsetMs),
      prefs.setBool(_keyPlayInBackground, playInBackground),
    ]);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is HapticSettings &&
        other.enabled == enabled &&
        other.intensity == intensity &&
        other.bassSensitivity == bassSensitivity &&
        other.syncOffsetMs == syncOffsetMs &&
        other.playInBackground == playInBackground;
  }

  @override
  int get hashCode =>
      Object.hash(enabled, intensity, bassSensitivity, syncOffsetMs, playInBackground);
}

/// Riverpod notifier managing [HapticSettings] persistence and live updates.
class HapticSettingsNotifier extends Notifier<HapticSettings> {
  bool _loaded = false;

  @override
  HapticSettings build() {
    if (!_loaded) {
      _loaded = true;
      _hydrate();
    }
    return const HapticSettings();
  }

  Future<void> _hydrate() async {
    final loaded = await HapticSettings.load();
    state = loaded;
  }

  Future<void> setEnabled(bool enabled) async {
    state = state.copyWith(enabled: enabled);
    await state.save();
  }

  Future<void> setIntensity(double intensity) async {
    state = state.copyWith(intensity: intensity);
    await state.save();
  }

  Future<void> setBassSensitivity(double sensitivity) async {
    state = state.copyWith(bassSensitivity: sensitivity);
    await state.save();
  }

  Future<void> setSyncOffsetMs(int offsetMs) async {
    state = state.copyWith(syncOffsetMs: offsetMs);
    await state.save();
  }

  Future<void> setPlayInBackground(bool playInBackground) async {
    state = state.copyWith(playInBackground: playInBackground);
    await state.save();
  }

  Future<void> resetDefaults() async {
    state = const HapticSettings(
      enabled: true,
      intensity: 0.68,
      bassSensitivity: 1.0,
      syncOffsetMs: 0,
      playInBackground: false,
    );
    await state.save();
  }
}

final hapticSettingsProvider =
    NotifierProvider<HapticSettingsNotifier, HapticSettings>(HapticSettingsNotifier.new);
