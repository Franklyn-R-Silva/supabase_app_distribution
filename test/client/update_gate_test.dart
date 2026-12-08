import 'dart:async';
import 'dart:io';

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

class _FakeDistribution implements SupabaseAppDistribution {
  _FakeDistribution(this.release);

  final ReleaseManifest? release;
  Completer<File> downloading = Completer();
  void Function(int received, int total)? onProgress;
  bool downloaded = false;
  int installs = 0;

  @override
  Future<ReleaseManifest?> checkForUpdate() async => release;

  @override
  Future<int> installedBuild() async => 7;

  @override
  Future<bool> isDownloaded(ReleaseManifest release) async => downloaded;

  @override
  Future<File> download(
    ReleaseManifest release, {
    void Function(int received, int total)? onProgress,
  }) {
    this.onProgress = onProgress;
    return downloading.future;
  }

  @override
  Future<void> install(File apk) async => installs++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Like a fake written before isDownloaded(): noSuchMethod throws at once.
class _NoIsDownloaded extends _FakeDistribution {
  _NoIsDownloaded(super.release);

  @override
  Future<bool> isDownloaded(ReleaseManifest release) =>
      throw NoSuchMethodError.withInvocation(
        this,
        Invocation.method(#isDownloaded, [release]),
      );
}

ReleaseManifest _release({int? minSupportedBuild}) => ReleaseManifest(
  semver: '1.1.0',
  build: 8,
  url: 'https://cdn.example.com/app.apk',
  sha256: 'abc',
  sizeBytes: 43 * 1024 * 1024,
  notes: '- Faster sync',
  minSupportedBuild: minSupportedBuild,
);

Future<void> _pump(
  WidgetTester tester,
  _FakeDistribution fake, {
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
    await _pump(tester, _FakeDistribution(null));
    expect(find.text('app'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('an optional update is a banner the user can dismiss', (
    tester,
  ) async {
    await _pump(tester, _FakeDistribution(_release()));
    expect(find.text('app'), findsOneWidget);
    expect(find.text('Version 1.1.0 is available (43.0 MB)'), findsOneWidget);
    expect(find.text('- Faster sync'), findsOneWidget);

    await tester.tap(find.text('Not now'));
    await tester.pump();
    expect(find.textContaining('Version 1.1.0'), findsNothing);
    expect(find.text('app'), findsOneWidget);
  });

  testWidgets('downloads with progress, then installs', (tester) async {
    final fake = _FakeDistribution(_release());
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
    expect(find.text('Update'), findsOneWidget);
  });

  testWidgets('an update already downloaded installs at once', (tester) async {
    final fake = _FakeDistribution(_release())..downloaded = true;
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

  testWidgets('every layout says an update already downloaded is ready', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    for (final layout in UpdateBannerLayout.values) {
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => UpdateGate(
            distribution: _FakeDistribution(_release())..downloaded = true,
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
      _FakeDistribution(_release(minSupportedBuild: 8))..downloaded = true,
    );
    expect(find.text('Update required'), findsOneWidget);
    expect(find.text('Install'), findsOneWidget);
    handle.dispose();
  });

  testWidgets('a fake without isDownloaded still shows the update', (
    tester,
  ) async {
    await _pump(tester, _NoIsDownloaded(_release()));
    expect(find.text('Version 1.1.0 is available (43.0 MB)'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await _pump(tester, _NoIsDownloaded(_release(minSupportedBuild: 8)));
    expect(find.text('Update required'), findsOneWidget);
  });

  testWidgets('a failure explains itself and offers to try again', (
    tester,
  ) async {
    final fake = _FakeDistribution(_release());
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

  testWidgets('a required update blocks the app and cannot be dismissed', (
    tester,
  ) async {
    await _pump(tester, _FakeDistribution(_release(minSupportedBuild: 8)));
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
      _FakeDistribution(_release()),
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

    await _pump(tester, _FakeDistribution(_release()));
    expect(find.text('Update'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await _pump(tester, _FakeDistribution(_release(minSupportedBuild: 8)));
    expect(find.text('Update required'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
