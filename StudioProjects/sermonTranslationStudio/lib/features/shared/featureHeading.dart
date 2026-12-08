import 'package:flutter/material.dart';
import '../../widgets/appTheme.dart';

class SermoFeatureHeading extends StatelessWidget {
  const SermoFeatureHeading({super.key, required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Text(title, style: context.sermoType.display),
    const SizedBox(height: 8),
    Text(subtitle, style: TextStyle(color: context.studioColors.muted, height: 1.5)),
  ]);
}
