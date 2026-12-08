import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../lib/features/home/dashboardScreen.dart';
import '../lib/models/studioRecording.dart';
import '../lib/services/channelApi.dart';
import '../lib/services/externalWorkflowClient.dart';
import '../lib/widgets/appTheme.dart';

const saved = StudioRecording({'channel_key': 'saved-key', 'sermon_title': 'Test recording', 'source_language': 'en'});

class WorkspaceTestApi extends ChannelApi {
  int detailCalls = 0;
  late final MockClient transport = MockClient((request) async {
    detailCalls++;
    expect(request.url.path, endsWith('/views/sermon_transcript_detail/query'));
    expect(jsonDecode(request.body)['filters'], [
      {'field': 'channel_key', 'operator': 'eq', 'value': 'saved-key'},
    ]);
    return http.Response(jsonEncode({'items': [
      {'channel_key': 'saved-key', 'source_text': 'Complete saved manuscript.'},
    ]}), 200);
  });

  @override
  late final ExternalWorkflowClient workflowClient = ExternalWorkflowClient(
    tenantTokenProvider: () async => 'test-token', client: transport);

  @override
  Future<StudioRecordingPage> queryStudioView(String viewKey, {required int limit, int offset = 0}) async =>
    const StudioRecordingPage(items: [saved], hasMore: false);

  @override
  void dispose() {
    super.dispose();
    transport.close();
  }
}

void main() {
  testWidgets('desktop reader retains workspace sidebar and returns to list', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final api = WorkspaceTestApi();
    addTearDown(api.dispose);
    await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: DashboardScreen(api: api, onSignOut: () {})));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dashboardNavTranscripts')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open transcript'));
    await tester.pumpAndSettle();
    expect(find.text('Complete saved manuscript.'), findsOneWidget);
    expect(find.byKey(const Key('downloadTranscriptPdf')), findsOneWidget);
    expect(find.ancestor(of: find.text('Complete saved manuscript.'),
      matching: find.byType(SingleChildScrollView)), findsOneWidget);
    expect(find.byKey(const Key('dashboardNavHome')), findsOneWidget);
    expect(tester.widget<ListTile>(find.byKey(const Key('dashboardNavTranscripts'))).selected, isTrue);
    expect(api.detailCalls, 1);
    expect(find.byType(Scaffold), findsOneWidget);
    await tester.tap(find.text('Back to transcripts'));
    await tester.pumpAndSettle();
    expect(find.text('Past recordings'), findsOneWidget);
    expect(api.detailCalls, 1);
    await tester.tap(find.text('Open transcript'));
    await tester.pumpAndSettle();
    expect(api.detailCalls, 2);
    await tester.tap(find.byKey(const Key('dashboardNavHome')));
    await tester.pumpAndSettle();
    expect(find.text('Complete saved manuscript.'), findsNothing);
    expect(tester.widget<ListTile>(find.byKey(const Key('dashboardNavHome'))).selected, isTrue);
  });

  testWidgets('narrow reader retains navigation drawer', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(430, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final api = WorkspaceTestApi();
    addTearDown(api.dispose);
    await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: DashboardScreen(api: api, onSignOut: () {})));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dashboardOpenMenu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dashboardNavTranscripts')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Open transcript'));
    await tester.tap(find.text('Open transcript'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('dashboardOpenMenu')), findsOneWidget);
    expect(api.detailCalls, 1);
    await tester.tap(find.byKey(const Key('dashboardOpenMenu')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('dashboardNavHome')), findsOneWidget);
  });
}
