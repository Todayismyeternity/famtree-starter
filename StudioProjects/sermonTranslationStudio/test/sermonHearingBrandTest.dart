import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import '../lib/widgets/commonWidgets.dart';
import '../lib/widgets/appTheme.dart';
import '../lib/config/sermoBrand.dart';
import '../lib/services/transcriptPdf.dart';

void main() {
  for (final width in [160.0, 192.0, 280.0]) {
    testWidgets('Brand fits constrained header width $width', (tester) async {
      await tester.pumpWidget(MaterialApp(theme: makeStudioTheme(), home: Scaffold(
        body: Align(alignment: Alignment.topLeft, child: SizedBox(width: width,
          child: const ShellHeader(trailing: Text('LIVE')))),
      )));
      expect(tester.takeException(), isNull);
      final logo = find.text(SermoBrand.wordmark);
      expect(logo, findsOneWidget);
      final span = tester.widget<Text>(logo).textSpan as TextSpan;
      expect(span.toPlainText(), 'SERMONHEAR.ING');
      final suffix = span.children!.single as TextSpan;
      expect(suffix.text, '.ING');
      expect(suffix.style?.color, StudioColors.mint);
    });
  }

  test('Public identity and transcript filenames use the new name', () {
    expect(SermoBrand.name, 'SermonHear.ing');
    expect(SermoBrand.wordmark, 'SERMONHEAR.ING');
    expect(SermoBrand.browserTitle, 'SermonHear.ing · IntegriByte');
    expect(SermoBrand.publicUrl, 'https://sermonhear.ing');
    expect(TranscriptPdf.fileName('Sunday Morning'), 'SermonHear.ing - Sunday Morning.pdf');
  });
}
