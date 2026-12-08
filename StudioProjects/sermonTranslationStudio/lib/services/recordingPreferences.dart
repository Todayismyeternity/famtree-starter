import 'dart:convert';
import '../models/channelModel.dart';
import 'recordingPreferenceStoreStub.dart'
    if (dart.library.html) 'recordingPreferenceStoreWeb.dart' as storage;

/// Device preferences only, never credentials. Microphone identifiers are
/// browser/origin specific and should not be synchronized across devices.
class RecordingPreferences {
  const RecordingPreferences({this.language = 'en', this.microphone = '', this.reduceNoise = true});
  final String language;
  final String microphone;
  final bool reduceNoise;
  static final Map<String, RecordingPreferences> _session = {};

  static String? _key(String? email) {
    final owner = email?.trim().toLowerCase();
    return owner == null || owner.isEmpty ? null : 'sermonHearing.recording.v1.$owner';
  }

  static RecordingPreferences load(String? email) {
    final key = _key(email);
    if (key == null) return const RecordingPreferences();
    if (_session.containsKey(key)) return _session[key]!;
    try {
      final raw = storage.readPreference(key);
      if (raw == null) return const RecordingPreferences();
      final data = jsonDecode(raw);
      if (data is! Map) return const RecordingPreferences();
      return RecordingPreferences(
        language: languageLabels.containsKey(data['language']) ? data['language'] as String : 'en',
        microphone: data['microphone'] is String ? data['microphone'] as String : '',
        reduceNoise: data['reduce_noise'] is bool ? data['reduce_noise'] as bool : true,
      );
    } catch (_) { return const RecordingPreferences(); }
  }

  bool save(String? email) {
    final key = _key(email);
    if (key == null) return false;
    _session[key] = this;
    return storage.writePreference(key, jsonEncode({
      'language': language, 'microphone': microphone, 'reduce_noise': reduceNoise,
    }));
  }
}
