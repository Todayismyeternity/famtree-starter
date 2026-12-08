import 'dart:convert';

import 'recordingPreferenceStoreStub.dart'
    if (dart.library.html) 'recordingPreferenceStoreWeb.dart' as browser;
import 'studioAuthClient.dart';

/// Only a local namespace. Studio independently authorizes every receipt read.
String? donationStorageScope(String? token) {
  try {
    final parts = token!.split('.');
    if (parts.length != 3) return null;
    final claims = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
    if (claims is! Map || claims['sub'] is! String || claims['oid'] is! String ||
        (claims['sub'] as String).isEmpty || (claims['oid'] as String).isEmpty) return null;
    return 'sermo.donations.v1.${base64Url.encode(utf8.encode(jsonEncode([
      StudioAuthClient.apiBaseUrl, StudioAuthClient.installationKey, claims['oid'], claims['sub'],
    ])))}';
  } catch (_) { return null; }
}

class DonationReceiptStore {
  const DonationReceiptStore(this.scope, {this.read = browser.readPreference, this.write = browser.writePreference});
  final String scope;
  final String? Function(String) read;
  final bool Function(String, String) write;
  String? load() => read('$scope.pending');
  bool save(String data) => write('$scope.pending', data);
  bool acknowledged(String id) => read('$scope.ack.$id') == '1';
  bool acknowledge(String id) => write('$scope.ack.$id', '1');
}

enum DonationReceiptState { pending, paid, expired, refunded, disputed }

class DonationReceipt {
  const DonationReceipt({required this.state, required this.cents, required this.monthly,
    required this.refundedCents, this.paidAt});
  final DonationReceiptState state;
  final int cents;
  final bool monthly;
  final int refundedCents;
  final DateTime? paidAt;
  bool get resolved => state != DonationReceiptState.pending;
  String get amount => '\$${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')} USD';
  String get frequency => monthly ? 'Monthly donation' : 'One-time donation';

  factory DonationReceipt.fromJson(Map<String, dynamic> data) {
    final state = switch (data['state']) {
      'pending' => DonationReceiptState.pending,
      'paid' => DonationReceiptState.paid,
      'expired' => DonationReceiptState.expired,
      'refunded' => DonationReceiptState.refunded,
      'disputed' => DonationReceiptState.disputed,
      _ => throw const FormatException('Unknown donation receipt state'),
    };
    final cents = data['amount_cents'];
    final refunded = data['refunded_cents'];
    final frequency = data['frequency'];
    final paidAt = data['paid_at'];
    final date = paidAt is String ? DateTime.tryParse(paidAt) : null;
    if (cents is! int || cents < 100 || cents > 100000 || data['currency'] != 'usd' ||
        (frequency != 'monthly' && frequency != 'one_time') || refunded is! int || refunded < 0 ||
        refunded > cents || (state == DonationReceiptState.paid && date == null)) {
      throw const FormatException('Invalid donation receipt');
    }
    return DonationReceipt(state: state, cents: cents, monthly: frequency == 'monthly',
      refundedCents: refunded, paidAt: date);
  }
}
