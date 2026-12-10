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

// Like a fake written before isDownloaded(): noSuchMethod throws at once.
class _NoIsDownloaded extends FakeDistribution {
  _NoIsDownloaded(super.release);

  @override
  Future<bool> isDownloaded(ReleaseManifest release) =>
      throw NoSuchMethodError.withInvocation(
        this,
        Invocation.method(#isDownloaded, [release]),
      );
}

// Counts how often the gate asks whether to report a failed update.
class _Reporting extends FakeDistribution {
  _Reporting(super.release);

  int asked = 0;

  @override
  bool get reportCheckIns {
    asked++;
    return false;
  }
}

Future<void> _pump(
  WidgetTester tester,
  FakeDistribution fake, {
  UpdateTexts texts = const UpdateTexts(),
}) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) =>
          UpdateGate(distribution: fake, texts: texts, child: child!),
      home: const Scaffold(body: Text('app')),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('shows nothing when up to date', (tester) async {
    await _pump(tester, FakeDistribution(null));
    expect(find.text('app'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('an optional update is a banner the user can dismiss', (
    tester,
  ) async {
    await _pump(tester, FakeDistribution(fakeRelease()));
    expect(find.text('app'), findsOneWidget);
    expect(find.text('Version 1.1.0 is available (43.0 MB)'), findsOneWidget);
    expect(find.text('- Faster sync'), findsOneWidget);

    await tester.tap(find.text('Not now'));
    await tester.pump();
    expect(find.textContaining('Version 1.1.0'), findsNothing);
    expect(find.text('app'), findsOneWidget);
  });

  testWidgets('downloads with progress, then installs', (tester) async {
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake);

    await tester.tap(find.text('Update'));
    await tester.pump();
    expect(find.text('Downloading the update…'), findsOneWidget);
    expect(find.text('Not now'), findsNothing);

    fake.onProgress!(50, 100);
    await tester.pump();
    expect(find.text('Downloading the update… 50%'), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, 0.5);

    fake.downloading.complete(File('update.apk'));
    await tester.pump();
    await tester.pump();
    expect(fake.installs, 1);
    // Back from the system confirmation: the button is offered again.
    fake.installing.complete();
    await tester.pump();
    expect(find.text('Update'), findsOneWidget);
  });

  testWidgets('Update tapped during a check updates once the check ends', (
    tester,
  ) async {
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake);
    // Back from a cancelled installer: a check starts and takes its time.
    fake.checking = Completer();
    await backToForeground(tester);
    expect(fake.checks, 2);

    // Twice, impatient: still one update.
    await tester.tap(find.text('Update'));
    await tester.tap(find.text('Update'));
    await tester.pump();
    expect(fake.downloads, isEmpty);

    // The check found a newer build: that one downloads.
    fake.checking!.complete(fakeRelease(build: 9));
    await tester.pump();
    expect(fake.downloads, [9]);
    expect(find.text('Downloading the update…'), findsOneWidget);
  });

  testWidgets('checks on return from the background, not on a focus change', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake);
    expect(fake.checks, 1);

    // The notification shade or a system dialog: inactive, then resumed.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(fake.checks, 1);

    await backToForeground(tester);
    expect(fake.checks, 2);
  });

  testWidgets('an update already downloaded installs at once', (tester) async {
    final fake = FakeDistribution(fakeRelease())..downloaded = true;
    await _pump(tester, fake);
    expect(find.text('Version 1.1.0 is ready to install'), findsOneWidget);

    await tester.tap(find.text('Install'));
    await tester.pump();
    expect(find.text('Installing the update…'), findsOneWidget);

    // The APK was gone after all: the real download shows, even of an
    // unknown size.
    fake.onProgress!(10, 0);
    await tester.pump();
    expect(find.text('Downloading the update…'), findsOneWidget);
    expect(find.text('Version 1.1.0 is available (43.0 MB)'), findsOneWidget);
    fake.onProgress!(50, 100);
    await tester.pump();
    expect(find.text('Downloading the update… 50%'), findsOneWidget);
  });

  testWidgets('Install after the APK changed takes the newer release', (
    tester,
  ) async {
    final fake = FakeDistribution(fakeRelease())..downloaded = true;
    await _pump(tester, fake);
    expect(find.text('Install'), findsOneWidget);

    // A background job downloaded build 9 over build 8's APK.
    fake.downloaded = false;
    fake.checking = Completer();
    await tester.tap(find.text('Install'));
    await tester.pump();
    expect(fake.checks, 2);
    expect(fake.downloads, isEmpty);

    fake.downloaded = true;
    fake.checking!.complete(fakeRelease(build: 9));
    await tester.pump();
    // Build 9 is ready: it installs, and build 8 is never downloaded again.
    expect(fake.downloads, [9]);
    expect(find.text('Installing the update…'), findsOneWidget);
  });

  testWidgets('every layout says an update already downloaded is ready', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    for (final layout in UpdateBannerLayout.values) {
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => UpdateGate(
            distribution: FakeDistribution(fakeRelease())..downloaded = true,
            theme: UpdateGateTheme(layout: layout),
            child: child!,
          ),
          home: const Scaffold(body: Text('app')),
        ),
      );
      await tester.pump();
      expect(find.text('Install'), findsOneWidget, reason: layout.name);
      expect(
        find.bySemanticsLabel(RegExp('^Version 1.1.0 is ready to install')),
        findsOneWidget,
        reason: layout.name,
      );
      await tester.pumpWidget(const SizedBox());
    }

    await _pump(
      tester,
      FakeDistribution(fakeRelease(minSupportedBuild: 8))..downloaded = true,
    );
    expect(find.text('Update required'), findsOneWidget);
    expect(find.text('Install'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('a fake without isDownloaded still shows the update', (
    tester,
  ) async {
    await _pump(tester, _NoIsDownloaded(fakeRelease()));
    expect(find.text('Version 1.1.0 is available (43.0 MB)'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await _pump(tester, _NoIsDownloaded(fakeRelease(minSupportedBuild: 8)));
    expect(find.text('Update required'), findsOneWidget);
  });

  testWidgets('a failed check stays quiet, and reaches onCheckError when '
      'set', (tester) async {
    const broken = UpdateException(
      UpdateFailure.invalidManifest,
      'Not a release manifest.',
    );
    final errors = <Object>[];
    // Without the callback first: as before it, nothing to see or catch.
    for (final onCheckError in [null, errors.add]) {
      final fake = FakeDistribution(fakeRelease())..checking = Completer();
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => UpdateGate(
            key: ObjectKey(fake),
            distribution: fake,
            onCheckError: onCheckError,
            child: child!,
          ),
          home: const Scaffold(body: Text('app')),
        ),
      );
      fake.checking!.completeError(broken);
      await tester.pump();
      expect(find.text('app'), findsOneWidget);
      expect(find.byType(FilledButton), findsNothing);
    }
    expect(errors, [broken]);
  });

  testWidgets('a failure explains itself and offers to try again', (
    tester,
  ) async {
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake);
    await tester.tap(find.text('Update'));
    await tester.pump();

    fake.downloading.completeError(
      const UpdateException(UpdateFailure.corrupted, 'Incomplete file.'),
    );
    await tester.pump();
    expect(find.text('Incomplete file.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('a failed update is reported for the fleet view', (tester) async {
    final fake = _Reporting(fakeRelease());
    await _pump(tester, fake);
    await tester.tap(find.text('Update'));
    await tester.pump();
    expect(fake.asked, 0);

    fake.downloading.completeError(
      const UpdateException(UpdateFailure.corrupted, 'Incomplete file.'),
    );
    await tester.pump();
    expect(fake.asked, 1);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('a required update blocks the app and cannot be dismissed', (
    tester,
  ) async {
    await _pump(tester, FakeDistribution(fakeRelease(minSupportedBuild: 8)));
    expect(find.text('app'), findsNothing);
    expect(find.text('Update required'), findsOneWidget);
    expect(
      tester.getSemantics(find.text('Update required')),
      isSemantics(isHeader: true),
    );
    expect(
      find.text(
        'Version 1.1.0 (43.0 MB) must be installed to keep using the '
        'app.',
      ),
      findsOneWidget,
    );
    expect(find.text('Update'), findsOneWidget);
    expect(find.text('Not now'), findsNothing);
  });

  testWidgets('texts can be replaced', (tester) async {
    await _pump(
      tester,
      FakeDistribution(fakeRelease()),
      texts: UpdateTexts(
        available: (r) => 'New: ${r.semver}',
        update: 'Install',
        later: 'Later',
      ),
    );
    expect(find.text('New: 1.1.0'), findsOneWidget);
    expect(find.text('Install'), findsOneWidget);
    expect(find.text('Later'), findsOneWidget);
  });

  testWidgets('fits large text on a small phone', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);

    await _pump(tester, FakeDistribution(fakeRelease()));
    expect(find.text('Update'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await _pump(tester, FakeDistribution(fakeRelease(minSupportedBuild: 8)));
    expect(find.text('Update required'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
