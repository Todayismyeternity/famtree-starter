import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/widgets/appTheme.dart';
import '../lib/widgets/commonWidgets.dart';

void main() {
  double contrast(Color a, Color b) {
    final x = a.computeLuminance();
    final y = b.computeLuminance();
    return x > y ? (x + .05) / (y + .05) : (y + .05) / (x + .05);
  }

  test('semantic reading and accent colors retain at least 4.5:1 contrast', () {
    for (final p in [StudioPalette.light, StudioPalette.dark]) {
      for (final fg in [p.text, p.muted, p.parchment, p.gold, p.mint, p.bronze]) {
        for (final bg in [p.background, p.canvas, p.surface, p.recessed, p.elevated]) {
          expect(contrast(fg, bg), greaterThanOrEqualTo(4.5));
        }
      }
      expect(contrast(p.onAccent, p.gold), greaterThanOrEqualTo(4.5));
      expect(contrast(p.onAccent, p.mint), greaterThanOrEqualTo(4.5));
    }
  });

  testWidgets('appearance switches an existing route without losing entered text', (tester) async {
    var mode = ThemeMode.light;
    await tester.pumpWidget(StatefulBuilder(builder: (context, setState) => MaterialApp(
      theme: makeStudioTheme(brightness: Brightness.light),
      darkTheme: makeStudioTheme(brightness: Brightness.dark), themeMode: mode,
      themeAnimationDuration: Duration.zero,
      builder: (context, child) => SermoNavigation(onHome: () {}, onSpeakerSignIn: () {},
        appearanceMode: mode, onAppearanceChanged: (value) => setState(() => mode = value), child: child!),
      home: const Scaffold(body: Column(children: [ShellHeader(), TextField(key: Key('draft'))])),
    )));
    await tester.enterText(find.byKey(const Key('draft')), 'Existing recording title');
    await tester.tap(find.byKey(const Key('appearanceMenu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Dark mode'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byKey(const Key('draft')));
    expect(field.key, const Key('draft'));
    expect(find.text('Existing recording title'), findsOneWidget);
    expect(Theme.of(tester.element(find.byKey(const Key('draft')))).brightness, Brightness.dark);
    await tester.tap(find.byKey(const Key('appearanceMenu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Light mode'));
    await tester.pumpAndSettle();
    expect(Theme.of(tester.element(find.byKey(const Key('draft')))).brightness, Brightness.light);
    expect(tester.takeException(), isNull);
  });
}
