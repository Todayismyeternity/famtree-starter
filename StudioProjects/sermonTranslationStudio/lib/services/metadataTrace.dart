import 'dart:convert';
import 'package:flutter/foundation.dart';
import '../models/recordingMetadata.dart';

// Enabled in debug builds or explicitly in release builds. Never print raw
// metadata, bearer tokens, capabilities, channel links or response bodies.
const metadataTraceEnabled = kDebugMode || bool.fromEnvironment('SERMO_METADATA_TRACE');

String metadataTraceKey(Object? key) {
  if (key is! String || key.isEmpty || key.codeUnits.any((code) => code > 127)) return 'unavailable';
  var hash = 5381;
  for (final code in key.codeUnits) {
    hash = (hash * 33 + code) % 4294967296;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

Map<String, dynamic> metadataTraceShape(Map body) => {
  for (final key in descriptiveRecordingFields)
    if (body.containsKey(key)) key: _safe(key, body[key]),
};

Object? _safe(String key, Object? value) {
  if (key == 'sermon_category' && value is String && recordingCategories.containsKey(value)) return value;
  if (value is String) return {'redacted': true, 'utf8_bytes': utf8.encode(value).length, 'nonblank': value.trim().isNotEmpty};
  return value == null ? null : {'redacted': true};
}

void emitMetadataTrace(String stage, Object? key, Map<String, dynamic> data) {
  if (!metadataTraceEnabled) return;
  debugPrintSynchronously('[sermo-metadata] ${jsonEncode({'stage': stage, 'trace': metadataTraceKey(key), ...data})}');
}
