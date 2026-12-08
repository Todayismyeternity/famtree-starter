import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import '../lib/features/account/creditPurchaseDialog.dart';
import '../lib/services/studioCreditPurchaseClient.dart';
import 'creditPurchaseCancellationTest.dart' show id, pendingRow, recovery, reply;

Future<void> tapVisible(WidgetTester tester, String label) async {
  final finder = find.text(label);
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Widget harness(StudioCreditPurchaseClient client, {void Function(int?)? onResult}) => MaterialApp(home: Scaffold(
  body: Builder(builder: (context) => TextButton(onPressed: () async {
    final result = await showDialog<int>(context: context, barrierDismissible: false,
      builder: (_) => CreditPurchaseDialog(client: client));
    onResult?.call(result);
  }, child: const Text('Open purchase')))));

void main() {
  testWidgets('Unquoted legacy attempt reconciles, never creates a checkout; cancellation unlocks new purchase', (tester) async {
    var state = 'pending';
    final posts = <String>[];
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/status')) return reply({'purchases_enabled': true});
      if (req.url.path.endsWith('/pending')) return reply({'purchase': state == 'pending' ? (pendingRow()
        ..remove('checkout_quote')..remove('checkout_url')) : null});
      if (req.method == 'POST') {
        posts.add(req.url.path);
        expect(req.body, isEmpty);
        if (req.url.path.endsWith('/reconcile')) return reply(recovery('pending', 'legacy_checkout_open'));
        expect(req.url.path, endsWith('/cancel'));
        state = 'expired';
        return reply(recovery(state, 'resolved'));
      }
      return reply({'state': state, 'net_credited_cents': 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await tester.pumpWidget(harness(client));
    await tapVisible(tester, 'Open purchase');
    expect(find.text('Open Stripe Checkout'), findsNothing);
    await tapVisible(tester, 'Check payment status');
    expect(posts.single, endsWith('/purchases/$id/reconcile'));
    expect(find.textContaining('earlier unpaid checkout'), findsOneWidget);
    expect(find.text('Open Stripe Checkout'), findsNothing);
    await tapVisible(tester, 'Cancel purchase');
    expect(find.text('Cancel pending purchase?'), findsOneWidget);
    await tapVisible(tester, 'Confirm cancellation');
    expect(posts.last, endsWith('/purchases/$id/cancel'));
    expect(posts, hasLength(2));
    expect(client.pending, isNull);
    expect(find.byType(CreditPurchaseDialog), findsNothing);
    await tapVisible(tester, 'Open purchase');
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
    expect(find.text('Prepare secure checkout'), findsOneWidget);
    expect(posts, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('Close offers retain or cancellation; retaining never calls a mutation', (tester) async {
    var posts = 0;
    final transport = MockClient((req) async {
      if (req.method == 'POST') posts++;
      if (req.url.path.endsWith('/status')) return reply({'purchases_enabled': false});
      if (req.url.path.endsWith('/pending')) return reply({'purchase': pendingRow()});
      return reply({'state': 'pending', 'net_credited_cents': 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await tester.pumpWidget(harness(client));
    await tapVisible(tester, 'Open purchase');
    expect(find.text(r'$11.66'), findsOneWidget);
    // Recovery remains available even when new purchases are disabled.
    expect(tester.widget<OutlinedButton>(find.ancestor(of: find.text('Cancel purchase'), matching: find.byWidgetPredicate((w) => w is OutlinedButton))).onPressed, isNotNull);
    await tapVisible(tester, 'Close');
    expect(find.text('Keep pending and close'), findsOneWidget);
    await tapVisible(tester, 'Go back');
    expect(find.byType(CreditPurchaseDialog), findsOneWidget);
    await tapVisible(tester, 'Close');
    await tapVisible(tester, 'Keep pending and close');
    expect(find.byType(CreditPurchaseDialog), findsNothing);
    expect(client.pending!.requestId, id);
    expect(client.pending!.checkoutQuote, isNull);
    expect(posts, 0);
    await tapVisible(tester, 'Open purchase');
    expect(find.text(r'$11.66'), findsOneWidget);
    expect(client.pending!.requestId, id);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('Pending cancellation disables duplicate actions and preserves unresolved purchase', (tester) async {
    final gate = Completer<http.Response>();
    var posts = 0;
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/status')) return reply({'purchases_enabled': true});
      if (req.url.path.endsWith('/pending')) return reply({'purchase': pendingRow()});
      if (req.method == 'POST') { posts++; return gate.future; }
      return reply({'state': 'pending', 'net_credited_cents': 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await tester.pumpWidget(harness(client));
    await tapVisible(tester, 'Open purchase');
    await tapVisible(tester, 'Cancel purchase');
    await tester.tap(find.text('Confirm cancellation'));
    await tester.pumpAndSettle();
    expect(tester.widget<OutlinedButton>(find.ancestor(of: find.text('Cancel purchase'), matching: find.byWidgetPredicate((w) => w is OutlinedButton))).onPressed, isNull);
    expect(tester.widget<TextButton>(find.ancestor(of: find.text('Check payment status'), matching: find.byWidgetPredicate((w) => w is TextButton))).onPressed, isNull);
    expect(tester.widget<TextButton>(find.ancestor(of: find.text('Close'), matching: find.byWidgetPredicate((w) => w is TextButton))).onPressed, isNull);
    gate.complete(reply(recovery('pending', 'provider_payment_unresolved')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Cancellation is not confirmed.'), findsOneWidget);
    expect(find.text('Open Stripe Checkout'), findsNothing);
    expect(find.byType(CreditPurchaseDialog), findsOneWidget);
    expect(client.pending!.requestId, id);
    expect(posts, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('Already-paid cancellation returns verified credit amount instead of reporting cancellation', (tester) async {
    int? returned;
    final transport = MockClient((req) async {
      if (req.url.path.endsWith('/status')) return reply({'purchases_enabled': true});
      if (req.url.path.endsWith('/pending')) return reply({'purchase': pendingRow()});
      if (req.url.path.endsWith('/cancel')) return reply(recovery('credited', 'resolved', 1000));
      return reply({'state': 'pending', 'net_credited_cents': 0});
    });
    final client = StudioCreditPurchaseClient(tokenProvider: () async => 'test', client: transport);
    addTearDown(client.dispose); addTearDown(transport.close);
    await tester.pumpWidget(harness(client, onResult: (value) => returned = value));
    await tapVisible(tester, 'Open purchase');
    await tapVisible(tester, 'Cancel purchase');
    await tapVisible(tester, 'Confirm cancellation');
    expect(returned, 1000);
    expect(find.textContaining('Unpaid purchase closed'), findsNothing);
    expect(client.pending, isNull);
    expect(client.takeCreditedCents(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
