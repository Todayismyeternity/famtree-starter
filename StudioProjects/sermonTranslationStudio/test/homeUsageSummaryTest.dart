import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/features/home/homeUsageSummary.dart';
import '../lib/widgets/appTheme.dart';

void main() {
  test('uses the owner-scoped settled credit response', () {
    final usage = HomeUsageSummary.fromResponse({
      'credit_balance_available': true,
      'credit_balance': {
        'available_credits': '25.005',
        'total_credits_consumed': '4.25',
        'total_transcription_seconds': '5400',
      },
    });
    expect(usage.available, r'$25.01');
    expect(usage.consumed, r'$4.25');
    expect(usage.recordingTime, '90.00 min');
  });

  test('missing or unavailable balances are not displayed as zero', () {
    for (final response in <Map<String, dynamic>>[
      {}, {'usage_available': false}, {'credit_balance_available': true},
      {'credit_balance_available': false, 'credit_balance': {'available_credits': '10'}},
      {'credit_balance_available': true, 'credit_balance': {'available_credits': 'bad',
        'total_transcription_seconds': 'NaN', 'total_credits_consumed': 1.5}},
    ]) {
      final usage = HomeUsageSummary.fromResponse(response);
      expect(usage.available, isNull);
      expect(usage.consumed, isNull);
      expect(usage.recordingTime, isNull);
    }
  });

  test('verified zero and negative credit balance remain meaningful', () {
    final usage = HomeUsageSummary.fromResponse({'credit_balance_available': true,
      'credit_balance': {'available_credits': '-1.25', 'total_credits_consumed': '0',
        'total_transcription_seconds': 0}});
    expect(usage.available, r'-$1.25');
    expect(usage.consumed, r'$0.00');
    expect(usage.recordingTime, '0.00 min');
  });

  for (final brightness in Brightness.values) {
    testWidgets('usage panel adapts to phone and desktop (${brightness.name})', (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      var refreshes = 0;
      var accountOpens = 0;
      for (final width in [390.0, 1440.0]) {
        tester.view.physicalSize = Size(width, 1200);
        await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(brightness: brightness),
          builder: (context, child) => MediaQuery(data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(width < 400 ? 1.5 : 1)), child: child!),
          home: Scaffold(body: SingleChildScrollView(child: Padding(padding: const EdgeInsets.all(16),
            child: HomeUsagePanel(summary: const HomeUsageSummary(available: r'$25.00',
              consumed: r'$4.00'), loading: false, onRefresh: () => refreshes++,
              onAccount: () => accountOpens++))))));
        await tester.pumpAndSettle();
        expect(find.text(r'$25.00'), findsOneWidget);
        expect(find.text('Unavailable'), findsOneWidget);
        await tester.tap(find.text('Refresh'));
        await tester.tap(find.text('Manage credits'));
        expect(tester.takeException(), isNull);
      }
      expect(refreshes, 2);
      expect(accountOpens, 2);
    });
  }
}
