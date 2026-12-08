import 'dart:convert';

import 'package:http/http.dart' as http;

/// Only these outcomes require leaving the authenticated workspace.
enum StudioPasswordChangeOutcome {
  changed,
  unknown,
  signInRequired;

  String get notice => switch (this) {
    changed => 'Your password was changed. Sign in with your new password.',
    unknown => 'Your password update could not be confirmed. Sign in again before attempting another change.',
    signInRequired => 'Your session is no longer authorized. Sign in again to change your password.',
  };
}

class StudioPasswordException implements Exception {
  const StudioPasswordException(this.message);
  final String message;
  @override
  String toString() => message;
}

class StudioPasswordClient {
  static String? validateNewPassword(String current, String next, String confirmation) {
    if (current.isEmpty) return 'Enter your current password.';
    if (next.trim().isEmpty || next.runes.length < 12) return 'Use at least 12 characters for your new password.';
    if (next == current) return 'Choose a password different from your current password.';
    if (next.runes.toSet().length < 2) return 'Choose a stronger password or passphrase.';
    if (next != confirmation) return 'The new passwords do not match.';
    return null;
  }

  /// Exactly one mutation request. Never include confirmation or identity fields,
  /// log the request, expose raw server errors, or retry an uncertain mutation.
  static Future<StudioPasswordChangeOutcome> change({required http.Client client,
    required Uri authUrl, required String token, required String current, required String next}) async {
    late final http.Response response;
    try {
      final request = http.Request('POST', authUrl)
        ..followRedirects = false
        ..headers.addAll({'Authorization': 'Bearer $token', 'Content-Type': 'application/json', 'Accept': 'application/json'})
        ..body = jsonEncode({'action': 'change_password', 'current_password': current, 'new_password': next});
      response = await client.send(request).then(http.Response.fromStream).timeout(const Duration(seconds: 20));
    } catch (_) {
      // A network failure does not establish whether the mutation committed.
      return StudioPasswordChangeOutcome.unknown;
    }
    Object? payload;
    try { payload = jsonDecode(utf8.decode(response.bodyBytes)); } catch (_) {}
    if (_containsCode(payload, 'password_change_outcome_unknown')) return StudioPasswordChangeOutcome.unknown;
    if (response.statusCode == 200 && payload is Map && payload['password_changed'] == true) {
      return StudioPasswordChangeOutcome.changed;
    }
    if (_containsCode(payload, 'current_password_invalid') && (response.statusCode == 200 || (response.statusCode >= 400 && response.statusCode < 500))) {
      throw const StudioPasswordException('Your current password is incorrect.');
    }
    if (response.statusCode == 422) {
      throw const StudioPasswordException('Studio rejected the password. Check the password requirements and try again.');
    }
    if (response.statusCode == 429) {
      throw const StudioPasswordException('Too many password-change attempts. Try again later.');
    }
    if (response.statusCode == 401 || response.statusCode == 403) return StudioPasswordChangeOutcome.signInRequired;
    // No positive confirmation, including malformed 200, 5xx, or an unrecognized error.
    return StudioPasswordChangeOutcome.unknown;
  }

  static bool _containsCode(Object? value, String code) {
    if (value is String) return value == code;
    if (value is List) return value.any((item) => _containsCode(item, code));
    if (value is Map) {
      return const ['detail', 'error', 'code', 'error_code', 'type', 'message', 'msg']
          .any((key) => _containsCode(value[key], code));
    }
    return false;
  }
}
