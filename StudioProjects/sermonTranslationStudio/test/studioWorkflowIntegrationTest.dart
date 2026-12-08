import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../lib/models/studioRecording.dart';
import '../lib/services/channelApi.dart';
import '../lib/services/externalWorkflowClient.dart';
import '../lib/services/studioAuthClient.dart';

void main() {
  test('Studio View pagination and approved fields are parsed without exposing record IDs', () {
    final page = StudioRecordingPage.fromJson({
      'data': {
        'rows': [
          {'title': 'Abiding in Christ', 'passage': 'John 15:1-14', 'record_id': 'internal-only'},
          {'title': 'The Good Shepherd'},
        ],
        'total': 3,
      },
    }, limit: 2, offset: 0);
    expect(page.items.length, 2);
    expect(page.items.first.title, 'Abiding in Christ');
    expect(page.items.first.passage, 'John 15:1-14');
    expect(page.hasMore, true);
    expect(page.items.first.title, isNot(contains('internal-only')));
  });

  test('Studio View query uses existing installation, verified bearer and offset', () async {
    final client = ExternalWorkflowClient(
      tenantTokenProvider: () async => 'test-id-token',
      client: MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, contains('/app-runtime/${StudioAuthClient.installationKey}/views/sermon_channel_history/query'));
        expect(request.headers.entries.any((item) =>
            item.key.toLowerCase() == 'authorization' && item.value == 'Bearer test-id-token'), true);
        expect(jsonDecode(request.body), {'limit': 18, 'offset': 18});
        return http.Response(jsonEncode({
          'rows': [{'title': 'Recording 19'}],
          'has_more': false,
        }), 200, headers: {'content-type': 'application/json'});
      }),
    );
    final page = await client.queryView('sermon_channel_history', limit: 18, offset: 18);
    expect(page.items.single.title, 'Recording 19');
    expect(page.hasMore, false);
    client.dispose();
  });

  test('Studio View request fails closed without a session token', () async {
    final client = ExternalWorkflowClient(tenantTokenProvider: () async => null,
      client: MockClient((request) async => throw StateError('Request must not be sent')));
    await expectLater(client.queryView('sermon_home_recent_channels', limit: 8),
        throwsA(isA<FreelanceRuntimeException>()));
    client.dispose();
  });

  test('A declared view grant is distinguished from a denied view', () {
    const result = StudioAuthResult(
      accessToken: 'token',
      capabilities: [
        {'resource_type': 'view', 'resource_key': 'sermon_home_recent_channels', 'action': 'query'},
      ],
    );
    expect(result.canQueryView('sermon_home_recent_channels'), true);
    expect(result.canQueryView('sermon_channel_history'), false);
    expect(const StudioAuthResult(accessToken: 'token').canQueryView('sermon_channel_history'), null);
  });
  test('Studio auth consumes only the new credential and rotates refresh', () async {
    var count = 0;
    final auth = StudioAuthClient(client: MockClient((request) async {
      final body = jsonDecode(request.body) as Map;
      count++;
      expect(body['action'], count == 1 ? 'sign_in' : 'refresh');
      if (count == 2) expect(body['studio_refresh_token'], 'refresh-1');
      return http.Response(jsonEncode({
        'authenticated': true, 'authorized': true,
        'profile': {'display_name': 'Speaker', 'email': 'speaker@example.com'},
        'studio_access_token': 'access-$count', 'studio_refresh_token': 'refresh-$count',
        'studio_expires_in': 300, 'studio_token_type': 'Bearer',
        'studio_token_issuer': StudioAuthClient.apiBaseUrl,
        'studio_token_audience': 'urn:integribyte:app-runtime:${StudioAuthClient.installationKey}',
        'id_token': 'legacy-not-used', 'capabilities': [],
      }), 200);
    }));
    final first = await auth.signIn(email: 'speaker@example.com', password: 'test');
    expect(first.accessToken, 'access-1');
    final second = await auth.refresh(first.refreshToken!);
    expect(second.accessToken, 'access-2');
    expect(second.refreshToken, 'refresh-2');
    auth.dispose();
  });

  test('Legacy-only response is rejected', () async {
    final auth = StudioAuthClient(client: MockClient((_) async =>
      http.Response(jsonEncode({'id_token': 'legacy'}), 200)));
    await expectLater(auth.signIn(email: 'speaker@example.com', password: 'test'),
        throwsA(isA<StudioAuthException>()));
    auth.dispose();
  });
  test('Recording creation sends a stable channel key, capabilities and native bearer', () async {
    final capabilities = [
      {'resource_type': 'workflow', 'resource_key': 'sermon_channels',
        'operation': 'submit', 'field_keys': ['channel_key', 'sermon_title', 'source_language']},
    ];
    final auth = StudioAuthClient(client: MockClient((request) async => http.Response(jsonEncode({
      'authenticated': true, 'authorized': true,
      'profile': {'display_name': 'Speaker', 'email': 'speaker@example.com'},
      'studio_access_token': 'native-access', 'studio_refresh_token': 'refresh',
      'studio_expires_in': 300, 'studio_token_type': 'Bearer',
      'studio_token_issuer': StudioAuthClient.apiBaseUrl,
      'studio_token_audience': 'urn:integribyte:app-runtime:${StudioAuthClient.installationKey}',
      'capabilities': capabilities,
    }), 200)));
    final keys = <String>[];
    final archiveMethods = <String>[];
    final api = ChannelApi(baseUrl: 'http://localhost:8099', studioAuth: auth,
      client: MockClient((request) async {
        expect(request.headers.entries.any((entry) => entry.key.toLowerCase() == 'authorization' &&
          entry.value == 'Bearer native-access'), true);
        if (request.url.path.endsWith('/archive')) {
          expect(request.method, anyOf('GET', 'POST'));
          if (request.method == 'POST') expect(jsonDecode(request.body), isEmpty);
          archiveMethods.add(request.method);
          return http.Response('{"enabled":true,"pending":0}', 200);
        }
        expect(request.url.path, '/api/channels');
        expect(request.method, 'POST');
        final body = jsonDecode(request.body) as Map;
        final key = body['channel_key'] as String;
        expect(key, matches(RegExp(r'^[A-Za-z0-9_-]{20,64}$')));
        expect(body['capabilities'], capabilities);
        keys.add(key);
        if (keys.length == 1) return http.Response('{"detail":"Retry same recording"}', 502);
        return http.Response(jsonEncode({'channel': {'channel_id': key, 'title': body['title']}}), 201);
      }));
    addTearDown(api.dispose);
    expect(await api.login(email: 'speaker@example.com', password: 'test'), true);
    Future<CreatedChannel> create() => api.createChannel(title: 'Integration test', passage: '',
      speaker: 'Speaker', sourceLanguage: 'en');
    await expectLater(create(), throwsA(isA<ChannelApiException>()));
    final first = await create();
    expect(keys[1], keys[0]);
    expect(await api.currentSpeakerToken(), 'native-access');
    expect((await api.archiveStatus(first.channel.id))['pending'], 0);
    expect((await api.archiveStatus(first.channel.id, retry: true))['pending'], 0);
    expect(archiveMethods, ['GET', 'POST']);
    await create();
    expect(keys[2], isNot(keys[1]));
  });
}
