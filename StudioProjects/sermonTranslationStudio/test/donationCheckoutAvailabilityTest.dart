import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../lib/features/donations/donationsPage.dart';
import '../lib/services/studioDonationClient.dart';
import '../lib/widgets/appTheme.dart';

void main() {
  for (final code in [503, 401, 403, 404, 200]) {
    for (final monthly in [false, true]) {
      testWidgets('Manual checkout reaches Studio for status HTTP $code, monthly=$monthly', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1200, 1100);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        final requests = <Map<String, dynamic>>[];
        final transport = MockClient((request) async {
          if (request.url.path.endsWith('/status')) {
            return http.Response('{"donations_enabled":false,"monthly_active":false}', code);
          }
          expect(request.url.path, endsWith('/donations/checkout'));
          expect(request.method, 'POST');
          expect(request.headers['authorization'], 'Bearer test-token');
          requests.add(Map<String, dynamic>.from(jsonDecode(request.body) as Map));
          if (requests.length == 1) return http.Response('{}', 503);
          return http.Response('{"checkout_url":"https://checkout.stripe.com/c/pay/test"}', 200);
        });
        final client = StudioDonationClient(tokenProvider: () async => 'test-token', client: transport);
        addTearDown(transport.close);
        addTearDown(client.dispose);
        await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: Scaffold(body:
          SingleChildScrollView(child: DonationsPage(client: client)))));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('manualCheckoutRevision')), findsOneWidget);
        if (monthly) { await tester.tap(find.text('Monthly')); await tester.pumpAndSettle(); }
        final button = find.byKey(const Key('donationCheckout'));
        expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(requests.single['frequency'], monthly ? 'monthly' : 'one_time');
        expect(requests.single['amount_cents'], 1000);
        expect(requests.single['request_id'], matches(RegExp(r'^[a-f0-9]{48}$')));
        expect(find.textContaining('Checkout HTTP 503:'), findsOneWidget);
        expect(client.pending?.hostedUrl, isNull);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(requests.length, 2);
        expect(requests.last, requests.first);
        expect(client.pending?.hostedUrl?.host, 'checkout.stripe.com');
        expect(tester.widget<FilledButton>(find.byKey(const Key('donationOpenStripe'))).onPressed, isNotNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
