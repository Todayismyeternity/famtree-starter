import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'studioPasswordClient.dart';

/// Studio owns the identity tenant. This Flutter client has no Firebase SDK,
/// Firebase configuration, API secret, or local password storage.
class StudioAuthException implements Exception {
  const StudioAuthException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;
  @override
  String toString() => message;
}

class StudioAuthResult {
  const StudioAuthResult({this.accessToken, this.refreshToken, this.displayName, this.email,
    this.expiresAt, this.capabilities, this.emailVerificationRequired = false});

  final String? accessToken;
  final String? refreshToken;
  final String? displayName;
  final String? email;
  final DateTime? expiresAt;
  final Object? capabilities;
  final bool emailVerificationRequired;

  bool get expired => expiresAt != null &&
      !DateTime.now().isBefore(expiresAt!.subtract(const Duration(seconds: 30)));

  /// null means the authorization envelope is unknown, NOT that a grant exists.
  /// The Studio endpoint remains the final authority on all read requests.
  bool? canQueryView(String viewKey) {
    final raw = capabilities;
    if (raw == null) return null;
    final entries = raw is List ? raw : raw is Map && raw['grants'] is List
        ? raw['grants'] as List : null;
    if (entries == null) return null;
    if (entries.isEmpty) return false;
    var recognized = false;
    for (final entry in entries) {
      if (entry is String) {
        // Only accept explicit, fully-qualified grants, not substring matches.
        recognized = true;
        if (entry == 'views/$viewKey/query' || entry == 'view:$viewKey:query') return true;
      } else if (entry is Map) {
        final type = entry['resource_type'] ?? entry['resource_kind'] ?? entry['type'];
        final key = entry['resource_key'] ?? entry['view_key'] ?? entry['key'];
        final action = entry['operation'] ?? entry['action'] ?? entry['permission'];
        final actions = entry['actions'] ?? entry['permissions'];
        if (type != null && key != null && (action != null || actions is List)) {
          recognized = true;
          if ((type == 'view' || type == 'workflow_view') && key == viewKey &&
              (action == 'query' || actions is List && actions.contains('query'))) {
            return true;
          }
        }
      }
    }
    return recognized ? false : null;
  }
}

class StudioAuthClient {
  StudioAuthClient({http.Client? client}) : _client = client ?? http.Client();

  static const apiBaseUrl = 'https://api.integribyte.io';
  static const installationKey = 'ic_P1Gj7S0cCSBdvBmMf3IJsN94lx1N1JqV';
  static final authUrl = Uri.parse('$apiBaseUrl/api/v1/app-runtime/$installationKey/auth');

  final http.Client _client;

  /// Send credentials to IntegriByte Studio exactly once for each user action.
  /// Studio performs tenant resolution, account creation/sign-in and authorization.
  /// No separate GET /auth, /manifest, /session or Flutter Firebase SDK.
  Future<StudioAuthResult> createAccount({
    required String displayName,
    required String email,
    required String password,
  }) async {
    final response = await _postAuth({
      'action': 'create_account',
      'display_name': displayName,
      'email': email,
      'password': password,
    });
    return _authResult(response, registration: true);
  }

  Future<StudioAuthResult> signIn({required String email, required String password}) async {
    final response = await _postAuth({
      'action': 'sign_in',
      'email': email,
      'password': password,
    });
    return _authResult(response);
  }

  Future<StudioAuthResult> refresh(String refreshToken) async => _authResult(
    await _postAuth({'action': 'refresh', 'studio_refresh_token': refreshToken}));

  Future<StudioPasswordChangeOutcome> changePassword({required String token, required String current, required String next}) =>
      StudioPasswordClient.change(client: _client, authUrl: authUrl, token: token, current: current, next: next);

  Future<void> signOut(String refreshToken) async {
    final response = await _postAuth({'action': 'sign_out', 'studio_refresh_token': refreshToken});
    if (response['signed_out'] != true) {
      throw const StudioAuthException('Studio did not confirm session revocation.');
    }
  }

  StudioAuthResult _authResult(Map<String, dynamic> response, {bool registration = false}) {
    if (registration) {
      // The new contract requires verified email sign-in after registration.
      return const StudioAuthResult(emailVerificationRequired: true);
    }
    final token = response['studio_access_token'];
    final refresh = response['studio_refresh_token'];
    final ttl = response['studio_expires_in'];
    final profile = response['profile'];
    if (response['authenticated'] != true || response['authorized'] != true ||
        token is! String || token.isEmpty || refresh is! String || refresh.isEmpty ||
        ttl is! int || ttl <= 30 || ttl > 300 || profile is! Map ||
        response['studio_token_type'] != 'Bearer' ||
        response['studio_token_issuer'] != apiBaseUrl ||
        response['studio_token_audience'] != 'urn:integribyte:app-runtime:$installationKey') {
      throw const StudioAuthException('Studio did not return the new authorized session. Verify the Studio authentication patch and signing keys.');
    }
    return StudioAuthResult(accessToken: token, refreshToken: refresh,
      displayName: profile['display_name'] is String ? profile['display_name'] as String : null,
      email: profile['email'] is String ? profile['email'] as String : null,
      expiresAt: DateTime.now().add(Duration(seconds: ttl)), capabilities: response['capabilities']);
  }

  Future<Map<String, dynamic>> _postAuth(Map<String, dynamic> data) async {
    late final http.Response response;
    try {
      response = await _client.post(authUrl, headers: const {
        'Accept': 'application/json',
        'Content-Type': 'application/json',
      }, body: jsonEncode(data)).timeout(const Duration(seconds: 15));
    } on TimeoutException {
      throw const StudioAuthException('Studio authentication timed out.');
    } catch (error) {
      throw StudioAuthException('Could not connect to Studio authentication: $error');
    }
    Map<String, dynamic> payload;
    try {
      final parsed = jsonDecode(utf8.decode(response.bodyBytes));
      payload = Map<String, dynamic>.from(parsed as Map);
    } catch (_) {
      throw StudioAuthException('Studio returned an unexpected response (HTTP ${response.statusCode}).');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final detail = payload['detail'] ?? payload['message'];
      throw StudioAuthException('Studio authentication HTTP ${response.statusCode}: '
          '${detail is String ? detail : 'Request rejected'}', statusCode: response.statusCode);
    }
    return payload;
  }

  void dispose() => _client.close();
}
