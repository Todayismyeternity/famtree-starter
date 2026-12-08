import 'dart:convert';
import 'package:http/http.dart' as http;
import 'studioAuthClient.dart';

/// Read-only development diagnostics. Does not create or change payment records.
class StudioPaymentPreflight {
  StudioPaymentPreflight({required this.tokenProvider, required this.client});
  final Future<String?> Function() tokenProvider;
  final http.Client client;
  static final _id = RegExp(r'^[0-9a-f]{48}$');

  Future<List<String>> run({bool Function()? isActive}) async {
    final lines = <String>['Studio payments preflight — authenticated workspace'];
    var failures = 0;
    var reviews = 0;
    final root = '${StudioAuthClient.apiBaseUrl}/api/v1/app-runtime/${Uri.encodeComponent(StudioAuthClient.installationKey)}';
    bool active() => isActive?.call() ?? true;
    Future<Object?> check(String path, {bool Function(Object?)? validate, String? label, bool allowUnsupportedPending = false}) async {
      if (!active()) return null;
      final route = label ?? path;
      try {
        final token = await tokenProvider();
        if (!active()) return null;
        if (token == null || token.isEmpty) {
          failures++;
          lines.add('FAIL $route: Studio session unavailable');
          return null;
        }
        final request = http.Request('GET', Uri.parse('$root$path'))
          ..followRedirects = false
          ..headers.addAll({'Authorization': 'Bearer $token', 'Accept': 'application/json'});
        final response = await client.send(request).then(http.Response.fromStream).timeout(const Duration(seconds: 12));
        if (!active()) return null;
        if (allowUnsupportedPending && response.statusCode == 409) {
          lines.add('PASS $route: HTTP 409, expected unsupported operation (record_only)');
          return null;
        }
        if (response.statusCode != 200) {
          failures++;
          lines.add('FAIL $route: HTTP ${response.statusCode}');
          return null;
        }
        final Object? data = jsonDecode(response.body);
        if (validate != null) {
          if (!validate(data)) {
            failures++;
            lines.add('FAIL $route: unexpected schema');
            return null;
          }
          lines.add('PASS $route: HTTP 200, expected schema');
        } else {
          reviews++;
          // Do not include raw response data, identifiers, payment URLs or tokens.
          final shape = data is Map ? 'object (${data.length} fields)' : data is List ? 'array (${data.length} items)' : data == null ? 'null' : 'scalar';
          lines.add('REVIEW $route: HTTP 200, $shape');
        }
        return data;
      } catch (_) {
        if (active()) { failures++; lines.add('FAIL $route: request or JSON error'); }
        return null;
      }
    }
    await check('/payments');
    for (final key in ['donation', 'credit_purchase']) {
      if (!active()) break;
      final donation = key == 'donation';
      final kind = donation ? 'record_only' : 'balance_increment';
      final base = '/payments/$key';
      final flag = donation ? 'donations_enabled' : 'purchases_enabled';
      final generic = await check('$base/status', validate: (v) => v is Map && v['payments_enabled'] is bool && v['monthly_active'] is bool && v['fulfillment_kind'] == kind);
      final legacy = await check(donation ? '/donations/status' : '/credits/status', validate: (v) => v is Map && v[flag] is bool && (!donation || v['monthly_active'] is bool));
      if (generic is Map && legacy is Map) {
        if (generic['payments_enabled'] != legacy[flag] || (donation && generic['monthly_active'] != legacy['monthly_active'])) {
          failures++; lines.add('FAIL $key: generic and legacy status differ');
        } else if (generic['payments_enabled'] != true) {
          reviews++; lines.add('REVIEW $key: payment configuration disabled');
        } else { lines.add('PASS $key: generic and legacy status agree'); }
      }
      // Studio supports pending recovery only for balance_increment payments.
      // Accept 409 only for donation with a verified record_only status schema.
      final pending = await check('$base/pending',
        allowUnsupportedPending: donation && generic is Map && generic['fulfillment_kind'] == 'record_only');
      final history = await check('$base/history');
      if (donation) {
        await check('$base/subscriptions');
      } else {
        lines.add('N/A $base/subscriptions: one-time credit purchases');
      }
      final id = receiptId(pending) ?? receiptId(history);
      if (id == null) {
        reviews++; lines.add('SKIP $base/receipts: no discoverable existing request');
      } else {
        final receipt = await check('$base/receipts/$id', label: '$base/receipts/{request_id}', validate: (v) => validReceipt(v, balance: !donation));
        if (receipt is Map) {
          lines.add('  Payment state: ${receipt['state']}');
          if (!donation) {
            lines.add('  Balance fulfillment credited: ${receipt['fulfillment_state'] == 'credited'}');
            lines.add('  Purchase amount (USD cents): ${receipt['amount_cents']}');
            lines.add('  Net credited (USD cents): ${receipt['net_credited_cents']}');
          }
        }
      }
    }
    await check('/credits/purchases/pending');
    lines.add(active() ? '$failures failures; $reviews review/skip items. Read-only, not release approval.' : 'Stopped: workspace closed.');
    return lines;
  }

  static bool validReceipt(Object? value, {required bool balance}) {
    if (value is! Map) return false;
    final amount = value['amount_cents'];
    final refunded = value['refunded_cents'];
    return const {'pending', 'paid', 'expired', 'refunded', 'disputed'}.contains(value['state']) &&
      amount is int && amount > 0 && value['currency'] == 'usd' &&
      (balance ? value['frequency'] == 'one_time' : const {'one_time', 'monthly'}.contains(value['frequency'])) &&
      value.containsKey('paid_at') && refunded is int && refunded >= 0 && refunded <= amount &&
      (!balance || (value['fulfillment_state'] is String && value['net_credited_cents'] is int && (value['net_credited_cents'] as int) >= 0));
  }

  /// Only inspect explicit request_id fields in recognized response envelopes.
  static String? receiptId(Object? data, [int depth = 0]) {
    if (depth > 3) return null;
    if (data is Map) {
      final id = data['request_id'];
      if (id is String && _id.hasMatch(id)) return id;
      for (final key in ['pending', 'purchase', 'items', 'receipts', 'history', 'payments', 'purchases']) {
        final found = receiptId(data[key], depth + 1);
        if (found != null) return found;
      }
    } else if (data is List) {
      for (final item in data.take(25)) {
        final found = receiptId(item, depth + 1);
        if (found != null) return found;
      }
    }
    return null;
  }
}
