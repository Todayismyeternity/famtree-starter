import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../lib/features/transcripts/studioTranscriptScreen.dart';
import '../lib/models/studioRecording.dart';
import '../lib/services/externalWorkflowClient.dart';

void main() {
  test('detail uses exact filter, native bearer, and complete source_text', () async {
    final client = ExternalWorkflowClient(installationKey: 'test-installation',
      tenantTokenProvider: () async => 'studio-access',
      client: MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/api/v1/app-runtime/test-installation/views/sermon_transcript_detail/query');
        expect(request.headers.entries.any((e) => e.key.toLowerCase() == 'authorization' && e.value == 'Bearer studio-access'), isTrue);
        expect(jsonDecode(request.body), {'limit': 1, 'offset': 0, 'filters': [
          {'field': 'channel_key', 'operator': 'eq', 'value': 'selected-key'},
        ]});
        return http.Response(jsonEncode({'items': [{'channel_key': 'selected-key',
          'sermon_title': 'Sermon', 'source_text': 'First paragraph.\n\nSecond paragraph.'}]}), 200);
      }));
    addTearDown(client.dispose);
    final result = await client.queryTranscriptDetail('selected-key');
    expect(result?.transcript, 'First paragraph.\n\nSecond paragraph.');
  });

  test('list query remains unfiltered', () async {
    final client = ExternalWorkflowClient(tenantTokenProvider: () async => 'studio-access',
      client: MockClient((request) async {
        expect(jsonDecode(request.body), {'limit': 18, 'offset': 0});
        return http.Response('{"items":[{"channel_key":"selected-key","sermon_title":"Sermon"}]}', 200);
      }));
    addTearDown(client.dispose);
    final result = await client.queryView('sermon_channel_history', limit: 18);
    expect(result.items.single.channelKey, 'selected-key');
    expect(result.items.single.transcript, isNull);
  });

  test('empty result does not fabricate a transcript', () async {
    final client = ExternalWorkflowClient(tenantTokenProvider: () async => 'studio-access',
      client: MockClient((_) async => http.Response('{"items":[]}', 200)));
    addTearDown(client.dispose);
    expect(await client.queryTranscriptDetail('selected-key'), isNull);
  });

  test('detail without key or token fails before transport', () async {
    final client = ExternalWorkflowClient(tenantTokenProvider: () async => null,
      client: MockClient((_) async => throw StateError('Unexpected request')));
    addTearDown(client.dispose);
    await expectLater(client.queryTranscriptDetail(''), throwsA(isA<FreelanceRuntimeException>().having((e) => e.statusCode, 'status', 400)));
    await expectLater(client.queryTranscriptDetail('selected-key'), throwsA(isA<FreelanceRuntimeException>().having((e) => e.statusCode, 'status', 401)));
  });

  test('Studio grant denial remains an error', () async {
    final client = ExternalWorkflowClient(tenantTokenProvider: () async => 'studio-access',
      client: MockClient((_) async => http.Response('{"detail":"Grant denied"}', 403)));
    addTearDown(client.dispose);
    await expectLater(client.queryTranscriptDetail('selected-key'), throwsA(isA<FreelanceRuntimeException>().having((e) => e.statusCode, 'status', 403)));
  });

  test('rejects a mismatched returned recording key', () async {
    final client = ExternalWorkflowClient(tenantTokenProvider: () async => 'studio-access',
      client: MockClient((_) async => http.Response('{"items":[{"channel_key":"different-key","source_text":"Not requested"}]}', 200)));
    addTearDown(client.dispose);
    await expectLater(client.queryTranscriptDetail('selected-key'), throwsA(isA<FreelanceRuntimeException>()));
  });

  testWidgets('reader queries once and displays the complete manuscript', (tester) async {
    var calls = 0;
    await tester.pumpWidget(MaterialApp(home: StudioTranscriptScreen(
      recording: const StudioRecording({'channel_key': 'selected-key', 'sermon_title': 'Sermon'}),
      loadDetail: (key) async {
        calls++;
        expect(key, 'selected-key');
        return const StudioRecording({'source_text': 'Saved manuscript.'});
      },
    )));
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('Saved manuscript.'), findsOneWidget);
    expect(find.byTooltip('Copy transcript'), findsOneWidget);
  });
}
