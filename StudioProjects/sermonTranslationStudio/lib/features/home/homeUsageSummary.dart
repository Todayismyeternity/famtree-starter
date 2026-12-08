import 'package:flutter/material.dart';

import '../../widgets/appTheme.dart';
import '../../widgets/commonWidgets.dart';

/// The same owner-scoped, settled credit fields used by AccountUsagePanel.
/// Missing data never becomes a zero balance or a zero usage total.
class HomeUsageSummary {
  const HomeUsageSummary({this.available, this.consumed, this.recordingTime});
  final String? available, consumed, recordingTime;

  factory HomeUsageSummary.fromResponse(Map<String, dynamic> response) {
    final row = response['credit_balance'];
    if (response['credit_balance_available'] != true || row is! Map) {
      return const HomeUsageSummary();
    }
    final seconds = double.tryParse(row['total_transcription_seconds']?.toString() ?? '');
    return HomeUsageSummary(
      available: _money(row['available_credits']),
      consumed: _money(row['total_credits_consumed']),
      recordingTime: seconds == null || !seconds.isFinite || seconds < 0
        ? null : '${(seconds / 60).toStringAsFixed(2)} min',
    );
  }

  static String? _money(Object? raw) {
    final value = raw is String ? raw : raw is int ? raw.toString() : null;
    if (value == null || !RegExp(r'^-?[0-9]{1,12}(\.[0-9]{1,12})?$').hasMatch(value)) return null;
    final negative = value.startsWith('-');
    final parts = (negative ? value.substring(1) : value).split('.');
    final fraction = (parts.length == 2 ? parts[1] : '').padRight(3, '0');
    var cents = BigInt.parse(parts[0]) * BigInt.from(100) + BigInt.parse(fraction.substring(0, 2));
    if (int.parse(fraction[2]) >= 5) cents += BigInt.one;
    final sign = negative && cents != BigInt.zero ? '-' : '';
    return '$sign\$${cents ~/ BigInt.from(100)}.${(cents % BigInt.from(100)).toString().padLeft(2, '0')}';
  }
}

class HomeUsagePanel extends StatelessWidget {
  const HomeUsagePanel({super.key, required this.summary, required this.loading,
    required this.onRefresh, required this.onAccount});
  final HomeUsageSummary? summary;
  final bool loading;
  final VoidCallback onRefresh, onAccount;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    Wrap(alignment: WrapAlignment.spaceBetween, crossAxisAlignment: WrapCrossAlignment.center, children: [
      Text('Your usage', style: context.sermoType.title.copyWith(fontSize: 24)),
      Wrap(children: [
        TextButton(onPressed: loading ? null : onRefresh, child: const Text('Refresh')),
        TextButton(onPressed: onAccount, child: const Text('Manage credits')),
      ]),
    ]),
    const SizedBox(height: 8),
    Text('Account totals, including settled recordings.',
      style: TextStyle(color: context.studioColors.muted, fontSize: 16)),
    const SizedBox(height: 12),
    if (loading) const LinearProgressIndicator(),
    if (loading) const SizedBox(height: 8),
    LayoutBuilder(builder: (context, bounds) {
      final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
      final cards = [
        _card(context, 'Available credits', summary?.available, Icons.account_balance_wallet_outlined, 'Remaining prepaid balance'),
        _card(context, 'Credits used', summary?.consumed, Icons.receipt_long_outlined, 'Total settled credit consumption'),
        _card(context, 'Recording time', summary?.recordingTime, Icons.schedule_outlined, 'Total settled recording minutes'),
      ];
      if (bounds.maxWidth < 920 * scale) return Column(crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [for (var i = 0; i < cards.length; i++) ...[if (i > 0) const SizedBox(height: 12), cards[i]]]);
      return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (var i = 0; i < cards.length; i++) ...[if (i > 0) const SizedBox(width: 16), Expanded(child: cards[i])],
      ]);
    }),
  ]);

  Widget _card(BuildContext context, String label, String? value, IconData icon, String detail) => StudioPanel(
    padding: const EdgeInsets.all(20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [Icon(icon, color: context.studioColors.mint, size: 25), const SizedBox(width: 10),
        Expanded(child: Text(label, style: TextStyle(color: context.studioColors.parchment, fontSize: 17, fontWeight: FontWeight.w600)))]),
      const SizedBox(height: 12),
      Text(loading ? 'Updating…' : value ?? 'Unavailable', style: context.sermoType.title.copyWith(
        fontSize: !loading && value != null ? 30 : 20)),
      const SizedBox(height: 8),
      Text(detail, style: TextStyle(color: context.studioColors.muted, fontSize: 16, height: 1.45)),
    ]));
}
