import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/features/account/accountPage.dart';
import '../lib/features/account/accountUsagePanel.dart';
import '../lib/services/channelApi.dart';
import '../lib/services/recordingPreferences.dart';
import '../lib/widgets/appTheme.dart';

class _AccountApi extends ChannelApi {
  _AccountApi({this.local = false});
  final bool local;
  int additions = 0;
  @override String? get studioEmail => 'speaker@example.test';
  @override bool get isLocalFrontend => local;
  @override Future<Map<String, dynamic>> accountUsage() async => {
    'credit_settlement_enabled': true,
    'credit_balance_available': true,
    'test_credit_topups_enabled': true,
    'usage_complete': false,
    'translation_usage_missing': 12,
    'credit_balance': {'available_credits': '9.900000000000', 'total_credits_consumed': '0.100000000000', 'total_transcription_seconds': '60'},
  };
  @override Future<Map<String, dynamic>> addTestCredits(String amount, String requestId) async {
    additions++; return {};
  }
}

void main() {
  test('Recording defaults isolated by signed-in identity', () {
    const saved = RecordingPreferences(language: 'es', microphone: 'device-a', reduceNoise: false);
    saved.save('first@example.test');
    expect(RecordingPreferences.load('FIRST@example.test').language, 'es');
    expect(RecordingPreferences.load('first@example.test').microphone, 'device-a');
    expect(RecordingPreferences.load('first@example.test').reduceNoise, false);
    expect(RecordingPreferences.load('other@example.test').language, 'en');
    expect(RecordingPreferences.load(null).microphone, '');
  });
  testWidgets('Account exposes credit purchases without exposing technical usage', (tester) async {
    final api = _AccountApi();
    addTearDown(api.dispose);
    await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: Scaffold(body: SingleChildScrollView(child: AccountPage(api: api)))));
    await tester.pumpAndSettle();
    expect(find.text('Edit profile'), findsNothing);
    expect(find.text('Change email'), findsNothing);
    expect(find.text('Account security'), findsNothing);
    expect(find.text('Manage subscription'), findsNothing);
    expect(find.text('Translation requests'), findsNothing);
    expect(find.text('Translation input tokens'), findsNothing);
    expect(find.text('Available credits'), findsOneWidget);
    expect(find.text(r'$9.90'), findsOneWidget);
    expect(find.text('Add credits'), findsOneWidget);
    final button = tester.widget<FilledButton>(find.ancestor(of: find.text('Add credits'), matching: find.byWidgetPredicate((widget) => widget is FilledButton)));
    expect(button.onPressed, isNotNull);
    expect(api.additions, 0);
    expect(tester.takeException(), isNull);
  });
  testWidgets('Local test top-up remains available', (tester) async {
    final api = _AccountApi(local: true);
    addTearDown(api.dispose);
    await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: Scaffold(body: SingleChildScrollView(child: AccountUsagePanel(api: api)))));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Add test credits'));
    await tester.tap(find.text('Add test credits'));
    await tester.pumpAndSettle();
    expect(api.additions, 1);
  });
}
