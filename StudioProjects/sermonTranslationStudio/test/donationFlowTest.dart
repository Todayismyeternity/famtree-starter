import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../lib/features/home/dashboardScreen.dart';
import '../lib/features/donations/donationsPage.dart';
import '../lib/features/donations/donationReceiptPanel.dart';
import '../lib/services/studioDonationClient.dart';
import '../lib/widgets/appTheme.dart';
import 'studioTranscriptWorkspaceTest.dart' show WorkspaceTestApi;

class FakeDonationClient extends StudioDonationClient {
  FakeDonationClient({this.active = false, this.unavailable = false}) : super(tokenProvider: () async => null);
  bool active;
  bool unavailable;
  int reads = 0;
  @override
  Future<DonationStatus> status() async {
    reads++;
    if (unavailable) throw StateError('Unavailable');
    return DonationStatus(enabled: true, monthlyActive: active);
  }
}

void main() {
  test('exact cents and bounds', () {
    expect(StudioDonationClient.parseCents('1.01'), 101);
    expect(StudioDonationClient.parseCents('1000'), 100000);
    for (final invalid in ['0.99', '1000.01', '-5', '2.999', '1e2', 'NaN']) {
      expect(StudioDonationClient.parseCents(invalid), isNull);
    }
  });
  test('Studio checkout uses bearer, cents and retry key; refuses non-Stripe URLs', () async {
    final key = StudioDonationClient.requestId();
    var valid = true;
    final transport = MockClient((request) async {
      expect(request.headers['authorization'], 'Bearer speaker-token');
      expect(request.url.path, endsWith('/donations/checkout'));
      expect(jsonDecode(request.body), {'amount_cents': 1000, 'currency': 'usd', 'frequency': 'monthly', 'request_id': key});
      return http.Response(jsonEncode({'checkout_url': valid ? 'https://checkout.stripe.com/c/pay/test' : 'https://checkout.stripe.com.evil.test/'}), 200);
    });
    final client = StudioDonationClient(tokenProvider: () async => 'speaker-token', client: transport);
    addTearDown(transport.close);
    expect((await client.checkout(cents: 1000, monthly: true, requestId: key)).host, 'checkout.stripe.com');
    valid = false;
    await expectLater(client.checkout(cents: 1000, monthly: true, requestId: key), throwsFormatException);
  });
  test('identical retry preserves request ID and immutable payload', () async {
    final requests = <Map<String, dynamic>>[];
    final transport = MockClient((request) async {
      requests.add(Map<String, dynamic>.from(jsonDecode(request.body) as Map));
      if (requests.length == 1) return http.Response('{}', 503);
      return http.Response('{"checkout_url":"https://checkout.stripe.com/c/pay/test"}', 200);
    });
    final client = StudioDonationClient(tokenProvider: () async => 'speaker-token', client: transport);
    addTearDown(transport.close);
    addTearDown(client.dispose);
    await expectLater(client.prepareCheckout(cents: 1000, monthly: true),
      throwsA(isA<DonationRequestException>().having((e) => e.statusCode, 'statusCode', 503)));
    final id = client.pending!.requestId;
    expect(id, matches(RegExp(r'^[a-f0-9]{48}$')));
    await expectLater(client.prepareCheckout(cents: 2500, monthly: true), throwsStateError);
    await client.prepareCheckout(cents: 1000, monthly: true);
    expect(requests.length, 2);
    expect(requests.first, requests.last);
    expect(client.pending!.requestId, id);
    expect(client.pending!.hostedUrl!.host, 'checkout.stripe.com');
  });

  test('status 503 and malformed booleans are not non-supporter status', () async {
    var code = 503;
    final transport = MockClient((request) async => http.Response('{"donations_enabled":true,"monthly_active":"false"}', code));
    final client = StudioDonationClient(tokenProvider: () async => 'speaker-token', client: transport);
    addTearDown(transport.close);
    addTearDown(client.dispose);
    await expectLater(client.status(), throwsA(isA<DonationRequestException>().having((e) => e.statusCode, 'statusCode', 503)));
    code = 200;
    await expectLater(client.status(), throwsFormatException);
  });

  test('donation status is requested by default without build configuration', () async {
    var calls = 0;
    var enabled = true;
    final transport = MockClient((request) async {
      calls++;
      expect(request.method, 'GET');
      expect(request.url.path, endsWith('/donations/status'));
      expect(request.headers['authorization'], 'Bearer speaker-token');
      return http.Response(jsonEncode({'donations_enabled': enabled, 'monthly_active': false}), 200);
    });
    final client = StudioDonationClient(tokenProvider: () async => 'speaker-token', client: transport);
    addTearDown(transport.close);
    addTearDown(client.dispose);
    expect((await client.status()).shouldPrompt, isTrue);
    enabled = false;
    expect((await client.status()).shouldPrompt, isFalse);
    expect(calls, 2);
  });

  test('missing Studio session makes no payment network requests', () async {
    final transport = MockClient((request) async { fail('Unexpected payment API call'); });
    final client = StudioDonationClient(tokenProvider: () async => null, client: transport);
    addTearDown(transport.close);
    addTearDown(client.dispose);
    await expectLater(client.status(), throwsStateError);
    await expectLater(client.portal(), throwsStateError);
  });

  testWidgets('focus refresh verifies monthly supporter and enables one-time gift', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1100, 1100);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    var active = false;
    final checkoutRequests = <Map<String, dynamic>>[];
    final transport = MockClient((request) async {
      if (request.url.path.endsWith('/status')) {
        return http.Response(jsonEncode({'donations_enabled': true, 'monthly_active': active}), 200);
      }
      if (request.url.path.contains('/receipts/')) {
        return http.Response(jsonEncode({'state': active ? 'paid' : 'pending', 'amount_cents': 1000,
          'currency': 'usd', 'frequency': 'monthly', 'paid_at': active ? '2026-12-02T00:25:06+00:00' : null,
          'refunded_cents': 0}), 200);
      }
      checkoutRequests.add(Map<String, dynamic>.from(jsonDecode(request.body) as Map));
      return http.Response('{"checkout_url":"https://checkout.stripe.com/c/pay/test"}', 200);
    });
    final client = StudioDonationClient(tokenProvider: () async => 'speaker-token', client: transport);
    addTearDown(transport.close);
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: Scaffold(body: SingleChildScrollView(child: Column(children: [DonationReceiptPanel(client: client), DonationsPage(client: client)])))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Monthly'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('donationCheckout')));
    await tester.tap(find.byKey(const Key('donationCheckout')));
    await tester.pumpAndSettle();
    expect(client.pending?.monthly, isTrue);
    expect(find.text('Monthly supporter'), findsNothing);
    expect(client.markCheckoutOpened(), isTrue);
    // Simulated return without verified payment: retain the original attempt.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(client.pending?.monthly, isTrue);
    active = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Monthly supporter'), findsOneWidget);
    expect(find.text('Thank you for your gift!'), findsOneWidget);
    expect(client.pending, isNotNull);
    await tester.ensureVisible(find.byKey(const Key('acknowledgeDonationReceipt')));
    await tester.tap(find.byKey(const Key('acknowledgeDonationReceipt')));
    await tester.pumpAndSettle();
    expect(client.pending, isNull);
    await tester.ensureVisible(find.byKey(const Key('donationCheckout')));
    await tester.tap(find.byKey(const Key('donationCheckout')));
    await tester.pumpAndSettle();
    expect(checkoutRequests.last['frequency'], 'one_time');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final active in [false, true]) {
    testWidgets('home and transcript prompts for monthly_active=$active', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 1000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final api = WorkspaceTestApi();
      final donations = FakeDonationClient(active: active);
      addTearDown(api.dispose);
      addTearDown(donations.dispose);
      await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: DashboardScreen(api: api, onSignOut: () {}, donationClient: donations)));
      await tester.pumpAndSettle();
      final prompt = find.byKey(const Key('donationPrompt'));
      expect(prompt, active ? findsNothing : findsOneWidget);
      if (!active) { await tester.tap(find.byKey(const Key('donationNotNow'))); await tester.pumpAndSettle(); }
      await tester.tap(find.byKey(const Key('dashboardNavTranscripts')));
      await tester.pumpAndSettle();
      expect(prompt, active ? findsNothing : findsOneWidget);
      if (!active) {
        await tester.tap(find.byKey(const Key('donationOpenPage')));
        await tester.pumpAndSettle();
        expect(find.byType(DonationsPage), findsOneWidget);
      }
    });
  }
  testWidgets('unverified supporter status fails open for app access, not solicitation', (tester) async {
    final api = WorkspaceTestApi();
    final donations = FakeDonationClient(unavailable: true);
    addTearDown(api.dispose);
    addTearDown(donations.dispose);
    await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: DashboardScreen(api: api, onSignOut: () {}, donationClient: donations)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('donationPrompt')), findsNothing);
    expect(find.byKey(const Key('dashboardNewRecording')), findsOneWidget);
    expect(find.byKey(const Key('dashboardDonate')), findsOneWidget);
    await tester.tap(find.byKey(const Key('dashboardDonate')));
    await tester.pumpAndSettle();
    expect(find.byType(DonationsPage), findsOneWidget);
    final checkout = tester.widget<FilledButton>(find.byKey(const Key('donationCheckout')));
    expect(checkout.onPressed, isNotNull);
  });
}
