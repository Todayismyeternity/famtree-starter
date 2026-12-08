import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/channelModel.dart';
import '../models/studioRecording.dart';
import '../models/recordingMetadata.dart';
import 'externalWorkflowClient.dart';
import 'studioAuthClient.dart';
import 'studioPasswordClient.dart';
import 'studioCreditPurchaseClient.dart';
import 'donationReceipt.dart';
import 'metadataTrace.dart';

class ChannelApiException implements Exception {
  const ChannelApiException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;
  @override
  String toString() => message;
}

/// Non-secret, hardcoded test identities; valid only on localhost when the
/// SermonLive backend explicitly enables SERMON_LOCAL_TEST_MODE.
class LocalTestProfiles {
  static const speakerEmail = 'speaker@sermon.test';
  static const speakerName = 'Test Speaker';
  static const speakerToken = 'sermon-live-local-test-speaker-v1';
  static const listenerEmail = 'listener@sermon.test';
  static const listenerName = 'Test Listener';
  static const listenerToken = 'sermon-live-local-test-listener-v1';
}

class CreatedChannel {
  const CreatedChannel(this.channel);
  final SermonChannel channel;
}

/// SermonLive owns realtime connections; Studio remains the durable data plane.
class ChannelApi {
  ChannelApi({http.Client? client, String? baseUrl, StudioAuthClient? studioAuth})
      : _http = client ?? http.Client(),
        _studioAuth = studioAuth ?? StudioAuthClient(),
        baseUrl = baseUrl ?? const String.fromEnvironment('SERMON_API_URL', defaultValue: '');

  final http.Client _http;
  final StudioAuthClient _studioAuth;
  final String baseUrl;
  String? accessToken;
  String? speakerName;
  String? localTestRole;
  StudioAuthResult? _studioSession;
  String? _studioEmail;
  late final ExternalWorkflowClient workflowClient = ExternalWorkflowClient(
    tenantTokenProvider: currentUserToken,
    deleteViaBackend: (key) => _call('POST', '/api/transcripts/delete',
      authenticated: true, data: {'record_key': key}, timeout: const Duration(seconds: 90)),
  );

  StudioCreditPurchaseClient? _creditPurchases;
  StudioCreditPurchaseClient get creditPurchases {
    final scope = donationStorageScope(accessToken);
    return _creditPurchases ??= StudioCreditPurchaseClient(tokenProvider: currentUserToken,
      store: scope == null ? null : DonationReceiptStore('$scope.credits'));
  }

  Future<void> _recoverCreditPurchase() async {
    try { await creditPurchases.recoverPending(); }
    catch (_) { /* Account exposes verification failures; never block sign-in. */ }
  }

  String? get studioEmail => _studioEmail;
  bool get hasStudioSession => _studioSession?.accessToken != null;
  bool? canQueryStudioView(String viewKey) => _studioSession?.canQueryView(viewKey);
  Future<String?>? _refreshInFlight;
  Timer? _renewalTimer;
  bool _renewing = false;
  bool _refreshRejected = false;
  bool _signingOut = false;
  bool _passwordChanging = false;
  bool _disposed = false;
  final Map<String, String?> _channelCredentials = {};

  Future<String?> currentUserToken() => _currentUserToken();

  Future<String?> _currentUserToken({bool passwordChange = false}) async {
    if (_signingOut || _disposed || (_passwordChanging && !passwordChange)) return null;
    if (_refreshRejected) throw const ChannelApiException('Studio session is no longer renewable. Sign out and sign in again.', statusCode: 401);
    final session = _studioSession;
    if (session == null) return null;
    if (!session.expired) return session.accessToken;
    final existing = _refreshInFlight;
    if (existing != null) return existing;
    final pending = _refreshSession(session);
    _refreshInFlight = pending;
    try { return await pending; }
    finally { if (identical(_refreshInFlight, pending)) _refreshInFlight = null; }
  }

  Future<String?> _refreshSession(StudioAuthResult previous) async {
    final refresh = previous.refreshToken;
    if (refresh == null) throw const ChannelApiException('Sign in again to renew the Studio session.', statusCode: 401);
    late final StudioAuthResult next;
    try { next = await _studioAuth.refresh(refresh); }
    on StudioAuthException catch (error) {
      if (identical(_studioSession, previous) && (error.statusCode == 401 || error.statusCode == 403)) _refreshRejected = true;
      rethrow;
    }
    if (_disposed || !identical(_studioSession, previous)) return null;
    _studioSession = next;
    accessToken = next.accessToken;
    speakerName = next.displayName ?? speakerName;
    _studioEmail = next.email ?? _studioEmail;
    return next.accessToken;
  }

  Future<void> _renewActiveChannels() async {
    if (_renewing || _signingOut || _passwordChanging || _disposed || _studioSession == null) return;
    _renewing = true;
    try {
      final token = await currentUserToken();
      if (token == null || _signingOut || _passwordChanging || _disposed) return;
      for (final id in _channelCredentials.keys.toList()) {
        if (_signingOut || _passwordChanging || _disposed || accessToken != token) break;
        if (_channelCredentials[id] == token) continue;
        try {
          await _call('POST', '/api/channels/${Uri.encodeComponent(id)}/archive',
            bearerOverride: token, data: <String, dynamic>{});
          if (_channelCredentials.containsKey(id)) _channelCredentials[id] = token;
        } on ChannelApiException catch (error) {
          if (error.statusCode == 403 || error.statusCode == 404) _channelCredentials.remove(id);
          // Other transient failures retry on the next timer tick.
        }
      }
    } catch (_) {
      // No new credentials are fabricated. User actions surface refresh failures.
    } finally { _renewing = false; }
  }

  Future<String?> currentSpeakerToken() async => localTestRole != null ? accessToken : currentUserToken();

  Future<StudioRecordingPage> queryStudioView(String viewKey, {required int limit, int offset = 0}) async {
    if (await currentUserToken() == null) {
      throw const ChannelApiException('Your Studio session has expired. Sign out and sign in again.', statusCode: 401);
    }
    if (canQueryStudioView(viewKey) == false) {
      throw ChannelApiException('Studio did not grant query access to the $viewKey View.', statusCode: 403);
    }
    _checkMetadataQueryGrants(viewKey);
    return workflowClient.queryView(viewKey, limit: limit, offset: offset);
  }

  void _checkMetadataQueryGrants(String viewKey) {
    final fields = recordingFieldGrants(_studioSession?.capabilities, 'view', viewKey, 'query');
    final missing = fields == null ? null : recordingMetadataFields.difference(fields);
    emitMetadataTrace('view_grants', null, {'view': viewKey, 'verified_from_capabilities': fields != null,
      'approved': fields == null ? null : (fields.intersection(recordingMetadataFields).toList()..sort()), 'missing': missing == null ? null : (missing.toList()..sort())});
  }

  Future<StudioRecording?> queryTranscriptDetail(String key) async {
    if (await currentUserToken() == null) {
      throw const ChannelApiException('Your Studio session has expired. Sign out and sign in again.', statusCode: 401);
    }
    const view = ExternalWorkflowClient.transcriptDetailView;
    if (canQueryStudioView(view) == false) {
      throw const ChannelApiException('Studio did not grant transcript detail access.', statusCode: 403);
    }
    _checkMetadataQueryGrants(view);
    return workflowClient.queryTranscriptDetail(key);
  }

  void _clearSession() {
    _creditPurchases?.dispose();
    _creditPurchases = null;
    _renewalTimer?.cancel();
    _refreshRejected = false;
    _channelCredentials.clear();
    _pendingChannelKey = null;
    _pendingChannelSignature = null;
    _studioSession = null;
    _studioEmail = null;
    accessToken = null;
    speakerName = null;
    localTestRole = null;
  }

  /// Acquire a valid token before dispatch; block competing renewal while the
  /// password mutation is in flight. Successful or uncertain outcomes clear
  /// local identity without a second auth request against revoked credentials.
  Future<StudioPasswordChangeOutcome> changePassword(String current, String next) async {
    if (_passwordChanging || _signingOut || _disposed) {
      throw const StudioPasswordException('An account operation is already in progress.');
    }
    _passwordChanging = true;
    try {
      String? token;
      try { token = await _currentUserToken(passwordChange: true); }
      catch (_) {
        _clearSession();
        return StudioPasswordChangeOutcome.signInRequired;
      }
      if (token == null || _disposed) {
        _clearSession();
        return StudioPasswordChangeOutcome.signInRequired;
      }
      final result = await _studioAuth.changePassword(token: token, current: current, next: next);
      _clearSession();
      return result;
    } finally {
      _passwordChanging = false;
    }
  }

  Future<void> signOut() async {
    if (_signingOut) return;
    if (_passwordChanging) throw const ChannelApiException('Wait for the password change to finish.');
    _signingOut = true;
    _renewalTimer?.cancel();
    try {
      try { await _refreshInFlight; } catch (_) {}
      final refresh = _studioSession?.refreshToken;
      if (refresh != null) await _studioAuth.signOut(refresh);
    } finally {
      _clearSession();
      _signingOut = false;
    }
  }

  bool get isLocalFrontend => const {'localhost', '127.0.0.1', '::1'}.contains(Uri.base.host.toLowerCase());

  /// Explicit development-only switch; localhost by itself never bypasses Studio.
  bool get localTestProfilesEnabled => isLocalFrontend &&
      const bool.fromEnvironment('SERMON_ENABLE_LOCAL_TEST_PROFILES', defaultValue: false);

  /// No Studio/Firebase calls. The backend accepts the speaker token ONLY when
  /// explicitly enabled for direct loopback access.
  void selectLocalTestRole(String role) {
    if (!localTestProfilesEnabled) {
      throw const ChannelApiException('Local test profiles are disabled. Sign in through Studio.');
    }
    if (role == 'speaker') {
      accessToken = LocalTestProfiles.speakerToken;
      speakerName = LocalTestProfiles.speakerName;
    } else if (role == 'listener') {
      accessToken = LocalTestProfiles.listenerToken;
      speakerName = null;
    } else {
      throw const ChannelApiException('Unknown local test role.');
    }
    localTestRole = role;
  }

  String get effectiveBaseUrl {
    if (baseUrl.trim().isNotEmpty) return baseUrl.replaceAll(RegExp(r'/$'), '');
    final hostname = Uri.base.host.isNotEmpty ? Uri.base.host : 'localhost';
    return 'http://$hostname:8099';
  }

  Uri socketUri(String channelId) {
    final uri = Uri.parse(effectiveBaseUrl);
    return uri.replace(scheme: uri.scheme == 'https' ? 'wss' : 'ws',
        path: '/ws/channels/$channelId', query: '');
  }

  Future<Map<String, dynamic>> _call(String method, String path, {Object? data, bool authenticated = false, String? bearerOverride, Duration timeout = const Duration(seconds: 15)}) async {
    final headers = <String, String>{'Accept': 'application/json'};
    if (data != null) headers['Content-Type'] = 'application/json';
    if (authenticated || bearerOverride != null) {
      final token = bearerOverride ?? await currentSpeakerToken();
      if (token == null) throw const ChannelApiException('Sign in as a speaker first.', statusCode: 401);
      headers['Authorization'] = 'Bearer $token';
    }
    final url = Uri.parse('${effectiveBaseUrl}$path');
    late final http.Response response;
    final traceCreate = metadataTraceEnabled && method == 'POST' && path == '/api/channels' && data is Map;
    final traceKey = data is Map ? data['channel_key'] : null;
    try {
      final body = method == 'GET' ? null : jsonEncode(data);
      if (traceCreate) {
        final serialized = jsonDecode(body!) as Map;
        emitMetadataTrace('flutter_request', traceKey, {'method': method, 'path': path,
          'host': url.host, 'metadata': metadataTraceShape(serialized)});
      }
      response = await (method == 'GET'
        ? _http.get(url, headers: headers)
        : _http.post(url, headers: headers, body: body))
          .timeout(timeout);
    } on TimeoutException {
      throw ChannelApiException('$method $path timed out at $effectiveBaseUrl.');
    } catch (error) {
      throw ChannelApiException('$method $path failed at $effectiveBaseUrl: $error');
    }
    if (traceCreate) {
      emitMetadataTrace('flutter_response', traceKey, {'http_status': response.statusCode});
    }
    dynamic decoded;
    try { decoded = jsonDecode(utf8.decode(response.bodyBytes)); }
    catch (_) { throw ChannelApiException('Unexpected backend response: HTTP ${response.statusCode}'); }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ChannelApiException(
        'HTTP ${response.statusCode}: ${decoded is Map ? decoded['detail'] ?? 'Request rejected' : 'Request rejected'}',
        statusCode: response.statusCode,
      );
    }
    return Map<String, dynamic>.from(decoded as Map);
  }

  Future<void> deleteTranscript(String channelKey) async {
    await workflowClient.deleteTranscript(channelKey);
    _channelCredentials.remove(channelKey);
  }

  Future<Map<String, dynamic>> accountUsage() =>
      _call('GET', '/api/account/usage', authenticated: true);

  String newCreditRequestId() {
    final random = Random.secure();
    return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  Future<Map<String, dynamic>> addTestCredits(String amount, String requestId) =>
      _call('POST', '/api/account/credits/test-add', authenticated: true,
        data: {'amount': amount, 'request_id': requestId});

  Future<Map<String, dynamic>> checkConnection() => _call('GET', '/health');

  /// Tests the actual WebSocket upgrade independently of speaker registration,
  /// channel creation, Redis availability, and OpenAI credentials.
  Future<String> checkWebSocket() async {
    final target = Uri.parse(effectiveBaseUrl);
    final url = target.replace(scheme: target.scheme == 'https' ? 'wss' : 'ws',
        path: '/ws/diagnostics', query: '', fragment: '');
    WebSocketChannel? socket;
    try {
      socket = WebSocketChannel.connect(url);
      await socket.ready.timeout(const Duration(seconds: 6));
      final payload = await socket.stream.first.timeout(const Duration(seconds: 6));
      final response = jsonDecode(payload as String);
      if (response is! Map || response['type'] != 'socket_ready') {
        throw const FormatException('Unexpected WebSocket handshake response');
      }
      return (response['fanout'] ?? 'memory').toString();
    } on TimeoutException {
      throw ChannelApiException('WebSocket timed out at $url. Check the server, Flutter origin, and port.');
    } catch (error) {
      if (error is ChannelApiException) rethrow;
      throw ChannelApiException('HTTP health is reachable, but WebSocket $url failed: $error');
    } finally {
      await socket?.sink.close();
    }
  }

  /// Studio controls account creation. Local SermonLive never receives a password.
  Future<bool> signup({required String displayName, required String email, required String password}) async {
    final result = await _studioAuth.createAccount(displayName: displayName, email: email, password: password);
    if (result.accessToken == null) return false; // Email verification is pending.
    _acceptStudioIdentity(result, result.displayName ?? displayName, email);
    return true;
  }

  Future<bool> login({required String email, required String password}) async {
    final result = await _studioAuth.signIn(email: email, password: password);
    if (result.accessToken == null) return false;
    _acceptStudioIdentity(result, result.displayName ?? email.split('@').first, email);
    return true;
  }

  /// The Studio-issued access token is forwarded directly to SermonLive.
  /// SermonLive verifies its signature, issuer and installation before allowing
  /// speaker actions. There is no second localhost authentication request.
  void _acceptStudioIdentity(StudioAuthResult session, String displayName, String email) {
    if (session.accessToken == null || session.expired) {
      throw const ChannelApiException('Studio did not return a usable session. Please sign in again.');
    }
    _creditPurchases?.dispose();
    _creditPurchases = null;
    _refreshRejected = false;
    _studioSession = session;
    _studioEmail = session.email ?? email;
    accessToken = session.accessToken;
    speakerName = displayName;
    localTestRole = null;
    unawaited(_recoverCreditPurchase());
    _renewalTimer?.cancel();
    _renewalTimer = Timer.periodic(const Duration(seconds: 10), (_) { unawaited(_renewActiveChannels()); });
  }

  String? _pendingChannelKey;
  String? _pendingChannelSignature;
  /// Owner-scoped, read-only Cloudflare checkpoint. Never a debit operation.
  Future<Map<String, dynamic>> recordingUsage(String id) =>
      _call('GET', '/api/channels/${Uri.encodeComponent(id)}/usage',
          authenticated: true, timeout: const Duration(seconds: 5));

  /// Owner-scoped Studio receipt. No service credential or mutation in Flutter.
  Future<Map<String, dynamic>> recordingSettlement(String id, int generation) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{20,64}$').hasMatch(id) || generation < 1) {
      throw const ChannelApiException('Invalid recording reference.');
    }
    final token = await currentUserToken();
    if (token == null) throw const ChannelApiException('Sign in to view the settlement.', statusCode: 401);
    final url = Uri.parse('${StudioAuthClient.apiBaseUrl}/api/v1/app-runtime/'
        '${StudioAuthClient.installationKey}/credits/settlements/${Uri.encodeComponent(id)}/$generation');
    final request = http.Request('GET', url)..followRedirects = false;
    request.headers.addAll({'Accept': 'application/json', 'Authorization': 'Bearer $token'});
    final response = await _http.send(request).then(http.Response.fromStream)
        .timeout(const Duration(seconds: 5));
    if (response.statusCode != 200) {
      throw ChannelApiException('Settlement receipt unavailable.', statusCode: response.statusCode);
    }
    final data = jsonDecode(utf8.decode(response.bodyBytes));
    if (data is! Map<String, dynamic>) throw const FormatException('Invalid settlement receipt');
    return data;
  }

  Future<Map<String, dynamic>> archiveStatus(String id, {bool retry = false}) =>
      _call(retry ? 'POST' : 'GET', '/api/channels/${Uri.encodeComponent(id)}/archive',
          authenticated: true, data: retry ? <String, dynamic>{} : null);

  Future<CreatedChannel> createChannel({required String title, required String passage,
      required String speaker, required String sourceLanguage, Map<String, String> metadata = const {}}) async {
    if (!metadata.keys.every(descriptiveRecordingFields.contains)) {
      throw const ChannelApiException('Unsupported recording details.');
    }
    final normalized = <String, String>{for (final key in descriptiveRecordingFields)
      if ((metadata[key] ?? '').trim().isNotEmpty) key: metadata[key]!.trim()};
    final signature = jsonEncode([title, passage, speaker, sourceLanguage, studioEmail, normalized]);
    if (_pendingChannelKey == null || _pendingChannelSignature != signature) {
      final random = Random.secure();
      _pendingChannelKey = base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
      _pendingChannelSignature = signature;
    }
    final token = await currentSpeakerToken();
    if (token == null) throw const ChannelApiException('Sign in as a speaker first.', statusCode: 401);
    if (_studioSession != null) {
      final fields = recordingFieldGrants(_studioSession?.capabilities, 'workflow', 'sermon_channels', 'submit');
      final missing = fields == null ? null : recordingMetadataFields.difference(fields);
      emitMetadataTrace('flutter_submit_grants', _pendingChannelKey, {'verified_from_capabilities': fields != null,
        'approved': fields == null ? null : (fields.intersection(recordingMetadataFields).toList()..sort()),
        'missing': missing == null ? null : (missing.toList()..sort())});
      if (fields != null && !normalized.keys.every(fields.contains)) {
        throw const ChannelApiException('Some recording details cannot be saved with your current permissions. Sign in again or contact support.', statusCode: 403);
      }
    }
    final result = await _call('POST', '/api/channels', bearerOverride: token, data: {
      'channel_key': _pendingChannelKey,
      'capabilities': _studioSession?.capabilities,
      'title': title, 'passage': passage, 'speaker': speaker,
      'source_language': sourceLanguage,
      ...normalized,
    });
    final created = CreatedChannel(SermonChannel.fromJson(Map<String, dynamic>.from(result['channel'] as Map)));
    if (_studioSession != null) _channelCredentials[created.channel.id] = token;
    _pendingChannelKey = null;
    _pendingChannelSignature = null;
    return created;
  }

  Future<SermonChannel> getChannel(String channelId) async => SermonChannel.fromJson(
      await _call('GET', '/api/channels/${Uri.encodeComponent(channelId)}'));

  Future<void> publishSegment(String channelId, String text) async {
    final normalized = text.trim();
    if (normalized.isEmpty) {
      throw const ChannelApiException('Enter a test caption or use Start speaking for automatic captions.');
    }
    await _call('POST', '/api/channels/${Uri.encodeComponent(channelId)}/segments',
      authenticated: true, data: {'source_text': normalized});
  }

  Future<void> reviseSegment(String channelId, int sequence, String language, String text, String reason) async {
    await _call('POST', '/api/channels/${Uri.encodeComponent(channelId)}/segments/$sequence/revisions',
      authenticated: true, data: {'language': language, 'text': text, 'reason': reason});
  }

  Future<void> setStatus(String channelId, String status) async {
    await _call('POST', '/api/channels/${Uri.encodeComponent(channelId)}/status',
      authenticated: true, data: {'status': status},
      timeout: status == 'ended' ? const Duration(seconds: 60) : const Duration(seconds: 15));
  }

  /// Same existing status endpoint; no server credential enters Flutter.
  Future<Map<String, dynamic>> completeRecording(String channelId, {Map<String, Object>? recordingLifecycle}) =>
    _call('POST', '/api/channels/${Uri.encodeComponent(channelId)}/status',
      authenticated: true, data: {'status': 'ended',
        if (recordingLifecycle != null) 'recording_lifecycle': recordingLifecycle},
      timeout: const Duration(seconds: 70));

  void dispose() { _disposed = true; _clearSession(); _http.close(); _studioAuth.dispose(); workflowClient.dispose(); }
}
