import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/models/channelModel.dart';
import '../lib/services/listenerLink.dart';
import '../lib/services/projectionCaptionText.dart';
import '../lib/features/listener/projectionScreen.dart';

SermonChannel channel(List<TranscriptSegment> segments) => SermonChannel(
  id: 'public-test-channel', title: 'Test', passage: '', speaker: '', sourceLanguage: 'en',
  languages: const ['en', 'es'], status: 'live', segments: segments, listeners: 0);
TranscriptSegment segment(int sequence, String source, [String? translation]) => TranscriptSegment(
  sequence: sequence, sourceText: source, createdAt: '', captions: {
    if (translation != null) 'es': TranslatedCaption(text: translation, version: 1, history: const []),
  });
void main() {
  test('projection URL contains only the public key and mode', () {
    final uri = projectionShareUri(Uri.parse('https://example.test/?old=private#home'), 'public-key');
    expect(uri.queryParameters, {'channel': 'public-key', 'mode': 'projection'});
    expect(listenerChannelFromUri(uri), 'public-key');
    expect(isProjectionUri(uri), isTrue);
    expect(isProjectionUri(listenerShareUri(uri, 'public-key')), isFalse);
  });
  test('selected translation never leaks original speech or partials', () {
    final c = channel([segment(2, 'source two'), segment(1, 'source one', 'hola')]);
    expect(projectionCaptionText(c, 'es', partialText: 'original partial'), 'hola');
    expect(projectionCaptionText(c, 'en', partialText: 'partial'), 'source one\n\nsource two\n\npartial');
  });
  test('latest three available captions are sorted and bounded', () {
    final c = channel([segment(4,'four'),segment(1,'one'),segment(3,'three'),segment(2,'two')]);
    expect(projectionCaptionText(c, 'en'), 'two\n\nthree\n\nfour');
  });
  testWidgets('projection caption view has no controls and fits screen', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: ProjectionCaptionView(text: 'Hola', foreground: Colors.white))));
    expect(find.text('Hola'), findsOneWidget);
    expect(find.byType(IconButton), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
