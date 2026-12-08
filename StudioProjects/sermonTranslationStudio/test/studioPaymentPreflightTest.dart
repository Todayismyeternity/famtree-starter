import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import '../lib/services/studioPaymentPreflight.dart';

void main() {
  test('uses session token and only GET requests, discovers existing receipt', () async {
    final id = List.filled(48, 'a').join();
    final paths = <String>[];
    final client = MockClient((request) async {
      expect(request.method, 'GET');
      expect(request.url.host, 'api.integribyte.io');
      expect(request.headers['authorization'], 'Bearer existing-session');
      final path = request.url.path;
      paths.add(path);
      final credit = path.contains('credit_purchase');
      Object data = <String, dynamic>{};
      if (path.endsWith('/payments/donation/pending')) {
        return http.Response('{}', 409);
      }
      if (path.contains('/payments/') && path.endsWith('/status')) {
        data = {'payments_enabled': true, 'monthly_active': false, 'fulfillment_kind': credit ? 'balance_increment' : 'record_only'};
      } else if (path.endsWith('/donations/status')) {
        data = {'donations_enabled': true, 'monthly_active': false};
      } else if (path.endsWith('/credits/status')) {
        data = {'purchases_enabled': true};
      } else if (path.endsWith('/history')) {
        data = {'items': [{'request_id': id}]};
      } else if (path.endsWith('/receipts/$id')) {
        data = {'state': 'paid', 'amount_cents': 1000, 'currency': 'usd', 'frequency': 'one_time', 'paid_at': '2026-12-02', 'refunded_cents': 0,
          if (credit) 'fulfillment_state': 'credited', if (credit) 'net_credited_cents': 1000};
      }
      return http.Response(jsonEncode(data), 200);
    });
    final lines = await StudioPaymentPreflight(client: client, tokenProvider: () async => 'existing-session').run();
    expect(paths.where((p) => p.endsWith('/receipts/$id')).length, 2);
    expect(lines.last, startsWith('0 failures'));
    expect(lines, contains('PASS /payments/donation/pending: HTTP 409, expected unsupported operation (record_only)'));
    expect(paths.any((p) => p.endsWith('/payments/credit_purchase/subscriptions')), isFalse);
    expect(paths.any((p) => p.endsWith('/payments/donation/subscriptions')), isTrue);
    expect(lines, contains('  Net credited (USD cents): 1000'));
    expect(lines.join('\n'), isNot(contains(id)));
    expect(lines.join('\n'), isNot(contains('existing-session')));
    client.close();
  });
  test('missing session never makes an HTTP request', () async {
    final client = MockClient((_) async => throw StateError('unexpected request'));
    final lines = await StudioPaymentPreflight(client: client, tokenProvider: () async => null).run();
    expect(lines.join('\n'), contains('Studio session unavailable'));
    client.close();
  });
  test('unknown receipt envelope is skipped and credit receipt requires fulfillment fields', () {
    expect(StudioPaymentPreflight.receiptId({'unknown': {'request_id': List.filled(48, 'a').join()}}), isNull);
    final data = {'state': 'paid', 'amount_cents': 1000, 'currency': 'usd', 'frequency': 'one_time', 'paid_at': null, 'refunded_cents': 0};
    expect(StudioPaymentPreflight.validReceipt(data, balance: true), isFalse);
    expect(StudioPaymentPreflight.validReceipt(data, balance: false), isTrue);
  });

  test('409 remains a failure for balance pending and other operations', () async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/payments/donation/status')) {
        return http.Response(jsonEncode({'payments_enabled': true, 'monthly_active': false, 'fulfillment_kind': 'record_only'}), 200);
      }
      if (path.endsWith('/payments/credit_purchase/status')) {
        return http.Response(jsonEncode({'payments_enabled': true, 'monthly_active': false, 'fulfillment_kind': 'balance_increment'}), 200);
      }
      if (path.endsWith('/donations/status')) return http.Response('{"donations_enabled":true,"monthly_active":false}', 200);
      if (path.endsWith('/credits/status')) return http.Response('{"purchases_enabled":true}', 200);
      if (path.endsWith('/payments/donation/pending') || path.endsWith('/payments/credit_purchase/pending') || path.endsWith('/payments/donation/history')) {
        return http.Response('{}', 409);
      }
      return http.Response('{}', 200);
    });
    final lines = await StudioPaymentPreflight(client: client, tokenProvider: () async => 'session').run();
    expect(lines, contains('FAIL /payments/credit_purchase/pending: HTTP 409'));
    expect(lines, contains('FAIL /payments/donation/history: HTTP 409'));
    expect(lines.last, startsWith('2 failures'));
    client.close();
  });
  test('donation pending 409 is not accepted without verified status', () async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/payments/donation/status')) return http.Response('{}', 503);
      if (path.endsWith('/payments/donation/pending')) return http.Response('{}', 409);
      return http.Response('{}', 200);
    });
    final lines = await StudioPaymentPreflight(client: client, tokenProvider: () async => 'session').run();
    expect(lines, contains('FAIL /payments/donation/pending: HTTP 409'));
    client.close();
  });
}
