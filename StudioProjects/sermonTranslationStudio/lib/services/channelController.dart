import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/channelModel.dart';
import 'channelApi.dart';
import 'liveTranscriptText.dart';

class ChannelController extends ChangeNotifier {
  ChannelController(this.api, this.channelId, {this.isSpeaker = false});

  final ChannelApi api;
  final String channelId;
  final bool isSpeaker;
  SermonChannel? channel;
  bool connected = false;
  bool channelUnavailable = false;
  String? error;
  String? partialText;
  String? transcriptionStatus;
  int audioFinalizedRevision = 0;
  String? listenerTranslationError;
  String? _sentLanguage;
  bool _connecting = false;
  String get liveTranscriptText => composeLiveTranscript(channel, partialText);
  String selectedLanguage = 'es';
  WebSocketChannel? _socket;
  StreamSubscription<dynamic>? _subscription;
  Timer? _retry;
  bool _closed = false;

  Future<void> start() async {
    await refresh();
    if (!_closed && !channelUnavailable) await _connect();
  }

  Future<void> _connect() async {
    if (_closed || channelUnavailable || _connecting || connected || channel?.status == 'ended') return;
    _connecting = true;
    try {
      await _subscription?.cancel();
      await _socket?.sink.close();
      if (_closed || channelUnavailable) return;
      final token = isSpeaker ? await api.currentSpeakerToken() : null;
      if (_closed || channelUnavailable) return;
      if (isSpeaker && token == null) throw StateError('Studio speaker session unavailable. Sign in again.');
      final socket = WebSocketChannel.connect(api.socketUri(channelId));
      _socket = socket;
      _subscription = socket.stream.listen((event) {
        if (identical(_socket, socket)) _handleEvent(event);
      }, onError: (Object exception) {
        if (identical(_socket, socket)) _lostConnection(exception.toString());
      }, onDone: () { if (identical(_socket, socket)) _lostConnection('WebSocket disconnected'); });
      await socket.ready;
      if (_closed || channelUnavailable || !identical(_socket, socket)) return;
      _sentLanguage = selectedLanguage;
      socket.sink.add(jsonEncode({
        'type': 'hello', 'role': isSpeaker ? 'speaker' : 'listener',
        'language': selectedLanguage,
        if (isSpeaker) 'access_token': token,
      }));
    } catch (exception) {
      _lostConnection(exception.toString());
    } finally {
      _connecting = false;
    }
  }

  Future<void> reconnect() async {
    if (_closed || channelUnavailable || connected || _connecting || channel?.status == 'ended') return;
    _retry?.cancel();
    await refresh();
    await _connect();
  }

  void _markUnavailable([String? message]) {
    if (_closed || channelUnavailable) return;
    channelUnavailable = true;
    connected = false;
    channel = null;
    error = message ?? 'This recording is no longer available. '
        'The speaker can start a new recording and share its new QR link.';
    _retry?.cancel();
    _subscription?.cancel();
    _socket?.sink.close();
    notifyListeners();
  }

  void _lostConnection(String message) {
    if (_closed || channelUnavailable) return;
    if (channel?.status == 'ended') {
      connected = false;
      _retry?.cancel();
      notifyListeners();
      return;
    }
    connected = false;
    error = message;
    notifyListeners();
    _retry?.cancel();
    // Check existence before every retry. A restarted backend has an empty
    // in-memory store, and repeatedly upgrading a stale channel is pointless.
    _retry = Timer(const Duration(seconds: 2), () async {
      if (_closed || channelUnavailable) return;
      await refresh();
      if (!_closed && !channelUnavailable) await _connect();
    });
  }

  void _handleEvent(dynamic incoming) {
    if (_closed) return;
    try {
      final message = jsonDecode(incoming as String) as Map<String, dynamic>;
      final kind = message['type'];
      if (kind == 'channel_unavailable') {
        _markUnavailable(message['message']?.toString());
        return;
      }
      if (kind == 'snapshot') {
        final incomingChannel = SermonChannel.fromJson(Map<String, dynamic>.from(message['channel'] as Map));
        channel = isSpeaker ? incomingChannel : _mergeListenerSnapshot(incomingChannel);
        connected = true;
        _retry?.cancel();
        error = null;
        if (!isSpeaker && channel?.status == 'ended') partialText = null;
        if (!isSpeaker && _sentLanguage != selectedLanguage) _sendListenerLanguage();
      } else if (kind == 'segment_added' || kind == 'segment_updated') {
        final changed = TranscriptSegment.fromJson(Map<String, dynamic>.from(message['segment'] as Map));
        final current = channel;
        if (current != null) {
          final rows = List<TranscriptSegment>.from(current.segments);
          final at = rows.indexWhere((row) => row.sequence == changed.sequence);
          if (at == -1) { rows.add(changed); rows.sort((a, b) => a.sequence.compareTo(b.sequence)); }
          else { rows[at] = isSpeaker ? changed : _mergeSegment(rows[at], changed); }
          channel = current.copyWith(segments: rows);
        }
        if (kind == 'segment_added') partialText = null;
        if (!isSpeaker && kind == 'segment_updated' && changed.captions[selectedLanguage]?.text.trim().isNotEmpty == true) {
          listenerTranslationError = null;
          debugPrint('[sermo-listener] translated_caption sequence=${changed.sequence} language=$selectedLanguage');
        }
      } else if (kind == 'presence') {
        final current = channel;
        if (current != null) channel = current.copyWith(listeners: (message['listeners'] as num?)?.toInt() ?? 0);
      } else if (kind == 'status') {
        final current = channel;
        if (current != null) channel = current.copyWith(status: message['status'] as String? ?? current.status);
        if (!isSpeaker && channel?.status == 'ended') partialText = null;
      } else if (kind == 'transcription_status') {
        if (message['stage'] == 'openai_ready') transcriptionStatus = 'Speech recognition connected';
        if (message['stage'] == 'audio_detected') transcriptionStatus = 'Microphone audio detected · recognizing speech';
        if (message['stage'] == 'audio_finalized') {
          audioFinalizedRevision++;
          partialText = null;
          transcriptionStatus = 'Microphone stopped';
          // The final REST snapshot repairs a missed caption update without
          // discarding newer versions already received over the WebSocket.
          if (!isSpeaker) unawaited(refresh());
        }
      } else if (kind == 'source_partial') {
        final text = message['text']?.toString().trim() ?? '';
        partialText = text.isEmpty ? null : text;
        if (text.isNotEmpty) transcriptionStatus = 'Speech recognized · updating live captions';
      } else if (kind == 'transcription_error') {
        error = message['message']?.toString() ?? 'Microphone transcription failed';
        transcriptionStatus = 'Transcription error';
      } else if (kind == 'translation_error' && !isSpeaker) {
        if (message['language'] == selectedLanguage) listenerTranslationError = message['message']?.toString() ?? 'Translation temporarily unavailable. Showing original speech.';
      } else if (kind == 'error') {
        error = message['message']?.toString();
      }
      notifyListeners();
    } catch (exception) {
      error = 'Invalid live event: $exception';
      notifyListeners();
    }
  }

  /// Send the microphone button state over the existing speaker socket.
  /// This logs a Start speaking click even if browser getUserMedia fails before
  /// the separate microphone WebSocket can open.
  void reportMicStage(String stage) {
    if (!isSpeaker || _closed) return;
    if (stage == 'mic_button_start') transcriptionStatus = 'Opening browser microphone';
    if (stage == 'mic_button_stop') transcriptionStatus = 'Finishing speech transcription';
    if (stage == 'mic_started') transcriptionStatus = 'Microphone capture started';
    if (stage == 'mic_failed') transcriptionStatus = 'Microphone startup failed';
    if (stage == 'mic_stopped') transcriptionStatus = 'Microphone stopped';
    debugPrint('[sermon-mic] speaker stage=$stage connected=$connected');
    if (connected) {
      _socket?.sink.add(jsonEncode({'type': 'speaker_debug', 'stage': stage}));
    }
    notifyListeners();
  }

  void setLanguage(String language) {
    if (isSpeaker || language == selectedLanguage) return;
    selectedLanguage = language;
    listenerTranslationError = null;
    if (connected) _sendListenerLanguage();
    notifyListeners();
  }

  void _sendListenerLanguage() {
    _socket?.sink.add(jsonEncode({'type': 'select_language', 'language': selectedLanguage}));
    _sentLanguage = selectedLanguage;
  }

  // Merge by sequence and caption version so a snapshot or a translation
  // arriving out of order cannot erase finalized words or newer corrections.
  TranscriptSegment _mergeSegment(TranscriptSegment prior, TranscriptSegment incoming) {
    final captions = Map<String, TranslatedCaption>.of(prior.captions);
    incoming.captions.forEach((language, caption) {
      if ((captions[language]?.version ?? 0) <= caption.version) captions[language] = caption;
    });
    return TranscriptSegment(sequence: incoming.sequence, sourceText: incoming.sourceText,
      createdAt: incoming.createdAt, captions: captions);
  }

  SermonChannel _mergeListenerSnapshot(SermonChannel incoming) {
    final prior = channel;
    if (prior == null || prior.id != incoming.id) return incoming;
    final rows = {for (final segment in prior.segments) segment.sequence: segment};
    for (final segment in incoming.segments) {
      final existing = rows[segment.sequence];
      rows[segment.sequence] = existing == null ? segment : _mergeSegment(existing, segment);
    }
    final ordered = rows.values.toList()..sort((a, b) => a.sequence.compareTo(b.sequence));
    return incoming.copyWith(segments: ordered, status: prior.status == 'ended' ? 'ended' : incoming.status);
  }

  Future<void> refresh() async {
    try {
      final latest = await api.getChannel(channelId);
      if (_closed) return;
      channel = isSpeaker ? latest : _mergeListenerSnapshot(latest);
      notifyListeners();
    } catch (exception) {
      if (_closed) return;
      if (exception is ChannelApiException && exception.statusCode == 410 && channel != null) {
        channel = channel!.copyWith(status: 'ended', listeners: 0);
        connected = false;
        error = null;
        _retry?.cancel();
        notifyListeners();
        return;
      }
      if (exception is ChannelApiException && (exception.statusCode == 404 || exception.statusCode == 410)) {
        _markUnavailable();
        return;
      }
      error = exception.toString();
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _closed = true;
    _retry?.cancel();
    _subscription?.cancel();
    _socket?.sink.close();
    super.dispose();
  }
}
