import 'package:flutter/material.dart';

import '../../widgets/appTheme.dart';
import 'settlementReceipt.dart';

/// The room checkpoint is an estimate, never a Studio settlement receipt.
class RecordingCostSummary {
  const RecordingCostSummary._(this.state, this.transcription, this.translation, this.total);

  final String state;
  final String? transcription;
  final String? translation;
  final String? total;

  static String? _money(Object? value) {
    if (value is! String || !RegExp(r'^\d{1,12}(\.\d{1,12})?$').hasMatch(value)) return null;
    return value;
  }

  static RecordingCostSummary? fromRoom(Map<String, dynamic> room) {
    final value = room['cost_summary'];
    if (room['status'] != 'closed' || value is! Map ||
        value['schema_version'] != 1 || value['currency'] != 'USD' ||
        value['settlement_state'] != 'shadow_only' || value['chargeable'] != false ||
        !const {'estimated', 'partial_estimate', 'unavailable'}.contains(value['state']) ||
        !RegExp(r'^0(?:\.0{1,12})?$').hasMatch(_money(value['credits_deducted_usd']) ?? '')) return null;
    final transcription = _money(value['transcription_usd']);
    final translation = _money(value['translation_usd']);
    final total = _money(value['estimated_total_usd']);
    if (value['state'] == 'estimated' && (transcription == null || translation == null || total == null)) return null;
    if (value['state'] == 'unavailable') return const RecordingCostSummary._('unavailable', null, null, null);
    // Do not display a total if either component is unavailable or malformed.
    return RecordingCostSummary._(value['state'] as String, transcription, translation,
      transcription != null && translation != null ? total : null);
  }

  static String formatMoney(String? value) {
    if (value == null) return 'Unavailable';
    final parts = value.split('.');
    var fraction = parts.length == 2 ? parts[1] : '';
    while (fraction.length > 2 && fraction.endsWith('0')) {
      fraction = fraction.substring(0, fraction.length - 1);
    }
    return '\$${parts[0]}.${fraction.padRight(2, '0')}';
  }
}

class RecordingCostDialog extends StatefulWidget {
  const RecordingCostDialog({super.key, required this.load, required this.loadReceipt, required this.archiveMessage,
    this.pollDelay = const Duration(seconds: 3), this.maxAttempts = 7});
  final Future<Map<String, dynamic>> Function() load;
  final Future<Map<String, dynamic>> Function() loadReceipt;
  final String archiveMessage;
  final Duration pollDelay;
  final int maxAttempts;

  @override
  State<RecordingCostDialog> createState() => _RecordingCostDialogState();
}

class _RecordingCostDialogState extends State<RecordingCostDialog> {
  bool loading = true;
  RecordingCostSummary? summary;
  SettlementReceipt? receipt;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() { loading = true; summary = null; receipt = null; });
    for (var attempt = 0; attempt < widget.maxAttempts && mounted; attempt++) {
      SettlementReceipt? current;
      try {
        final data = await widget.loadReceipt().timeout(const Duration(seconds: 6));
        current = SettlementReceipt.parse(data);
      } catch (_) {
        // Missing/forbidden/unavailable is never a successful settlement.
      }
      if (!mounted) return;
      if (current != null) setState(() => receipt = current);
      if (current?.status == 'settled') {
        setState(() => loading = false);
        return;
      }
      if (receipt?.status != 'pending_reconciliation') {
        try {
          final room = await widget.load().timeout(const Duration(seconds: 5));
          if (!mounted) return;
          final value = RecordingCostSummary.fromRoom(room);
          if (value != null) setState(() => summary = value);
        } catch (_) { /* no checkpoint available */ }
      }
      if (!mounted) return;
      if (receipt?.status == 'shadow_only' && (summary != null || receipt?.shadowTotal != null)) break;
      if (attempt + 1 < widget.maxAttempts) {
        // Bounded backoff; no provider mutations from the popup.
        final multiplier = attempt < 2 ? (1 << attempt) : 4;
        await Future<void>.delayed(widget.pollDelay * multiplier);
      }
    }
    if (mounted) setState(() => loading = false);
  }

  Widget _line(String label, String? amount, {bool strong = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Expanded(child: Text(label, style: strong ? const TextStyle(fontWeight: FontWeight.bold) : null)),
      const SizedBox(width: 8),
      Flexible(child: Text(RecordingCostSummary.formatMoney(amount), textAlign: TextAlign.end,
        style: strong ? TextStyle(fontWeight: FontWeight.bold, color: context.studioColors.gold) : null)),
    ]),
  );

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Recording complete'),
    content: SizedBox(width: 420, child: SingleChildScrollView(child: Column(
      mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(widget.archiveMessage),
      const SizedBox(height: 16),
      if (receipt?.status == 'settled') ...[
        const Text('Sandbox settlement verified. No real-money charge.'),
        _line('Transcription', receipt!.transcription),
        _line('Translation', receipt!.translation),
        const Divider(),
        _line('Credits deducted', receipt!.deducted, strong: true),
        _line('Balance at settlement', receipt!.remaining),
        _line('Available at settlement', receipt!.unreserved),
        _line('Unused reservation released', receipt!.released),
        const Text('The Account page shows the current balance. Taxes and operating costs are recovered at credit purchase.', style: TextStyle(fontSize: 14)),
      ] else if (receipt?.status == 'pending_reconciliation') ...[
        const Text('Usage received; settlement pending.'),
        const Text('Studio has not confirmed a deduction. You may return home without changing the financial state.'),
      ] else ...[
        if (summary != null || receipt?.shadowTotal != null) ...[
          Text(summary?.state == 'partial_estimate' ? 'Partial usage estimate' : 'Estimated provider cost',
            style: const TextStyle(fontWeight: FontWeight.bold)),
          _line('Transcription (estimate)', summary?.transcription),
          _line('Translation (estimate)', summary?.translation),
          const Divider(),
          _line('Estimated total', receipt?.shadowTotal ?? summary?.total, strong: true),
        ],
        if (receipt?.status == 'shadow_only')
          const Text('Shadow billing only. This recording is non-chargeable. The estimate is not a debit.')
        else
          const Text('No verified settlement receipt is available. Any displayed costs are estimates, not confirmed deductions.'),
      ],
      if (loading) ...[
        const SizedBox(height: 12), const LinearProgressIndicator(),
        const Text('Checking Studio settlement… You can return home without waiting.'),
      ],
    ]))),
    actions: [
      if (!loading && receipt?.status != 'settled') TextButton(onPressed: _load, child: const Text('Refresh settlement')),
      FilledButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Return home')),
    ],
  );
}
