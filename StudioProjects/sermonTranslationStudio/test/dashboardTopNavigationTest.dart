import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/features/home/dashboardScreen.dart';
import '../lib/widgets/appTheme.dart';
import '../lib/widgets/commonWidgets.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('desktop header navigation and sign-out (${brightness.name})', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      var page = DashboardPage.home;
      var signOuts = 0;
      await tester.pumpWidget(MaterialApp(
        theme: makeStudioTheme(brightness: brightness),
        builder: (_, child) => SermoNavigation(onHome: () {}, onSpeakerSignIn: () {},
          onAppearanceChanged: (_) {}, child: child!),
        home: Scaffold(body: StatefulBuilder(builder: (context, setState) => Column(children: [
          DashboardTopNavigation(page: page, isLive: false,
            onSelect: (value) => setState(() => page = value), onSignOut: () => signOuts++),
        ]))),
      ));
      for (final destination in DashboardPage.values) {
        final button = find.byKey(DashboardTopNavigation.navKey(destination));
        expect(button, findsOneWidget);
        expect(tester.getTopLeft(button).dy, lessThan(90));
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(page, destination);
      }
      expect(find.byKey(const Key('appearanceMenu')), findsOneWidget);
      expect(find.byType(Drawer), findsNothing);
      await tester.tap(find.byKey(const Key('dashboardAccountMenu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sign out'));
      await tester.pumpAndSettle();
      expect(signOuts, 1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('mobile top menu works at enlarged text size', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    var page = DashboardPage.home;
    await tester.pumpWidget(MaterialApp(
      theme: makeStudioTheme(brightness: Brightness.light),
      builder: (context, child) => MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(1.5)),
        child: SermoNavigation(onHome: () {}, onSpeakerSignIn: () {}, onAppearanceChanged: (_) {}, child: child!)),
      home: Scaffold(body: StatefulBuilder(builder: (context, setState) => Column(children: [
        DashboardTopNavigation(page: page, isLive: true,
          onSelect: (value) => setState(() => page = value), onSignOut: () {}),
      ]))),
    ));
    expect(find.byType(Drawer), findsNothing);
    await tester.tap(find.byKey(const Key('dashboardOpenMenu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(DashboardTopNavigation.navKey(DashboardPage.transcripts)));
    await tester.pumpAndSettle();
    expect(page, DashboardPage.transcripts);
    expect(find.byKey(const Key('appearanceMenu')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
