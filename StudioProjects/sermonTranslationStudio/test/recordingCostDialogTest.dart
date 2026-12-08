import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sermon_translation_studio/features/speaker/recordingCostDialog.dart';
import 'package:sermon_translation_studio/features/speaker/settlementReceipt.dart';

Map<String, dynamic> room({String status = 'closed', String state = 'estimated'}) => {
  'status': status, 'delivery': 'sent', 'cost_summary': {
    'schema_version': 1, 'currency': 'USD', 'state': state,
    'transcription_usd': '0.017000000000', 'translation_usd': '0.000232000000',
    'estimated_total_usd': '0.017232000000', 'settlement_state': 'shadow_only',
    'credits_deducted_usd': '0', 'chargeable': false,
  },
};
Map<String, dynamic> settled() => {
  'settlement_status': 'settled', 'payment_mode': 'sandbox', 'currency': 'usd',
  'pricing_version': 'openai_standard_2026_12_03_v2',
  'transcription_cost_usd': '0.017000000000', 'translation_cost_usd': '0.002009700000',
  'total_credits_deducted_usd': '0.019009700000', 'remaining_balance_usd': '9.980990300000',
  'unreserved_balance_usd': '9.980990300000', 'released_reservation_usd': '0.980990300000',
  'balance_revision': 2, 'settled_at': '2026-12-06T16:01:00+00:00', 'reason': null,
};
Map<String, dynamic> pending() => {
  'settlement_status': 'pending_reconciliation', 'payment_mode': 'sandbox', 'currency': 'usd',
  'reason': 'final_usage_pending', 'total_credits_deducted_usd': null,
};
Map<String, dynamic> shadow() => {
  'settlement_status': 'shadow_only', 'payment_mode': null, 'currency': 'usd',
  'shadow_estimated_total_usd': '0.017232000000',
};

void main() {
  test('separate exact decimal estimates, no loss of sub-cent values', () {
    final summary = RecordingCostSummary.fromRoom(room())!;
    expect(RecordingCostSummary.formatMoney(summary.transcription), '\$0.017');
    expect(RecordingCostSummary.formatMoney(summary.translation), '\$0.000232');
    expect(RecordingCostSummary.formatMoney(summary.total), '\$0.017232');
    expect(RecordingCostSummary.formatMoney('0'), '\$0.00');
    expect(RecordingCostSummary.formatMoney(null), 'Unavailable');
  });
  test('no premature or financial receipt inference', () {
    expect(RecordingCostSummary.fromRoom(room(status: 'live')), isNull);
    expect(RecordingCostSummary.fromRoom({'status': 'closed', 'delivery': 'sent'}), isNull);
    final invalid = room();
    (invalid['cost_summary'] as Map)['chargeable'] = true;
    expect(RecordingCostSummary.fromRoom(invalid), isNull);
    (invalid['cost_summary'] as Map)['chargeable'] = false;
    (invalid['cost_summary'] as Map)['credits_deducted_usd'] = '1';
    expect(RecordingCostSummary.fromRoom(invalid), isNull);
  });
  test('partial missing measurement does not become zero or a total', () {
    final partial = room(state: 'partial_estimate');
    (partial['cost_summary'] as Map)['translation_usd'] = null;
    final parsed = RecordingCostSummary.fromRoom(partial)!;
    expect(parsed.translation, isNull);
    expect(parsed.total, isNull);
  });
  test('strict authoritative sandbox receipt and exact money', () {
    final receipt = SettlementReceipt.parse(settled())!;
    expect(receipt.deducted, '0.019009700000');
    expect(receipt.remaining, '9.980990300000');
    for (final mutation in <Map<String,dynamic>>[
      {'payment_mode':'live'}, {'total_credits_deducted_usd':0.0190097},
      {'total_credits_deducted_usd':null}, {'settled_at':'invalid'},
      {'pricing_version':'other'}, {'currency':'USD'}, {'settlement_status':'unknown'},
    ]) {
      expect(SettlementReceipt.parse({...settled(),...mutation}), isNull);
    }
  });
  test('pending and shadow are never committed debit evidence', () {
    expect(SettlementReceipt.parse({...pending(),'total_credits_deducted_usd':'1.000000000000'})!.deducted,isNull);
    expect(SettlementReceipt.parse(shadow())!.deducted,isNull);
  });
  testWidgets('shadow estimate explicitly nonchargeable', (tester) async {
    await tester.pumpWidget(MaterialApp(home: RecordingCostDialog(
      load: () async => room(), loadReceipt: () async => shadow(), archiveMessage: 'Transcript saved.', pollDelay: Duration.zero)));
    await tester.pumpAndSettle();
    expect(find.text('Recording complete'), findsOneWidget);
    expect(find.text('Transcription (estimate)'), findsOneWidget);
    expect(find.text('Translation (estimate)'), findsOneWidget);
    expect(find.text('\$0.000232'), findsOneWidget);
    expect(find.text('Credits deducted'), findsNothing);
  });
  testWidgets('missing receipt cannot invent a deduction', (tester) async {
    await tester.pumpWidget(MaterialApp(home: RecordingCostDialog(load: () async => room(),
      loadReceipt: () async => throw StateError('unavailable'), archiveMessage: 'Transcript saved.', maxAttempts: 1)));
    await tester.pumpAndSettle();
    expect(find.text('Credits deducted'), findsNothing);
    expect(find.text('Refresh settlement'), findsOneWidget);
  });
  testWidgets('settled receipt uses Studio amounts, not room estimate', (tester) async {
    await tester.pumpWidget(MaterialApp(home: RecordingCostDialog(load: () async => room(),
      loadReceipt: () async => settled(), archiveMessage: 'Transcript saved.')));
    await tester.pumpAndSettle();
    expect(find.text('Credits deducted'), findsOneWidget);
    expect(find.text('\$0.0190097'), findsOneWidget);
    expect(find.text('Balance at settlement'), findsOneWidget);
  });
  testWidgets('pending then verified receipt via bounded polling', (tester) async {
    var calls=0;
    await tester.pumpWidget(MaterialApp(home: RecordingCostDialog(load: () async => room(),
      loadReceipt: () async => ++calls==1?pending():settled(), archiveMessage: 'Transcript saved.',
      pollDelay: const Duration(milliseconds: 100), maxAttempts: 2)));
    await tester.pump();
    expect(find.text('Usage received; settlement pending.'), findsOneWidget);
    expect(find.text('Credits deducted'), findsNothing);
    await tester.pump(const Duration(milliseconds: 101));
    await tester.pumpAndSettle();
    expect(find.text('Credits deducted'), findsOneWidget);
    expect(calls,2);
  });
}
