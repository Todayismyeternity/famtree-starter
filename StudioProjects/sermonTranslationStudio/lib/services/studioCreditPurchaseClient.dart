import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart';
import 'studioAuthClient.dart';
import 'studioDonationClient.dart';
import 'donationReceipt.dart';
import 'creditCheckoutQuote.dart';

class CreditPurchaseException implements Exception {
  const CreditPurchaseException(this.statusCode, {this.reason});
  final int statusCode;
  final String? reason;
  static const knownReasons = {'payment_credit_purchase_expired', 'payment_credit_purchase_failed',
    'payment_credit_purchase_terminal', 'payment_credit_purchase_pending',
    'payment_credit_legacy_attempt_unresolved', 'payment_credit_quote_expired'};
}

class CreditPurchaseRecoveryResult {
  const CreditPurchaseRecoveryResult(this.state, this.recoveryState);
  final String state;
  final String recoveryState;
  bool get terminal => state == 'expired' || state == 'failed' || state == 'credited';
}

class CreditPurchaseAttempt {
  CreditPurchaseAttempt(this.cents, {String? requestId}) : requestId = requestId ?? StudioDonationClient.requestId();
  final int cents;
  final String requestId;
  Uri? checkoutUrl;
  CreditCheckoutQuote? checkoutQuote;
  bool canOpenCheckout(DateTime now) => checkoutUrl != null && checkoutQuote?.isCurrent(now) == true;
  void clearQuote() { checkoutUrl = null; checkoutQuote = null; }
  bool serverKnown = false;
  Map<String, dynamic> toJson() => {'request_id': requestId, 'amount_cents': cents, 'server_known': serverKnown};
}

/// Studio owns all fulfillment. Local storage remembers only checkout identity.
class StudioCreditPurchaseClient {
  StudioCreditPurchaseClient({required Future<String?> Function() tokenProvider, http.Client? client, this.store, DateTime Function()? retryClock})
      : _tokenProvider = tokenProvider, _http = client ?? http.Client(), _ownsClient = client == null, _retryClock = retryClock ?? DateTime.now { _restore(); }
  final Future<String?> Function() _tokenProvider;
  final http.Client _http;
  final bool _ownsClient;
  final DonationReceiptStore? store;
  final DateTime Function() _retryClock;
  CreditPurchaseAttempt? pending;
  bool busy = false;
  bool _closed = false;
  bool recoveryVerified = false;
  String? lastState;
  int? lastCreditedCents;
  Future<String?>? _recovery;
  String? _creditedRequestId;
  final Set<String> _acknowledgedCredits = {};
  final Map<String, DateTime> _retryAt = {};
  final Map<String, int> _retryCount = {};
  DateTime? _postRetryAt;

  Duration recoveryRetryDelay(String operation) {
    final now = _retryClock();
    final local = _retryAt[operation];
    final shared = _postRetryAt;
    final deadline = local == null ? shared : shared == null || local.isAfter(shared) ? local : shared;
    return deadline != null && deadline.isAfter(now) ? deadline.difference(now) : Duration.zero;
  }

  Duration get checkoutRetryDelay => recoveryRetryDelay('checkout');

  // Retry-After can be delta seconds or an HTTP-date. If unavailable (e.g.
  // not exposed by CORS), conservatively wait for the full rate-limit window.
  static Duration retryAfter(String? value, DateTime now) {
    final seconds = int.tryParse(value ?? '');
    if (seconds != null && seconds >= 0) return Duration(seconds: seconds);
    final match = RegExp(r'^\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$').firstMatch(value ?? '');
    if (match != null) {
      final month = const ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'].indexOf(match[2]!);
      if (month >= 0) {
        final date = DateTime.utc(int.parse(match[3]!), month + 1, int.parse(match[1]!),
          int.parse(match[4]!), int.parse(match[5]!), int.parse(match[6]!));
        final delay = date.difference(now.toUtc());
        return delay.isNegative ? Duration.zero : delay;
      }
    }
    return const Duration(seconds: 60);
  }

  void _backoff(String operation) {
    final count = _retryCount[operation] ?? 0;
    const seconds = [2, 4, 8, 16, 30, 60];
    final index = count < seconds.length ? count : seconds.length - 1;
    _retryAt[operation] = _retryClock().add(Duration(seconds: seconds[index]));
    _retryCount[operation] = index + 1;
  }

  Future<CreditPurchaseRecoveryResult> cancelPending() => _resolvePending('cancel');
  Future<CreditPurchaseRecoveryResult> reconcilePending() => _resolvePending('reconcile');

  Future<CreditPurchaseRecoveryResult> _resolvePending(String operation) async {
    if (_closed || busy || pending == null) throw StateError('Purchase recovery unavailable');
    if (recoveryRetryDelay(operation) > Duration.zero) throw const CreditPurchaseException(429);
    final attempt = pending!;
    busy = true;
    recoveryVerified = false;
    attempt.clearQuote();
    try {
      // POST is scoped to the existing ID, with no request body. It cannot
      // create a new purchase, accept an amount, or request a refund.
      final data = await _request('POST', 'purchases/${attempt.requestId}/$operation');
      final recovery = data['recovery_state'];
      final state = data['state'];
      if (recovery is! String || !const {'resolved', 'legacy_checkout_open', 'checkout_open',
          'reservation_waiting', 'provider_payment_unresolved'}.contains(recovery) ||
          state is! String || !const {'pending', 'expired', 'failed', 'credited'}.contains(state) ||
          (state != 'pending' && recovery != 'resolved')) {
        throw const FormatException('Invalid credit recovery response');
      }
      if ((state == 'expired' || state == 'failed') &&
          (data['net_credited_cents'] is! int || data['net_credited_cents'] != 0)) {
        throw const FormatException('Invalid net credited amount');
      }
      _applyReceipt(attempt, data);
      if (state == 'pending') {
        _backoff(operation);
      } else {
        _retryAt.clear();
        _retryCount.clear();
      }
      // Even a terminal response requires fresh discovery before a new checkout.
      return CreditPurchaseRecoveryResult(state, recovery);
    } catch (_) {
      // A timeout, 404, malformed body or provider error is not proof of failure.
      _backoff(operation);
      rethrow;
    } finally { busy = false; }
  }

  /// Reset dialog-only state without destroying the recovery identity. A
  /// pending payment can outlive a dialog, but a quote or error must not.
  void resetCheckoutPresentation() {
    if (_closed || busy) return;
    pending?.clearQuote();
    recoveryVerified = false;
    if (pending == null && lastCreditedCents == null) lastState = null;
  }

  bool _alreadyAcknowledged(String id) {
    if (_acknowledgedCredits.contains(id)) return true;
    try { return store?.acknowledged(id) == true; } catch (_) { return false; }
  }

  static bool _validCents(Object? value) => value is int && value >= 100 && value <= 100000;
  static Uri? _url(Object? raw) {
    if (raw == null) return null;
    final uri = raw is String ? Uri.tryParse(raw) : null;
    if (uri == null || uri.scheme != 'https' || uri.host != 'checkout.stripe.com' || uri.userInfo.isNotEmpty || uri.port != 443) {
      throw const FormatException('Invalid credit payment destination');
    }
    return uri;
  }
  static CreditPurchaseAttempt _attempt(Map row, {bool fromServer = true}) {
    final id = row['request_id'];
    final cents = row['amount_cents'];
    if (id is! String || !RegExp(r'^[a-f0-9]{48}$').hasMatch(id) || !_validCents(cents) ||
        (fromServer && row['currency'] != 'usd')) throw const FormatException('Invalid pending credit purchase');
    return CreditPurchaseAttempt(cents as int, requestId: id);
  }
  static Uri _applyQuote(CreditPurchaseAttempt attempt, Map row) {
    attempt.clearQuote();
    final uri = _url(row['checkout_url']);
    if (uri == null) throw const FormatException('Missing credit payment destination');
    if (row['checkout_quote'] == null) throw const FormatException('Missing Studio checkout quotation');
    final quote = CreditCheckoutQuote.parse(row['checkout_quote'], requestId: attempt.requestId, creditCents: attempt.cents);
    if (!quote.isCurrent(DateTime.now())) throw const FormatException('Expired credit payment quotation');
    attempt.checkoutUrl = uri;
    attempt.checkoutQuote = quote;
    return uri;
  }
  void _restore() {
    try {
      final raw = store?.load();
      if (raw == null || raw.isEmpty) return;
      final row = jsonDecode(raw);
      if (row is! Map) throw const FormatException('Invalid stored purchase');
      pending = _attempt(row, fromServer: false)..serverKnown = row['server_known'] == true;
    } catch (_) { /* Studio discovery remains authoritative. */ }
  }
  void _persist() {
    try { store?.save(pending == null ? '' : jsonEncode(pending!.toJson())); } catch (_) { /* Recovery also uses Studio. */ }
  }

  Future<bool> enabled() async {
    final result = await _request('GET', 'status');
    final value = result['purchases_enabled'];
    if (value is! bool) throw const FormatException('Invalid credit purchase availability');
    return value;
  }

  /// Coalesce login/account/dialog recovery. No new checkout until discovery succeeds.
  Future<String?> recoverPending() {
    if (_closed) return Future.error(StateError('Session ended'));
    if (_recovery != null) return _recovery!;
    if (busy) return Future.error(StateError('Credit purchase in progress'));
    recoveryVerified = false;
    pending?.clearQuote();
    busy = true;
    final future = _recover().whenComplete(() { busy = false; _recovery = null; });
    _recovery = future;
    return future;
  }

  Future<String?> _recover() async {
    // Terminal failures and zero-credit outcomes are observations, not a
    // durable UI state. Preserve only a verified, unconsumed positive receipt.
    if (pending == null && lastCreditedCents == null) lastState = null;
    final data = await _request('GET', 'purchases/pending');
    if (!data.containsKey('purchase')) throw const FormatException('Unknown pending purchase response');
    final row = data['purchase'];
    if (row != null) {
      if (row is! Map || row['state'] != 'pending') throw const FormatException('Invalid pending purchase state');
      final recovered = _attempt(row)..serverKnown = true;
      final local = pending;
      if (local != null && local.requestId != recovered.requestId) {
        // Resolve the older local attempt before switching to Studio's current one.
        // If it cannot be verified, do not overwrite its ID or start another checkout.
        await _readReceipt(local);
        if (pending != null) throw StateError('Multiple unresolved purchases');
      }
      if (local?.requestId == recovered.requestId && local?.cents != recovered.cents) throw const FormatException('Purchase amount mismatch');
      pending = recovered;
      _persist();
      // Only a freshly verified server quote can authorize checkout.
      // Missing/malformed/expired evidence leaves the request recoverable, not payable.
      if (row['checkout_quote'] != null && row['checkout_url'] != null) {
        try { _applyQuote(recovered, row); } on FormatException { recovered.clearQuote(); }
      }
    }
    if (pending != null) {
      try { await _readReceipt(pending!); }
      on CreditPurchaseException catch (error) {
        // A locally-created request may not have reached Studio yet. Only the
        // same ID can be retried, never a fresh checkout. A server-known 404 is ambiguous.
        if (error.statusCode != 404 || pending?.serverKnown != false || row != null) { pending?.clearQuote(); rethrow; }
        lastState = 'pending';
      } catch (_) { pending?.clearQuote(); rethrow; }
    }
    recoveryVerified = true;
    return pending != null ? 'pending' : lastState;
  }

  Future<Uri> checkout(int cents) async {
    if (_closed || busy) throw StateError('Credit purchase unavailable');
    if (!_validCents(cents)) throw const FormatException('Invalid amount');
    if (checkoutRetryDelay > Duration.zero) throw const CreditPurchaseException(429);
    // Discovery is required for every fresh attempt; server also rejects concurrent duplicates.
    final before = pending;
    if (pending == null || !recoveryVerified) {
      final state = await recoverPending();
      if ((before != null && pending == null) || (state == 'credited' && lastCreditedCents != null)) {
        throw StateError('Existing purchase resolved. Refresh before starting another purchase');
      }
    }
    if (_closed || busy || !recoveryVerified) throw StateError('Credit purchase recovery unavailable');
    final newAttempt = pending == null;
    final attempt = pending ??= CreditPurchaseAttempt(cents);
    if (attempt.cents != cents) throw StateError('Resolve the existing credit purchase first');
    lastState = null;
    lastCreditedCents = null;
    _creditedRequestId = null;
    var dispatched = false;
    busy = true;
    attempt.clearQuote();
    try {
      final data = await _request('POST', 'checkout', {
        'amount_cents': attempt.cents, 'currency': 'usd', 'request_id': attempt.requestId,
      }, () {
        // Persist just before dispatch. A failure obtaining a token cannot
        // create a payment or leave a brand-new phantom pending request.
        dispatched = true;
        _persist();
      });
      attempt.serverKnown = true;
      _persist();
      return _applyQuote(attempt, data);
    } on CreditPurchaseException catch (error) {
      recoveryVerified = false;
      attempt.clearQuote();
      if (error.statusCode == 409) {
        // A conflict is never permission to generate a replacement ID.
        // Query the original receipt even for expiry/failed conflicts.
        try { await _readReceipt(attempt); } catch (_) { /* Keep unresolved identity. */ }
      }
      rethrow;
    } catch (_) { recoveryVerified = false; attempt.clearQuote(); rethrow; } finally {
      if (newAttempt && !dispatched && identical(pending, attempt)) {
        pending = null;
        _persist();
      }
      busy = false;
    }
  }

  Future<String> _readReceipt(CreditPurchaseAttempt attempt) async {
    final result = await _request('GET', 'purchases/${attempt.requestId}');
    return _applyReceipt(attempt, result);
  }

  String _applyReceipt(CreditPurchaseAttempt attempt, Map<String, dynamic> result) {
    final state = result['state'];
    if (state is! String || !const {'pending', 'credited', 'expired', 'failed'}.contains(state)) {
      throw const FormatException('Invalid credit purchase state');
    }
    if ((result['request_id'] != null && result['request_id'] != attempt.requestId) ||
        (result['amount_cents'] != null && result['amount_cents'] != attempt.cents)) throw const FormatException('Purchase receipt mismatch');
    final net = result['net_credited_cents'];
    if (state == 'credited' && (net is! int || net < 0 || net > attempt.cents)) {
      throw const FormatException('Invalid net credited amount');
    }
    attempt.serverKnown = true;
    if (identical(pending, attempt)) _persist();
    final acknowledged = state == 'credited' && _alreadyAcknowledged(attempt.requestId);
    lastState = acknowledged ? null : state;
    lastCreditedCents = !acknowledged && state == 'credited' && net is int && net > 0 ? net : null;
    _creditedRequestId = lastCreditedCents == null ? null : attempt.requestId;
    if (state != 'pending' && identical(pending, attempt)) {
      attempt.clearQuote(); pending = null; _persist();
      _retryAt.clear(); _retryCount.clear();
    }
    return state;
  }

  /// Consume a verified completion once in this authenticated session. A
  /// recovery performed at sign-in can be delivered later by the Account UI.
  int? takeCreditedCents() {
    if (_closed || pending != null || lastState != 'credited' || lastCreditedCents == null) return null;
    final cents = lastCreditedCents;
    final id = _creditedRequestId;
    if (id != null) {
      _acknowledgedCredits.add(id);
      try { store?.acknowledge(id); } catch (_) { /* Session deduplication remains. */ }
    }
    _creditedRequestId = null;
    lastState = null;
    lastCreditedCents = null;
    return cents;
  }

  Future<String?> refreshPending() => recoverPending();

  Future<Map<String, dynamic>> _request(String method, String endpoint, [Map<String, dynamic>? body, void Function()? beforeDispatch]) async {
    if (_closed) throw StateError('Session ended');
    final token = await _tokenProvider();
    if (_closed || token == null || token.isEmpty) throw const CreditPurchaseException(401);
    final uri = Uri.parse('${StudioAuthClient.apiBaseUrl}/api/v1/app-runtime/'
        '${Uri.encodeComponent(StudioAuthClient.installationKey)}/credits/$endpoint');
    final headers = {'Accept': 'application/json', 'Authorization': 'Bearer $token',
      if (body != null) 'Content-Type': 'application/json'};
    beforeDispatch?.call();
    final response = await (method == 'GET' ? _http.get(uri, headers: headers)
        : _http.post(uri, headers: headers, body: body == null ? null : jsonEncode(body))).timeout(const Duration(seconds: 15));
    if (_closed) throw StateError('Session ended');
    final operation = endpoint.endsWith('/cancel') ? 'cancel' : endpoint.endsWith('/reconcile') ? 'reconcile'
        : endpoint.startsWith('purchases/') && endpoint != 'purchases/pending' ? 'receipt' : endpoint;
    if (kDebugMode) debugPrint('[sermo-credit-recovery] $method $operation HTTP ${response.statusCode}');
    if (response.statusCode != 200 && response.statusCode != 201) {
      if (method == 'POST' && response.statusCode == 429) {
        final now = _retryClock();
        _postRetryAt = now.add(retryAfter(response.headers['retry-after'], now));
      }
      String? reason;
      if (response.statusCode == 409) {
        try {
          final error = jsonDecode(utf8.decode(response.bodyBytes));
          final detail = error is Map ? error['detail'] : null;
          if (detail is String && CreditPurchaseException.knownReasons.contains(detail)) reason = detail;
        } catch (_) { /* Never display raw response bodies. */ }
      }
      if (kDebugMode && response.statusCode == 409) debugPrint('[sermo-credit-recovery] conflict=${reason ?? 'unclassified'}');
      throw CreditPurchaseException(response.statusCode, reason: reason);
    }
    final data = jsonDecode(utf8.decode(response.bodyBytes));
    if (data is! Map<String, dynamic>) throw const FormatException('Invalid credit purchase response');
    if (kDebugMode) {
      final row = endpoint == 'purchases/pending' ? data['purchase'] : data;
      if (endpoint == 'purchases/pending' || endpoint == 'checkout' || operation == 'receipt') {
        final state = row is Map ? row['state'] : null;
        final safeState = const ['pending', 'credited', 'expired', 'failed'].contains(state) ? state : 'not_reported';
        debugPrint('[sermo-credit-recovery] $operation record=${row is Map} state=$safeState quote=${row is Map && row['checkout_quote'] != null} url=${row is Map && row['checkout_url'] != null}');
      }
    }
    return data;
  }

  void dispose() { _closed = true; pending = null; if (_ownsClient) _http.close(); }
}
