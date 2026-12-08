import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/studioDonationClient.dart';
import '../../services/donationLinkStub.dart' if (dart.library.html) '../../services/donationLinkWeb.dart' as links;
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';

class MonthlySupporterPanel extends StatefulWidget {
  const MonthlySupporterPanel({super.key, required this.client, required this.onDonate});
  final StudioDonationClient client;
  final VoidCallback onDonate;
  @override
  State<MonthlySupporterPanel> createState() => _MonthlySupporterPanelState();
}

class _MonthlySupporterPanelState extends State<MonthlySupporterPanel> {
  Uri? portalUrl;
  bool busy = false;
  String? error;

  Future<void> manage() async {
    if (busy || widget.client.currentStatus?.monthlyActive != true) return;
    if (portalUrl != null) {
      final url = portalUrl!;
      try {
        if (!links.openDonationLink(url)) {
          await Clipboard.setData(ClipboardData(text: url.toString()));
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Secure giving link copied. Open it in your browser.')));
        }
        if (mounted) setState(() => portalUrl = null);
      } catch (_) {
        if (mounted) setState(() => error = 'Unable to open the giving portal. Try again.');
      }
      return;
    }
    setState(() { busy = true; error = null; });
    try {
      final url = await widget.client.portal();
      if (mounted) setState(() => portalUrl = url);
    } catch (_) {
      if (mounted) setState(() => error = 'Monthly giving management is unavailable. Try again.');
    } finally { if (mounted) setState(() => busy = false); }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: widget.client, builder: (context, _) {
    final status = widget.client.currentStatus;
    return StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      SanctuaryEyebrow('Your giving', color: context.studioColors.mint), const SizedBox(height: 12),
      if (status?.monthlyActive == true) ...[
        Row(children: [Icon(Icons.volunteer_activism_outlined, color: context.studioColors.gold), SizedBox(width: 10),
          Expanded(child: Text('Monthly Supporter', key: Key('accountMonthlySupporter'), style: context.sermoType.title))]),
        const SizedBox(height: 8), const Text('Thank you for your ongoing support. Automatic donation reminders are turned off.'),
        const SizedBox(height: 10), OutlinedButton.icon(key: const Key('manageMonthlyGiving'), onPressed: busy ? null : manage,
          icon: const Icon(Icons.settings_outlined), label: Text(busy ? 'Preparing…' : portalUrl == null ? 'Manage Monthly Giving' : 'Open secure giving portal')),
      ] else if (status == null) const Text('Supporter status is not currently verified.')
      else const Text('Support the mission with a voluntary gift.'),
      if (error != null) InfoBanner(error!, warning: true),
      const SizedBox(height: 10),
      TextButton.icon(onPressed: widget.onDonate, icon: const Icon(Icons.favorite_border), label: Text(status?.monthlyActive == true ? 'Make a one-time donation' : 'View donations')),
    ]));
  });
}
