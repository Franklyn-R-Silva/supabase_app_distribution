import 'dart:async';
import 'dart:io';

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

const _channel = MethodChannel('supabase_app_distribution');
const _title = 'Open again after updates';

/// The real plugin API over a fake channel; only the release is made up.
class _Distribution extends SupabaseAppDistribution {
  _Distribution(super.client, this.release, this.checking);

  final ReleaseManifest? release;
  final Completer<ReleaseManifest?>? checking;

  @override
  Future<ReleaseManifest?> checkForUpdate() =>
      checking?.future ?? Future.value(release);

  @override
  Future<int> installedBuild() async => 7;
}

void main() {
  // Outside the tests: its timers would outlive the first one.
  final supabase = SupabaseClient(
    'https://abc.supabase.co',
    'key',
    httpClient: MockClient((_) => throw StateError('unexpected request')),
  );
  late Directory cache, noBackup;
  late List<String> calls;
  // What the fake device answers. askable: the app declares the permission,
  // and the device runs Android 10+ (12+: silent updates), not Android Go.
  late bool askable, installs, reopens, settingsFail;

  setUp(() {
    cache = Directory.systemTemp.createTempSync('sad_cache');
    noBackup = Directory.systemTemp.createTempSync('sad_no_backup');
    calls = [];
    askable = installs = true;
    reopens = settingsFail = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          calls.add(call.method);
          return switch (call.method) {
            'appInfo' => {
              'packageName': 'com.example.app',
              'build': 7,
              'cacheDir': cache.path,
              'noBackupDir': noBackup.path,
              'canAskToReopen': askable,
            },
            'canRequestInstalls' => installs,
            'openReopenSettings' when settingsFail => throw PlatformException(
              code: 'error',
            ),
            'canReopenAfterUpdate' || 'openReopenSettings' => reopens,
            _ => null,
          };
        });
  });

  tearDown(() {
    cache.deleteSync(recursive: true);
    noBackup.deleteSync(recursive: true);
  });

  Future<void> pump(
    WidgetTester tester, {
    ReleaseManifest? release,
    Completer<ReleaseManifest?>? checking,
    bool askToReopen = true,
    UpdateTexts texts = const UpdateTexts(),
    UpdateGateTheme? theme,
  }) async {
    // A fresh tree: the start of the app.
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => UpdateGate(
          distribution: _Distribution(supabase, release, checking),
          askToReopen: askToReopen,
          texts: texts,
          theme: theme,
          child: child!,
        ),
        home: const Scaffold(body: Text('app')),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  testWidgets('asks once; Allow opens the setting', (tester) async {
    await pump(tester);
    expect(find.text(_title), findsOneWidget);
    expect(
      tester.getSemantics(find.text(_title)),
      isSemantics(isHeader: true, isLiveRegion: true),
    );
    expect(find.text('app'), findsOneWidget);

    await tester.tap(find.text('Allow'));
    await tester.pump();
    expect(calls, contains('openReopenSettings'));
    expect(find.text(_title), findsNothing);

    await pump(tester);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('sits above the banner, and below the minimal pill', (
    tester,
  ) async {
    const release = ReleaseManifest(
      semver: '1.1.0',
      build: 8,
      url: 'https://cdn.example.com/app.apk',
      sha256: 'abc',
    );
    Rect prompt() => tester.getRect(
      find.ancestor(of: find.text(_title), matching: find.byType(Material)),
    );
    for (final layout in UpdateBannerLayout.values) {
      await pump(
        tester,
        release: release,
        theme: UpdateGateTheme(layout: layout),
      );
      final update = tester.getRect(find.text('Update'));
      if (layout == UpdateBannerLayout.minimal) {
        // The pill floats above the prompt, clear of its buttons.
        expect(update.bottom, lessThan(prompt().top));
      } else {
        expect(prompt().bottom, lessThanOrEqualTo(update.top));
      }
      expect(find.text('Allow').hitTestable(), findsOneWidget);
      expect(find.text('Update').hitTestable(), findsOneWidget);
    }
  });

  testWidgets('"Not now" is an answer too', (tester) async {
    await pump(tester);
    await tester.tap(find.text('Not now'));
    await tester.pump();
    expect(find.text(_title), findsNothing);
    expect(calls, isNot(contains('openReopenSettings')));

    await pump(tester);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('the answer survives clearing the cache', (tester) async {
    await pump(tester);
    await tester.tap(find.text('Not now'));
    await tester.pump();

    cache
      ..deleteSync(recursive: true)
      ..createSync();
    await pump(tester);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('does not ask where Android cannot help', (tester) async {
    // Not declared, below Android 12, or Android Go.
    askable = false;
    await pump(tester);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('does not ask when updates cannot be silent', (tester) async {
    installs = false;
    await pump(tester);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('does not ask when the app can reopen already', (tester) async {
    reopens = true;
    await pump(tester);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('does not ask while a required update blocks the app', (
    tester,
  ) async {
    await pump(
      tester,
      release: const ReleaseManifest(
        semver: '1.1.0',
        build: 8,
        url: 'https://cdn.example.com/app.apk',
        sha256: 'abc',
        minSupportedBuild: 8,
      ),
    );
    expect(find.text('Update required'), findsOneWidget);
    expect(find.text(_title), findsNothing);
  });

  testWidgets('waits for the update check, which may block the app', (
    tester,
  ) async {
    final checking = Completer<ReleaseManifest?>();
    await pump(tester, checking: checking);
    expect(find.text(_title), findsNothing);

    checking.complete(null);
    await tester.pump();
    await tester.pump();
    expect(find.text(_title), findsOneWidget);
  });

  testWidgets('a device without the setting screen breaks nothing', (
    tester,
  ) async {
    settingsFail = true;
    await pump(tester);
    await tester.tap(find.text('Allow'));
    await tester.pump();
    expect(find.text(_title), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('shouldAskToReopen is true only when asking helps', () async {
    Future<bool> ask() =>
        _Distribution(supabase, null, null).shouldAskToReopen();
    expect(await ask(), isTrue);
    for (final change in <void Function()>[
      () => askable = false,
      () => installs = false,
      () => reopens = true,
    ]) {
      askable = installs = true;
      reopens = false;
      change();
      expect(await ask(), isFalse);
    }
  });

  testWidgets('is off by default', (tester) async {
    await pump(tester, askToReopen: false);
    expect(find.text(_title), findsNothing);
    expect(calls, isNot(contains('canReopenAfterUpdate')));
  });

  testWidgets('texts can be replaced, and large text fits', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);

    await pump(
      tester,
      texts: const UpdateTexts(
        reopenTitle: 'Reopen?',
        reopenBody: 'So it comes back after updates.',
        reopenAllow: 'Yes',
        reopenLater: 'No',
      ),
    );
    expect(find.text('Reopen?'), findsOneWidget);
    expect(find.text('So it comes back after updates.'), findsOneWidget);
    expect(find.text('No'), findsOneWidget);
    await tester.tap(find.text('Yes'));
    await tester.pump();
    expect(calls, contains('openReopenSettings'));

    // The default text, the longest, at twice the size.
    noBackup
      ..deleteSync(recursive: true)
      ..createSync();
    await pump(tester);
    expect(find.text(_title), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
