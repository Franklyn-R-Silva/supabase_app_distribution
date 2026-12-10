import 'dart:io';

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/src/supabase_app_distribution.dart'
    show updateStarts;
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

import 'fake_distribution.dart';

Future<void> _pump(
  WidgetTester tester,
  FakeDistribution fake, {
  bool allow = true,
  UpdateBannerLayout layout = UpdateBannerLayout.standard,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => UpdateGate(
        key: ObjectKey(fake),
        distribution: fake,
        allowLaterWhileDownloading: allow,
        theme: UpdateGateTheme(layout: layout),
        child: child!,
      ),
      home: const Scaffold(body: Text('app')),
    ),
  );
  await tester.pump();
}

// "Not now" of the standard banner is a text button; the others' an icon.
Finder _later(UpdateBannerLayout layout) =>
    layout == UpdateBannerLayout.standard
    ? find.text('Not now')
    : find.byIcon(Icons.close);

void main() {
  for (final layout in UpdateBannerLayout.values) {
    testWidgets('${layout.name}: without allowLaterWhileDownloading, a '
        'download has no "Not now"', (tester) async {
      final fake = FakeDistribution(fakeRelease());
      await _pump(tester, fake, allow: false, layout: layout);
      expect(_later(layout), findsOneWidget);
      await tester.tap(find.text('Update'));
      await tester.pump();
      expect(fake.downloads, [8]);
      expect(_later(layout), findsNothing);
    });

    testWidgets('${layout.name}: "Not now" hides a download, which goes on '
        'and comes back ready to install, without installing', (tester) async {
      final fake = FakeDistribution(fakeRelease());
      await _pump(tester, fake, layout: layout);
      await tester.tap(find.text('Update'));
      await tester.pump();

      await tester.tap(_later(layout));
      await tester.pump();
      expect(find.text('Install'), findsNothing);
      expect(find.byType(ProgressIndicator), findsNothing);
      expect(find.text('app'), findsOneWidget);

      fake.onProgress!(50, 100);
      fake.downloaded = true;
      fake.downloading.complete(File('update.apk'));
      await tester.pump();
      await tester.pump();
      expect(fake.installs, 0);
      expect(find.text('Install'), findsOneWidget);

      await tester.tap(find.text('Install'));
      await tester.pump();
      await tester.pump();
      expect(fake.installs, 1);
    });
  }

  testWidgets('a required update has no "Not now" while it downloads', (
    tester,
  ) async {
    final fake = FakeDistribution(fakeRelease(minSupportedBuild: 8));
    await _pump(tester, fake);
    await tester.tap(find.text('Update'));
    await tester.pump();
    expect(find.text('Downloading the update…'), findsOneWidget);
    expect(find.text('Not now'), findsNothing);
  });

  testWidgets('an update started outside the gate brings back a banner '
      'hidden with "Not now", only with allowLaterWhileDownloading', (
    tester,
  ) async {
    for (final allow in [false, true]) {
      final fake = FakeDistribution(fakeRelease());
      await _pump(tester, fake, allow: allow);
      await tester.tap(find.text('Not now'));
      await tester.pump();
      expect(find.text('Update'), findsNothing);

      // Another distribution's update is not this gate's.
      // The event comes after the next frame, its rebuild in the one after.
      updateStarts.add(FakeDistribution(fakeRelease()));
      await tester.pump();
      await tester.pump();
      expect(find.text('Update'), findsNothing);

      updateStarts.add(fake);
      await tester.pump();
      await tester.pump();
      expect(find.text('Update'), allow ? findsOneWidget : findsNothing);
    }
  });
}
