import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../storage/storage_service.dart';

/// Studio equalizer preset configuration with 5-band gains, optional Bass Boost,
/// and optional Loudness / Preamp boost.
class EqualizerPreset {
  final String name;
  final List<double> gains; // 60 Hz, 230 Hz, 910 Hz, 4 kHz, 14 kHz in [-12, +12] dB
  final double bassBoost; // 0.0 to 1.0
  final double loudnessDb; // 0.0 to 10.0 dB
  final bool isCustom;

  const EqualizerPreset({
    required this.name,
    required this.gains,
    this.bassBoost = 0.0,
    this.loudnessDb = 0.0,
    this.isCustom = false,
  });
}

/// Manages hardware-backed 5-band Equalizer, Bass Boost, Loudness Enhancer,
/// built-in + custom presets, and persistence via [StorageService].
class EqualizerService {
  static const MethodChannel _channel =
      MethodChannel('com.example.music_app/audio_routing');

  static const List<String> bandLabels = [
    '60 Hz',
    '230 Hz',
    '910 Hz',
    '4 kHz',
    '14 kHz',
  ];

  static const Map<String, EqualizerPreset> builtInPresets = {
    'Flat': EqualizerPreset(
      name: 'Flat',
      gains: [0.0, 0.0, 0.0, 0.0, 0.0],
    ),
    'Bass Boost': EqualizerPreset(
      name: 'Bass Boost',
      gains: [6.5, 4.0, 0.5, 0.0, 1.0],
      bassBoost: 0.55,
      loudnessDb: 1.5,
    ),
    'Punjabi & Hip-Hop': EqualizerPreset(
      name: 'Punjabi & Hip-Hop',
      gains: [6.0, 3.5, 1.0, 2.5, 3.5],
      bassBoost: 0.50,
      loudnessDb: 2.0,
    ),
    'Vocal Clarity': EqualizerPreset(
      name: 'Vocal Clarity',
      gains: [-2.0, 1.0, 4.5, 3.5, 1.5],
      bassBoost: 0.0,
      loudnessDb: 1.5,
    ),
    'Pop': EqualizerPreset(
      name: 'Pop',
      gains: [-1.5, 1.5, 3.5, 2.5, -0.5],
      bassBoost: 0.20,
    ),
    'Rock': EqualizerPreset(
      name: 'Rock',
      gains: [4.5, 2.0, -1.0, 2.5, 5.0],
      bassBoost: 0.25,
      loudnessDb: 1.0,
    ),
    'Electronic': EqualizerPreset(
      name: 'Electronic',
      gains: [5.5, 3.0, 0.0, 3.5, 4.5],
      bassBoost: 0.45,
      loudnessDb: 1.5,
    ),
    'Lo-Fi': EqualizerPreset(
      name: 'Lo-Fi',
      gains: [3.5, 1.5, -1.5, -3.5, -4.5],
      bassBoost: 0.25,
    ),
    'Acoustic': EqualizerPreset(
      name: 'Acoustic',
      gains: [1.5, 2.0, 1.5, 3.0, 2.5],
    ),
    'Late Night': EqualizerPreset(
      name: 'Late Night',
      gains: [2.0, 1.5, 2.5, 1.0, -1.0],
      bassBoost: 0.15,
      loudnessDb: 3.0,
    ),
  };

  static bool _isEnabled = false;
  static String _selectedPreset = 'Flat';
  static List<double> _bandGains = [0.0, 0.0, 0.0, 0.0, 0.0];
  static double _bassBoost = 0.0;
  static double _loudnessGainDb = 0.0;
  static Map<String, List<double>> _customPresets = {};
  static int? _activeAudioSessionId;
  static bool _initialized = false;

  static bool get isEnabled => _isEnabled;
  static String get selectedPreset => _selectedPreset;
  static List<double> get bandGains => List<double>.unmodifiable(_bandGains);
  static double get bassBoost => _bassBoost;
  static double get loudnessGainDb => _loudnessGainDb;
  static Map<String, List<double>> get customPresets =>
      Map<String, List<double>>.unmodifiable(_customPresets);

  static Future<void> init() async {
    if (_initialized) return;
    try {
      final en = StorageService.getSetting('eq_enabled', defaultValue: false);
      _isEnabled = en is bool ? en : false;

      final p = StorageService.getSetting('eq_preset_name', defaultValue: 'Flat');
      _selectedPreset = (p is String && p.isNotEmpty) ? p : 'Flat';

      final gainsRaw = StorageService.getSetting('eq_band_gains');
      if (gainsRaw is List && gainsRaw.length == 5) {
        _bandGains = gainsRaw
            .map((e) => (e is num ? e.toDouble() : 0.0).clamp(-12.0, 12.0))
            .toList();
      }

      final bb = StorageService.getSetting('eq_bass_boost', defaultValue: 0.0);
      _bassBoost = (bb is num ? bb.toDouble() : 0.0).clamp(0.0, 1.0);

      final ld = StorageService.getSetting('eq_loudness_gain_db', defaultValue: 0.0);
      _loudnessGainDb = (ld is num ? ld.toDouble() : 0.0).clamp(0.0, 10.0);

      final customRaw = StorageService.getSetting('eq_custom_presets');
      if (customRaw is String && customRaw.isNotEmpty) {
        try {
          final decoded = jsonDecode(customRaw) as Map<String, dynamic>;
          _customPresets = decoded.map((k, v) {
            final list = (v as List)
                .map((n) => (n is num ? n.toDouble() : 0.0).clamp(-12.0, 12.0))
                .toList();
            return MapEntry(k, list.length == 5 ? list : [0.0, 0.0, 0.0, 0.0, 0.0]);
          });
        } catch (_) {}
      }

      _initialized = true;
      if (_isEnabled) {
        await apply();
      }
    } catch (e) {
      debugPrint('[AURA-EQ] init error: $e');
    }
  }

  static Future<void> setEnabled(bool enabled) async {
    _isEnabled = enabled;
    await StorageService.saveSetting('eq_enabled', enabled);
    await apply();
  }

  static Future<void> setBandGain(int index, double gainDb, {bool autoEnable = true}) async {
    if (index < 0 || index >= _bandGains.length) return;
    _bandGains[index] = gainDb.clamp(-12.0, 12.0);
    _selectedPreset = 'Custom';
    if (autoEnable && !_isEnabled) {
      _isEnabled = true;
      await StorageService.saveSetting('eq_enabled', true);
    }
    await Future.wait([
      StorageService.saveSetting('eq_band_gains', _bandGains),
      StorageService.saveSetting('eq_preset_name', _selectedPreset),
    ]);
    await apply();
  }

  static Future<void> applyPreset(String name, {bool autoEnable = true}) async {
    if (builtInPresets.containsKey(name)) {
      final preset = builtInPresets[name]!;
      _selectedPreset = name;
      _bandGains = List<double>.from(preset.gains);
      _bassBoost = preset.bassBoost;
      _loudnessGainDb = preset.loudnessDb;
    } else if (_customPresets.containsKey(name)) {
      _selectedPreset = name;
      _bandGains = List<double>.from(_customPresets[name]!);
    } else {
      return;
    }

    if (autoEnable && !_isEnabled && name != 'Flat') {
      _isEnabled = true;
    }

    await Future.wait([
      StorageService.saveSetting('eq_enabled', _isEnabled),
      StorageService.saveSetting('eq_preset_name', _selectedPreset),
      StorageService.saveSetting('eq_band_gains', _bandGains),
      StorageService.saveSetting('eq_bass_boost', _bassBoost),
      StorageService.saveSetting('eq_loudness_gain_db', _loudnessGainDb),
    ]);
    await apply();
  }

  static Future<void> setBassBoost(double value, {bool autoEnable = true}) async {
    _bassBoost = value.clamp(0.0, 1.0);
    if (autoEnable && !_isEnabled && _bassBoost > 0.01) {
      _isEnabled = true;
      await StorageService.saveSetting('eq_enabled', true);
    }
    await StorageService.saveSetting('eq_bass_boost', _bassBoost);
    await apply();
  }

  static Future<void> setLoudnessGain(double db, {bool autoEnable = true}) async {
    _loudnessGainDb = db.clamp(0.0, 10.0);
    if (autoEnable && !_isEnabled && _loudnessGainDb > 0.1) {
      _isEnabled = true;
      await StorageService.saveSetting('eq_enabled', true);
    }
    await StorageService.saveSetting('eq_loudness_gain_db', _loudnessGainDb);
    await apply();
  }

  static Future<void> saveCustomPreset(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty || builtInPresets.containsKey(trimmed) || trimmed == 'Custom') {
      return;
    }
    _customPresets[trimmed] = List<double>.from(_bandGains);
    _selectedPreset = trimmed;
    await Future.wait([
      StorageService.saveSetting('eq_custom_presets', jsonEncode(_customPresets)),
      StorageService.saveSetting('eq_preset_name', _selectedPreset),
    ]);
  }

  static Future<void> deleteCustomPreset(String name) async {
    if (_customPresets.remove(name) != null) {
      if (_selectedPreset == name) {
        _selectedPreset = 'Custom';
        await StorageService.saveSetting('eq_preset_name', _selectedPreset);
      }
      await StorageService.saveSetting('eq_custom_presets', jsonEncode(_customPresets));
    }
  }

  static Future<void> reset() async {
    _selectedPreset = 'Flat';
    _bandGains = [0.0, 0.0, 0.0, 0.0, 0.0];
    _bassBoost = 0.0;
    _loudnessGainDb = 0.0;
    await Future.wait([
      StorageService.saveSetting('eq_preset_name', _selectedPreset),
      StorageService.saveSetting('eq_band_gains', _bandGains),
      StorageService.saveSetting('eq_bass_boost', _bassBoost),
      StorageService.saveSetting('eq_loudness_gain_db', _loudnessGainDb),
    ]);
    await apply();
  }

  static void updateAudioSessionId(int? sessionId) {
    if (sessionId != null && sessionId > 0) {
      final changed = sessionId != _activeAudioSessionId;
      _activeAudioSessionId = sessionId;
      if (changed || _isEnabled) {
        apply();
      }
    }
  }

  static Future<void> apply() async {
    try {
      await _channel.invokeMethod('setEqualizerParams', {
        'enabled': _isEnabled,
        'gainsDb': _bandGains,
        'bassBoostStrength': _bassBoost,
        'loudnessGainDb': _loudnessGainDb,
        'audioSessionId': _activeAudioSessionId ?? 0,
      });
    } catch (e) {
      debugPrint('[AURA-EQ] Failed to apply native equalizer: $e');
    }
  }
}
