import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../lib/models/channelModel.dart';
import '../lib/widgets/captionCard.dart';
import '../lib/widgets/commonWidgets.dart';

void main() {
  testWidgets('Panel tiles have a local Material and remain interactive', (tester) async {
    var tapped = false;
    var enabled = false;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: StudioPanel(
      child: StatefulBuilder(builder: (context, setState) => Column(children: [
        ListTile(title: const Text('Open'), onTap: () => tapped = true),
        SwitchListTile(title: const Text('Reduce room noise'), value: enabled,
          onChanged: (value) => setState(() => enabled = value)),
        const ExpansionTile(title: Text('Recording options'), children: [Text('Extra options')]),
      ])),
    ))));
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Open'));
    await tester.tap(find.text('Reduce room noise'));
    await tester.tap(find.text('Recording options'));
    await tester.pumpAndSettle();
    expect(tapped, isTrue);
    expect(enabled, isTrue);
    expect(find.text('Extra options'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final tile = tester.element(find.widgetWithText(ListTile, 'Open'));
    expect(tile.findAncestorWidgetOfExactType<Material>()?.type, MaterialType.transparency);
  });

  testWidgets('Caption card expansion works inside a decorated panel', (tester) async {
    const segment = TranscriptSegment(sequence: 1, sourceText: 'Original text', createdAt: '',
      captions: {'es': TranslatedCaption(text: 'Texto original', version: 1, history: [])});
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: StudioPanel(
      child: CaptionCard(segment: segment, language: 'es'),
    ))));
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Original sermon text'));
    await tester.pumpAndSettle();
    expect(find.text('Original text'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
