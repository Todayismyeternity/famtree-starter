import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import '../lib/features/account/creditPurchaseDialog.dart';
import '../lib/services/donationReceipt.dart';
import '../lib/services/studioCreditPurchaseClient.dart';
import 'creditCheckoutQuoteTest.dart' show quote;

void main() {
  final id = List.filled(48, 'a').join();
  http.Response reply(Map<String, dynamic> body) => http.Response(jsonEncode(body), 200);
  Map<String, dynamic> row() => {'request_id': id, 'amount_cents': 2500, 'currency': 'usd', 'state': 'pending'};
  for (final terminal in ['failed', 'expired']) {
    test('$terminal clears persisted attempt and terminal state; next checkout uses a new ID', () async {
      var state = 'pending';
      final storage = <String, String>{};
      final store = DonationReceiptStore('lifecycle-$terminal', read: (key) => storage[key], write: (key, value) { storage[key] = value; return true; });
      final posted = <Map<String, dynamic>>[];
      final transport = MockClient((req) async {
        if (req.url.path.endsWith('/pending')) return reply({'purchase': state == 'pending' ? row() : null});
        if (req.method == 'POST') {
          final data = Map<String, dynamic>.from(jsonDecode(req.body) as Map);
          posted.add(data);
          return reply({'checkout_url': 'https://checkout.stripe.com/c/pay/test', 'checkout_quote': quote(data['request_id'] as String)});
        }
        return reply({'state': state, 'net_credited_cents': 0});
      });
      final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport, store: store);
      addTearDown(client.dispose); addTearDown(transport.close);
      expect(await client.recoverPending(), 'pending');
      state = terminal;
      expect(await client.recoverPending(), terminal);
      expect(client.pending, isNull);
      expect(store.load(), '');
      client.resetCheckoutPresentation();
      expect(client.lastState, isNull);
      expect(await client.recoverPending(), isNull);
      await client.checkout(1000);
      expect(posted.single['request_id'], isNot(id));
      expect(posted.single['amount_cents'], 1000);
      expect(client.pending!.checkoutQuote!.totalCents, 1166);
    });
  }
  test('authentication failure before POST dispatch does not persist phantom pending state', () async {
    var tokenCalls = 0;
    var posts = 0;
    final storage = <String, String>{};
    final store = DonationReceiptStore('lifecycle-no-dispatch', read: (key) => storage[key], write: (key, value) { storage[key] = value; return true; });
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/pending')) return reply({'purchase': null});
      posts++;
      final data = jsonDecode(req.body) as Map;
      return reply({'checkout_url': 'https://checkout.stripe.com/c/pay/test', 'checkout_quote': quote(data['request_id'] as String)});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => ++tokenCalls == 2 ? null : 'test', client: transport, store: store);
    addTearDown(client.dispose); addTearDown(transport.close);
    await expectLater(client.checkout(2500), throwsA(isA<CreditPurchaseException>()));
    expect(posts, 0);
    expect(client.pending, isNull);
    expect(store.load(), '');
    await client.checkout(1000);
    expect(posts, 1);
    expect(client.pending!.cents, 1000);
  });
  test('reset clears quote but keeps unresolved identity across recreation', () async {
    final storage = <String, String>{};
    final store = DonationReceiptStore('lifecycle-pending', read: (key) => storage[key], write: (key, value) { storage[key] = value; return true; });
    var includeQuote = true;
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/pending')) return reply({'purchase': {
        'request_id': id, 'amount_cents': 1000, 'currency': 'usd', 'state': 'pending',
        if (includeQuote) 'checkout_url': 'https://checkout.stripe.com/c/pay/test',
        if (includeQuote) 'checkout_quote': quote(id),
      }});
      return reply({'state': 'pending', 'net_credited_cents': 0});
    });
    StudioCreditPurchaseClient make() => StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport, store: store);
    addTearDown(transport.close);
    final first = make();
    await first.recoverPending();
    expect(first.pending!.canOpenCheckout(DateTime.now()), isTrue);
    first.resetCheckoutPresentation();
    expect(first.pending!.requestId, id);
    expect(first.pending!.checkoutQuote, isNull);
    expect(first.recoveryVerified, isFalse);
    first.dispose();
    includeQuote = false;
    final next = make(); addTearDown(next.dispose);
    expect(await next.recoverPending(), 'pending');
    expect(next.pending!.requestId, id);
    expect(next.pending!.checkoutUrl, isNull);
  });
  test('credited acknowledgement survives client recreation and stale pending discovery', () async {
    final storage = <String, String>{};
    final store = DonationReceiptStore('lifecycle-credit', read: (key) => storage[key], write: (key, value) { storage[key] = value; return true; });
    final transport = MockClient((req) async => req.url.path.endsWith('/pending')
      ? reply({'purchase': row()}) : reply({'state': 'credited', 'net_credited_cents': 2500}));
    StudioCreditPurchaseClient make() => StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport, store: store);
    addTearDown(transport.close);
    final first = make();
    expect(await first.recoverPending(), 'credited');
    expect(first.takeCreditedCents(), 2500);
    first.dispose();
    final next = make(); addTearDown(next.dispose);
    expect(await next.recoverPending(), isNull);
    expect(next.pending, isNull);
    expect(next.takeCreditedCents(), isNull);
  });
  testWidgets('terminal recovery unlocks amount and reopening starts clean', (tester) async {
    var state = 'pending';
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/status')) return reply({'purchases_enabled': true});
      if (req.url.path.endsWith('/pending')) return reply({'purchase': state == 'pending' ? row() : null});
      return reply({'state': state, 'net_credited_cents': 0,
        if (req.url.path.endsWith('/reconcile')) 'recovery_state': 'resolved'});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) => TextButton(
      onPressed: () => showDialog<int>(context: context, builder: (_) => CreditPurchaseDialog(client: client)), child: const Text('Open purchase'))))));
    await tester.tap(find.text('Open purchase'));
    await tester.pumpAndSettle();
    TextField field() => tester.widget<TextField>(find.byType(TextField));
    expect(field().controller!.text, '25.00');
    expect(field().enabled, isFalse);
    state = 'failed';
    await tester.ensureVisible(find.text('Check payment status'));
    await tester.tap(find.text('Check payment status'));
    await tester.pumpAndSettle();
    expect(client.pending, isNull);
    expect(find.byType(CreditPurchaseDialog), findsNothing);
    await tester.tap(find.text('Open purchase'));
    await tester.pumpAndSettle();
    expect(field().controller!.text, '10');
    expect(field().enabled, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
