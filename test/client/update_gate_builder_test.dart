import 'dart:async';
import 'dart:io';

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

import 'fake_distribution.dart';

/// The state the custom UI was last built with.
UpdateState? _shown;

Future<void> _pump(WidgetTester tester, FakeDistribution fake) async {
  _shown = null;
  Widget draw(String name, UpdateState update) {
    _shown = update;
    return Text('$name ${update.step.name}');
  }

  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => UpdateGate(
        distribution: fake,
        bannerBuilder: (context, update) => draw('banner', update),
        requiredBuilder: (context, update) => draw('required', update),
        child: child!,
      ),
      home: const Scaffold(body: Text('app')),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('a custom banner goes through every step', (tester) async {
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake);
    expect(find.text('app'), findsOneWidget);
    expect(find.text('banner idle'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
    expect(_shown!.release.build, 8);
    expect(_shown!.later, isNotNull);

    _shown!.update();
    await tester.pump();
    expect(find.text('banner downloading'), findsOneWidget);
    expect(_shown!.percent, isNull);
    expect(_shown!.later, isNull);

    fake.onProgress!(50, 100);
    await tester.pump();
    expect(_shown!.percent, 50);

    fake.downloading.complete(File('update.apk'));
    await tester.pump();
    await tester.pump();
    expect(find.text('banner installing'), findsOneWidget);
    expect(_shown!.percent, isNull);
    expect(_shown!.later, isNull);

    // Back from the system confirmation: the update is offered again.
    fake.installing.complete();
    await tester.pump();
    await tester.pump();
    expect(find.text('banner idle'), findsOneWidget);
    expect(_shown!.later, isNotNull);
  });

  testWidgets('a custom banner knows the APK is already downloaded', (
    tester,
  ) async {
    final fake = FakeDistribution(fakeRelease())..downloaded = true;
    await _pump(tester, fake);
    expect(_shown!.downloaded, isTrue);

    _shown!.update();
    // It first makes sure the APK is still the one downloaded.
    await tester.pump();
    await tester.pump();
    expect(find.text('banner installing'), findsOneWidget);
  });

  testWidgets('a custom banner gets the failure and tries again', (
    tester,
  ) async {
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake);
    _shown!.update();
    await tester.pump();

    const error = UpdateException(UpdateFailure.corrupted, 'Incomplete file.');
    fake.downloading.completeError(error);
    await tester.pump();
    await tester.pump();
    expect(find.text('banner failed'), findsOneWidget);
    expect(_shown!.error, error);
    expect(_shown!.later, isNotNull);

    fake.downloading = Completer();
    _shown!.update();
    await tester.pump();
    expect(find.text('banner downloading'), findsOneWidget);
    expect(_shown!.error, isNull);
  });

  testWidgets('later hides a custom banner until a newer build', (
    tester,
  ) async {
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake);
    _shown!.later!();
    await tester.pump();
    expect(find.textContaining('banner'), findsNothing);
    expect(find.text('app'), findsOneWidget);

    await backToForeground(tester);
    expect(find.textContaining('banner'), findsNothing);

    fake.release = fakeRelease(build: 9);
    await backToForeground(tester);
    expect(find.text('banner idle'), findsOneWidget);
    expect(_shown!.release.build, 9);
  });

  testWidgets('a custom required screen has no later and Back leaves the app', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake);
    unawaited(
      tester
          .state<NavigatorState>(find.byType(Navigator))
          .push(MaterialPageRoute<void>(builder: (_) => const Text('details'))),
    );
    await tester.pumpAndSettle();
    expect(find.text('details'), findsOneWidget);

    fake.release = fakeRelease(minSupportedBuild: 8);
    await backToForeground(tester);
    expect(find.text('required idle'), findsOneWidget);
    expect(find.text('details'), findsNothing);
    expect(_shown!.later, isNull);

    // No route of the app handles Back, so Android leaves the app.
    expect(await tester.binding.handlePopRoute(), isFalse);
    await tester.pump();
    expect(find.text('required idle'), findsOneWidget);
  });
}
