import 'package:flutter/material.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';

class SanctuaryEyebrow extends StatelessWidget {
  const SanctuaryEyebrow(this.text, {super.key, this.color = StudioColors.gold});
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Text(text.toUpperCase(),
    style: context.sermoType.eyebrow.copyWith(color: context.studioColors.resolve(color)));
}

class SanctuaryHero extends StatelessWidget {
  const SanctuaryHero({super.key, required this.eyebrow,
    required this.title, required this.subtitle, this.icon = Icons.auto_stories_outlined});
  final String eyebrow;
  final String title;
  final String subtitle;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(27),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft, end: Alignment.bottomRight,
        colors: [context.studioColors.elevated, context.studioColors.surface, context.studioColors.recessed],
      ),
      borderRadius: BorderRadius.circular(17),
      border: Border.all(color: context.studioColors.goldLeaf.withValues(alpha: .15)),
    ),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Icon(icon, size: 17, color: context.studioColors.gold),
        const SizedBox(width: 9),
        Expanded(child: SanctuaryEyebrow(eyebrow)),
      ]),
      const SizedBox(height: 13),
      Text(title, style: context.sermoType.display),
      const SizedBox(height: 14),
      Text(subtitle, style: TextStyle(
        color: context.studioColors.parchment, height: 1.55, fontSize: 15)),
    ]),
  );
}

class SanctuaryActionTile extends StatelessWidget {
  const SanctuaryActionTile({super.key, required this.icon,
    required this.label, required this.onTap, this.subtitle});
  final IconData icon;
  final String label;
  final String? subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: context.studioColors.surface,
    borderRadius: BorderRadius.circular(14),
    child: InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 17),
        decoration: BoxDecoration(
          border: Border.all(color: context.studioColors.goldLeaf.withValues(alpha: .15)),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 43, height: 43,
            decoration: BoxDecoration(color: context.studioColors.elevated,
              borderRadius: BorderRadius.circular(30)),
            child: Icon(icon, color: onTap == null
              ? context.studioColors.muted : context.studioColors.gold, size: 22),
          ),
          const SizedBox(height: 10),
          Text(label, textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
          if (subtitle != null) ...[
            const SizedBox(height: 3),
            Text(subtitle!, textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: context.studioColors.muted)),
          ],
        ]),
      ),
    ),
  );
}

class SanctuaryLedgerRow extends StatelessWidget {
  const SanctuaryLedgerRow({super.key, required this.icon,
    required this.label, required this.value, this.valueColor = StudioColors.text});
  final IconData icon;
  final String label;
  final String value;
  final Color valueColor;

  @override
  Widget build(BuildContext context) => Row(children: [
    Icon(icon, color: context.studioColors.mint, size: 18),
    const SizedBox(width: 11),
    Expanded(child: Text(label, style: TextStyle(color: context.studioColors.parchment))),
    Flexible(child: Text(value, textAlign: TextAlign.end, style: TextStyle(
      color: context.studioColors.resolve(valueColor), fontSize: 14, fontWeight: FontWeight.w700))),
  ]);
}
