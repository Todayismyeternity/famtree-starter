import 'package:flutter_test/flutter_test.dart';
import '../lib/models/studioRecording.dart';

void main() {
  test('full transcript only comes from the explicit source_text projection', () {
    final page = StudioRecordingPage.fromJson({'rows': [
      {'fields': {'sermon_title': 'Sermon', 'source_text': 'Complete text.', 'channel_key': 'internal'}},
      {'fields': {'sermon_title': 'Preview only', 'transcript_preview': 'Excerpt'}},
    ]}, limit: 18, offset: 0);
    expect(page.items.first.transcript, 'Complete text.');
    expect(page.items.first.preview, 'Complete text.');
    expect(page.items.last.transcript, isNull);
    expect(page.items.last.preview, 'Excerpt');
  });
}
