import 'package:flutter/material.dart';

import '../config/sermoBrand.dart';
import 'appTheme.dart';

class StudioPanel extends StatelessWidget {
  const StudioPanel({super.key, required this.child,
    this.padding = const EdgeInsets.all(22), this.highlighted = false});
  final Widget child;
  final EdgeInsetsGeometry padding;
  final bool highlighted;

  @override
  Widget build(BuildContext context) => Container(
    padding: padding,
    decoration: BoxDecoration(
      color: context.studioColors.surface,
      border: Border.all(color: highlighted
          ? context.studioColors.goldLeaf.withValues(alpha: .62)
          : context.studioColors.border.withValues(alpha: .65)),
      borderRadius: BorderRadius.circular(16),
      boxShadow: [BoxShadow(
        color: Colors.black.withValues(alpha: Theme.of(context).brightness == Brightness.light ? .07 : .20),
        blurRadius: highlighted ? 30 : 20, offset: const Offset(0, 9),
      )],
    ),
    // Ink must paint above the decorated panel, not on the page below it.
    child: Material(
      type: MaterialType.transparency,
      child: child,
    ),
  );
}

class SectionHeading extends StatelessWidget {
  const SectionHeading(this.title, {super.key, this.subtitle});
  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title, style: context.sermoType.title),
      if (subtitle != null) ...[
        const SizedBox(height: 6),
        Text(subtitle!, style: TextStyle(
          color: context.studioColors.muted, fontSize: 15, height: 1.5)),
      ],
    ],
  );
}

class StatusPill extends StatelessWidget {
  const StatusPill(this.status, {super.key});
  final String status;

  @override
  Widget build(BuildContext context) {
    final isLive = status.toLowerCase() == 'live';
    final color = isLive ? context.studioColors.mint : context.studioColors.gold;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .13),
        borderRadius: BorderRadius.circular(30),
        border: Border.all(color: color.withValues(alpha: .26)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.circle, color: color, size: 8),
        const SizedBox(width: 8),
        Text(status.toUpperCase(), style: TextStyle(
          color: color, fontSize: 13, fontWeight: FontWeight.w800,
          letterSpacing: 1.1)),
      ]),
    );
  }
}

class InfoBanner extends StatelessWidget {
  const InfoBanner(this.message, {super.key, this.warning = false});
  final String message;
  final bool warning;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(15),
    decoration: BoxDecoration(
      color: warning
          ? context.studioColors.bronze.withValues(alpha: .09)
          : context.studioColors.recessed,
      borderRadius: BorderRadius.circular(11),
      border: Border.all(color: warning
          ? context.studioColors.bronze.withValues(alpha: .35)
          : context.studioColors.border.withValues(alpha: .7)),
    ),
    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Icon(warning ? Icons.warning_amber_rounded : Icons.info_outline,
        size: 19, color: warning ? context.studioColors.bronze : context.studioColors.mint),
      const SizedBox(width: 11),
      Expanded(child: Text(message, style: TextStyle(
        color: context.studioColors.muted, height: 1.5, fontSize: 15))),
    ]),
  );
}

/// Audio waveform identity for Sermon Hearing.
class SermoLogoMark extends StatelessWidget {
  const SermoLogoMark({super.key, this.size = 30});
  final double size;

  @override
  Widget build(BuildContext context) {
    const barHeights = <double>[.24, .43, .63, .43, .24];
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: context.studioColors.gold.withValues(alpha: .08),
        borderRadius: BorderRadius.circular(size * .24),
      ),
      alignment: Alignment.center,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          for (var i = 0; i < barHeights.length; i++) Container(
            width: size * .063,
            height: size * barHeights[i],
            margin: EdgeInsets.symmetric(horizontal: size * .027),
            decoration: BoxDecoration(
              color: i == 2 ? context.studioColors.mint : context.studioColors.gold,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
        ],
      ),
    );
  }
}

/// The root app owns authentication and navigation; shared branding never
/// constructs an authenticated page or bypasses the session gate.
class SermoNavigation extends InheritedWidget {
  const SermoNavigation({super.key, required this.onHome,
    required this.onSpeakerSignIn, this.appearanceMode = ThemeMode.light, this.onAppearanceChanged, required super.child});
  final VoidCallback onHome;
  final VoidCallback onSpeakerSignIn;
  final ThemeMode appearanceMode;
  final ValueChanged<ThemeMode>? onAppearanceChanged;

  static SermoNavigation? maybeOf(BuildContext context) =>
    context.dependOnInheritedWidgetOfExactType<SermoNavigation>();

  @override
  bool updateShouldNotify(SermoNavigation oldWidget) =>
    onHome != oldWidget.onHome || onSpeakerSignIn != oldWidget.onSpeakerSignIn ||
    appearanceMode != oldWidget.appearanceMode || onAppearanceChanged != oldWidget.onAppearanceChanged;
}

class ShellHeader extends StatelessWidget {
  const ShellHeader({super.key, this.trailing, this.onHome, this.listener = false, this.showAppearance = true});
  final Widget? trailing;
  final VoidCallback? onHome;
  final bool listener;
  final bool showAppearance;

  @override
  Widget build(BuildContext context) {
    final navigation = SermoNavigation.maybeOf(context);
    final action = listener ? navigation?.onSpeakerSignIn : onHome ?? navigation?.onHome;
    final brand = Row(children: [
      SermoLogoMark(size: 32),
      SizedBox(width: 10),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft,
          child: Text.rich(TextSpan(text: SermoBrand.wordmarkStem, children: [
            TextSpan(text: SermoBrand.wordmarkSuffix, style: TextStyle(color: context.studioColors.mint)),
          ]), maxLines: 1, style: TextStyle(
            fontFamily: SermoType.editorial, fontWeight: FontWeight.w700,
            fontSize: 20, height: 1.08, color: context.studioColors.gold, letterSpacing: .45))),
        FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft,
          child: Text(SermoBrand.descriptor, maxLines: 1, style: TextStyle(
            fontSize: 12, fontWeight: FontWeight.w700,
            color: context.studioColors.parchment, letterSpacing: 1.15))),
      ])),
    ]);
    return Row(children: [
      Expanded(child: action == null ? brand : Tooltip(
        message: listener ? 'Speaker sign-in' : '${SermoBrand.name} home',
        child: Material(type: MaterialType.transparency, child: InkWell(
          key: const ValueKey('sermoBrandHome'), onTap: action,
          borderRadius: BorderRadius.circular(8), child: brand,
        )),
      )),
      if (trailing != null) trailing!,
      if (showAppearance) const AppearanceMenu(),
    ]);
  }
}

/// Theme control stays above the navigator and never recreates a recording.
class AppearanceMenu extends StatelessWidget {
  const AppearanceMenu({super.key});
  @override
  Widget build(BuildContext context) {
    final navigation = SermoNavigation.maybeOf(context);
    if (navigation == null || navigation.onAppearanceChanged == null) return const SizedBox.shrink();
    final dark = Theme.of(context).brightness == Brightness.dark;
    return PopupMenuButton<ThemeMode>(
      key: const Key('appearanceMenu'), tooltip: 'Appearance: light, dark or system',
      initialValue: navigation.appearanceMode, onSelected: navigation.onAppearanceChanged,
      icon: Icon(dark ? Icons.dark_mode_outlined : Icons.light_mode_outlined, size: 23),
      itemBuilder: (context) => const [
        PopupMenuItem(value: ThemeMode.light, child: Text('Light mode')),
        PopupMenuItem(value: ThemeMode.dark, child: Text('Dark mode')),
        PopupMenuItem(value: ThemeMode.system, child: Text('Use device setting')),
      ],
    );
  }
}

class AppearanceSettingsPanel extends StatelessWidget {
  const AppearanceSettingsPanel({super.key});
  @override
  Widget build(BuildContext context) {
    final navigation = SermoNavigation.maybeOf(context);
    if (navigation == null || navigation.onAppearanceChanged == null) return const SizedBox.shrink();
    return StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('Appearance', style: context.sermoType.title),
      const SizedBox(height: 8),
      const Text('Choose the display that is most comfortable for your eyes. Your choice is saved on this browser when local storage is available.'),
      const SizedBox(height: 12),
      Wrap(spacing: 10, runSpacing: 10, children: [
        for (final entry in const {ThemeMode.light: 'Light', ThemeMode.dark: 'Dark', ThemeMode.system: 'Device setting'}.entries)
          ChoiceChip(label: Text(entry.value), selected: navigation.appearanceMode == entry.key,
            onSelected: (_) => navigation.onAppearanceChanged?.call(entry.key)),
      ]),
    ]));
  }
}
