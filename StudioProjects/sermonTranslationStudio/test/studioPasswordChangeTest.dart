import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../lib/features/account/accountPage.dart';
import '../lib/services/channelApi.dart';
import '../lib/services/studioAuthClient.dart';
import '../lib/services/studioPasswordClient.dart';
import '../lib/widgets/appTheme.dart';

const oldPassword = 'old-test-password';
const newPassword = 'new-test-passphrase';

http.Response reply(int status, Object body) => http.Response(jsonEncode(body), status,
  headers: {'content-type': 'application/json'});

http.Response identity() => reply(200, {
  'authenticated': true, 'authorized': true, 'studio_access_token': 'old-access',
  'studio_refresh_token': 'old-refresh', 'studio_expires_in': 300,
  'studio_token_type': 'Bearer', 'studio_token_issuer': StudioAuthClient.apiBaseUrl,
  'studio_token_audience': 'urn:integribyte:app-runtime:${StudioAuthClient.installationKey}',
  'profile': {'display_name': 'Speaker', 'email': 'speaker@example.test'},
});

class _AccountApi extends ChannelApi {
  _AccountApi(StudioAuthClient auth) : super(studioAuth: auth);
  @override Future<Map<String, dynamic>> accountUsage() async => {};
}

class _SwitchableSession extends StudioAuthResult {
  _SwitchableSession() : super(accessToken: 'old-access', refreshToken: 'old-refresh');
  bool needsRefresh = false;
  @override bool get expired => needsRefresh;
}

class _RefreshAuth extends StudioAuthClient {
  _RefreshAuth(http.Client client) : super(client: client);
  final session = _SwitchableSession();
  final pending = Completer<StudioAuthResult>();
  final started = Completer<void>();
  int refreshes = 0;
  @override Future<StudioAuthResult> signIn({required String email, required String password}) async => session;
  @override Future<StudioAuthResult> refresh(String refreshToken) {
    refreshes++;
    started.complete();
    return pending.future;
  }
}

Future<ChannelApi> signedIn(Future<http.Response> Function(http.Request) handler) async {
  final client = MockClient((request) async {
    final body = jsonDecode(request.body) as Map;
    if (body['action'] == 'sign_in') return identity();
    return handler(request);
  });
  final api = _AccountApi(StudioAuthClient(client: client));
  addTearDown(api.dispose);
  expect(await api.login(email: 'speaker@example.test', password: oldPassword), isTrue);
  return api;
}

void main() {
  test('Local validation rejects short, unchanged and mismatched passwords', () {
    expect(StudioPasswordClient.validateNewPassword(oldPassword, 'short', 'short'), isNotNull);
    expect(StudioPasswordClient.validateNewPassword(oldPassword, oldPassword, oldPassword), isNotNull);
    expect(StudioPasswordClient.validateNewPassword(oldPassword, newPassword, 'different'), isNotNull);
    expect(StudioPasswordClient.validateNewPassword(oldPassword, 'aaaaaaaaaaaa', 'aaaaaaaaaaaa'), isNotNull);
    expect(StudioPasswordClient.validateNewPassword(oldPassword, newPassword, newPassword), isNull);
  });

  test('Success sends exact authenticated contract once and clears local session', () async {
    var calls = 0;
    final api = await signedIn((request) async {
      calls++;
      expect(request.method, 'POST');
      expect(request.url, StudioAuthClient.authUrl);
      expect(request.headers['authorization'], 'Bearer old-access');
      expect(jsonDecode(request.body), {'action': 'change_password', 'current_password': oldPassword, 'new_password': newPassword});
      return reply(200, {'password_changed': true});
    });
    expect(await api.changePassword(oldPassword, newPassword), StudioPasswordChangeOutcome.changed);
    expect(api.hasStudioSession, isFalse);
    expect(api.accessToken, isNull);
    expect(api.studioEmail, isNull);
    expect(await api.currentUserToken(), isNull);
    await api.signOut(); // No remaining refresh token, no extra authentication request.
    expect(calls, 1);
  });

  for (final row in [
    (401, {'detail': {'code': 'current_password_invalid'}}, 'incorrect'),
    (422, {'detail': [{'msg': 'validation failed'}]}, 'requirements'),
    (429, {'detail': 'rate_limited'}, 'Too many'),
  ]) {
    test('HTTP ${row.$1} known rejection preserves the session', () async {
      var calls = 0;
      final api = await signedIn((_) async { calls++; return reply(row.$1, row.$2); });
      await expectLater(api.changePassword(oldPassword, newPassword), throwsA(isA<StudioPasswordException>()
        .having((e) => e.message, 'safe error', contains(row.$3))));
      expect(api.hasStudioSession, isTrue);
      expect(await api.currentUserToken(), 'old-access');
      expect(calls, 1);
    });
  }

  for (final row in [
    (500, {'detail': 'password_change_outcome_unknown'}),
    (422, {'error_code': 'password_change_outcome_unknown'}),
    (200, {'password_changed': false}),
    (200, {'unexpected': true}),
    (503, {'detail': 'temporary failure'}),
  ]) {
    test('Unconfirmed outcome ${row.$1} ${row.$2.keys.first} forces sign-in without retry', () async {
      var calls = 0;
      final api = await signedIn((_) async { calls++; return reply(row.$1, row.$2); });
      expect(await api.changePassword(oldPassword, newPassword), StudioPasswordChangeOutcome.unknown);
      expect(await api.currentUserToken(), isNull);
      expect(api.hasStudioSession, isFalse);
      expect(calls, 1);
    });
  }

  test('Network failure does not retry or refresh a possibly revoked session', () async {
    var calls = 0;
    final api = await signedIn((_) async { calls++; throw http.ClientException('sensitive response'); });
    expect(await api.changePassword(oldPassword, newPassword), StudioPasswordChangeOutcome.unknown);
    expect(await api.currentUserToken(), isNull);
    expect(calls, 1);
  });

  test('Duplicate mutation and competing token acquisition are blocked in flight', () async {
    final pending = Completer<http.Response>();
    final dispatched = Completer<void>();
    var calls = 0;
    final api = await signedIn((_) { calls++; dispatched.complete(); return pending.future; });
    final first = api.changePassword(oldPassword, newPassword);
    await dispatched.future;
    expect(await api.currentUserToken(), isNull);
    await expectLater(api.changePassword(oldPassword, newPassword), throwsA(isA<StudioPasswordException>()));
    pending.complete(reply(200, {'password_changed': true}));
    expect(await first, StudioPasswordChangeOutcome.changed);
    expect(calls, 1);
  });

  test('Password mutation waits for an existing renewal before dispatch and never refreshes after success', () async {
    var calls = 0;
    final auth = _RefreshAuth(MockClient((request) async {
      calls++;
      expect(request.headers['authorization'], 'Bearer fresh-access');
      return reply(200, {'password_changed': true});
    }));
    final api = ChannelApi(studioAuth: auth);
    addTearDown(api.dispose);
    await api.login(email: 'speaker@example.test', password: oldPassword);
    auth.session.needsRefresh = true;
    final renewal = api.currentUserToken();
    await auth.started.future;
    final mutation = api.changePassword(oldPassword, newPassword);
    expect(await api.currentUserToken(), isNull);
    expect(calls, 0);
    auth.pending.complete(const StudioAuthResult(accessToken: 'fresh-access', refreshToken: 'fresh-refresh'));
    await renewal;
    expect(await mutation, StudioPasswordChangeOutcome.changed);
    expect(await api.currentUserToken(), isNull);
    expect(auth.refreshes, 1);
    expect(calls, 1);
  });

  test('An expired authorization error requires fresh sign-in without a retry', () async {
    var calls = 0;
    final api = await signedIn((_) async { calls++; return reply(401, {'detail': 'token_expired'}); });
    expect(await api.changePassword(oldPassword, newPassword), StudioPasswordChangeOutcome.signInRequired);
    expect(await api.currentUserToken(), isNull);
    expect(calls, 1);
  });

  testWidgets('Dialog visibility, validation, success callback and cleared controllers', (tester) async {
    var calls = 0;
    final api = await signedIn((_) async { calls++; return reply(200, {'password_changed': true}); });
    StudioPasswordChangeOutcome? outcome;
    await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: Scaffold(body: SingleChildScrollView(
      child: AccountPage(api: api, onPasswordSessionEnded: (value) => outcome = value)))));
    await tester.pumpAndSettle();
    final open = find.byKey(const Key('accountChangePassword'));
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    final current = find.byKey(const Key('currentPassword'));
    expect(tester.widget<TextField>(current).obscureText, isTrue);
    await tester.tap(find.byTooltip('Show Current password'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(current).obscureText, isFalse);
    final submit = find.descendant(of: dialog, matching: find.widgetWithText(FilledButton, 'Change password'));
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(find.text('Enter your current password.'), findsOneWidget);
    expect(calls, 0);
    await tester.enterText(current, oldPassword);
    await tester.enterText(find.byKey(const Key('newPassword')), newPassword);
    await tester.enterText(find.byKey(const Key('confirmPassword')), newPassword);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(outcome, StudioPasswordChangeOutcome.changed);
    expect(find.byType(AlertDialog), findsNothing);
    expect(api.hasStudioSession, isFalse);
    expect(calls, 1);
  });
}
