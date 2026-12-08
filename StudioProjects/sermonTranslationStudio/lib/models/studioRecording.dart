import 'recordingMetadata.dart';

/// A read-only, owner-scoped Studio Workflow View row.
/// Only approved projection fields are surfaced; internal record IDs stay opaque.
class StudioRecording {
  const StudioRecording(this.fields, {this.sessionTimingOnly = false});

  final Map<String, dynamic> fields;
  final bool sessionTimingOnly;

  /// Overlay only absent timing fields from a matching private session copy.
  /// Studio values always win and the UI explicitly identifies transient values.
  StudioRecording withSessionTiming(StudioRecording? copy) {
    if (channelKey == null || copy == null || copy.channelKey != channelKey) return this;
    final extra = <String, dynamic>{
      if (recordingStartedAt == null && copy.recordingStartedAt != null)
        'recording_started_at': copy.recordingStartedAt!.toIso8601String(),
      if (recordingEndedAt == null && copy.recordingEndedAt != null)
        'recording_ended_at': copy.recordingEndedAt!.toIso8601String(),
      if (recordingDurationSeconds == null && copy.recordingDurationSeconds != null)
        'recording_duration_seconds': copy.recordingDurationSeconds,
    };
    return extra.isEmpty ? this : StudioRecording({...fields, ...extra}, sessionTimingOnly: true);
  }

  factory StudioRecording.fromJson(Map<String, dynamic> json) {
    final nested = json['fields'] ?? json['values'] ?? json['record'] ?? json['data'];
    return StudioRecording(Map<String, dynamic>.from(nested is Map ? nested : json));
  }

  String? _text(List<String> keys) {
    for (final key in keys) {
      final value = fields[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
    return null;
  }

  String? get title => _text(const ['title', 'channel_title', 'sermon_title', 'recording_title']);
  String? get passage => _text(const ['passage', 'scripture_reference', 'reference']);
  String? get status => _text(const ['status', 'channel_status']);
  String? get sourceLanguage => _text(const ['source_language']);
  String? get createdAt => _text(const ['created_at', 'started_at', 'recorded_at']);
  String? get speaker => _text(const ['speaker_display_name', 'speaker']);
  String? get series => _text(const ['sermon_series']);
  String? get category => _text(const ['sermon_category']);
  String? get categoryLabel => recordingCategories[category] ?? category;
  String? get description => _text(const ['description']);
  String? get church => _text(const ['church_name']);
  String? get location => _text(const ['location_name']);
  DateTime? _utc(String key) {
    final value = _text([key]);
    if (value == null || !RegExp(r'(Z|[+-]\d{2}:?\d{2})$', caseSensitive: false).hasMatch(value)) return null;
    return DateTime.tryParse(value)?.toUtc();
  }
  DateTime? get recordingStartedAt => _utc('recording_started_at');
  DateTime? get recordingEndedAt => _utc('recording_ended_at');
  int? get recordingDurationSeconds {
    final raw = fields['recording_duration_seconds'];
    final value = raw is int ? raw : raw is String && RegExp(r'^\d+$').hasMatch(raw) ? int.tryParse(raw) : null;
    return value != null && value >= 0 ? value : null;
  }
  String? get preview => _text(const ['transcript_preview', 'preview', 'summary']) ?? transcript;
  // Full source text must be explicitly projected by the owner-scoped View.
  // Never treat a summary or preview as a complete manuscript.
  String? get transcript => _text(const ['source_text']);
  String? get channelKey => _text(const ['channel_key']);

  int? get segmentCount {
    final value = fields['segment_count'] ?? fields['finalized_segments'];
    if (value is num && value >= 0) return value.toInt();
    return null;
  }
}

class StudioRecordingPage {
  const StudioRecordingPage({required this.items, required this.hasMore});

  final List<StudioRecording> items;
  final bool hasMore;

  factory StudioRecordingPage.fromJson(Map<String, dynamic> response, {
    required int limit,
    required int offset,
  }) {
    final data = response['data'];
    final envelope = data is Map ? Map<String, dynamic>.from(data) : response;
    Object? rawRows;
    if (data is List) rawRows = data;
    for (final key in const ['rows', 'records', 'items', 'results']) {
      rawRows ??= envelope[key];
    }
    if (rawRows is! List) {
      throw const FormatException('Studio View did not return a recognized rows array. Check the published View query contract.');
    }
    final items = <StudioRecording>[];
    for (final row in rawRows) {
      if (row is! Map) throw const FormatException('Studio View returned a non-object recording row.');
      items.add(StudioRecording.fromJson(Map<String, dynamic>.from(row)));
    }
    final page = envelope['pagination'] is Map
        ? Map<String, dynamic>.from(envelope['pagination'] as Map)
        : response['pagination'] is Map
            ? Map<String, dynamic>.from(response['pagination'] as Map)
            : const <String, dynamic>{};
    final flag = envelope['has_more'] ?? envelope['hasMore'] ??
        response['has_more'] ?? response['hasMore'] ??
        page['has_more'] ?? page['hasMore'];
    final total = envelope['total'] ?? response['total'] ?? page['total'];
    final hasMore = flag is bool ? flag
        : total is num ? offset + items.length < total
        : items.length == limit;
    return StudioRecordingPage(items: items, hasMore: hasMore);
  }
}
