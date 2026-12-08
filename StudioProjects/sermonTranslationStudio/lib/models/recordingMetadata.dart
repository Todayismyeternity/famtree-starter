const recordingCategories = <String, String>{
  'sermon': 'Sermon', 'bible_study': 'Bible study', 'devotional': 'Devotional',
  'evangelistic': 'Evangelistic', 'teaching': 'Teaching', 'other': 'Other',
};

const descriptiveRecordingFields = <String>{'sermon_series', 'sermon_category',
  'description', 'church_name', 'location_name'};
const recordingMetadataFields = <String>{...descriptiveRecordingFields,
  'recording_started_at', 'recording_ended_at', 'recording_duration_seconds'};

/// Returns null when field-level grants cannot be verified from this envelope.
/// Studio remains authoritative; this never grants access by itself.
Set<String>? recordingFieldGrants(Object? capabilities, String resource, String key, String operation) {
  final entries = capabilities is List ? capabilities : capabilities is Map ? capabilities['grants'] : null;
  if (entries is! List) return null;
  final fields = <String>{};
  var matched = false;
  for (final entry in entries) {
    if (entry is! Map) continue;
    final type = entry['resource_type'] ?? entry['resource_kind'] ?? entry['type'];
    final name = entry['resource_key'] ?? entry['view_key'] ?? entry['key'];
    final action = entry['operation'] ?? entry['action'] ?? entry['permission'];
    final actions = entry['actions'] ?? entry['permissions'];
    if (!(type == resource || resource == 'view' && type == 'workflow_view') || name != key ||
        !(action == operation || actions is List && actions.contains(operation))) continue;
    matched = true;
    final allowed = entry['field_keys'];
    if (allowed is! List) return null;
    fields.addAll(allowed.whereType<String>());
  }
  return matched ? fields : null;
}
