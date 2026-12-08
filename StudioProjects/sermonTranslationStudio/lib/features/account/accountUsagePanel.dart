import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import '../../services/channelApi.dart';
import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';
import '../shared/sanctuaryUi.dart';
import 'creditPurchaseDialog.dart';
import '../../services/donationLinkStub.dart'
    if (dart.library.html) '../../services/donationLinkWeb.dart' as links;

class AccountUsagePanel extends StatefulWidget {
  const AccountUsagePanel({super.key, required this.api});
  final ChannelApi api;

  @override
  State<AccountUsagePanel> createState() => _AccountUsagePanelState();
}

class _AccountUsagePanelState extends State<AccountUsagePanel> {
  Map<String, dynamic>? usage;
  bool loading = true;
  bool failed = false;
  bool addingCredits = false;
  String? creditError;
  String? requestId;
  String? requestAmount;
  late final void Function() unwatch;
  bool purchaseDialogOpen = false;
  String? purchaseNotice;
  bool purchaseVerificationUnavailable = false;
  int loadRevision = 0;
  final creditAmount = TextEditingController(text: '10');

  @override
  void dispose() {
    unwatch();
    creditAmount.dispose();
    super.dispose();
  }

  Future<void> addCredits() async {
    if (addingCredits || !widget.api.isLocalFrontend || usage?['test_credit_topups_enabled'] != true) return;
    if (requestId == null && creditBalance == null && usage?['credit_balance_missing'] != true) return;
    final amount = requestAmount ?? creditAmount.text.trim();
    final parsed = double.tryParse(amount);
    if (!RegExp(r'^[0-9]{1,4}(\.[0-9]{1,2})?$').hasMatch(amount) || parsed == null || parsed < 0.01 || parsed > 1000) {
      setState(() => creditError = 'Enter an amount between 0.01 and 1000, with up to two decimal places.');
      return;
    }
    setState(() { addingCredits = true; creditError = null; requestId ??= widget.api.newCreditRequestId(); requestAmount = amount; });
    try {
      await widget.api.addTestCredits(amount, requestId!);
      if (!mounted) return;
      setState(() { requestId = null; requestAmount = null; });
      await load();
    } catch (_) {
      if (!mounted) return;
      setState(() => creditError = 'Credit addition not confirmed. Retry the same request.');
      await load();
    } finally {
      if (mounted) setState(() => addingCredits = false);
    }
  }


  @override
  void initState() {
    super.initState();
    unwatch = links.watchDonationFocus(() { if (mounted && !purchaseDialogOpen && !loading && !addingCredits) load(); });
    load();
  }

  String purchaseThankYou(int cents) => 'Thank you for your purchase! Your \$${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')} credit purchase has been verified and added to your account.';

  Future<void> openCreditPurchase() async {
    if (purchaseDialogOpen) return;
    setState(() { purchaseDialogOpen = true; purchaseNotice = null; });
    int? creditedCents;
    try {
      creditedCents = await showDialog<int>(context: context, barrierDismissible: false, builder: (_) => CreditPurchaseDialog(
        client: widget.api.creditPurchases));
    } finally {
      if (mounted) {
        setState(() => purchaseDialogOpen = false);
        // The dialog has already verified the receipt. Read the authoritative
        // balance once rather than repeating recovery and balance queries.
        await load(recoverPurchase: creditedCents == null);
        if (mounted && creditedCents != null) {
          final message = purchaseThankYou(creditedCents);
          setState(() { purchaseNotice = message; purchaseVerificationUnavailable = false; });
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
        }
      }
    }
  }

  Future<void> load({bool recoverPurchase = true}) async {
    if (!mounted) return;
    final revision = ++loadRevision;
    bool current() => mounted && revision == loadRevision;
    setState(() { loading = true; failed = false; });
    if (recoverPurchase && widget.api.hasStudioSession && !purchaseDialogOpen) {
      try {
        final client = widget.api.creditPurchases;
        final state = await client.recoverPending();
        if (!current()) return;
        // If the dialog opened during recovery, let it consume completion.
        final cents = purchaseDialogOpen ? null : client.takeCreditedCents();
        setState(() {
          purchaseVerificationUnavailable = false;
          if (cents != null) {
            purchaseNotice = purchaseThankYou(cents);
          } else if (state == 'pending') {
            purchaseNotice = 'A credit purchase is awaiting confirmation. Open Add credits to resume.';
          } else if (state == 'expired' || state == 'failed') {
            purchaseNotice = 'The previous checkout ended without adding credits.';
          } else if (purchaseNotice?.startsWith('Thank you for your purchase!') != true) {
            purchaseNotice = null;
          }
        });
      } catch (_) {
        if (!current()) return;
        setState(() { purchaseVerificationUnavailable = true;
          purchaseNotice = 'Credit purchase verification is unavailable. Refresh to check again.'; });
      }
    }
    if (!current()) return;
    try {
      final value = await widget.api.accountUsage();
      if (kDebugMode) {
        final row = value['credit_balance'];
        debugPrint('[sermo-credit-read] stage=flutter_account available=${value['credit_balance_available']} '
            'missing=${value['credit_balance_missing']} error=${value['credit_balance_error']} '
            'balance_type=${row.runtimeType} amount_type=${row is Map ? row['available_credits'].runtimeType : null} '
            'consumed_type=${row is Map ? row['total_credits_consumed'].runtimeType : null}');
      }
      if (current()) setState(() {
        usage = value;
        final pending = value['pending_test_credit'];
        if (pending is Map && pending['request_id'] is String && pending['amount'] is String) {
          requestId = pending['request_id'] as String;
          requestAmount = pending['amount'] as String;
          creditAmount.text = requestAmount!;
        }
      });
    } catch (_) {
      if (current()) setState(() { failed = true; usage = null; });
    } finally {
      if (current()) setState(() => loading = false);
    }
  }

  Map<String, dynamic>? get creditBalance {
    final value = usage?['credit_balance'];
    return usage?['credit_balance_available'] == true && value is Map ? Map<String, dynamic>.from(value) : null;
  }

  String credit(String key) {
    final raw = creditBalance?[key];
    // Studio amounts are exact decimal strings. Format without a binary float.
    final value = raw is String ? raw : raw is int ? raw.toString() : null;
    if (value == null || !RegExp(r'^-?[0-9]{1,12}(\.[0-9]{1,12})?$').hasMatch(value)) return 'Unavailable';
    final negative = value.startsWith('-');
    final parts = (negative ? value.substring(1) : value).split('.');
    final fraction = (parts.length == 2 ? parts[1] : '').padRight(3, '0');
    var cents = BigInt.parse(parts[0]) * BigInt.from(100) + BigInt.parse(fraction.substring(0, 2));
    if (int.parse(fraction[2]) >= 5) cents += BigInt.one;
    final sign = negative && cents != BigInt.zero ? '-' : '';
    return '$sign\$${cents ~/ BigInt.from(100)}.${(cents % BigInt.from(100)).toString().padLeft(2, '0')}';
  }

  String get settledMinutes {
    final raw = creditBalance?['total_transcription_seconds'];
    final seconds = double.tryParse(raw?.toString() ?? '');
    return seconds == null || !seconds.isFinite || seconds < 0 ? '—' : '${(seconds / 60).toStringAsFixed(2)} min';
  }

  @override
  Widget build(BuildContext context) => StudioPanel(child: Column(
    crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: SanctuaryEyebrow('Credits', color: context.studioColors.mint)),
        IconButton(tooltip: 'Refresh credits', onPressed: loading || addingCredits ? null : load,
          icon: const Icon(Icons.refresh_rounded, size: 19)),
      ]),
      if (loading) const LinearProgressIndicator(),
      const SizedBox(height: 12),
      SanctuaryLedgerRow(icon: Icons.account_balance_wallet_outlined, label: 'Available credits',
        value: usage?['credit_balance_missing'] == true ? 'Not initialized' : credit('available_credits')),
      const SizedBox(height: 12),
      SanctuaryLedgerRow(icon: Icons.receipt_long_outlined, label: 'Credits consumed', value: credit('total_credits_consumed')),
      if (creditBalance != null) ...[
        const SizedBox(height: 12),
        SanctuaryLedgerRow(icon: Icons.mic_none_rounded, label: 'Settled recording time', value: settledMinutes),
      ],
      if (!loading && (failed || creditBalance == null && usage?['credit_balance_missing'] != true)) ...[
        const SizedBox(height: 12),
        const InfoBanner('Credit balance is temporarily unavailable. Refresh to try again.', warning: true),
      ],
      if (creditBalance != null && usage?['credit_settlement_enabled'] != true) ...[
        const SizedBox(height: 12),
        const InfoBanner('Automatic credit deductions are not enabled for this deployment.'),
      ],
      const Divider(height: 30),
      if (purchaseNotice != null) ...[
        InfoBanner(purchaseNotice!, warning: purchaseVerificationUnavailable),
        const SizedBox(height: 10),
      ],
      FilledButton.icon(onPressed: purchaseDialogOpen ? null : openCreditPurchase, icon: const Icon(Icons.add_circle_outline), label: const Text('Add credits')),
      const SizedBox(height: 8),
      Text('Purchase prepaid credits with secure checkout.', style: TextStyle(color: context.studioColors.muted, fontSize: 14)),
      if (usage?['test_credit_topups_enabled'] == true && widget.api.isLocalFrontend) ...[
        const Divider(height: 24),
        Text('Test credits (local development only)', style: TextStyle(color: context.studioColors.muted, fontSize: 14)),
        const SizedBox(height: 8),
        TextField(controller: creditAmount, enabled: !loading && !addingCredits && requestId == null,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(labelText: 'Amount (USD)', prefixText: '\$')),
        const SizedBox(height: 10),
        FilledButton.icon(onPressed: loading || addingCredits || (requestId == null && creditBalance == null && usage?['credit_balance_missing'] != true) ? null : addCredits,
          icon: const Icon(Icons.add_circle_outline),
          label: Text(addingCredits ? 'Adding test credits…' : requestId != null ? 'Retry test credit addition' : 'Add test credits')),
        if (creditError != null) ...[const SizedBox(height: 8), InfoBanner(creditError!, warning: true)],
      ],
    ],
  ));
}
