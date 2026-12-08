import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../config/sermoBrand.dart';
import '../../services/studioDonationClient.dart';
import '../../services/donationLinkStub.dart' if (dart.library.html) '../../services/donationLinkWeb.dart' as paymentLink;
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';

class DonationsPage extends StatefulWidget {
  const DonationsPage({super.key, required this.client});
  final StudioDonationClient client;

  @override
  State<DonationsPage> createState() => _DonationsPageState();
}

class _DonationsPageState extends State<DonationsPage> with WidgetsBindingObserver {
  DonationStatus? status;
  bool loading = true;
  bool monthly = false;
  int? preset = 10;
  final custom = TextEditingController();
  bool portalBusy = false;
  bool statusInFlight = false;
  String? error;
  String? statusError;
  Uri? portalUrl;

  PendingDonation? get pending => widget.client.pending;
  String? get requestId => pending?.requestId;
  Uri? get hostedUrl => portalUrl ?? pending?.hostedUrl;
  bool get portalLink => portalUrl != null;
  bool get busy => portalBusy || widget.client.checkoutBusy;

  @override
  void initState() {
    super.initState();
    _restorePending();
    widget.client.addListener(_pendingChanged);
    WidgetsBinding.instance.addObserver(this);
    load();
  }

  void _restorePending() {
    final attempt = pending;
    if (attempt == null) return;
    monthly = attempt.monthly;
    final dollars = attempt.cents ~/ 100;
    preset = attempt.cents % 100 == 0 && [5, 10, 25, 50].contains(dollars) ? dollars : null;
    if (preset == null) custom.text = (attempt.cents / 100).toStringAsFixed(2);
  }

  void _pendingChanged() {
    if (mounted) setState(() {
      _restorePending();
      status = widget.client.currentStatus;
      if (status?.monthlyActive == true && pending == null) monthly = false;
      if (widget.client.receipt?.resolved == true || pending == null || pending?.opened == true) error = null;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      load();
      widget.client.refreshReceipt();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.client.removeListener(_pendingChanged);
    custom.dispose();
    super.dispose();
  }

  Future<void> load() async {
    if (!mounted || statusInFlight) return;
    statusInFlight = true;
    setState(() { loading = true; statusError = null; });
    try {
      final next = await widget.client.status();
      if (!mounted) return;
      setState(() {
        status = next;
        if (next.monthlyActive && pending == null) monthly = false;
      });
    } catch (exception) {
      final message = exception is DonationRequestException
        ? switch (exception.statusCode) {
            401 => 'Studio status HTTP 401: sign in again.',
            403 => 'Studio status HTTP 403: payment access is not authorized.',
            404 => 'Studio status HTTP 404: the donation endpoint is unavailable.',
            503 => 'Studio status HTTP 503: supporter status cannot be verified.',
            _ => 'Studio status HTTP ${exception.statusCode}: payment availability could not be verified.',
          }
        : exception is FormatException ? 'Studio returned an invalid donation status response.'
        : 'Unable to reach Studio or verify your session. Refresh to retry.';
      if (mounted) setState(() {
        status = null;
        statusError = message;
      });
    } finally {
      statusInFlight = false;
      if (mounted) setState(() => loading = false);
    }
  }

  int? get cents => pending?.cents ?? (preset == null ? StudioDonationClient.parseCents(custom.text) : preset! * 100);
  bool get locked => busy || pending != null || portalUrl != null;
  // Manual checkout is authorized by Studio's POST, not by the status read.
  // Unknown monthly state remains unknown; Studio must reject duplicates.
  bool get canPay => pending?.opened != true && widget.client.receipt?.resolved != true &&
      !widget.client.receiptBusy && (!monthly || status?.monthlyActive != true || pending != null);
  bool get canOpenHosted => portalLink
      ? !loading && status?.enabled == true && status?.monthlyActive == true
      : widget.client.receipt?.resolved != true && pending != null;

  Future<void> checkout() async {
    final amount = cents;
    if (busy || !canPay || hostedUrl != null) return;
    if (amount == null) { setState(() => error = 'Enter a donation between \$1 and \$1,000 USD.'); return; }
    setState(() => error = null);
    try {
      await widget.client.prepareCheckout(cents: amount, monthly: monthly);
    } on DonationRequestException catch (exception) {
      if (!mounted) return;
      setState(() => error = switch (exception.statusCode) {
        409 => 'Checkout HTTP 409: Studio reported a conflicting checkout or subscription. Refresh status before starting a new gift.',
        401 || 403 => 'Checkout HTTP ${exception.statusCode}: Studio did not authorize checkout.',
        503 => 'Checkout HTTP 503: Studio payment service unavailable. Retry this same request.',
        _ => 'Checkout HTTP ${exception.statusCode}: checkout was not confirmed. Retry the same request.',
      });
      if (exception.statusCode == 409 || exception.statusCode == 503) await load();
    } catch (_) {
      if (mounted) setState(() => error = widget.client.receiptNotice ?? 'Checkout was not confirmed. Retry the same request. No payment has been confirmed.');
    } finally {
      if (mounted) {
        setState(() {});
      }
    }
  }

  Future<void> manage() async {
    if (locked || loading || status?.enabled != true || status?.monthlyActive != true) return;
    setState(() { portalBusy = true; error = null; });
    try {
      final url = await widget.client.portal();
      if (mounted) setState(() => portalUrl = url);
    } catch (_) {
      if (mounted) setState(() => error = 'Could not open supporter management. Please retry.');
    } finally { if (mounted) setState(() => portalBusy = false); }
  }

  Future<void> openHosted() async {
    final url = hostedUrl;
    if (url == null || busy || !canOpenHosted) return;
    if (!portalLink && !widget.client.markCheckoutOpened()) return;
    if (!paymentLink.openDonationLink(url)) {
      try {
        await Clipboard.setData(ClipboardData(text: url.toString()));
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Secure Stripe link copied. Open it in your browser.')));
      } catch (_) {
        if (mounted) setState(() => error = 'Unable to open the secure payment link.');
      }
    }
  }

  Future<void> finish() async {
    if (busy || loading || !portalLink) return;
    setState(() { portalUrl = null; error = null; });
    await load();
  }

  Future<void> refreshConfirmation() async {
    await widget.client.refreshReceipt();
    if (mounted) await load();
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    const SanctuaryHero(eyebrow: 'Support accessibility', title: 'Give so others can hear',
      subtitle: 'One sermon. Every language. Your support helps make the spoken message accessible.', icon: Icons.volunteer_activism_outlined),
    const SizedBox(height: 20),
    StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [Expanded(child: SanctuaryEyebrow('Your support', color: context.studioColors.mint)),
        IconButton(tooltip: 'Refresh donation status', onPressed: loading ? null : load, icon: const Icon(Icons.refresh))]),
      if (loading) const LinearProgressIndicator()
      else if (status?.monthlyActive == true) ...[
        Text('Monthly supporter', style: context.sermoType.title),
        const Text('Thank you for your ongoing support. Donation reminders are turned off.'),
        const SizedBox(height: 12),
        OutlinedButton.icon(onPressed: locked || status?.enabled != true ? null : manage,
          icon: const Icon(Icons.settings_outlined), label: const Text('Manage monthly donation')),
      ] else if (status?.enabled == true) const Text('You can give once or support us monthly.')
      else if (status == null) ...[
        InfoBanner(statusError ?? 'Supporter status unavailable. Refresh to try again.', warning: true),
        const SizedBox(height: 8),
        Text('Supporter status is unavailable. You can still request checkout. Studio will verify payment eligibility.', style: TextStyle(color: context.studioColors.muted)),
      ]
      else const InfoBanner('Studio reports donations are disabled. Studio must authorize any checkout request.', warning: true),
    ])),
    const SizedBox(height: 16),
    LayoutBuilder(builder: (context, bounds) {
      final form = StudioPanel(highlighted: true, child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SanctuaryEyebrow('Make a donation', color: context.studioColors.mint), const SizedBox(height: 10),
        Text('Choose your gift', style: context.sermoType.heading), const SizedBox(height: 16),
        Wrap(spacing: 8, runSpacing: 8, children: [
          ChoiceChip(label: const Text('One time'), selected: !monthly, onSelected: locked ? null : (_) => setState(() => monthly = false)),
          ChoiceChip(label: const Text('Monthly'), selected: monthly, onSelected: locked || status?.monthlyActive == true ? null : (_) => setState(() => monthly = true)),
        ]), const SizedBox(height: 16),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final value in [5, 10, 25, 50]) ChoiceChip(label: Text('\$$value'), selected: preset == value,
            onSelected: locked ? null : (_) => setState(() { preset = value; error = null; })),
          ChoiceChip(label: const Text('Custom'), selected: preset == null, onSelected: locked ? null : (_) => setState(() { preset = null; error = null; })),
        ]),
        if (preset == null) ...[const SizedBox(height: 12), TextField(key: const Key('customDonationAmount'), controller: custom,
          enabled: !locked, keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(labelText: 'Amount (USD)', prefixText: '\$'), onChanged: (_) => setState(() {}))],
        const SizedBox(height: 12),
        Text(monthly ? 'Recurring monthly gift. Manage or cancel through Stripe.' : 'One-time gift. No recurring charge.', style: TextStyle(color: context.studioColors.muted)),
        const SizedBox(height: 12),
        Text('Non-refundable donations', style: context.sermoType.title),
        const SizedBox(height: 5),
        Text('All donations are voluntary and final once processed. Donations are non-refundable except where required by applicable law.',
          key: Key('donationRefundPolicy'), style: TextStyle(color: context.studioColors.parchment, fontSize: 14, height: 1.5)),
        if (monthly) ...[
          const SizedBox(height: 5),
          Text('You may cancel future monthly donations through Manage Monthly Giving. Cancellation does not refund donations already processed.',
            key: Key('monthlyCancellationPolicy'), style: TextStyle(color: context.studioColors.parchment, fontSize: 14, height: 1.5)),
        ],
        const SizedBox(height: 8),
        Text('Checkout availability is confirmed by Studio when you continue.', key: Key('manualCheckoutRevision'), style: TextStyle(color: context.studioColors.muted, fontSize: 14)),
        const SizedBox(height: 16),
        if (widget.client.receipt?.resolved == true)
          const Text('Your checkout has been resolved by Studio. Acknowledge the receipt above to continue.')
        else if (pending?.opened == true && !portalLink) ...[
          Text(widget.client.receiptNotice ?? 'Payment confirmation pending. Studio will verify your gift.', style: TextStyle(color: context.studioColors.parchment)),
          OutlinedButton.icon(onPressed: widget.client.receiptBusy ? null : refreshConfirmation,
            icon: const Icon(Icons.refresh), label: const Text('Check payment confirmation')),
          if (hostedUrl != null) TextButton(onPressed: busy || widget.client.receiptBusy ? null : openHosted,
            child: const Text('Reopen existing Stripe checkout')),
        ] else if (hostedUrl == null) FilledButton.icon(key: const Key('donationCheckout'), onPressed: canPay && !busy && cents != null ? checkout : null,
          icon: const Icon(Icons.lock_outline), label: Text(busy ? 'Preparing…' : requestId != null ? 'Retry checkout' : 'Continue to secure checkout'))
        else ...[
          FilledButton.icon(key: const Key('donationOpenStripe'), onPressed: !busy && canOpenHosted ? openHosted : null, icon: const Icon(Icons.open_in_new),
            label: Text(portalLink ? 'Open Stripe supporter portal' : 'Open Stripe checkout')),
          if (portalLink) TextButton(onPressed: loading || busy ? null : finish, child: const Text('Close portal link'))
          else TextButton(onPressed: widget.client.receiptBusy ? null : refreshConfirmation, child: const Text('Check payment confirmation')),
          Text('Stripe opens in a separate browser tab. Return here after completing or canceling. A checkout link is not a payment confirmation.', style: TextStyle(color: context.studioColors.muted, fontSize: 14)),
        ],
        if (pending != null && hostedUrl == null && pending?.opened != true && widget.client.receipt?.resolved != true) ...[
          const SizedBox(height: 8),
          TextButton(onPressed: widget.client.receiptBusy ? null : refreshConfirmation, child: const Text('Check payment confirmation')),
          Text('Retrying uses the original request ID, amount and frequency.', style: TextStyle(color: context.studioColors.muted, fontSize: 14)),
        ],
        if (pending?.monthly == true && widget.client.receipt?.resolved != true) Text('Monthly checkout sessions expire after two hours. Studio must confirm expiry before a new gift can be started.', style: TextStyle(color: context.studioColors.muted, fontSize: 14)),
        if (error != null) ...[const SizedBox(height: 12), InfoBanner(error!, warning: true)],
      ]));
      final mission = StudioPanel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SanctuaryEyebrow('Giving with purpose'), SizedBox(height: 10), Text('Support the mission', style: context.sermoType.title), SizedBox(height: 12),
        Text('Your gift helps support ${SermoBrand.name} and the ongoing cost of delivering accessible live captions and translation.'), SizedBox(height: 18),
        SanctuaryLedgerRow(icon: Icons.mic_none, label: 'Live transcription', value: ''), SizedBox(height: 12),
        SanctuaryLedgerRow(icon: Icons.translate, label: 'Multilingual translation', value: ''), SizedBox(height: 12),
        SanctuaryLedgerRow(icon: Icons.groups_outlined, label: 'Accessible listening', value: ''), SizedBox(height: 18),
        Text('Donations are voluntary and separate from recording credits. Listener access does not depend on giving.', style: TextStyle(color: context.studioColors.parchment)),
      ]));
      return bounds.maxWidth < 700 ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [form, const SizedBox(height: 16), mission])
        : Row(crossAxisAlignment: CrossAxisAlignment.start, children: [Expanded(flex: 6, child: form), const SizedBox(width: 16), Expanded(flex: 4, child: mission)]);
    }),
  ]);
}
