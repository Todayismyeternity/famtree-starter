import 'dart:async';

import 'package:flutter/material.dart';
import '../../services/studioCreditPurchaseClient.dart';
import '../../services/creditCheckoutQuote.dart';
import '../../services/studioDonationClient.dart';
import '../../services/donationLinkStub.dart'
    if (dart.library.html) '../../services/donationLinkWeb.dart' as links;
import '../../widgets/commonWidgets.dart';

class CreditPurchaseDialog extends StatefulWidget {
  const CreditPurchaseDialog({super.key, required this.client});
  final StudioCreditPurchaseClient client;
  @override
  State<CreditPurchaseDialog> createState() => _CreditPurchaseDialogState();
}

class _CreditPurchaseDialogState extends State<CreditPurchaseDialog> {
  final amount = TextEditingController(text: '10');
  bool checking = true;
  bool available = false;
  bool working = false;
  String? notice;
  bool completed = false;
  bool checkoutOpened = false;
  bool confirmingClose = false;
  bool reconciledAfterReturn = false;
  String? recoveryNotice;
  Timer? cooldownTimer;
  bool get locked => working || confirmingClose || widget.client.busy || completed;

  bool canRecover(String operation) => !locked && pending != null &&
      widget.client.recoveryRetryDelay(operation) == Duration.zero;

  void scheduleCooldown() {
    cooldownTimer?.cancel();
    if (!mounted || completed) return;
    final delays = ['cancel', 'reconcile', 'checkout'].map(widget.client.recoveryRetryDelay)
        .where((delay) => delay > Duration.zero).toList()..sort();
    if (delays.isNotEmpty) {
      cooldownTimer = Timer(delays.first + const Duration(milliseconds: 50), () {
        if (!mounted || completed) return;
        setState(() {});
        scheduleCooldown();
      });
    }
  }

  void onCheckoutReturn() {
    if (!mounted || locked || !checkoutOpened || pending == null) return;
    if (!reconciledAfterReturn && canRecover('reconcile')) {
      reconciledAfterReturn = true;
      resolvePurchase(cancel: false);
    } else {
      refresh(); // bounded GET-only polling remains separate from mutation
    }
  }

  String pendingMessage(String recoveryState, {required bool cancel}) {
    final prefix = cancel ? 'Cancellation is not confirmed. ' : '';
    switch (recoveryState) {
      case 'legacy_checkout_open':
        return '${prefix}An earlier unpaid checkout is still open. Cancel purchase to resolve it; an unquoted checkout cannot be opened here.';
      case 'checkout_open':
        return '${prefix}Stripe still reports an open checkout. No payment is confirmed.';
      case 'reservation_waiting':
        return '${prefix}Studio is waiting to verify whether a checkout session was created. The purchase remains pending until provider verification or the reservation expiry and grace period.';
      case 'provider_payment_unresolved':
        return '${prefix}Stripe payment verification is incomplete. Keep this purchase and check again later.';
      default:
        return '${prefix}Studio has not returned a terminal payment state. The original purchase remains protected.';
    }
  }

  Future<void> requestClose({bool cancelOnly = false}) async {
    if (!mounted || locked) return;
    if (pending == null) {
      Navigator.of(context).pop();
      return;
    }
    receiptRetry?.cancel();
    setState(() => confirmingClose = true);
    final choice = await showDialog<String>(context: context, barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Cancel pending purchase?'),
        content: const Text('Studio will cancel the checkout only if it is unpaid and eligible. If payment has already succeeded, Studio will verify and fulfill it instead. No refund is initiated.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop('stay'), child: const Text('Go back')),
          if (!cancelOnly) TextButton(onPressed: () => Navigator.of(dialogContext).pop('retain'), child: const Text('Keep pending and close')),
          FilledButton(onPressed: widget.client.recoveryRetryDelay('cancel') > Duration.zero ? null
              : () => Navigator.of(dialogContext).pop('cancel'), child: const Text('Confirm cancellation')),
        ],
      ));
    if (!mounted) return;
    setState(() => confirmingClose = false);
    if (choice == 'retain') {
      Navigator.of(context).pop();
    } else if (choice == 'cancel') {
      await resolvePurchase(cancel: true);
    } else {
      scheduleReceiptRetry();
    }
  }

  void finishRecovery(String state, {required bool cancel}) {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    final cents = state == 'credited' ? widget.client.takeCreditedCents() : null;
    completed = true;
    receiptRetry?.cancel();
    // AccountUsagePanel reloads the authoritative balance on every dialog exit.
    // Only positive verified fulfillment is returned as a thank-you amount.
    if (state == 'credited' && cents == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text(
        'Studio verified the purchase. No additional net credits remain on this receipt. Your balance will be refreshed.')));
    } else if (state != 'credited') {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(cancel
        ? 'Unpaid purchase closed. No credits were added. You may start a new purchase.'
        : 'Previous checkout ended without adding credits. You may start a new purchase.')));
    }
    Navigator.of(context).pop(cents);
  }

  Future<void> resolvePurchase({required bool cancel}) async {
    final operation = cancel ? 'cancel' : 'reconcile';
    if (!mounted || !canRecover(operation)) return;
    receiptRetry?.cancel();
    if (cancel) checkoutOpened = false;
    if (!cancel && checkoutOpened) reconciledAfterReturn = true;
    setState(() { working = true; notice = cancel ? 'Verifying cancellation with Studio…' : 'Checking payment with Studio…'; recoveryNotice = null; });
    try {
      final result = cancel ? await widget.client.cancelPending() : await widget.client.reconcilePending();
      if (!mounted) return;
      if (result.terminal) {
        finishRecovery(result.state, cancel: cancel);
        return;
      }
      recoveryNotice = pendingMessage(result.recoveryState, cancel: cancel);
      // Only a freshly validated GET quote can resume a confirmed open checkout.
      // Never restore a cached quote after an uncertain cancellation.
      if (!cancel && result.recoveryState == 'checkout_open') {
        final state = await widget.client.recoverPending();
        if (!mounted) return;
        if (const {'expired', 'failed', 'credited'}.contains(state) && pending == null) {
          finishRecovery(state!, cancel: false);
          return;
        }
      }
      setState(() => notice = recoveryNotice);
    } catch (error) {
      if (mounted) setState(() {
        recoveryNotice = '${cancel ? 'Cancellation is not confirmed.' : 'Payment verification is unavailable.'} ${unavailable(error)} The original purchase is retained.';
        notice = recoveryNotice;
      });
    } finally {
      if (mounted && !completed) {
        setState(() => working = false);
        scheduleCooldown();
        scheduleReceiptRetry();
      }
    }
  }

  Timer? receiptRetry;
  int retryIndex = 0;
  static const retrySeconds = [2, 4, 8, 16, 30, 60];
  late final void Function() unwatch;
  CreditPurchaseAttempt? get pending => widget.client.pending;
  String _format(int cents) => '${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')}';

  @override
  void initState() {
    super.initState();
    widget.client.resetCheckoutPresentation();
    unwatch = links.watchDonationFocus(onCheckoutReturn);
    refresh();
  }

  @override
  void dispose() { receiptRetry?.cancel(); cooldownTimer?.cancel(); unwatch(); widget.client.resetCheckoutPresentation(); amount.dispose(); super.dispose(); }

  bool get canPrepare => !locked && pending == null && available &&
      widget.client.recoveryVerified && widget.client.checkoutRetryDelay == Duration.zero;

  String unavailable(Object error) {
    if (error is CreditPurchaseException) {
      if (error.statusCode == 429) return 'Too many recovery requests. Retry after the waiting period.';
      if (error.statusCode == 409) {
        switch (error.reason) {
          case 'payment_credit_legacy_attempt_unresolved':
            return 'Studio cannot resume this earlier unquoted purchase (payment_credit_legacy_attempt_unresolved). Studio must resolve it with Stripe before a new purchase can start.';
          case 'payment_credit_quote_expired':
            return 'Studio reports that the quotation expired (payment_credit_quote_expired). The purchase must be resolved before another can start.';
          default:
            return 'Studio rejected checkout with HTTP 409 (${error.reason ?? 'unclassified conflict'}). The original purchase remains protected until Studio verifies its result.';
        }
      }
      return 'Studio credit purchase verification unavailable (HTTP ${error.statusCode}). Refresh to try again.';
    }
    if (error is FormatException) {
      // Only display fixed messages from our validators, never raw JSON or IDs.
      final message = error.message;
      const safe = {'Missing Studio checkout quotation', 'Missing credit payment destination', 'Invalid credit payment destination',
        'Expired credit payment quotation', 'Checkout quotation identity or sandbox mode mismatch',
        'Invalid checkout quotation totals, policy or expiry', 'Invalid pending credit purchase',
        'Invalid pending purchase state', 'Unknown pending purchase response',
        'Invalid credit purchase state', 'Invalid credit recovery response', 'Purchase receipt mismatch', 'Invalid net credited amount',
        'Invalid credit purchase availability', 'Purchase amount mismatch'};
      const fields = {'credit_amount_cents', 'provider_tax_recovery_cents', 'business_tax_recovery_cents',
        'operating_cost_recovery_cents', 'sales_tax_cents', 'total_cents'};
      if (safe.contains(message) || fields.any((field) => message == 'Invalid checkout quotation amount: $field')) {
        return '$message. Checkout cannot proceed until Studio verifies it.';
      }
      return 'Studio returned an invalid payment response. Checkout cannot proceed until it is verified.';
    }
    return 'Credit purchase verification unavailable. Refresh to try again.';
  }

  void scheduleReceiptRetry() {
    receiptRetry?.cancel();
    if (!mounted || completed || confirmingClose || !checkoutOpened || pending == null || retryIndex >= retrySeconds.length) return;
    receiptRetry = Timer(Duration(seconds: retrySeconds[retryIndex++]), () => refresh(restartPolling: false));
  }

  Future<void> refresh({bool restartPolling = true}) async {
    if (!mounted || working || confirmingClose || completed) return;
    receiptRetry?.cancel();
    if (restartPolling) retryIndex = 0;
    final hadPending = pending != null;
    setState(() { working = true; checking = true; available = false; if (recoveryNotice == null) notice = null; });
    try {
      // Recovery is independent of the ability to create a new checkout.
      final state = await widget.client.recoverPending();
      if (!mounted) return;
      if (pending != null) {
        amount.text = _format(pending!.cents);
      } else {
        recoveryNotice = null;
        checkoutOpened = false;
        if (hadPending) amount.text = '10';
      }
      if (state == 'credited' && ModalRoute.of(context)?.isCurrent == true) {
        final cents = widget.client.takeCreditedCents();
        if (cents != null) {
          completed = true;
          // Return only verified fulfillment to the Account page. No checkout
          // or status availability request is needed after successful payment.
          Navigator.of(context).pop(cents);
          return;
        }
        setState(() => notice = 'Studio verified the purchase, but no net credits remain on this receipt.');
      } else if (state == 'pending') {
        setState(() => notice = pending?.canOpenCheckout(DateTime.now()) == true
            ? 'Review the itemized total before opening secure checkout.'
            : recoveryNotice ?? 'A previous purchase needs to be resolved. Check payment status or cancel the unpaid purchase.');
      } else if (state == 'expired' || state == 'failed') {
        setState(() => notice = 'Previous checkout ended without adding credits. You may start a new purchase.');
      }
    } catch (error) {
      if (mounted) setState(() {
        if (pending != null) amount.text = _format(pending!.cents);
        notice = unavailable(error);
      });
    }
    // Availability and receipt recovery are independent. A failed receipt
    // read must not leave the availability button permanently disabled.
    try {
      if (!mounted || completed) return;
      final enabled = await widget.client.enabled();
      if (mounted) setState(() => available = enabled);
    } catch (error) {
      if (mounted) setState(() => notice = [if (notice != null) notice!, unavailable(error)].join('\n'));
    } finally {
      if (mounted && !completed) {
        setState(() { checking = false; working = false; });
        scheduleCooldown();
        scheduleReceiptRetry();
      }
    }
  }

  Future<void> prepare() async {
    if (!canPrepare) return;
    receiptRetry?.cancel();
    final cents = pending?.cents ?? StudioDonationClient.parseCents(amount.text);
    if (cents == null) {
      setState(() => notice = 'Enter an amount between \$1 and \$1,000 USD.');
      return;
    }
    setState(() { working = true; notice = null; recoveryNotice = null; });
    try {
      await widget.client.checkout(cents);
      if (mounted) setState(() => notice = pending?.canOpenCheckout(DateTime.now()) == true
          ? 'Review the itemized total before opening secure checkout. No payment has been confirmed.'
          : 'Studio has not provided a current, verified checkout breakdown. Payment cannot proceed yet.');
    } catch (error) {
      if (mounted) setState(() {
        if (pending != null) {
          amount.text = _format(pending!.cents);
          notice = unavailable(error);
        } else if (widget.client.lastState == 'expired' || widget.client.lastState == 'failed') {
          amount.text = '10';
          notice = 'Previous checkout ended without adding credits. You may start a new purchase.';
        } else {
          notice = unavailable(error);
        }
      });
    } finally {
      if (mounted && !completed) {
        setState(() => working = false);
        if (widget.client.lastState == 'credited' || widget.client.lastState == 'expired' || widget.client.lastState == 'failed') {
          // A verified terminal failure already cleared the attempt. Refresh
          // discovery without retaining the old amount or blocking the form.
          await refresh();
        } else {
          scheduleCooldown();
          scheduleReceiptRetry();
        }
      }
    }
  }

  Widget chargeRow(String label, int cents, {bool emphasized = false, Key? key}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(key: key, children: [Expanded(child: Text(label, style: emphasized ? const TextStyle(fontWeight: FontWeight.w700) : null)),
      const SizedBox(width: 12), Text('\$${_format(cents)}', style: emphasized ? const TextStyle(fontWeight: FontWeight.w700, fontSize: 17) : null)]));

  Widget breakdown(CreditCheckoutQuote quote) => Column(
    key: const Key('creditCheckoutBreakdown'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const Text('Payment breakdown', style: TextStyle(fontWeight: FontWeight.w700)),
      const SizedBox(height: 8),
      chargeRow('Purchased credits', quote.creditCents),
      chargeRow('Provider tax recovery', quote.providerTaxCents),
      chargeRow('Business tax recovery', quote.businessTaxCents),
      chargeRow('Operating cost recovery', quote.operatingCostCents),
      chargeRow('Applicable sales tax', quote.salesTaxCents),
      const Divider(),
      chargeRow('Total payment', quote.totalCents, emphasized: true, key: const Key('creditTotalPayment')),
      chargeRow('Credits added to your account', quote.creditCents, emphasized: true),
      const SizedBox(height: 4),
      const Text('Applicable taxes and operating cost recovery are included in the total. Your full selected credit amount is added to your balance.', style: TextStyle(fontSize: 14)),
      const SizedBox(height: 4),
      const Text('Sandbox checkout — synthetic test charges; no real-money purchases.', style: TextStyle(fontSize: 14)),
    ]);

  @override
  Widget build(BuildContext context) => PopScope<int>(
    canPop: !locked && pending == null,
    onPopInvokedWithResult: (didPop, _) { if (!didPop && !locked) requestClose(); },
    child: AlertDialog(
    title: const Text('Add credits'),
    content: SizedBox(width: 420, child: SingleChildScrollView(child: Column(
      mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Text('Purchase prepaid transcription and translation credits at provider cost, without a profit markup on usage. The purchase price also includes applicable taxes and cost recovery for providing and processing the service. These charges are separate from your usable credits and from voluntary donations.'),
        const SizedBox(height: 16),
        TextField(controller: amount, enabled: !locked && pending == null,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(labelText: 'Usable credit amount (USD)', prefixText: '\$')),
        const SizedBox(height: 12),
        if (checking) const LinearProgressIndicator(),
        if (!checking && !available) const InfoBanner('Studio has not confirmed that new credit purchases are available.', warning: true),
        if (notice != null) ...[const SizedBox(height: 8), InfoBanner(notice!)],
        if (pending != null) ...[
          const SizedBox(height: 10),
          const Text('You can cancel an unpaid purchase or keep it for later. Studio will verify the payment before releasing the pending purchase.'),
        ],
        const SizedBox(height: 12),
        if (pending?.canOpenCheckout(DateTime.now()) == true)
          breakdown(pending!.checkoutQuote!)
        else if (pending == null)
          const Text('Your selected amount is the usable credit balance you will receive, not the total payment. Select Prepare secure checkout to see the full price, including applicable taxes and operating cost recovery, before paying.', key: Key('creditQuoteUnavailable')),
        const SizedBox(height: 12),
        const Text('Non-refundable credit purchases', style: TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 5),
        const Text('Prepaid transcription credit purchases are final once processed. Unused credits are not refundable or redeemable for cash, except where required by applicable law.',
          key: Key('creditRefundPolicy'), style: TextStyle(fontSize: 14, height: 1.5)),
        const SizedBox(height: 12),
        if (pending == null) FilledButton.icon(onPressed: canPrepare ? prepare : null,
          icon: const Icon(Icons.lock_outline), label: const Text('Prepare secure checkout')),
        if (pending?.canOpenCheckout(DateTime.now()) == true) FilledButton.icon(
          onPressed: locked || !available || !widget.client.recoveryVerified ? null : () {
            if (pending?.canOpenCheckout(DateTime.now()) != true) {
              setState(() => notice = 'Checkout quotation expired. Refresh the breakdown before paying.');
              return;
            }
            final url = pending?.checkoutUrl;
            if (url != null && !links.openDonationLink(url)) {
              setState(() => notice = 'Unable to open checkout in this browser.');
            } else if (url != null) {
              checkoutOpened = true;
              reconciledAfterReturn = false;
              retryIndex = 0;
              scheduleReceiptRetry();
            }
          }, icon: const Icon(Icons.open_in_new), label: const Text('Open Stripe Checkout')),
        if (pending != null) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(onPressed: canRecover('cancel') ? () => requestClose(cancelOnly: true) : null,
            icon: const Icon(Icons.close), label: const Text('Cancel purchase')),
          TextButton.icon(onPressed: canRecover('reconcile') ? () => resolvePurchase(cancel: false) : null,
            icon: const Icon(Icons.refresh), label: const Text('Check payment status')),
          if (widget.client.recoveryRetryDelay('cancel') > Duration.zero || widget.client.recoveryRetryDelay('reconcile') > Duration.zero)
            const Text('Recovery retry is temporarily paused. You can try again after the waiting period.', style: TextStyle(fontSize: 14)),
        ] else ...[
          TextButton.icon(onPressed: locked ? null : () => refresh(), icon: const Icon(Icons.refresh), label: const Text('Refresh payment status')),
          if (widget.client.checkoutRetryDelay > Duration.zero)
            const Text('Checkout retry is temporarily paused.', style: TextStyle(fontSize: 14)),
        ],
      ],
    ))),
    actions: [TextButton(onPressed: locked ? null : () => requestClose(), child: const Text('Close'))],
  ));
}
