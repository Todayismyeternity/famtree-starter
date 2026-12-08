/// Studio is the only authority for committed credit deductions.
class SettlementReceipt {
  const SettlementReceipt._(this.status, {this.transcription, this.translation,
    this.deducted, this.remaining, this.unreserved, this.released, this.settledAt,
    this.reason, this.shadowTotal});

  final String status;
  final String? transcription, translation, deducted, remaining, unreserved, released;
  final String? settledAt, reason, shadowTotal;

  static String? money(Object? value) => value is String &&
      RegExp(r'^\d{1,12}\.\d{12}$').hasMatch(value) ? value : null;

  static SettlementReceipt? parse(Map<String, dynamic> data) {
    if (data['currency'] != 'usd') return null;
    final reason = data['reason'];
    switch (data['settlement_status']) {
      case 'settled':
        if (data['payment_mode'] != 'sandbox' ||
            data['pricing_version'] != 'openai_standard_2026_12_03_v2' ||
            reason != null || data['balance_revision'] is! int ||
            (data['balance_revision'] as int) < 0) return null;
        final transcription = money(data['transcription_cost_usd']);
        final translation = money(data['translation_cost_usd']);
        final deducted = money(data['total_credits_deducted_usd']);
        final remaining = money(data['remaining_balance_usd']);
        final unreserved = money(data['unreserved_balance_usd']);
        final released = money(data['released_reservation_usd']);
        final time = data['settled_at'];
        if (transcription == null || translation == null || deducted == null ||
            remaining == null || unreserved == null || released == null ||
            time is! String || DateTime.tryParse(time)?.isUtc != true) return null;
        return SettlementReceipt._('settled', transcription: transcription,
          translation: translation, deducted: deducted, remaining: remaining,
          unreserved: unreserved, released: released, settledAt: time);
      case 'pending_reconciliation':
        if (data['payment_mode'] != 'sandbox') return null;
        return SettlementReceipt._('pending_reconciliation', reason: reason is String ? reason : null);
      case 'shadow_only':
        if (data['payment_mode'] != null) return null;
        return SettlementReceipt._('shadow_only', shadowTotal: money(data['shadow_estimated_total_usd']));
      default:
        return null;
    }
  }
}
