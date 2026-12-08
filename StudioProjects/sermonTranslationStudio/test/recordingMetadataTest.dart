import 'package:flutter_test/flutter_test.dart';
import '../lib/models/recordingMetadata.dart';
import '../lib/models/studioRecording.dart';

void main() {
  test('approved categories and field grants are exact', () {
    expect(recordingCategories.keys, ['sermon', 'bible_study', 'devotional', 'evangelistic', 'teaching', 'other']);
    final caps = {'grants': [
      {'resource_type': 'workflow', 'resource_key': 'sermon_channels', 'operation': 'submit', 'field_keys': ['sermon_series']},
      {'resource_type': 'view', 'resource_key': 'sermon_channel_history', 'operation': 'query', 'field_keys': ['sermon_category']},
    ]};
    expect(recordingFieldGrants(caps, 'workflow', 'sermon_channels', 'submit'), {'sermon_series'});
    expect(recordingFieldGrants(caps, 'view', 'sermon_channel_history', 'query'), {'sermon_category'});
    expect(recordingFieldGrants(caps, 'view', 'sermon_transcript_detail', 'query'), isNull);
  });
  test('historical and new Studio rows parse without inventing timing', () {
    const old = StudioRecording({'sermon_title': 'Old sermon'});
    expect(old.category, isNull);
    expect(old.recordingDurationSeconds, isNull);
    final row = StudioRecording.fromJson({'fields': {
      'channel_key': 'abc', 'sermon_series': 'Abiding', 'sermon_category': 'bible_study',
      'description': 'Message', 'church_name': 'Church', 'location_name': 'Amarillo',
      'recording_started_at': '2026-12-08T10:00:00-06:00',
      'recording_ended_at': '2026-12-08T17:00:00Z', 'recording_duration_seconds': 1800,
    }});
    expect(row.series, 'Abiding');
    expect(row.categoryLabel, 'Bible study');
    expect(row.description, 'Message');
    expect(row.church, 'Church');
    expect(row.location, 'Amarillo');
    expect(row.recordingStartedAt, DateTime.utc(2026, 12, 8, 16));
    expect(row.recordingEndedAt, DateTime.utc(2026, 12, 8, 17));
    expect(row.recordingDurationSeconds, 1800);
    expect(const StudioRecording({'recording_duration_seconds': -1}).recordingDurationSeconds, isNull);
    expect(const StudioRecording({'recording_duration_seconds': 1.5}).recordingDurationSeconds, isNull);
    expect(const StudioRecording({'recording_started_at': '2026-12-08T10:00:00'}).recordingStartedAt, isNull);
  });
  test('session timing is labeled and cannot override persisted timing or cross records', () {
    const saved = StudioRecording({'channel_key': 'abc', 'recording_duration_seconds': 42});
    const copy = StudioRecording({'channel_key': 'abc', 'recording_duration_seconds': 50,
      'recording_started_at': '2026-12-08T16:00:00Z'});
    final merged = saved.withSessionTiming(copy);
    expect(merged.sessionTimingOnly, isTrue);
    expect(merged.recordingDurationSeconds, 42);
    expect(merged.recordingStartedAt, DateTime.utc(2026, 12, 8, 16));
    expect(saved.withSessionTiming(const StudioRecording({'channel_key': 'other', 'recording_duration_seconds': 100})), same(saved));
    expect(saved.recordingStartedAt, isNull);
  });
}
