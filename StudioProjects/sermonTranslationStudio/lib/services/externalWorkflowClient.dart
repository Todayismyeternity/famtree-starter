import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/studioRecording.dart';
import 'studioAuthClient.dart';
import '../config/sermoBrand.dart';

/// Owner-scoped Studio reads; privileged deletion is delegated to Sermo backend.
/// Live channels and microphone WebSockets remain exclusively in ChannelApi.
class ExternalWorkflowClient {
  ExternalWorkflowClient({
    this.apiBaseUrl = StudioAuthClient.apiBaseUrl,
    this.installationKey = StudioAuthClient.installationKey,
    required Future<String?> Function() tenantTokenProvider,
    http.Client? client,
    Future<Map<String, dynamic>> Function(String)? deleteViaBackend,
  }) : _deleteViaBackend = deleteViaBackend,
       _tenantTokenProvider = tenantTokenProvider,
       _client = client ?? http.Client(),
       _ownsClient = client == null;

  final String apiBaseUrl;
  final String installationKey;
  final Future<String?> Function() _tenantTokenProvider;
  final http.Client _client;
  final bool _ownsClient;
  final Future<Map<String, dynamic>> Function(String)? _deleteViaBackend;
  final Set<String> _deleting = {};

  Future<void> deleteTranscript(String channelKey) async {
    final execute = _deleteViaBackend;
    if (execute == null) throw const FreelanceRuntimeException(503, 'Transcript deletion is unavailable.');
    if (!_deleting.add(channelKey)) throw const FreelanceRuntimeException(409, 'Deletion is already processing.');
    try {
      final receipt = await execute(channelKey);
      if (receipt['deleted'] != true || !const {'deleted', 'duplicate'}.contains(receipt['status'])) {
        throw const FreelanceRuntimeException(502, 'Deletion was not confirmed. Retry the same recording.');
      }
    } finally {
      _deleting.remove(channelKey);
    }
  }

  static const transcriptDetailView = 'sermon_transcript_detail';

  /// Studio enforces the live resource grant and authenticated parent ownership.
  Future<StudioRecording?> queryTranscriptDetail(String channelKey) async {
    final result = await queryView(transcriptDetailView, limit: 1, channelKey: channelKey);
    if (result.items.isEmpty) return null;
    if (result.items.length != 1) {
      throw const FreelanceRuntimeException(502, 'Studio returned more than one transcript detail row.');
    }
    final recording = result.items.single;
    if (recording.channelKey != null && recording.channelKey != channelKey) {
      throw const FreelanceRuntimeException(502, 'Studio returned a transcript for a different recording.');
    }
    return recording;
  }

  Future<StudioRecordingPage> queryView(String viewKey, {required int limit, int offset = 0, String? channelKey}) async {
    if (!const {'sermon_home_recent_channels', 'sermon_channel_history', transcriptDetailView}.contains(viewKey)) {
      throw const FreelanceRuntimeException(400, 'This Studio View is not enabled for ${SermoBrand.name}.');
    }
    if (limit < 1 || limit > 100 || offset < 0) {
      throw const FreelanceRuntimeException(400, 'Invalid Studio View pagination.');
    }
    final isDetail = viewKey == transcriptDetailView;
    if (isDetail && (channelKey == null || channelKey.trim().isEmpty || limit != 1 || offset != 0)) {
      throw const FreelanceRuntimeException(400, 'A recording key and single-row query are required for transcript detail.');
    }
    if (!isDetail && channelKey != null) {
      throw const FreelanceRuntimeException(400, 'Recording filters are only supported by the transcript detail View.');
    }
    final body = <String, dynamic>{'limit': limit, 'offset': offset,
      if (isDetail) 'filters': [{'field': 'channel_key', 'operator': 'eq', 'value': channelKey}],
    };
    final token = await _tenantTokenProvider();
    if (token == null || token.trim().isEmpty) {
      throw const FreelanceRuntimeException(401, 'Your Studio session has expired. Sign out and sign in again.');
    }
    final uri = Uri.parse('${apiBaseUrl.replaceFirst(RegExp(r"/+$"), "")}'
        '/api/v1/app-runtime/${Uri.encodeComponent(installationKey)}'
        '/views/${Uri.encodeComponent(viewKey)}/query');
    late final http.Response response;
    try {
      response = await _client.post(uri, headers: {
        'Accept': 'application/json',
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      }, body: jsonEncode(body))
          .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      throw const FreelanceRuntimeException(408, 'Studio recording request timed out.');
    } catch (error) {
      throw FreelanceRuntimeException(503, 'Could not query Studio recordings: $error');
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      throw FreelanceRuntimeException(response.statusCode, 'Studio returned invalid JSON for its recording View.');
    }
    if (decoded is! Map) {
      throw const FreelanceRuntimeException(502, 'Studio returned an unexpected recording View response.');
    }
    final data = Map<String, dynamic>.from(decoded);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final detail = data['detail'];
      final message = detail is String ? detail
          : detail is Map && detail['message'] is String ? detail['message'] as String
          : response.statusCode == 403
              ? 'The ${SermoBrand.name} installation does not have query access to this Studio View.'
              : 'Studio rejected the recording request.';
      throw FreelanceRuntimeException(response.statusCode, message);
    }
    try {
      return StudioRecordingPage.fromJson(data, limit: limit, offset: offset);
    } on FormatException catch (error) {
      throw FreelanceRuntimeException(502, error.message);
    }
  }

  void dispose() {
    if (_ownsClient) _client.close();
  }
}

class FreelanceRuntimeException implements Exception {
  const FreelanceRuntimeException(this.statusCode, this.message);
  final int statusCode;
  final String message;

  @override
  String toString() => message;
}
