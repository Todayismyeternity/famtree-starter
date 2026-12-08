import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import '../lib/services/creditCheckoutQuote.dart';
import '../lib/services/studioCreditPurchaseClient.dart';

Map<String, dynamic> quote(String id) => {
  'request_id': id, 'currency': 'usd', 'payment_mode': 'sandbox',
  'credit_amount_cents': 1000, 'provider_tax_recovery_cents': 20,
  'business_tax_recovery_cents': 10, 'operating_cost_recovery_cents': 64, 'sales_tax_cents': 72,
  'total_cents': 1166, 'policy_version': 'synthetic_test_only',
  'expires_at': DateTime.now().toUtc().add(const Duration(minutes: 15)).toIso8601String(),
};

void main() {
  final id = List.filled(48, 'a').join();
  CreditCheckoutQuote parse(Object? data) => CreditCheckoutQuote.parse(data, requestId: id, creditCents: 1000);
  test('server amounts are retained; purchased credit and gross total differ', () {
    final result = parse(quote(id));
    expect(result.creditCents, 1000);
    expect(result.operatingCostCents, 64);
    expect(result.totalCents, 1166);
    expect(result.isCurrent(DateTime.now()), isTrue);
  });
  test('UTC expiry accepts Z and explicit zero offset, not local or nonzero offsets', () {
    final data = quote(id);
    final z = data['expires_at'] as String;
    expect(parse(data..['expires_at'] = z.replaceFirst(RegExp(r'Z$'), '+00:00')).expiresAt.isUtc, isTrue);
    expect(() => parse(data..['expires_at'] = z.replaceFirst(RegExp(r'Z$'), '+01:00')), throwsFormatException);
    expect(() => parse(data..['expires_at'] = z.replaceFirst(RegExp(r'Z$'), '')), throwsFormatException);
  });
  test('explicit zero charges are valid, missing charges are not', () {
    final data = quote(id)..addAll({'provider_tax_recovery_cents': 0, 'business_tax_recovery_cents': 0,
      'operating_cost_recovery_cents': 0, 'sales_tax_cents': 0, 'total_cents': 1000});
    expect(parse(data).totalCents, 1000);
    for (final key in ['sales_tax_cents', 'operating_cost_recovery_cents']) {
      final missing = Map<String, dynamic>.from(data)..remove(key);
      expect(() => parse(missing), throwsFormatException);
    }
  });
  test('reject malformed, mismatched and live quotations', () {
    for (final change in <Map<String, dynamic>>[
      {'total_cents': 1000}, {'operating_cost_recovery_cents': -1},
      {'operating_cost_recovery_cents': '64'}, {'operating_cost_recovery_cents': 0}, {'sales_tax_cents': -1}, {'sales_tax_cents': '68'},
      {'request_id': 'other'}, {'credit_amount_cents': 2000}, {'currency': 'eur'},
      {'payment_mode': 'live'}, {'policy_version': ''}, {'policy_version': 'unapproved'}, {'policy_version': 'synthetic_exempt_test_only'}, {'expires_at': 'invalid'},
    ]) {
      expect(() => parse(quote(id)..addAll(change)), throwsFormatException);
    }
  });
  test('expired quote cannot open even with a valid Stripe URL', () {
    final attempt = CreditPurchaseAttempt(1000, requestId: id)
      ..checkoutUrl = Uri.parse('https://checkout.stripe.com/c/pay/test')
      ..checkoutQuote = parse(quote(id)..['expires_at'] = '2000-01-01T00:00:00Z');
    expect(attempt.canOpenCheckout(DateTime.now()), isFalse);
  });
  test('missing quote blocks opening, retry uses same request and amount', () async {
    final requests = <Map<String, dynamic>>[];
    var includeQuote = false;
    var paid = false;
    http.Response reply(Map<String, dynamic> body) => http.Response(jsonEncode(body), 200);
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/purchases/pending')) return reply({'purchase': null});
      if (req.method == 'POST') {
        final body = Map<String, dynamic>.from(jsonDecode(req.body) as Map);
        requests.add(body);
        return reply({'checkout_url': 'https://checkout.stripe.com/c/pay/test',
          if (includeQuote) 'checkout_quote': quote(body['request_id'] as String)});
      }
      return reply({'state': paid ? 'credited' : 'pending', 'net_credited_cents': paid ? 1000 : 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
    addTearDown(transport.close); addTearDown(client.dispose);
    await expectLater(client.checkout(1000), throwsFormatException);
    expect(client.pending!.canOpenCheckout(DateTime.now()), isFalse);
    includeQuote = true;
    await client.checkout(1000);
    expect(requests, hasLength(2));
    expect(requests.first, requests.last);
    expect(client.pending!.canOpenCheckout(DateTime.now()), isTrue);
    expect(client.pending!.checkoutQuote!.totalCents, 1166);
    paid = true;
    expect(await client.recoverPending(), 'credited');
    expect(client.takeCreditedCents(), 1000);
    expect(client.takeCreditedCents(), isNull);
  });
  test('exempt synthetic quotation has explicit zero sales tax', () {
    final result = parse(quote(id)..addAll({'policy_version': 'synthetic_exempt_test_only',
      'sales_tax_cents': 0, 'total_cents': 1094}));
    expect(result.salesTaxCents, 0);
    expect(result.totalCents, 1094);
  });
  test('pending recovery never reuses a withdrawn quote or URL', () async {
    var includeQuote = true;
    var failReceipt = false;
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/pending')) return http.Response(jsonEncode({'purchase': {
        'request_id': id, 'amount_cents': 1000, 'currency': 'usd', 'state': 'pending',
        if (includeQuote) 'checkout_quote': quote(id),
        if (includeQuote) 'checkout_url': 'https://checkout.stripe.com/c/pay/test',
      }}), 200);
      return failReceipt ? http.Response('{}', 503) : http.Response('{"state":"pending","net_credited_cents":0}', 200);
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await client.recoverPending();
    expect(client.pending!.canOpenCheckout(DateTime.now()), isTrue);
    includeQuote = false;
    await client.recoverPending();
    expect(client.pending!.requestId, id);
    expect(client.pending!.checkoutUrl, isNull);
    expect(client.pending!.checkoutQuote, isNull);
    includeQuote = true;
    failReceipt = true;
    await expectLater(client.recoverPending(), throwsA(isA<CreditPurchaseException>()));
    expect(client.pending!.canOpenCheckout(DateTime.now()), isFalse);
    expect(client.recoveryVerified, isFalse);
  });
  for (final code in ['payment_credit_purchase_expired', 'payment_credit_purchase_failed',
    'payment_credit_purchase_terminal', 'payment_credit_purchase_pending',
    'payment_credit_legacy_attempt_unresolved', 'payment_credit_quote_expired']) {
    test('409 $code polls original receipt, no replacement ID', () async {
      var reads = 0;
      final posted = <String>[];
      final transport = MockClient((req) async {
        if (req.url.path.endsWith('/pending')) return http.Response(jsonEncode({'purchase': {
          'request_id': id, 'amount_cents': 1000, 'currency': 'usd', 'state': 'pending'}}), 200);
        if (req.method == 'POST') {
          posted.add((jsonDecode(req.body) as Map)['request_id'] as String);
          return http.Response(jsonEncode({'detail': code}), 409);
        }
        expect(req.url.path, endsWith('/purchases/$id'));
        reads++;
        return http.Response('{"state":"pending","net_credited_cents":0}', 200);
      });
      final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
      addTearDown(client.dispose); addTearDown(transport.close);
      await client.recoverPending();
      await expectLater(client.checkout(1000), throwsA(isA<CreditPurchaseException>().having((e) => e.reason, 'reason', code)));
      expect(reads, 2);
      expect(client.pending!.requestId, id);
      expect(client.pending!.canOpenCheckout(DateTime.now()), isFalse);
      await expectLater(client.checkout(1000), throwsA(isA<CreditPurchaseException>()));
      expect(posted, [id, id]);
    });
  }
  test('receipt uses verified net amount, not gross or requested credits', () async {
    var net = 500;
    final transport = MockClient((req) async => req.url.path.endsWith('/pending')
      ? http.Response(jsonEncode({'purchase': {'request_id': id, 'amount_cents': 1000, 'currency': 'usd', 'state': 'pending'}}), 200)
      : http.Response(jsonEncode({'state': 'credited', 'net_credited_cents': net}), 200));
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    expect(await client.recoverPending(), 'credited');
    expect(client.takeCreditedCents(), 500);
    expect(client.takeCreditedCents(), isNull);
    net = 0;
    // Replayed terminal discovery for an already acknowledged ID is silent.
    expect(await client.recoverPending(), isNull);
    expect(client.takeCreditedCents(), isNull);
    net = 1166;
    await expectLater(client.recoverPending(), throwsFormatException);
    expect(client.pending!.requestId, id);
  });

}
