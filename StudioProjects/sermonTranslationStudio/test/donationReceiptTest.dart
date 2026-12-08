import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../lib/features/account/monthlySupporterPanel.dart';
import '../lib/features/donations/donationReceiptPanel.dart';
import '../lib/services/donationReceipt.dart';
import '../lib/services/studioDonationClient.dart';
import '../lib/widgets/appTheme.dart';

String token(String owner, {String org = 'org', String session = 'session'}) =>
  'header.${base64Url.encode(utf8.encode(jsonEncode({'sub': owner, 'oid': org, 'sid': session})))}.signature';

String receiptBody(String state, {bool monthly = false, int cents = 1000}) => jsonEncode({
  'state': state, 'amount_cents': cents, 'currency': 'usd', 'frequency': monthly ? 'monthly' : 'one_time',
  'paid_at': state == 'paid' ? '2026-12-02T00:25:06+00:00' : null, 'refunded_cents': state == 'refunded' ? cents : 0,
});

void main() {
  test('storage namespace is installation, organization and stable owner, not session', () {
    expect(donationStorageScope(token('a')), donationStorageScope(token('a', session: 'renewed')));
    expect(donationStorageScope(token('a')), isNot(donationStorageScope(token('b'))));
    expect(donationStorageScope(token('a')), isNot(donationStorageScope(token('a', org: 'other'))));
    expect(donationStorageScope('not-a-token'), isNull);
  });

  test('preserve checkout across reload, unknown and unavailable receipts; acknowledge paid once', () async {
    final saved = <String, String>{};
    final ownerToken = token('owner');
    DonationReceiptStore store(String identity) => DonationReceiptStore(donationStorageScope(identity)!,
      read: (key) => saved[key], write: (key, value) { saved[key] = value; return true; });
    var receiptCode = 404;
    var receiptState = 'pending';
    var checkouts = 0;
    var receiptReads = 0;
    late String id;
    final transport = MockClient((request) async {
      expect(request.headers['authorization'], 'Bearer $ownerToken');
      if (request.url.path.endsWith('/checkout')) {
        checkouts++;
        id = (jsonDecode(request.body) as Map)['request_id'] as String;
        expect(saved.values.any((value) => value.contains(id)), isTrue, reason: 'Persist before POST');
        return http.Response('{"checkout_url":"https://checkout.stripe.com/c/pay/test"}', 200);
      }
      expect(request.url.path, endsWith('/receipts/$id'));
      expect(request.method, 'GET');
      receiptReads++;
      return http.Response(receiptBody(receiptState), receiptCode);
    });
    addTearDown(transport.close);
    StudioDonationClient create(String identity) => StudioDonationClient(tokenProvider: () async => identity,
      client: transport, receiptStore: store(identity), requireReceiptStorage: true);
    final first = create(ownerToken);
    await first.prepareCheckout(cents: 1000, monthly: false);
    expect(first.markCheckoutOpened(), isTrue);
    expect(first.receipt, isNull);
    first.dispose();
    final other = create(token('other'));
    expect(other.pending, isNull);
    other.dispose();
    final restored = create(ownerToken);
    addTearDown(restored.dispose);
    expect(restored.pending?.requestId, id);
    expect(restored.pending?.opened, isTrue);
    expect(restored.pending?.hostedUrl, isNull);
    await restored.refreshReceipt();
    expect(restored.pending?.requestId, id);
    expect(restored.receipt, isNull);
    receiptCode = 503;
    await restored.refreshReceipt();
    expect(restored.pending?.requestId, id);
    expect(restored.receipt, isNull);
    receiptCode = 200;
    await restored.refreshReceipt();
    expect(restored.receipt?.state, DonationReceiptState.pending);
    await expectLater(restored.prepareCheckout(cents: 1000, monthly: false), throwsStateError);
    expect(restored.acknowledgeReceipt(), isFalse);
    receiptState = 'paid';
    await restored.refreshReceipt();
    expect(restored.receipt?.state, DonationReceiptState.paid);
    expect(restored.receipt?.amount, '\$10.00 USD');
    expect(restored.acknowledgeReceipt(), isTrue);
    expect(restored.pending, isNull);
    expect(store(ownerToken).acknowledged(id), isTrue);
    final reopened = create(ownerToken);
    addTearDown(reopened.dispose);
    await reopened.refreshReceipt();
    expect(reopened.pending, isNull);
    expect(reopened.receipt, isNull);
    expect(checkouts, 1);
    expect(receiptReads, 4);
  });

  test('blocked browser storage prevents opening a checkout', () async {
    final identity = token('a');
    final transport = MockClient((_) async { fail('No payment network call expected'); });
    final client = StudioDonationClient(tokenProvider: () async => identity, client: transport,
      receiptStore: DonationReceiptStore(donationStorageScope(identity)!, read: (_) => null, write: (_, __) => false),
      requireReceiptStorage: true);
    addTearDown(client.dispose);
    addTearDown(transport.close);
    await expectLater(client.prepareCheckout(cents: 1000, monthly: false), throwsStateError);
  });

  testWidgets('bounded retries never submit a second checkout; paid monthly status drives account', (tester) async {
    var paid = false;
    var reads = 0;
    var statusReads = 0;
    var checkouts = 0;
    var portals = 0;
    final transport = MockClient((request) async {
      if (request.url.path.endsWith('/checkout')) {
        checkouts++;
        return http.Response('{"checkout_url":"https://checkout.stripe.com/c/pay/test"}', 200);
      }
      if (request.url.path.endsWith('/status')) {
        statusReads++;
        return http.Response(jsonEncode({'donations_enabled': true, 'monthly_active': paid}), 200);
      }
      if (request.url.path.endsWith('/portal')) {
        portals++;
        expect(jsonDecode(request.body), {});
        return http.Response('{"portal_url":"https://billing.stripe.com/p/session/test"}', 200);
      }
      reads++;
      return http.Response(receiptBody(paid ? 'paid' : 'pending', monthly: true), 200);
    });
    final client = StudioDonationClient(tokenProvider: () async => 'test-token', client: transport);
    addTearDown(client.dispose);
    addTearDown(transport.close);
    await tester.runAsync(() async { await client.prepareCheckout(cents: 1000, monthly: true); });
    await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: Scaffold(body: SingleChildScrollView(child:
      Column(children: [DonationReceiptPanel(client: client), MonthlySupporterPanel(client: client, onDonate: () {})])))));
    expect(client.markCheckoutOpened(), isTrue);
    await tester.pump();
    expect(find.byKey(const Key('verifiedDonationThanks')), findsNothing);
    for (final seconds in [2, 2, 4, 8, 16, 30, 60]) {
      await tester.pump(Duration(seconds: seconds));
      await tester.pump();
    }
    expect(reads, 7);
    await tester.pump(const Duration(minutes: 5));
    expect(reads, 7);
    expect(checkouts, 1);
    paid = true;
    await tester.runAsync(() => client.refreshReceipt());
    await tester.pumpAndSettle();
    expect(find.text('Thank you for your gift!'), findsOneWidget);
    expect(find.text('\$10.00 USD · Monthly donation'), findsOneWidget);
    expect(find.byKey(const Key('accountMonthlySupporter')), findsOneWidget);
    expect(statusReads, 1);
    await tester.ensureVisible(find.byKey(const Key('acknowledgeDonationReceipt')));
    await tester.tap(find.byKey(const Key('acknowledgeDonationReceipt')));
    await tester.pumpAndSettle();
    expect(find.text('Thank you for your gift!'), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('manageMonthlyGiving')));
    await tester.tap(find.byKey(const Key('manageMonthlyGiving')));
    await tester.pumpAndSettle();
    expect(portals, 1);
    expect(find.text('Open secure giving portal'), findsOneWidget);
    expect(checkouts, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('non-paid terminal states are not paid; malformed paid receipt rejected', () {
    for (final state in ['expired', 'refunded', 'disputed']) {
      final value = DonationReceipt.fromJson(jsonDecode(receiptBody(state)) as Map<String, dynamic>);
      expect(value.resolved, isTrue);
      expect(value.state, isNot(DonationReceiptState.paid));
    }
    final malformed = jsonDecode(receiptBody('paid')) as Map<String, dynamic>;
    malformed['paid_at'] = null;
    expect(() => DonationReceipt.fromJson(malformed), throwsFormatException);
  });
}
