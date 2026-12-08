import 'package:flutter/material.dart';

import '../../services/donationReceipt.dart';
import '../../services/studioDonationClient.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';

/// Workspace-wide receipt notice, never based on the Stripe redirect or URL.
class DonationReceiptPanel extends StatelessWidget {
  const DonationReceiptPanel({super.key, required this.client});
  final StudioDonationClient client;

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: client, builder: (context, _) {
    final receipt = client.receipt;
    final pending = client.pending;
    if (pending == null) return const SizedBox.shrink();
    final paid = receipt?.state == DonationReceiptState.paid;
    final resolved = receipt?.resolved == true;
    if (!resolved && !client.awaitingConfirmation && client.receiptNotice == null) return const SizedBox.shrink();
    return Padding(padding: const EdgeInsets.only(bottom: 16), child: StudioPanel(highlighted: paid,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (paid) ...[
          SanctuaryEyebrow('Verified donation', color: context.studioColors.mint),
          const SizedBox(height: 8),
          Text('Thank you for your gift!', key: Key('verifiedDonationThanks'), style: context.sermoType.heading),
          const SizedBox(height: 8),
          const Text('Your generosity helps make the spoken message accessible to people around the world, regardless of their language.'),
          const SizedBox(height: 8),
          Text('One sermon. Every language.', style: TextStyle(fontWeight: FontWeight.bold, color: context.studioColors.gold)),
        ] else if (resolved) ...[
          Text(switch (receipt!.state) {
            DonationReceiptState.expired => 'Donation checkout expired',
            DonationReceiptState.refunded => 'Donation refunded',
            DonationReceiptState.disputed => 'Donation disputed',
            _ => 'Donation receipt',
          }, style: context.sermoType.title),
          const Text('Studio has verified this receipt state.'),
        ] else ...[
          SanctuaryEyebrow('Payment confirmation', color: context.studioColors.mint),
          const SizedBox(height: 6),
          Text(client.receiptNotice ?? 'Payment confirmation pending. Studio will verify your gift.', key: const Key('donationReceiptPending')),
        ],
        if (receipt != null) ...[
          const SizedBox(height: 12),
          Text('${receipt.amount} · ${receipt.frequency}', style: context.sermoType.title),
        ],
        if (resolved && client.receiptNotice != null) InfoBanner(client.receiptNotice!, warning: true),
        const SizedBox(height: 10),
        if (client.receiptBusy) const LinearProgressIndicator(minHeight: 2),
        if (resolved) FilledButton(onPressed: client.receiptBusy ? null : () { client.acknowledgeReceipt(); },
          key: const Key('acknowledgeDonationReceipt'), child: const Text('Done'))
        else OutlinedButton.icon(onPressed: client.receiptBusy || client.checkoutBusy ? null : () { client.refreshReceipt(); },
          icon: const Icon(Icons.refresh), label: const Text('Refresh confirmation')),
      ])));
  });
}
