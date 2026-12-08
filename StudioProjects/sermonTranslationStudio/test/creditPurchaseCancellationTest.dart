import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import '../lib/services/donationReceipt.dart';
import '../lib/services/studioCreditPurchaseClient.dart';
import 'creditCheckoutQuoteTest.dart' show quote;

final id = List.filled(48, 'a').join();
http.Response reply(Map<String, dynamic> body) => http.Response(jsonEncode(body), 200);
Map<String, dynamic> pendingRow() => {'request_id': id, 'amount_cents': 1000, 'currency': 'usd', 'state': 'pending',
  'checkout_url': 'https://checkout.stripe.com/c/pay/test', 'checkout_quote': quote(id)};
Map<String, dynamic> recovery(String state, String recoveryState, [int net = 0]) => {
  'state': state, 'recovery_state': recoveryState, 'net_credited_cents': net,
};

void main() {
  test('cancel uses the same scoped ID, bearer and no body; fresh checkout gets new ID', () async {
    var state = 'pending';
    final persisted = <String, String>{};
    final store = DonationReceiptStore('cancel-test', read: (key) => persisted[key],
      write: (key, value) { persisted[key] = value; return true; });
    String? newId;
    var cancelCalls = 0;
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/pending')) return reply({'purchase': state == 'pending' ? pendingRow() : null});
      if (req.url.path.endsWith('/cancel')) {
        cancelCalls++;
        expect(req.method, 'POST');
        expect(req.url.path, endsWith('/credits/purchases/$id/cancel'));
        expect(req.headers['authorization'], 'Bearer speaker-token');
        expect(req.body, isEmpty);
        state = 'expired';
        return reply(recovery(state, 'resolved'));
      }
      if (req.url.path.endsWith('/checkout')) {
        newId = (jsonDecode(req.body) as Map)['request_id'] as String;
        return reply({'checkout_url': 'https://checkout.stripe.com/c/pay/new', 'checkout_quote': quote(newId!)});
      }
      return reply({'state': state, 'net_credited_cents': 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'speaker-token', client: transport, store: store);
    addTearDown(client.dispose); addTearDown(transport.close);
    await client.recoverPending();
    expect(client.pending!.checkoutQuote!.totalCents, 1166);
    final result = await client.cancelPending();
    expect(result.state, 'expired');
    expect(result.recoveryState, 'resolved');
    expect(result.terminal, isTrue);
    expect(client.pending, isNull);
    expect(store.load(), '');
    expect(client.takeCreditedCents(), isNull);
    expect(client.recoveryVerified, isFalse);
    await client.checkout(1000);
    expect(newId, isNot(id));
    expect(cancelCalls, 1);
  });

  for (final status in ['reservation_waiting', 'provider_payment_unresolved', 'legacy_checkout_open', 'checkout_open', 'resolved']) {
    test('HTTP 200 pending/$status never clears original purchase', () async {
      final storage = <String, String>{};
      final store = DonationReceiptStore('pending-$status', read: (key) => storage[key],
        write: (key, value) { storage[key] = value; return true; });
      final transport = MockClient((req) async {
        if (req.url.path.endsWith('/pending')) return reply({'purchase': pendingRow()});
        if (req.url.path.endsWith('/cancel')) return reply(recovery('pending', status));
        return reply({'state': 'pending', 'net_credited_cents': 0});
      });
      final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport, store: store);
      addTearDown(client.dispose); addTearDown(transport.close);
      await client.recoverPending();
      final result = await client.cancelPending();
      expect(result.terminal, isFalse);
      expect(client.pending!.requestId, id);
      expect(client.pending!.checkoutUrl, isNull);
      expect(jsonDecode(store.load()!)['request_id'], id);
      expect(client.recoveryRetryDelay('cancel'), greaterThan(Duration.zero));
    });
  }

  for (final net in [0, 1000]) {
    test('already-paid cancellation returns verified net $net, never a cancellation', () async {
      final transport = MockClient((req) async {
        if (req.url.path.endsWith('/pending')) return reply({'purchase': pendingRow()});
        if (req.url.path.endsWith('/cancel')) return reply(recovery('credited', 'resolved', net));
        return reply({'state': 'pending', 'net_credited_cents': 0});
      });
      final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
      addTearDown(client.dispose); addTearDown(transport.close);
      await client.recoverPending();
      expect((await client.cancelPending()).state, 'credited');
      expect(client.pending, isNull);
      expect(client.takeCreditedCents(), net == 0 ? null : net);
      expect(client.takeCreditedCents(), isNull);
    });
  }

  for (final status in [401, 403, 404, 429, 503]) {
    test('HTTP $status retains identity and never authorizes checkout', () async {
      final transport = MockClient((req) async {
        if (req.url.path.endsWith('/pending')) return reply({'purchase': pendingRow()});
        if (req.url.path.endsWith('/cancel')) return http.Response('{}', status);
        return reply({'state': 'pending', 'net_credited_cents': 0});
      });
      final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
      addTearDown(client.dispose); addTearDown(transport.close);
      await client.recoverPending();
      await expectLater(client.cancelPending(), throwsA(isA<CreditPurchaseException>()));
      expect(client.pending!.requestId, id);
      expect(client.pending!.checkoutQuote, isNull);
      expect(client.recoveryVerified, isFalse);
    });
  }

  for (final malformed in [
    {'state': 'expired', 'net_credited_cents': 0},
    recovery('expired', 'provider_payment_unresolved'),
    recovery('credited', 'resolved', 1166),
    recovery('failed', 'resolved', 100),
    recovery('pending', 'unknown'),
  ]) {
    test('malformed cancellation response $malformed preserves pending', () async {
      final transport = MockClient((req) async {
        if (req.url.path.endsWith('/pending')) return reply({'purchase': pendingRow()});
        if (req.url.path.endsWith('/cancel')) return reply(malformed);
        return reply({'state': 'pending', 'net_credited_cents': 0});
      });
      final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
      addTearDown(client.dispose); addTearDown(transport.close);
      await client.recoverPending();
      await expectLater(client.cancelPending(), throwsA(isA<FormatException>()));
      expect(client.pending!.requestId, id);
      expect(client.pending!.checkoutUrl, isNull);
    });
  }

  test('concurrent cancellation/reconciliation and checkout are blocked', () async {
    final gate = Completer<http.Response>();
    var posts = 0;
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/pending')) return reply({'purchase': pendingRow()});
      if (req.method == 'POST') { posts++; return gate.future; }
      return reply({'state': 'pending', 'net_credited_cents': 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await client.recoverPending();
    final cancelling = client.cancelPending();
    expect(client.busy, isTrue);
    await expectLater(client.cancelPending(), throwsStateError);
    await expectLater(client.reconcilePending(), throwsStateError);
    await expectLater(client.checkout(1000), throwsStateError);
    await expectLater(client.recoverPending(), throwsStateError);
    gate.complete(reply(recovery('expired', 'resolved')));
    expect((await cancelling).terminal, isTrue);
    expect(posts, 1);
  });

  test('429 Retry-After blocks both recovery operations and checkout until due', () async {
    var now = DateTime.utc(2026, 12, 6, 12);
    var posts = 0;
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/pending')) return reply({'purchase': pendingRow()});
      if (req.method == 'POST') {
        posts++;
        if (posts == 1) return http.Response('{}', 429, headers: {'retry-after': '30'});
        expect(req.url.path, endsWith('/reconcile'));
        expect(req.body, isEmpty);
        return reply(recovery('failed', 'resolved'));
      }
      return reply({'state': 'pending', 'net_credited_cents': 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport, retryClock: () => now);
    addTearDown(client.dispose); addTearDown(transport.close);
    await client.recoverPending();
    await expectLater(client.cancelPending(), throwsA(isA<CreditPurchaseException>()));
    expect(client.recoveryRetryDelay('reconcile'), const Duration(seconds: 30));
    await expectLater(client.reconcilePending(), throwsA(isA<CreditPurchaseException>()));
    await expectLater(client.checkout(1000), throwsA(isA<CreditPurchaseException>()));
    expect(posts, 1);
    now = now.add(const Duration(seconds: 30));
    expect((await client.reconcilePending()).state, 'failed');
    expect(posts, 2);
    expect(client.pending, isNull);
  });

  test('Retry-After HTTP date and missing header are handled', () {
    final now = DateTime.utc(2026, 12, 6, 12);
    expect(StudioCreditPurchaseClient.retryAfter('Sun, 06 Dec 2026 12:01:00 GMT', now), const Duration(minutes: 1));
    expect(StudioCreditPurchaseClient.retryAfter(null, now), const Duration(minutes: 1));
    expect(StudioCreditPurchaseClient.retryAfter('Sun, 06 Dec 2026 11:59:00 GMT', now), Duration.zero);
  });
}
