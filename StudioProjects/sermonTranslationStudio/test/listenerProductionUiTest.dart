import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../lib/features/listener/listenerScreen.dart';
import '../lib/models/channelModel.dart';
import '../lib/widgets/appTheme.dart';
import '../lib/widgets/commonWidgets.dart';
import '../lib/services/listenerTranscriptText.dart';

const spanish = TranslatedCaption(text: 'La vid verdadera.', version: 1, history: []);
const channel = SermonChannel(id: 'test', title: 'Sunday Morning', passage: 'John 15', speaker: 'Speaker',
  sourceLanguage: 'en', languages: ['en', 'es'], status: 'live', listeners: 1, translationEnabled: true,
  segments: [
    TranscriptSegment(sequence: 1, sourceText: 'The true vine.', createdAt: '', captions: {'es': spanish}),
    TranscriptSegment(sequence: 2, sourceText: 'Pending English text.', createdAt: '', captions: {}),
  ]);

Future<void> renderListener(WidgetTester tester, Size size, {String initialLanguage = 'es', bool connected = true, bool initialFollow = true, VoidCallback? onDownload, VoidCallback? onSpeakerSignIn, VoidCallback? onHome}) async {
  await tester.binding.setSurfaceSize(size);
  final scroll = ScrollController();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    scroll.dispose();
    await tester.binding.setSurfaceSize(null);
  });
  var language = initialLanguage;
  var follow = initialFollow;
  var readingSize = 22.0;
  await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(),
    builder: (context, child) => SermoNavigation(onHome: onHome ?? () {},
      onSpeakerSignIn: onSpeakerSignIn ?? () {}, child: child!),
    home: Scaffold(body: SafeArea(child:
    StatefulBuilder(builder: (context, setState) => ListenerReadingView(channel: channel,
      language: language, connected: connected, partialText: 'Interim English text.',
      follow: follow, readingSize: readingSize, scroll: scroll,
      onLanguageChanged: (value) => setState(() => language = value),
      onFollowChanged: (value) => setState(() => follow = value),
      onReadingSizeChanged: (value) => setState(() => readingSize = value), onRetry: () {},
      onDownload: onDownload ?? () {},
    )),
  ))));
  await tester.pumpAndSettle();
}

void main() {
  for (final size in [const Size(320, 568), const Size(390, 844), const Size(667, 320), const Size(1440, 900)]) {
    testWidgets('Translation-only view fits $size', (tester) async {
      await renderListener(tester, size);
      expect(tester.takeException(), isNull);
      expect(find.text('La vid verdadera.'), findsOneWidget);
      expect(find.text('The true vine.'), findsNothing);
      expect(find.text('Pending English text.'), findsNothing);
      expect(find.text('Interim English text.'), findsNothing);
      expect(find.byTooltip('Text size'), findsOneWidget);
      expect(find.byKey(const ValueKey('listenerTranscript')), findsOneWidget);
    });
  }

  testWidgets('Text size and download controls operate', (tester) async {
    var downloads = 0;
    await renderListener(tester, const Size(390, 844), initialFollow: false, onDownload: () => downloads++);
    await tester.tap(find.byTooltip('Text size'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Large'));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.text('La vid verdadera.')).style?.fontSize, 28);
    await tester.tap(find.byTooltip('Download transcript'));
    await tester.pumpAndSettle();
    expect(downloads, 1);
    expect(find.text('Jump to latest'), findsNothing);
    expect(find.byTooltip('Pause auto-scroll'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Original language still displays original speech and interim text', (tester) async {
    await renderListener(tester, const Size(390, 844), initialLanguage: 'en');
    expect(find.text('The true vine.'), findsOneWidget);
    expect(find.text('Pending English text.'), findsOneWidget);
    expect(find.text('Interim English text.'), findsOneWidget);
    expect(find.text('La vid verdadera.'), findsNothing);
  });

  testWidgets('Disconnected listener keeps existing translation and retry action', (tester) async {
    await renderListener(tester, const Size(390, 844), connected: false);
    expect(find.text('La vid verdadera.'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Listener logo and both words always use speaker sign-in', (tester) async {
    var home = 0;
    var signIn = 0;
    await renderListener(tester, const Size(390, 844),
      onHome: () => home++, onSpeakerSignIn: () => signIn++);
    for (final target in [find.byType(SermoLogoMark), find.text('SERMONHEAR.ING'), find.text('LIVE TRANSLATION')]) {
      await tester.tap(target);
      await tester.pump();
    }
    expect(signIn, 3);
    expect(home, 0);
  });

  testWidgets('Workspace logo and wordmark use home callback', (tester) async {
    var home = 0;
    var signIn = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SermoNavigation(
      onHome: () => home++, onSpeakerSignIn: () => signIn++, child: const ShellHeader()))));
    for (final target in [find.byType(SermoLogoMark), find.text('SERMONHEAR.ING'), find.text('LIVE TRANSLATION')]) {
      await tester.tap(target);
      await tester.pump();
    }
    expect(home, 3);
    expect(signIn, 0);
  });

  test('Export only finalized text in selected language', () {
    expect(composeListenerTranscript(channel, 'es'), 'La vid verdadera.');
    expect(composeListenerTranscript(channel, 'en'), 'The true vine.\n\nPending English text.');
    expect(composeListenerTranscript(channel, 'fr'), isEmpty);
  });

  testWidgets('Download disabled when selected language has no captions', (tester) async {
    await renderListener(tester, const Size(390, 844), initialLanguage: 'fr');
    final button = tester.widget<IconButton>(find.byKey(const ValueKey('listenerDownload')));
    expect(button.onPressed, isNull);
  });

}
