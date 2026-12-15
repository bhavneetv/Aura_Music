import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../providers/customization_provider.dart';
import '../../providers/playback_provider.dart';
import '../../services/audio/equalizer_service.dart';
import '../../services/audio/spatial_audio_service.dart';
import '../../themes/app_theme.dart';

class EqualizerScreen extends ConsumerStatefulWidget {
  const EqualizerScreen({super.key});

  @override
  ConsumerState<EqualizerScreen> createState() => _EqualizerScreenState();
}

class _EqualizerScreenState extends ConsumerState<EqualizerScreen> {
  late bool _eqEnabled;
  late List<double> _bandGains;
  late String _selectedPreset;
  late double _bassBoost;
  late double _loudnessGainDb;
  late Map<String, List<double>> _customPresets;

  late bool _is3dEnabled;
  late String _spatialMode;
  late double _spatialIntensity;

  @override
  void initState() {
    super.initState();
    _syncFromServices();
  }

  void _syncFromServices() {
    _eqEnabled = EqualizerService.isEnabled;
    _bandGains = List<double>.from(EqualizerService.bandGains);
    _selectedPreset = EqualizerService.selectedPreset;
    _bassBoost = EqualizerService.bassBoost;
    _loudnessGainDb = EqualizerService.loudnessGainDb;
    _customPresets = Map<String, List<double>>.from(EqualizerService.customPresets);

    _is3dEnabled = SpatialAudioService.isEnabled;
    _spatialMode = SpatialAudioService.currentMode;
    _spatialIntensity = SpatialAudioService.intensity;
  }

  Future<void> _toggleEq(bool value) async {
    triggerHaptic(HapticFeedbackType.selection);
    setState(() => _eqEnabled = value);
    await EqualizerService.setEnabled(value);
  }

  Future<void> _applyPreset(String name) async {
    triggerHaptic(HapticFeedbackType.light);
    await EqualizerService.applyPreset(name);
    if (!mounted) return;
    setState(_syncFromServices);
  }

  Future<void> _resetEqualizer() async {
    triggerHaptic(HapticFeedbackType.medium);
    await EqualizerService.reset();
    if (!mounted) return;
    setState(_syncFromServices);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Equalizer reset to Flat'),
        duration: Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _showSavePresetDialog(Color accentColor) async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Save Custom Preset'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 24,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(
            hintText: 'e.g. Car Bass, Gym Mix',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (val) => Navigator.pop(ctx, val),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: accentColor),
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();

    final trimmed = name?.trim() ?? '';
    if (trimmed.isEmpty) return;

    await EqualizerService.saveCustomPreset(trimmed);
    if (!mounted) return;
    setState(_syncFromServices);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Saved custom preset "$trimmed"'),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _deleteCustomPreset(String name) async {
    triggerHaptic(HapticFeedbackType.medium);
    await EqualizerService.deleteCustomPreset(name);
    if (!mounted) return;
    setState(_syncFromServices);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final customBranding = ref.watch(customizationProvider);
    final accent = customBranding.accentColor;
    final cardBg = isDark ? const Color(0xFF141418) : Colors.white;
    final subtleBorder = (isDark ? Colors.white : Colors.black).withValues(alpha: 0.08);

    final allPresetNames = <String>[
      ...EqualizerService.builtInPresets.keys,
      ..._customPresets.keys,
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text(
          'Equalizer & FX',
          style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontFamily: 'Outfit',
                fontWeight: FontWeight.w800,
              ),
        ),
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          IconButton(
            tooltip: 'Save custom preset',
            onPressed: () => _showSavePresetDialog(accent),
            icon: Icon(Icons.bookmark_add_outlined, size: 21, color: accent),
          ),
          TextButton.icon(
            onPressed: _resetEqualizer,
            icon: Icon(Icons.restart_alt_rounded, size: 18, color: accent),
            label: Text(
              'Reset',
              style: TextStyle(color: accent, fontWeight: FontWeight.bold, fontSize: 13),
            ),
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 6, 20, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Master EQ On/Off Bypass Header
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: _eqEnabled ? accent.withValues(alpha: 0.45) : subtleBorder,
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: (_eqEnabled ? accent : Colors.grey).withValues(alpha: 0.14),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.graphic_eq_rounded,
                        color: _eqEnabled ? accent : Colors.grey,
                        size: 20,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '5-Band Hardware Equalizer',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 14,
                              color: _eqEnabled ? accent : null,
                            ),
                          ),
                          Text(
                            _eqEnabled
                                ? 'Active • Preset: $_selectedPreset'
                                : 'Bypassed • Natural studio output',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.55),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Switch.adaptive(
                      value: _eqEnabled,
                      activeThumbColor: accent,
                      activeTrackColor: accent.withValues(alpha: 0.45),
                      onChanged: _toggleEq,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // Live Bezier Curve Graph Card
              Container(
                height: 164,
                width: double.infinity,
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF141414) : const Color(0xFFF3EFE9),
                  borderRadius: BorderRadius.circular(AppTheme.cardRadius),
                  border: Border.all(color: subtleBorder),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppTheme.cardRadius),
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: CustomPaint(
                          painter: EqualizerCurvePainter(
                            gains: _bandGains,
                            isDark: isDark,
                            accentColor: _eqEnabled ? accent : Colors.grey,
                          ),
                        ),
                      ),
                      Positioned(
                        left: 12,
                        top: 10,
                        child: Text(
                          '+12 dB',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.35),
                          ),
                        ),
                      ),
                      Positioned(
                        left: 12,
                        bottom: 10,
                        child: Text(
                          '-12 dB',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.35),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),

              // Built-in + Custom Preset Chips
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: allPresetNames.map((presetName) {
                    final isSelected = _selectedPreset == presetName;
                    final isCustom = _customPresets.containsKey(presetName);
                    return Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: InputChip(
                        label: Text(presetName),
                        selected: isSelected,
                        onSelected: (val) {
                          if (val) _applyPreset(presetName);
                        },
                        onDeleted: isCustom ? () => _deleteCustomPreset(presetName) : null,
                        deleteIconColor: Colors.grey,
                        selectedColor: accent.withValues(alpha: 0.16),
                        checkmarkColor: accent,
                        labelStyle: TextStyle(
                          fontSize: 12.5,
                          color: isSelected ? accent : Colors.grey,
                          fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ),
              const SizedBox(height: 16),

              // 5-Band Vertical EQ Sliders
              Container(
                height: 230,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 16),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: subtleBorder),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: List.generate(_bandGains.length, (index) {
                    return _buildVerticalSlider(index, accent, isDark);
                  }),
                ),
              ),
              const SizedBox(height: 16),

              // Bass Boost & Loudness Enhancer Card
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: subtleBorder),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.speaker_rounded, size: 18, color: accent),
                        const SizedBox(width: 8),
                        const Text(
                          'Bass & Preamp Dynamics',
                          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    _buildEffectSliderRow(
                      label: 'Deep Bass Boost',
                      valueLabel: '${(_bassBoost * 100).round()}%',
                      value: _bassBoost,
                      min: 0.0,
                      max: 1.0,
                      accentColor: accent,
                      isDark: isDark,
                      onChanged: (val) {
                        setState(() {
                          _bassBoost = val;
                          if (!_eqEnabled && val > 0.01) _eqEnabled = true;
                        });
                        EqualizerService.setBassBoost(val);
                      },
                    ),
                    const SizedBox(height: 10),
                    _buildEffectSliderRow(
                      label: 'Loudness / Preamp Gain',
                      valueLabel: '+${_loudnessGainDb.toStringAsFixed(1)} dB',
                      value: _loudnessGainDb,
                      min: 0.0,
                      max: 10.0,
                      accentColor: accent,
                      isDark: isDark,
                      onChanged: (val) {
                        setState(() {
                          _loudnessGainDb = val;
                          if (!_eqEnabled && val > 0.1) _eqEnabled = true;
                        });
                        EqualizerService.setLoudnessGain(val);
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // Expandable 3D Virtual Soundstage Card
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: _is3dEnabled ? accent.withValues(alpha: 0.5) : subtleBorder,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: (_is3dEnabled ? accent : Colors.grey).withValues(alpha: 0.14),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            Icons.headphones_rounded,
                            color: _is3dEnabled ? accent : Colors.grey,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '3D Virtual Sound for Headphones',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13.5,
                                  color: _is3dEnabled ? accent : null,
                                ),
                              ),
                              Text(
                                _is3dEnabled
                                    ? 'Mode: $_spatialMode (${(_spatialIntensity * 100).toInt()}%)'
                                    : 'Binaural 360° soundstage disabled',
                                style: const TextStyle(fontSize: 11.5, color: Colors.grey),
                              ),
                            ],
                          ),
                        ),
                        Switch.adaptive(
                          value: _is3dEnabled,
                          activeThumbColor: accent,
                          activeTrackColor: accent.withValues(alpha: 0.45),
                          onChanged: (val) async {
                            triggerHaptic(HapticFeedbackType.selection);
                            setState(() => _is3dEnabled = val);
                            await SpatialAudioService.setEnabled(val);
                          },
                        ),
                      ],
                    ),
                    if (_is3dEnabled) ...[
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: SpatialAudioService.presets.entries.map((entry) {
                          final selected = _spatialMode == entry.key;
                          return ChoiceChip(
                            label: Text(entry.key),
                            selected: selected,
                            onSelected: (v) async {
                              if (!v) return;
                              triggerHaptic(HapticFeedbackType.light);
                              await SpatialAudioService.setMode(entry.key);
                              if (!mounted) return;
                              setState(() {
                                _spatialMode = SpatialAudioService.currentMode;
                                _spatialIntensity = SpatialAudioService.intensity;
                              });
                            },
                            selectedColor: accent.withValues(alpha: 0.16),
                            checkmarkColor: accent,
                            labelStyle: TextStyle(
                              fontSize: 12,
                              color: selected ? accent : Colors.grey,
                              fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                            ),
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 12),
                      _buildEffectSliderRow(
                        label: 'Soundstage Width',
                        valueLabel: '${(_spatialIntensity * 100).round()}%',
                        value: _spatialIntensity,
                        min: 0.0,
                        max: 1.0,
                        accentColor: accent,
                        isDark: isDark,
                        onChanged: (val) {
                          setState(() => _spatialIntensity = val);
                          SpatialAudioService.setIntensity(val);
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEffectSliderRow({
    required String label,
    required String valueLabel,
    required double value,
    required double min,
    required double max,
    required Color accentColor,
    required bool isDark,
    required ValueChanged<double> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.8),
              ),
            ),
            Text(
              valueLabel,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: accentColor,
              ),
            ),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3.5,
            activeTrackColor: accentColor,
            inactiveTrackColor: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.1),
            thumbColor: accentColor,
            overlayColor: accentColor.withValues(alpha: 0.2),
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
          ),
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }

  Widget _buildVerticalSlider(int index, Color accentColor, bool isDark) {
    final gain = _bandGains[index];
    final activeAccent = _eqEnabled ? accentColor : Colors.grey;

    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: activeAccent.withValues(alpha: gain.abs() > 0.05 ? 0.14 : 0.06),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            '${gain > 0 ? "+" : ""}${gain.toStringAsFixed(1)}dB',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.bold,
              color: gain.abs() > 0.05 ? activeAccent : Colors.grey,
            ),
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: RotatedBox(
            quarterTurns: 3,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3.5,
                activeTrackColor: activeAccent,
                inactiveTrackColor: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.08),
                thumbColor: activeAccent,
                overlayColor: activeAccent.withValues(alpha: 0.2),
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.5),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 13),
              ),
              child: Slider(
                value: gain,
                min: -12.0,
                max: 12.0,
                onChanged: (val) {
                  setState(() {
                    _eqEnabled = true;
                    _selectedPreset = 'Custom';
                    _bandGains[index] = val;
                  });
                  EqualizerService.setBandGain(index, val);
                },
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          EqualizerService.bandLabels[index],
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
        ),
      ],
    );
  }
}

/// Live Bezier Curve Painter for the 5-band Equalizer Graph.
class EqualizerCurvePainter extends CustomPainter {
  final List<double> gains;
  final bool isDark;
  final Color accentColor;

  EqualizerCurvePainter({
    required this.gains,
    required this.isDark,
    required this.accentColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.width;
    final height = size.height;
    final middleY = height / 2;

    final gridPaint = Paint()
      ..color = (isDark ? Colors.white : Colors.black).withValues(alpha: 0.05)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;

    canvas.drawLine(Offset(0, height * 0.25), Offset(width, height * 0.25), gridPaint);
    canvas.drawLine(Offset(0, middleY), Offset(width, middleY), gridPaint);
    canvas.drawLine(Offset(0, height * 0.75), Offset(width, height * 0.75), gridPaint);

    if (gains.isEmpty) return;

    final points = <Offset>[];
    final stepX = gains.length > 1 ? width / (gains.length - 1) : width;

    for (int i = 0; i < gains.length; i++) {
      final x = i * stepX;
      final normalizedGain = gains[i] / 12.0;
      final y = middleY - (normalizedGain * (height * 0.35));
      points.add(Offset(x, y));
    }

    final path = Path()..moveTo(0, points[0].dy);

    for (int i = 0; i < points.length - 1; i++) {
      final p0 = points[i];
      final p1 = points[i + 1];
      final controlPoint1 = Offset(p0.dx + stepX / 2, p0.dy);
      final controlPoint2 = Offset(p1.dx - stepX / 2, p1.dy);
      path.cubicTo(
        controlPoint1.dx,
        controlPoint1.dy,
        controlPoint2.dx,
        controlPoint2.dy,
        p1.dx,
        p1.dy,
      );
    }

    final fillPath = Path.from(path)
      ..lineTo(width, height)
      ..lineTo(0, height)
      ..close();

    final areaShader = LinearGradient(
      colors: [
        accentColor.withValues(alpha: 0.22),
        accentColor.withValues(alpha: 0.0),
      ],
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
    ).createShader(Rect.fromLTRB(0, 0, width, height));

    final fillPaint = Paint()
      ..style = PaintingStyle.fill
      ..shader = areaShader;

    canvas.drawPath(fillPath, fillPaint);

    final linePaint = Paint()
      ..color = accentColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round;

    canvas.drawPath(path, linePaint);

    final dotPaint = Paint()
      ..color = isDark ? Colors.white : const Color(0xFF090909)
      ..style = PaintingStyle.fill;
    final dotOuterPaint = Paint()
      ..color = accentColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;

    for (final point in points) {
      canvas.drawCircle(point, 5, dotPaint);
      canvas.drawCircle(point, 5, dotOuterPaint);
    }
  }

  @override
  bool shouldRepaint(covariant EqualizerCurvePainter oldDelegate) => true;
}
