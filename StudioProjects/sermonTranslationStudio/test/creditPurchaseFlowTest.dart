import 'dart:convert';
import 'creditCheckoutQuoteTest.dart' show quote;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import '../lib/services/studioCreditPurchaseClient.dart';
import '../lib/services/donationReceipt.dart';

void main() {
  final id = List.filled(48, 'a').join();
  final other = List.filled(48, 'b').join();
  http.Response response(Map<String, dynamic> data) => http.Response(jsonEncode(data), 200);
  Map<String, dynamic> row(String requestId) => {'request_id': requestId, 'amount_cents': 1000, 'currency': 'usd', 'state': 'pending'};

  test('new session recovers server pending ID and resumes original checkout', () async {
    var state = 'pending';
    var posts = 0;
    final transport = MockClient((request) async {
      expect(request.headers['authorization'], 'Bearer speaker-token');
      if (request.url.path.endsWith('/purchases/pending')) return response({'purchase': state == 'pending' ? row(id) : null});
      if (request.method == 'POST') {
        posts++;
        expect(jsonDecode(request.body), {'request_id': id, 'amount_cents': 1000, 'currency': 'usd'});
        return response({'checkout_url': 'https://checkout.stripe.com/c/pay/test', 'checkout_quote': quote((jsonDecode(request.body) as Map)['request_id'] as String)});
      }
      expect(request.url.path, endsWith('/purchases/$id'));
      return response({'state': state, 'net_credited_cents': state == 'credited' ? 1000 : 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'speaker-token', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    expect(await client.recoverPending(), 'pending');
    expect(client.pending!.requestId, id);
    expect(posts, 0);
    await expectLater(client.checkout(2500), throwsStateError);
    await client.checkout(1000);
    expect(posts, 1);
    state = 'credited';
    expect(await client.recoverPending(), 'credited');
    expect(client.lastCreditedCents, 1000);
    expect(client.pending, isNull);
    expect(client.takeCreditedCents(), 1000);
    expect(client.takeCreditedCents(), isNull);
    expect(await client.recoverPending(), isNull);
  });

  test('ambiguous checkout retains ID across a reload and retries same payload', () async {
    final storage = <String, String>{};
    final store = DonationReceiptStore('credit-test', read: (key) => storage[key], write: (key, value) { storage[key] = value; return true; });
    final posts = <Map<String, dynamic>>[];
    var credited = false;
    final transport = MockClient((request) async {
      if (request.url.path.endsWith('/purchases/pending')) return response({'purchase': null});
      if (request.method == 'POST') {
        posts.add(Map<String, dynamic>.from(jsonDecode(request.body) as Map));
        if (posts.length == 1) return http.Response('{}', 503);
        return response({'checkout_url': 'https://checkout.stripe.com/c/pay/test', 'checkout_quote': quote((jsonDecode(request.body) as Map)['request_id'] as String)});
      }
      return credited ? response({'state': 'credited', 'net_credited_cents': 1000}) : http.Response('{}', 404);
    });
    addTearDown(transport.close);
    StudioCreditPurchaseClient make() => StudioCreditPurchaseClient(tokenProvider: () async => 'speaker-token', client: transport, store: store);
    final first = make();
    await expectLater(first.checkout(1000), throwsA(isA<CreditPurchaseException>()));
    final original = first.pending!.requestId;
    expect(original, matches(RegExp(r'^[a-f0-9]{48}$')));
    first.dispose();
    final next = make(); addTearDown(next.dispose);
    expect(await next.recoverPending(), 'pending');
    expect(next.pending!.requestId, original);
    await next.checkout(1000);
    expect(posts.first, posts.last);
    next.dispose();
    credited = true;
    final restored = make(); addTearDown(restored.dispose);
    expect(await restored.recoverPending(), 'credited');
    expect(restored.pending, isNull);
    expect(storage.values, contains(''));
    expect(posts, hasLength(2));
  });

  test('503 or unexpected discovery never starts a new checkout', () async {
    var status = 503;
    final transport = MockClient((request) async {
      expect(request.method, 'GET');
      return http.Response('{}', status);
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'speaker-token', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await expectLater(client.checkout(1000), throwsA(isA<CreditPurchaseException>()));
    expect(client.pending, isNull);
    status = 200;
    await expectLater(client.checkout(1000), throwsFormatException);
    expect(client.recoveryVerified, isFalse);
  });

  test('receipt 503 retains recovered pending request', () async {
    final transport = MockClient((request) async => request.url.path.endsWith('/pending')
        ? response({'purchase': row(other)}) : http.Response('{}', 503));
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'speaker-token', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await expectLater(client.recoverPending(), throwsA(isA<CreditPurchaseException>()));
    expect(client.pending!.requestId, other);
    expect(client.recoveryVerified, isFalse);
    expect(client.lastCreditedCents, isNull);
  });

  test('invalid status and unsafe checkout URL fail without clearing pending', () async {
    final transport = MockClient((request) async {
      if (request.url.path.endsWith('/status')) return response({'purchases_enabled': 'true'});
      if (request.url.path.endsWith('/pending')) return response({'purchase': null});
      return response({'checkout_url': 'https://checkout.stripe.com.evil.test/'});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'speaker-token', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await expectLater(client.enabled(), throwsFormatException);
    await expectLater(client.checkout(99), throwsFormatException);
    await expectLater(client.checkout(1000), throwsFormatException);
    expect(client.pending, isNotNull);
    expect(client.pending!.checkoutUrl, isNull);
  });
}
