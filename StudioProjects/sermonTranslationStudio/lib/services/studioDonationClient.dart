import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'studioAuthClient.dart';
import 'donationReceipt.dart';

class DonationStatus {
  const DonationStatus({required this.enabled, required this.monthlyActive});
  final bool enabled;
  final bool monthlyActive;
  bool get shouldPrompt => enabled && !monthlyActive;

  factory DonationStatus.fromJson(Map<String, dynamic> data) {
    if (data['donations_enabled'] is! bool || data['monthly_active'] is! bool) {
      throw const FormatException('Invalid donation status');
    }
    return DonationStatus(enabled: data['donations_enabled'] as bool,
      monthlyActive: data['monthly_active'] as bool);
  }
}

class DonationRequestException implements Exception {
  const DonationRequestException(this.statusCode);
  final int statusCode;
}

/// A checkout attempt is scoped to the authenticated workspace, not a page.
/// This is request metadata only; it never represents a successful payment.
class PendingDonation {
  PendingDonation({required this.cents, required this.monthly, required this.requestId});
  final int cents;
  final bool monthly;
  final String requestId;
  Uri? hostedUrl;
  bool opened = false;
  Map<String, dynamic> toJson() => {'amount_cents': cents, 'monthly': monthly,
    'request_id': requestId, 'opened': opened};
}

/// Confirmed Studio app-runtime contract. No Stripe secrets or payment state in Sermo.
class StudioDonationClient extends ChangeNotifier {
  StudioDonationClient({required Future<String?> Function() tokenProvider,
    http.Client? client, this.receiptStore, this.requireReceiptStorage = false})
      : _tokenProvider = tokenProvider, _client = client ?? http.Client(), _ownsClient = client == null { _restore(); }

  final Future<String?> Function() _tokenProvider;
  final http.Client _client;
  final bool _ownsClient;
  final DonationReceiptStore? receiptStore;
  final bool requireReceiptStorage;
  PendingDonation? pending;
  DonationReceipt? receipt;
  DonationStatus? currentStatus;
  bool receiptBusy = false;
  String? receiptNotice;
  Timer? _receiptTimer;
  int _retryIndex = 0;
  static const _retrySeconds = [2, 4, 8, 16, 30, 60];
  bool get awaitingConfirmation => pending?.opened == true || receipt?.state == DonationReceiptState.pending;
  bool get hasUnresolvedGift => pending != null;

  void _restore() {
    try {
      final raw = receiptStore?.load();
      if (raw == null) return;
      final row = jsonDecode(raw);
      if (row is! Map) return;
      final id = row['request_id'];
      final cents = row['amount_cents'];
      if (id is! String || !RegExp(r'^[a-f0-9]{48}$').hasMatch(id) || cents is! int ||
          cents < 100 || cents > 100000 || row['monthly'] is! bool ||
          receiptStore!.acknowledged(id)) return;
      pending = PendingDonation(cents: cents, monthly: row['monthly'] as bool, requestId: id)
        ..opened = row['opened'] == true;
    } catch (_) { receiptNotice = 'Saved checkout information could not be read.'; }
  }

  bool _persist(PendingDonation attempt) {
    final store = receiptStore;
    if (store == null) return !requireReceiptStorage;
    try {
      final existing = store.load();
      if (existing != null) {
        final row = jsonDecode(existing);
        final id = row is Map ? row['request_id'] : null;
        if (id is String && id != attempt.requestId && !store.acknowledged(id)) return false;
      }
      if (store.acknowledged(attempt.requestId)) return false;
      return store.save(jsonEncode(attempt.toJson()));
    } catch (_) { return false; }
  }

  /// Persist before handing the customer to Stripe. No payment status is stored.
  bool markCheckoutOpened() {
    final attempt = pending;
    if (attempt == null || receipt?.resolved == true) return false;
    final alreadyOpened = attempt.opened;
    attempt.opened = true;
    if (!_persist(attempt)) {
      attempt.opened = alreadyOpened;
      receiptNotice = 'Browser storage is unavailable. Allow site storage before opening checkout.';
      _changed();
      return false;
    }
    receiptNotice = 'Payment confirmation pending. Studio will verify your gift.';
    _receiptTimer?.cancel();
    _retryIndex = 0;
    _receiptTimer = Timer(const Duration(seconds: 2), () => unawaited(refreshReceipt(restartBackoff: false)));
    _changed();
    return true;
  }

  Future<DonationReceipt> readReceipt(String id) async {
    if (!RegExp(r'^[a-f0-9]{48}$').hasMatch(id)) throw const FormatException('Invalid receipt request');
    return DonationReceipt.fromJson(await _request('GET', 'receipts/$id'));
  }

  /// Initial load, focus and explicit refresh reset the bounded retry window.
  Future<void> refreshReceipt({bool restartBackoff = true}) async {
    if (_disposed || receiptBusy || checkoutBusy || pending == null) return;
    if (restartBackoff) { _receiptTimer?.cancel(); _retryIndex = 0; }
    final attempt = pending!;
    if (receiptStore?.acknowledged(attempt.requestId) == true) {
      _forgetAcknowledged();
      return;
    }
    receiptBusy = true;
    _changed();
    try {
      final next = await readReceipt(attempt.requestId);
      if (_disposed || !identical(pending, attempt)) return;
      if (next.cents != attempt.cents || next.monthly != attempt.monthly) {
        throw const FormatException('Receipt does not match checkout');
      }
      if (receiptStore?.acknowledged(attempt.requestId) == true) { _forgetAcknowledged(); return; }
      receipt = next;
      receiptNotice = next.resolved ? null : 'Payment confirmation pending. Studio has not confirmed payment yet.';
      if (next.resolved) {
        _receiptTimer?.cancel();
        if (next.monthly) { try { await status(); } catch (_) {} }
      }
    } on DonationRequestException catch (error) {
      if (!_disposed && identical(pending, attempt)) {
        receiptNotice = error.statusCode == 404
          ? 'Studio has not found this request in the current account and payment mode. Confirmation is still unavailable.'
          : 'Payment confirmation is temporarily unavailable (HTTP ${error.statusCode}). No payment failure is implied.';
      }
    } catch (_) {
      if (!_disposed && identical(pending, attempt)) receiptNotice = 'Payment confirmation is temporarily unavailable. Refresh to retry.';
    } finally {
      receiptBusy = false;
      if (!_disposed && identical(pending, attempt)) {
        if (receipt?.resolved != true && (attempt.opened || receipt != null) && _retryIndex < _retrySeconds.length) {
          _receiptTimer?.cancel();
          _receiptTimer = Timer(Duration(seconds: _retrySeconds[_retryIndex++]), () => unawaited(refreshReceipt(restartBackoff: false)));
        }
        _changed();
      }
    }
  }

  void _forgetAcknowledged() {
    _receiptTimer?.cancel();
    pending = null; receipt = null; receiptNotice = null;
    _changed();
  }

  bool acknowledgeReceipt() {
    final attempt = pending;
    if (attempt == null || receipt?.resolved != true || receiptBusy) return false;
    final store = receiptStore;
    if (store != null) {
      try {
        if (!store.acknowledge(attempt.requestId)) throw StateError('Storage unavailable');
      } catch (_) {
        receiptNotice = 'Could not save acknowledgement. Allow browser storage and retry.';
        _changed(); return false;
      }
      // The acknowledgement tombstone is retained; remove financial metadata
      // only if the slot still belongs to this attempt.
      try {
        final row = jsonDecode(store.load() ?? '{}');
        if (row is Map && row['request_id'] == attempt.requestId) store.save('{}');
      } catch (_) { /* The persisted acknowledgement still prevents replay. */ }
    }
    _forgetAcknowledged();
    return true;
  }
  bool checkoutBusy = false;
  bool _disposed = false;
  void _changed() { if (!_disposed) notifyListeners(); }
  Future<DonationStatus>? _statusRequest;

  Future<DonationStatus> status() async {
    final existing = _statusRequest;
    if (existing != null) return existing;
    final request = _request('GET', 'status').then(DonationStatus.fromJson);
    _statusRequest = request;
    try {
      final result = await request;
      if (kDebugMode) debugPrint('[sermo-donations] status HTTP success: enabled=${result.enabled}, monthly_active=${result.monthlyActive}');
      if (!_disposed) { currentStatus = result; _changed(); }
      return result;
    } catch (error) {
      if (!_disposed) { currentStatus = null; _changed(); }
      if (kDebugMode) debugPrint('[sermo-donations] status failed: ${error is DonationRequestException ? 'HTTP ${error.statusCode}' : error.runtimeType}');
      rethrow;
    } finally { if (identical(_statusRequest, request)) _statusRequest = null; }
  }

  Future<Uri> prepareCheckout({required int cents, required bool monthly}) async {
    if (_disposed || checkoutBusy || receiptBusy || pending?.opened == true || receipt?.resolved == true) throw StateError('Resolve the pending checkout first');
    if (cents < 100 || cents > 100000) throw const FormatException('Invalid donation amount');
    if (pending == null) _restore();
    final attempt = pending ??= PendingDonation(cents: cents, monthly: monthly, requestId: requestId());
    if (attempt.opened) { _changed(); throw StateError('A saved checkout is awaiting confirmation'); }
    if (attempt.cents != cents || attempt.monthly != monthly) throw StateError('Resolve the pending checkout first');
    if (!_persist(attempt)) {
      receiptNotice = 'Could not save checkout. Allow browser storage and close other donation tabs before retrying.';
      _changed();
      throw StateError('Receipt storage unavailable');
    }
    checkoutBusy = true;
    _changed();
    try {
      final url = await checkout(cents: attempt.cents, monthly: attempt.monthly, requestId: attempt.requestId);
      if (_disposed) throw StateError('Workspace closed');
      attempt.hostedUrl = url;
      return url;
    } finally { checkoutBusy = false; _changed(); }
  }



  static int? parseCents(String input) {
    final value = input.trim();
    if (!RegExp(r'^[0-9]{1,4}(\.[0-9]{1,2})?$').hasMatch(value)) return null;
    final parts = value.split('.');
    final cents = int.parse(parts[0]) * 100 + (parts.length == 2 ? int.parse(parts[1].padRight(2, '0')) : 0);
    return cents >= 100 && cents <= 100000 ? cents : null;
  }

  static String requestId() {
    final random = Random.secure();
    return List.generate(24, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  Future<Uri> checkout({required int cents, required bool monthly, required String requestId}) async {
    if (cents < 100 || cents > 100000 || !RegExp(r'^[a-f0-9]{48}$').hasMatch(requestId)) {
      throw const FormatException('Invalid donation request');
    }
    final result = await _request('POST', 'checkout', {
      'amount_cents': cents, 'currency': 'usd', 'frequency': monthly ? 'monthly' : 'one_time', 'request_id': requestId,
    });
    return _stripeUrl(result['checkout_url'], 'checkout.stripe.com');
  }

  Future<Uri> portal() async => _stripeUrl((await _request('POST', 'portal', <String, dynamic>{}))['portal_url'], 'billing.stripe.com');

  static Uri _stripeUrl(Object? raw, String host) {
    final uri = raw is String ? Uri.tryParse(raw) : null;
    if (uri == null || uri.scheme != 'https' || uri.host != host || uri.userInfo.isNotEmpty || uri.port != 443) {
      throw const FormatException('Invalid payment destination');
    }
    return uri;
  }

  Future<Map<String, dynamic>> _request(String method, String endpoint, [Map<String, dynamic>? body]) async {
    if (_disposed) throw StateError('Workspace closed');
    final token = await _tokenProvider();
    if (_disposed) throw StateError('Workspace closed');
    if (receiptStore != null && requireReceiptStorage && donationStorageScope(token) != receiptStore!.scope) throw StateError('Studio account changed');
    if (token == null || token.isEmpty) throw StateError('Studio session required');
    final uri = Uri.parse('${StudioAuthClient.apiBaseUrl}/api/v1/app-runtime/'
      '${Uri.encodeComponent(StudioAuthClient.installationKey)}/donations/$endpoint');
    final headers = {'Accept': 'application/json', 'Authorization': 'Bearer $token',
      if (body != null) 'Content-Type': 'application/json'};
    final response = await (method == 'GET' ? _client.get(uri, headers: headers)
      : _client.post(uri, headers: headers, body: jsonEncode(body))).timeout(const Duration(seconds: 15));
    if (kDebugMode && endpoint != 'status') debugPrint('[sermo-donations] $method /donations/${endpoint.startsWith('receipts/') ? 'receipts/[request]' : endpoint} HTTP ${response.statusCode}');
    if (response.statusCode < 200 || response.statusCode >= 300) throw DonationRequestException(response.statusCode);
    final data = jsonDecode(utf8.decode(response.bodyBytes));
    if (data is! Map<String, dynamic>) throw const FormatException('Invalid donation response');
    return data;
  }

  @override
  void dispose() { _disposed = true; _receiptTimer?.cancel(); pending = null; if (_ownsClient) _client.close(); super.dispose(); }
}
