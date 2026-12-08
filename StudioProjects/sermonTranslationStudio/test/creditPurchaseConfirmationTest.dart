import 'dart:convert';
import 'creditCheckoutQuoteTest.dart' show quote;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import '../lib/features/account/accountUsagePanel.dart';
import '../lib/services/channelApi.dart';
import '../lib/services/studioCreditPurchaseClient.dart';
import '../lib/widgets/appTheme.dart';

class _AccountApi extends ChannelApi {
  _AccountApi(this.purchaseClient, this.balance);
  final StudioCreditPurchaseClient purchaseClient;
  final String Function() balance;
  @override StudioCreditPurchaseClient get creditPurchases => purchaseClient;
  @override bool get hasStudioSession => true;
  @override bool get isLocalFrontend => false;
  @override Future<Map<String, dynamic>> accountUsage() async => {
    'credit_balance_available': true,
    'credit_settlement_enabled': false,
    'credit_balance': {'available_credits': balance(), 'total_credits_consumed': '0.10'},
  };
}

void main() {
  testWidgets('Pending and 503 keep dialog open; credited closes it and thanks once', (tester) async {
    final id = List.filled(48, 'a').join();
    var state = 'pending';
    var started = false;
    var posts = 0;
    var now = DateTime.utc(2026, 12, 6, 12);
    http.Response response(Map<String, dynamic> data) => http.Response(jsonEncode(data), 200);
    String? checkoutId;
    final transport = MockClient((request) async {
      if (request.url.path.endsWith('/status')) return response({'purchases_enabled': true});
      if (request.url.path.endsWith('/purchases/pending')) return response({'purchase': started && state != 'credited' ? {
        'request_id': checkoutId ?? id, 'amount_cents': 1000, 'currency': 'usd', 'state': 'pending',
        'checkout_url': 'https://checkout.stripe.com/c/pay/test', 'checkout_quote': quote(checkoutId ?? id),
      } : null});
      if (request.url.path.endsWith('/reconcile') || request.url.path.endsWith('/cancel')) {
        if (state == 'unavailable') return http.Response('{}', 503);
        return response({'state': state, 'net_credited_cents': state == 'credited' ? 1000 : 0,
          'recovery_state': state == 'credited' ? 'resolved' : 'checkout_open'});
      }
      if (request.method == 'POST') {
        posts++;
        started = true;
        checkoutId = (jsonDecode(request.body) as Map)['request_id'] as String;
        return response({'checkout_url': 'https://checkout.stripe.com/c/pay/test', 'checkout_quote': quote(checkoutId!)});
      }
      if (state == 'unavailable') return http.Response('{}', 503);
      return response({'state': state, 'net_credited_cents': state == 'credited' ? 1000 : 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'speaker-token', client: transport, retryClock: () => now);
    final api = _AccountApi(client, () => state == 'credited' ? '19.90' : '9.90');
    addTearDown(api.dispose);
    addTearDown(client.dispose);
    addTearDown(transport.close);
    await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: Scaffold(
      body: SingleChildScrollView(child: AccountUsagePanel(api: api)))));
    await tester.pumpAndSettle();
    expect(find.text(r'$9.90'), findsOneWidget);
    await tester.tap(find.text('Add credits'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Prepare secure checkout'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.ensureVisible(find.text('Check payment status'));
    await tester.tap(find.text('Check payment status'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    state = 'unavailable';
    now = now.add(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Check payment status'));
    await tester.tap(find.text('Check payment status'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('Thank you for your purchase!'), findsNothing);
    state = 'credited';
    // Cancellation races with a paid session; Studio returns the verified receipt.
    await tester.ensureVisible(find.text('Cancel purchase'));
    await tester.tap(find.text('Cancel purchase'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm cancellation'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text(r'$19.90'), findsOneWidget);
    expect(find.textContaining('Thank you for your purchase!'), findsWidgets);
    expect(posts, 1);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add credits'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Prepare secure checkout'), findsOneWidget);
    expect(posts, 1);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Thank you for your purchase!'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
