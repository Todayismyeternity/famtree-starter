import 'package:flutter/material.dart';

import '../../config/sermoBrand.dart';
import '../../widgets/appTheme.dart';

enum DonationPromptReason { home, transcripts, recordingEnded }

Future<bool?> showDonationPrompt(BuildContext context, {required DonationPromptReason reason, ValueChanged<Route<bool>>? onRoute}) {
  final route = DialogRoute<bool>(context: context, builder: (dialogContext) => AlertDialog(
    key: const Key('donationPrompt'),
    backgroundColor: dialogContext.studioColors.surface,
    icon: Icon(Icons.volunteer_activism_outlined, color: dialogContext.studioColors.gold, size: 35),
    title: Text(reason == DonationPromptReason.recordingEnded ? 'Thank you for sharing the message' : 'Help every listener hear the message'),
    content: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 420), child: SingleChildScrollView(child: Column(
      mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Your voluntary support helps ${SermoBrand.name} cover transcription and translation costs and keep listening accessible to everyone.'),
        const SizedBox(height: 12),
        Text('Give once or become a monthly supporter. You can continue without donating.', style: TextStyle(color: dialogContext.studioColors.parchment)),
      ],
    ))),
    actions: [
      TextButton(key: const Key('donationNotNow'), onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Not now')),
      FilledButton.icon(key: const Key('donationOpenPage'), onPressed: () => Navigator.pop(dialogContext, true),
        icon: const Icon(Icons.favorite_border), label: const Text('Donate')),
    ],
  ));
  onRoute?.call(route);
  return Navigator.of(context, rootNavigator: true).push(route);
}
