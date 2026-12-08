
class CaptionVersion {
  const CaptionVersion({required this.version, required this.text, required this.reason, required this.createdAt});

  final int version;
  final String text;
  final String reason;
  final String createdAt;

  factory CaptionVersion.fromJson(Map<String, dynamic> json) => CaptionVersion(
        version: (json['version'] as num?)?.toInt() ?? 1,
        text: json['text'] as String? ?? '',
        reason: json['reason'] as String? ?? '',
        createdAt: json['created_at'] as String? ?? '',
      );
}

class TranslatedCaption {
  const TranslatedCaption({required this.text, required this.version, required this.history});

  final String text;
  final int version;
  final List<CaptionVersion> history;

  bool get wasRevised => version > 1;

  factory TranslatedCaption.fromJson(Map<String, dynamic> json) => TranslatedCaption(
        text: json['text'] as String? ?? '',
        version: (json['version'] as num?)?.toInt() ?? 1,
        history: ((json['history'] as List<dynamic>?) ?? [])
            .map((item) => CaptionVersion.fromJson(Map<String, dynamic>.from(item as Map)))
            .toList(),
      );
}

class TranscriptSegment {
  const TranscriptSegment({required this.sequence, required this.sourceText, required this.createdAt, required this.captions});

  final int sequence;
  final String sourceText;
  final String createdAt;
  final Map<String, TranslatedCaption> captions;

  factory TranscriptSegment.fromJson(Map<String, dynamic> json) => TranscriptSegment(
        sequence: (json['sequence'] as num?)?.toInt() ?? 0,
        sourceText: json['source_text'] as String? ?? '',
        createdAt: json['created_at'] as String? ?? '',
        captions: (json['captions'] as Map<String, dynamic>? ?? {}).map(
          (language, value) => MapEntry(language, TranslatedCaption.fromJson(Map<String, dynamic>.from(value as Map))),
        ),
      );
}

class SermonChannel {
  const SermonChannel({
    required this.id,
    required this.title,
    required this.passage,
    required this.speaker,
    required this.sourceLanguage,
    required this.languages,
    required this.status,
    required this.segments,
    required this.listeners,
    this.translationEnabled,
  });

  final String id;
  final String title;
  final String passage;
  final String speaker;
  final String sourceLanguage;
  final List<String> languages;
  final String status;
  final List<TranscriptSegment> segments;
  final int listeners;
  final bool? translationEnabled;

  SermonChannel copyWith({String? status, List<TranscriptSegment>? segments, int? listeners}) => SermonChannel(
        id: id,
        title: title,
        passage: passage,
        speaker: speaker,
        sourceLanguage: sourceLanguage,
        languages: languages,
        status: status ?? this.status,
        segments: segments ?? this.segments,
        listeners: listeners ?? this.listeners,
        translationEnabled: translationEnabled,
      );

  factory SermonChannel.fromJson(Map<String, dynamic> json) => SermonChannel(
        id: json['channel_id'] as String? ?? '',
        title: json['title'] as String? ?? '',
        passage: json['passage'] as String? ?? '',
        speaker: json['speaker'] as String? ?? '',
        sourceLanguage: json['source_language'] as String? ?? 'en',
        languages: (json['languages'] as List<dynamic>? ?? []).map((value) => value.toString()).toList(),
        status: json['status'] as String? ?? 'live',
        segments: (json['segments'] as List<dynamic>? ?? [])
            .map((value) => TranscriptSegment.fromJson(Map<String, dynamic>.from(value as Map)))
            .toList(),
        listeners: (json['listeners'] as num?)?.toInt() ?? 0,
        translationEnabled: json['translation_enabled'] as bool?,
      );
}

const languageLabels = <String, String>{
  'en': 'English', 'es': 'Español', 'fr': 'Français', 'pt': 'Português',
  'de': 'Deutsch', 'it': 'Italiano', 'hi': 'हिन्दी', 'ru': 'Русский',
  'zh': '中文', 'ko': '한국어', 'ja': '日本語', 'vi': 'Tiếng Việt', 'id': 'Bahasa Indonesia',
};

String languageName(String code) => languageLabels[code] ?? code.toUpperCase();
