import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../models/haptic_event.dart';
import '../../../providers/music_haptics_provider.dart';
import '../../../services/haptics/haptic_output.dart';
import '../../../services/haptics/haptic_settings.dart';
import '../../../services/haptics/haptic_timeline_repository.dart';
import '../../../services/haptics/music_haptics_coordinator.dart';

/// Premium Apple Music-style Music Haptics settings card for SettingsScreen.
class MusicHapticsSettingsCard extends ConsumerWidget {
  const MusicHapticsSettingsCard({
    super.key,
    required this.accent,
  });

  final Color accent;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(hapticSettingsProvider);
    final notifier = ref.read(hapticSettingsProvider.notifier);
    final statusAsync = ref.watch(musicHapticsStatusProvider);
    final status = statusAsync.value;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final tintBase = isDark ? Colors.white : Colors.black;

    return Material(
      color: tintBase.withValues(alpha: 0.045),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: tintBase.withValues(alpha: 0.06)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: () => notifier.setEnabled(!settings.enabled),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10.8),
                    ),
                    child: Icon(Icons.multitrack_audio_rounded, color: accent, size: 19),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            const Text(
                              'Music Haptics',
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                            ),
                            _StatusPill(status: status, enabled: settings.enabled, accent: accent),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          settings.enabled && status?.status == HapticTrackStatus.jioSaavnOnly
                              ? 'Only available for JioSaavn songs'
                              : 'Tactile vibrations synced to bass & kick drums',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: tintBase.withValues(alpha: 0.56),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Switch.adaptive(
                    value: settings.enabled,
                    activeTrackColor: accent,
                    onChanged: (val) => notifier.setEnabled(val),
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
            child: settings.enabled
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Divider(height: 1, thickness: 1, indent: 66, color: tintBase.withValues(alpha: 0.06)),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                        child: _MusicHapticsControlsBody(
                          settings: settings,
                          notifier: notifier,
                          accent: accent,
                        ),
                      ),
                    ],
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _MusicHapticsControlsBody extends StatelessWidget {
  const _MusicHapticsControlsBody({
    required this.settings,
    required this.notifier,
    required this.accent,
  });

  final HapticSettings settings;
  final HapticSettingsNotifier notifier;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final subColor = (isDark ? Colors.white : Colors.black).withValues(alpha: 0.58);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 1. Intensity (0 - 100%)
        _SliderHeader(
          label: 'Intensity',
          valueText: '${(settings.intensity * 100).round()}%',
          accent: accent,
        ),
        _ThemedSlider(
          accent: accent,
          value: settings.intensity,
          min: 0.0,
          max: 1.0,
          divisions: 20,
          onChanged: (v) => notifier.setIntensity(v),
        ),
        const SizedBox(height: 6),

        // 2. Bass Sensitivity (0.5x - 2.0x)
        _SliderHeader(
          label: 'Bass sensitivity',
          valueText: _sensitivityLabel(settings.bassSensitivity),
          accent: accent,
        ),
        _ThemedSlider(
          accent: accent,
          value: settings.bassSensitivity,
          min: 0.5,
          max: 2.0,
          divisions: 15,
          onChanged: (v) => notifier.setBassSensitivity(v),
        ),
        const SizedBox(height: 6),

        // 3. Bluetooth Sync Offset (-300 to +300 ms)
        _SliderHeader(
          label: 'Bluetooth sync offset',
          valueText: '${settings.syncOffsetMs >= 0 ? '+' : ''}${settings.syncOffsetMs} ms',
          accent: accent,
          onValueTap: settings.syncOffsetMs != 0 ? () => notifier.setSyncOffsetMs(0) : null,
        ),
        _ThemedSlider(
          accent: accent,
          value: settings.syncOffsetMs.toDouble(),
          min: -300,
          max: 300,
          divisions: 60,
          onChanged: (v) => notifier.setSyncOffsetMs(v.round()),
        ),
        Text(
          'Slide right (+ms) to delay haptics for Bluetooth headphone lag.',
          style: TextStyle(fontSize: 11.5, color: subColor),
        ),
        const SizedBox(height: 12),

        // 4. Background vibrations toggle + battery/power notice
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.06),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Vibrate in background',
                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                    ),
                  ),
                  Switch.adaptive(
                    value: settings.playInBackground,
                    activeTrackColor: accent,
                    onChanged: (v) => notifier.setPlayInBackground(v),
                  ),
                ],
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.battery_alert_rounded,
                    size: 14,
                    color: Colors.amber.shade700,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Keeps music vibrations active when minimized or screen is off (Android). Increases battery power consumption.',
                      style: TextStyle(fontSize: 11.5, color: subColor, height: 1.35),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Preview & Reset buttons row + Clear Cache below to prevent narrow-screen overflow
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () async {
                  final preview = PlatformHapticOutput();
                  await preview.init();
                  await preview.prepare();
                  preview.playEvent(
                    const HapticEvent(
                      timeMs: 0,
                      intensity: 0.78,
                      durationMs: 24,
                      type: HapticEventType.transient,
                      sharpness: 0.22,
                    ),
                    userIntensity: settings.intensity,
                  );
                },
                icon: Icon(Icons.touch_app_rounded, size: 17, color: accent),
                label: Text(
                  'Test thump',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: accent, fontWeight: FontWeight.w600, fontSize: 13),
                ),
                style: OutlinedButton.styleFrom(
                  side: BorderSide(color: accent.withValues(alpha: 0.35)),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () async {
                  await notifier.resetDefaults();
                  final preview = PlatformHapticOutput();
                  await preview.init();
                  await preview.prepare();
                  preview.playEvent(
                    const HapticEvent(
                      timeMs: 0,
                      intensity: 0.78,
                      durationMs: 24,
                      type: HapticEventType.transient,
                      sharpness: 0.22,
                    ),
                    userIntensity: 0.68,
                  );
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Reset Music Haptics to best config'),
                        behavior: SnackBarBehavior.floating,
                      ),
                    );
                  }
                },
                icon: Icon(Icons.restart_alt_rounded, size: 17, color: accent),
                label: Text(
                  'Reset to best',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: accent, fontWeight: FontWeight.w600, fontSize: 13),
                ),
                style: OutlinedButton.styleFrom(
                  side: BorderSide(color: accent.withValues(alpha: 0.35)),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: () async {
              await HapticTimelineRepository.instance.clearAll();
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Cleared cached haptic timelines'),
                    behavior: SnackBarBehavior.floating,
                  ),
                );
              }
            },
            icon: Icon(Icons.delete_sweep_outlined, size: 16, color: subColor),
            label: Text(
              'Clear cached timelines',
              style: TextStyle(color: subColor, fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ),
      ],
    );
  }

  static String _sensitivityLabel(double val) {
    if (val < 0.8) return 'Kicks only';
    if (val <= 1.25) return 'Balanced';
    return 'Deep groove';
  }
}

class _SliderHeader extends StatelessWidget {
  const _SliderHeader({
    required this.label,
    required this.valueText,
    required this.accent,
    this.onValueTap,
  });

  final String label;
  final String valueText;
  final Color accent;
  final VoidCallback? onValueTap;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
          ),
        ),
        GestureDetector(
          onTap: onValueTap,
          child: Text(
            valueText,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: accent,
            ),
          ),
        ),
      ],
    );
  }
}

class _ThemedSlider extends StatelessWidget {
  const _ThemedSlider({
    required this.accent,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
  });

  final Color accent;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        activeTrackColor: accent,
        inactiveTrackColor: accent.withValues(alpha: 0.18),
        thumbColor: accent,
        overlayColor: accent.withValues(alpha: 0.14),
        trackHeight: 4,
      ),
      child: Slider(
        value: value.clamp(min, max),
        min: min,
        max: max,
        divisions: divisions,
        onChanged: onChanged,
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({
    required this.status,
    required this.enabled,
    required this.accent,
  });

  final MusicHapticsStatusSnapshot? status;
  final bool enabled;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return const SizedBox.shrink();

    final st = status?.status ?? HapticTrackStatus.ready;
    String text;
    Color pillColor = accent;
    switch (st) {
      case HapticTrackStatus.analyzing:
        text = 'Analyzing';
        break;
      case HapticTrackStatus.ready:
        text = (status?.eventCount ?? 0) > 0 ? '${status!.eventCount} beats' : 'Active';
        break;
      case HapticTrackStatus.unsupportedDevice:
        text = 'No motor';
        pillColor = Colors.orange;
        break;
      case HapticTrackStatus.jioSaavnOnly:
        text = 'JioSaavn only';
        pillColor = Colors.amber.shade700;
        break;
      case HapticTrackStatus.unavailable:
        text = 'Stream pending';
        pillColor = Colors.grey;
        break;
      case HapticTrackStatus.disabled:
        return const SizedBox.shrink();
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: pillColor.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: pillColor,
        ),
      ),
    );
  }
}

/// Compact header button for NowPlayingScreen:
/// - Tap: immediately toggles Music Haptics ON / OFF
/// - Long-press: opens tuning sheet (intensity, sensitivity, Bluetooth offset)
class MusicHapticsQuickButton extends ConsumerWidget {
  const MusicHapticsQuickButton({
    super.key,
    required this.accentColor,
    required this.idleColor,
  });

  final Color accentColor;
  final Color idleColor;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(hapticSettingsProvider);
    final notifier = ref.read(hapticSettingsProvider.notifier);
    final status = ref.watch(musicHapticsStatusProvider).value;
    final isAnalyzing = settings.enabled && status?.status == HapticTrackStatus.analyzing;

    return Tooltip(
      message: settings.enabled
          ? 'Music Haptics On (tap to turn off, hold to tune)'
          : 'Music Haptics Off (tap to turn on)',
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () async {
          final nextEnabled = !settings.enabled;
          await notifier.setEnabled(nextEnabled);
          if (nextEnabled) {
            final preview = PlatformHapticOutput();
            await preview.init();
            await preview.prepare();
            preview.playEvent(
              const HapticEvent(
                timeMs: 0,
                intensity: 0.72,
                durationMs: 24,
                type: HapticEventType.transient,
                sharpness: 0.24,
              ),
              userIntensity: settings.intensity,
            );
          }
          if (context.mounted) {
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  content: Text(
                    nextEnabled
                        ? 'Music Haptics ON · Hold icon to tune'
                        : 'Music Haptics OFF',
                  ),
                  duration: const Duration(seconds: 1),
                  behavior: SnackBarBehavior.floating,
                ),
              );
          }
        },
        onLongPress: () => showMusicHapticsBottomSheet(context, accentColor),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: settings.enabled
                ? accentColor.withValues(alpha: 0.18)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
            border: settings.enabled
                ? Border.all(color: accentColor.withValues(alpha: 0.4), width: 1)
                : null,
          ),
          child: isAnalyzing
              ? SizedBox(
                  width: 17,
                  height: 17,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(accentColor),
                  ),
                )
              : Icon(
                  Icons.multitrack_audio_rounded,
                  color: settings.enabled ? accentColor : idleColor,
                  size: 19,
                ),
        ),
      ),
    );
  }
}

/// Modal bottom sheet for quick Music Haptics toggling & latency tuning from Now Playing.
void showMusicHapticsBottomSheet(BuildContext context, Color accent) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (sheetContext) {
      return Consumer(
        builder: (context, ref, _) {
          final settings = ref.watch(hapticSettingsProvider);
          final notifier = ref.read(hapticSettingsProvider.notifier);
          final status = ref.watch(musicHapticsStatusProvider).value;
          final isDark = Theme.of(context).brightness == Brightness.dark;
          final bg = isDark ? const Color(0xFF16161C) : Colors.white;

          return Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 16),
            padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(26),
              border: Border.all(
                color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.08),
              ),
            ),
            child: SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 38,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 14),
                      decoration: BoxDecoration(
                        color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(Icons.multitrack_audio_rounded, color: accent, size: 22),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 8,
                              runSpacing: 4,
                              children: [
                                const Text(
                                  'Music Haptics',
                                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                                ),
                                _StatusPill(status: status, enabled: settings.enabled, accent: accent),
                              ],
                            ),
                            Text(
                              settings.enabled && status?.status == HapticTrackStatus.jioSaavnOnly
                                  ? 'Only available for JioSaavn songs'
                                  : 'Bass-synced tactile feedback',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.56),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Switch.adaptive(
                        value: settings.enabled,
                        activeTrackColor: accent,
                        onChanged: (val) => notifier.setEnabled(val),
                      ),
                    ],
                  ),
                  if (settings.enabled) ...[
                    const SizedBox(height: 16),
                    _MusicHapticsControlsBody(
                      settings: settings,
                      notifier: notifier,
                      accent: accent,
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      );
    },
  );
}
