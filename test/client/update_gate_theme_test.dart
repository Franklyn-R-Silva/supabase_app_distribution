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

const _failure = UpdateException(UpdateFailure.corrupted, 'Incomplete file.');

Future<FakeDistribution> _pump(
  WidgetTester tester, {
  UpdateGateTheme? theme,
  UpdateGateTheme? app,
  ReleaseManifest? release,
  UpdateTexts texts = const UpdateTexts(),
}) async {
  final fake = FakeDistribution(release ?? fakeRelease());
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(extensions: [?app]),
      builder: (context, child) => UpdateGate(
        distribution: fake,
        theme: theme,
        texts: texts,
        child: child!,
      ),
      home: const Scaffold(body: Text('app')),
    ),
  );
  await tester.pump();
  return fake;
}

final _title = find.text('Version 1.1.0 is available (43.0 MB)');

/// The Material of the banner around [inside].
Material _banner(WidgetTester tester, Finder inside) => tester.widget(
  find.ancestor(of: inside.first, matching: find.byType(Material)).first,
);

ThemeData _theme(WidgetTester tester) =>
    Theme.of(tester.element(find.text('app')));

TextStyle _defaultStyle(WidgetTester tester, Finder text) =>
    DefaultTextStyle.of(tester.element(text)).style;

/// How many times screen readers read [text], in a node of its own or merged
/// into another.
int _reads(String text) {
  final nodes = find.semantics.byPredicate((n) => n.label.contains(text));
  return nodes.evaluate().expand((n) => text.allMatches(n.label)).length;
}

void main() {
  group('precedence', () {
    testWidgets('without a theme, the defaults come from ThemeData', (
      tester,
    ) async {
      await _pump(tester);
      final theme = _theme(tester);
      expect(_banner(tester, _title).color, theme.colorScheme.primaryContainer);
      expect(tester.widget<Text>(_title).style, theme.textTheme.titleSmall);
    });

    testWidgets('the gate\'s theme wins over the app\'s, field by field', (
      tester,
    ) async {
      await _pump(
        tester,
        app: const UpdateGateTheme(
          bannerColor: Colors.blue,
          titleStyle: TextStyle(fontSize: 30),
        ),
        theme: const UpdateGateTheme(bannerColor: Colors.red),
      );
      expect(_banner(tester, _title).color, Colors.red);
      expect(tester.widget<Text>(_title).style!.fontSize, 30);
    });

    testWidgets('the app\'s theme wins over the defaults', (tester) async {
      await _pump(tester, app: const UpdateGateTheme(bannerColor: Colors.blue));
      expect(_banner(tester, _title).color, Colors.blue);
    });
  });

  test('copyWith, merge and lerp', () {
    const a = UpdateGateTheme(
      bannerColor: Color(0xFF000000),
      progressHeight: 2,
      layout: UpdateBannerLayout.compact,
    );
    const b = UpdateGateTheme(
      bannerColor: Color(0xFFFFFFFF),
      progressHeight: 6,
      layout: UpdateBannerLayout.minimal,
    );
    expect(a.copyWith(progressHeight: 4).progressHeight, 4);
    expect(a.copyWith(progressHeight: 4).layout, UpdateBannerLayout.compact);
    expect(
      a.merge(const UpdateGateTheme(progressHeight: 8)).bannerColor,
      a.bannerColor,
    );
    expect(a.merge(const UpdateGateTheme(progressHeight: 8)).progressHeight, 8);
    final half = a.lerp(b, 0.4);
    expect(half.progressHeight, closeTo(3.6, 1e-9));
    expect(half.bannerColor, Color.lerp(a.bannerColor, b.bannerColor, 0.4));
    expect(half.layout, UpdateBannerLayout.compact);
    expect(a.lerp(b, 0.6).layout, UpdateBannerLayout.minimal);
    expect(a.lerp(null, 0.5), a);
    // From null, places and sizes switch halfway instead of flying in.
    const pill = UpdateGateTheme(minimalAlignment: AlignmentDirectional.topEnd);
    expect(
      pill.lerp(const UpdateGateTheme(), 0.4).minimalAlignment,
      AlignmentDirectional.topEnd,
    );
    expect(pill.lerp(const UpdateGateTheme(), 0.6).minimalAlignment, isNull);
    expect(a.lerp(const UpdateGateTheme(), 0.4).progressHeight, 2);
  });

  test('equal themes are equal', () {
    UpdateGateTheme make() => UpdateGateTheme(
      bannerColor: Colors.red,
      progressBorderRadius: BorderRadius.circular(3),
      layout: UpdateBannerLayout.compact,
    );
    expect(make(), make());
    expect(make().hashCode, make().hashCode);
    expect(make(), isNot(make().copyWith(progressHeight: 6)));
    expect(ThemeData(extensions: [make()]), ThemeData(extensions: [make()]));
  });

  testWidgets('every field of the banner reaches its widget', (tester) async {
    final update = FilledButton.styleFrom(backgroundColor: Colors.amber);
    final later = TextButton.styleFrom(foregroundColor: Colors.white);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
    );
    final fake = await _pump(
      tester,
      theme: UpdateGateTheme(
        bannerColor: const Color(0xFF0B3D2E),
        bannerFailedColor: const Color(0xFF5C1A1A),
        foregroundColor: Colors.white,
        titleStyle: const TextStyle(fontSize: 22),
        bodyStyle: const TextStyle(fontSize: 13),
        errorStyle: const TextStyle(fontStyle: FontStyle.italic),
        bannerShape: shape,
        bannerElevation: 4,
        bannerPadding: const EdgeInsets.all(20),
        progressColor: Colors.green,
        progressTrackColor: Colors.white24,
        progressHeight: 6,
        progressBorderRadius: BorderRadius.circular(3),
        updateButtonStyle: update,
        laterButtonStyle: later,
      ),
    );
    final material = _banner(tester, _title);
    expect(material.color, const Color(0xFF0B3D2E));
    expect(material.shape, shape);
    expect(material.elevation, 4);
    // The app's background shows at the rounded corners.
    expect(
      tester
          .widget<ColoredBox>(
            find.ancestor(of: _title, matching: find.byType(ColoredBox)).first,
          )
          .color,
      _theme(tester).scaffoldBackgroundColor,
    );
    expect(
      find.byWidgetPredicate(
        (w) => w is Padding && w.padding == const EdgeInsets.all(20),
      ),
      findsOneWidget,
    );
    final title = tester.widget<Text>(_title).style!;
    expect(title.fontSize, 22);
    expect(title.color, Colors.white);
    final notes = _defaultStyle(tester, find.text('- Faster sync'));
    expect(notes.fontSize, 13);
    expect(notes.color, Colors.white);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).style,
      update,
    );
    expect(tester.widget<TextButton>(find.byType(TextButton)).style, later);

    await tester.tap(find.text('Update'));
    await tester.pump();
    fake.onProgress!(50, 100);
    await tester.pump();
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, 0.5);
    expect(bar.color, Colors.green);
    expect(bar.backgroundColor, Colors.white24);
    expect(bar.minHeight, 6);
    expect(bar.borderRadius, BorderRadius.circular(3));

    fake.downloading.completeError(_failure);
    await tester.pump();
    expect(_banner(tester, _title).color, const Color(0xFF5C1A1A));
    final error = tester.widget<Text>(find.text('Incomplete file.')).style!;
    expect(error.color, Colors.white);
    expect(error.fontStyle, FontStyle.italic);
  });

  testWidgets('every field of the blocking screen reaches its widget', (
    tester,
  ) async {
    await _pump(
      tester,
      release: fakeRelease(minSupportedBuild: 8),
      theme: const UpdateGateTheme(
        requiredBackgroundColor: Colors.black,
        requiredIcon: Icons.download_for_offline,
        requiredIconColor: Colors.green,
        requiredIconSize: 80,
        requiredTitleStyle: TextStyle(fontSize: 30),
        requiredBodyStyle: TextStyle(color: Colors.white),
        layout: UpdateBannerLayout.minimal,
      ),
    );
    expect(find.text('app'), findsNothing);
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
      Colors.black,
    );
    final icon = tester.widget<Icon>(find.byIcon(Icons.download_for_offline));
    expect(icon.color, Colors.green);
    expect(icon.size, 80);
    expect(
      tester.widget<Text>(find.text('Update required')).style!.fontSize,
      30,
    );
    expect(
      _defaultStyle(tester, find.text('- Faster sync')).color,
      Colors.white,
    );
  });

  testWidgets('the required update fills the screen in every layout', (
    tester,
  ) async {
    for (final layout in UpdateBannerLayout.values) {
      await _pump(
        tester,
        release: fakeRelease(minSupportedBuild: 8),
        theme: UpdateGateTheme(layout: layout),
      );
      expect(find.text('app'), findsNothing);
      expect(find.text('Update required'), findsOneWidget);
      expect(find.text('Not now'), findsNothing);
      expect(find.byIcon(Icons.close), findsNothing);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('every layout announces the progress once', (tester) async {
    final handle = tester.ensureSemantics();
    for (final required in [false, true]) {
      for (final layout in UpdateBannerLayout.values) {
        final fake = await _pump(
          tester,
          release: fakeRelease(minSupportedBuild: required ? 8 : null),
          theme: UpdateGateTheme(layout: layout),
        );
        await tester.tap(find.text('Update'));
        await tester.pump();
        fake.onProgress!(50, 100);
        await tester.pump();
        expect(
          _reads('Downloading the update… 50%'),
          1,
          reason: '${layout.name}, required: $required',
        );
        await tester.pumpWidget(const SizedBox());
      }
    }
    handle.dispose();
  });

  group('animations', () {
    testWidgets('the banner slides in and out with the duration and curve', (
      tester,
    ) async {
      const duration = Duration(milliseconds: 400);
      final fake = await _pump(
        tester,
        theme: const UpdateGateTheme(
          transition: UpdateBannerTransition.slide,
          transitionDuration: duration,
          transitionCurve: Curves.easeIn,
          bannerElevation: 4,
        ),
      );
      final banner = find.ancestor(of: _title, matching: find.byType(Material));
      final screen = tester.getSize(find.byType(UpdateGate)).height;
      final full = tester.getSize(banner).height;
      double top() => tester.getTopLeft(banner).dy;
      double app() => tester.getSize(find.byType(Scaffold)).height;
      expect(top(), screen);
      expect(app(), screen);
      await tester.pump(duration ~/ 2);
      final shown = full * Curves.easeIn.transform(0.5);
      expect(top(), moreOrLessEquals(screen - shown, epsilon: 0.5));
      expect(app(), moreOrLessEquals(screen - shown, epsilon: 0.5));
      // Nothing clips it, so its shadow stays.
      expect(
        find.ancestor(of: banner, matching: find.byType(ClipRect)),
        findsNothing,
      );
      await tester.pump(duration ~/ 2);
      expect(top(), screen - full);

      await tester.tap(find.text('Not now'));
      await tester.pump();
      await tester.pump(duration ~/ 2);
      expect(_title, findsOneWidget);
      // Still tappable while it leaves, but it was dismissed.
      await tester.tap(find.text('Update'), warnIfMissed: false);
      await tester.pump();
      expect(fake.onProgress, isNull);
      // An animation ends on the first frame past its duration.
      await tester.pump(duration ~/ 2 + const Duration(milliseconds: 1));
      expect(_title, findsNothing);
    });

    testWidgets('the banner fades or grows, and none shows it at once', (
      tester,
    ) async {
      await _pump(
        tester,
        theme: const UpdateGateTheme(transition: UpdateBannerTransition.fade),
      );
      final fade = find.ancestor(
        of: _title,
        matching: find.byType(FadeTransition),
      );
      expect(tester.widget<FadeTransition>(fade.first).opacity.value, 0);
      await tester.pumpAndSettle();
      expect(tester.widget<FadeTransition>(fade.first).opacity.value, 1);

      await tester.pumpWidget(const SizedBox());
      await _pump(
        tester,
        theme: const UpdateGateTheme(transition: UpdateBannerTransition.size),
      );
      final size = find.ancestor(
        of: _title,
        matching: find.byType(SizeTransition),
      );
      expect(tester.widget<SizeTransition>(size).alignment, isNull);
      expect(tester.widget<SizeTransition>(size).sizeFactor.value, 0);

      await tester.pumpWidget(const SizedBox());
      await _pump(
        tester,
        theme: const UpdateGateTheme(transition: UpdateBannerTransition.none),
      );
      expect(
        find.ancestor(of: _title, matching: find.byType(AnimatedSwitcher)),
        findsNothing,
      );
    });

    testWidgets('steps cross-fade, and the progress glides', (tester) async {
      const duration = Duration(milliseconds: 200);
      final fake = await _pump(
        tester,
        theme: const UpdateGateTheme(
          transition: UpdateBannerTransition.fade,
          transitionDuration: duration,
          transitionCurve: Curves.linear,
          animateProgress: true,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Update'));
      await tester.pump();
      await tester.pump(duration ~/ 2);
      // The old step fades out while the new one fades in.
      expect(find.text('Not now'), findsOneWidget);
      expect(find.text('Downloading the update…'), findsOneWidget);
      await tester.pump(duration);
      expect(find.text('Not now'), findsNothing);

      double value() => tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value!;
      fake.onProgress!(50, 100);
      await tester.pump();
      expect(value(), 0.5);
      fake.onProgress!(60, 100);
      await tester.pump();
      await tester.pump(duration ~/ 2);
      expect(value(), closeTo(0.55, 0.001));
      await tester.pump(duration ~/ 2);
      expect(value(), 0.6);
    });

    testWidgets('nothing moves when the system removes animations', (
      tester,
    ) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      final fake = await _pump(
        tester,
        theme: const UpdateGateTheme(
          transition: UpdateBannerTransition.slide,
          animateProgress: true,
        ),
      );
      expect(
        find.ancestor(of: _title, matching: find.byType(AnimatedSwitcher)),
        findsNothing,
      );
      await tester.tap(find.text('Update'));
      await tester.pump();
      expect(find.text('Not now'), findsNothing);
      fake.onProgress!(50, 100);
      await tester.pump();
      fake.onProgress!(60, 100);
      await tester.pump();
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        0.6,
      );
      fake.downloading.completeError(_failure);
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('Not now'));
      await tester.pump();
      expect(_title, findsNothing);
    });

    testWidgets('without animations an unknown progress stands still', (
      tester,
    ) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      for (final layout in UpdateBannerLayout.values) {
        final fake = await _pump(
          tester,
          theme: UpdateGateTheme(layout: layout),
        );
        // A download of unknown size, then the install: both settle.
        await tester.tap(find.text('Update'));
        await tester.pumpAndSettle();
        fake.downloading.complete(File('update.apk'));
        await tester.pumpAndSettle();
        expect(fake.installs, 1, reason: layout.name);
        await tester.pumpWidget(const SizedBox());
      }
    });
  });

  group('compact', () {
    const compact = UpdateGateTheme(layout: UpdateBannerLayout.compact);

    testWidgets('one line; the version opens the notes', (tester) async {
      final handle = tester.ensureSemantics();
      await _pump(tester, theme: compact);
      expect(_title, findsNothing);
      expect(find.text('1.1.0 (43.0 MB)'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Version 1.1.0 is available (43.0 MB)'),
        findsOneWidget,
      );
      expect(find.text('Update'), findsOneWidget);
      expect(find.bySemanticsLabel('Not now'), findsOneWidget);
      expect(
        tester.getSize(find.byType(Wrap)).height,
        kMinInteractiveDimension,
      );
      expect(find.text('- Faster sync'), findsNothing);
      expect(
        tester.getSemantics(find.byType(TextButton)),
        isSemantics(isButton: true, hasExpandedState: true, isExpanded: false),
      );

      await tester.tap(find.text('1.1.0 (43.0 MB)'));
      await tester.pump();
      expect(find.text('- Faster sync'), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(TextButton)),
        isSemantics(isButton: true, hasExpandedState: true, isExpanded: true),
      );
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));

      await tester.tap(find.byIcon(Icons.close));
      await tester.pump();
      expect(find.text('1.1.0 (43.0 MB)'), findsNothing);
      expect(find.text('app'), findsOneWidget);
      handle.dispose();
    });

    testWidgets('without notes, the version is plain text', (tester) async {
      await _pump(
        tester,
        theme: compact,
        release: fakeRelease(notes: ''),
      );
      expect(find.text('1.1.0 (43.0 MB)'), findsOneWidget);
      expect(find.byType(TextButton), findsNothing);
    });

    testWidgets('downloads along the edge, installs, and comes back', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      final fake = await _pump(
        tester,
        theme: compact.copyWith(progressColor: Colors.green),
      );
      await tester.tap(find.text('Update'));
      await tester.pump();
      expect(find.text('Downloading the update…'), findsOneWidget);
      expect(find.byIcon(Icons.close), findsNothing);
      expect(
        tester.getSemantics(find.text('Downloading the update…')),
        isSemantics(isLiveRegion: true, label: 'Downloading the update…'),
      );
      fake.onProgress!(50, 100);
      await tester.pump();
      final bar = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(bar.value, 0.5);
      expect(bar.minHeight, 3);
      expect(bar.color, Colors.green);
      // Along the banner's top edge.
      expect(
        tester.getTopLeft(find.byType(LinearProgressIndicator)).dy,
        tester.getTopLeft(find.byType(Wrap)).dy,
      );
      expect(find.text('Downloading the update… 50%'), findsOneWidget);

      fake.downloading.complete(File('update.apk'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Installing the update…'), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        isNull,
      );

      fake.installing.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('Update'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      handle.dispose();
    });

    testWidgets('a failure turns the line red and offers to retry', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      final fake = await _pump(tester, theme: compact);
      await tester.tap(find.text('Update'));
      await tester.pump();
      fake.downloading.completeError(_failure);
      await tester.pump();
      await tester.pump();
      final scheme = _theme(tester).colorScheme;
      expect(_banner(tester, find.byType(Wrap)).color, scheme.errorContainer);
      expect(
        tester.getSemantics(find.text('Incomplete file.')),
        isSemantics(isLiveRegion: true, label: 'Incomplete file.'),
      );
      final line = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(line.value, 1);
      expect(line.color, scheme.error);
      expect(find.bySemanticsLabel('Not now'), findsOneWidget);
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));

      fake.downloading = Completer();
      await tester.tap(find.bySemanticsLabel('Try again'));
      await tester.pump();
      expect(find.text('Downloading the update…'), findsOneWidget);
      handle.dispose();
    });
  });

  group('minimal', () {
    const minimal = UpdateGateTheme(layout: UpdateBannerLayout.minimal);

    testWidgets('a pill over the app, which keeps its padding', (tester) async {
      final handle = tester.ensureSemantics();
      tester.view.padding = FakeViewPadding(
        bottom: 24 * tester.view.devicePixelRatio,
      );
      addTearDown(tester.view.reset);
      await _pump(tester, theme: minimal);
      final app = tester.element(find.text('app'));
      expect(MediaQuery.paddingOf(app).bottom, 24);
      expect(
        tester.getSize(find.byType(Scaffold)),
        tester.view.physicalSize / tester.view.devicePixelRatio,
      );
      expect(
        find.bySemanticsLabel('Version 1.1.0 is available (43.0 MB)\nUpdate'),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel('Not now'), findsOneWidget);
      final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
      final pill = find
          .ancestor(
            of: find.byType(TextButton),
            matching: find.byType(Material),
          )
          .first;
      expect(tester.widget<Material>(pill).shape, const StadiumBorder());
      expect(
        tester.getBottomRight(pill),
        Offset(screen.width - 16, screen.height - 24 - 16),
      );
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));

      // A long press is "Not now" too.
      await tester.longPress(find.text('Update'));
      await tester.pump();
      expect(find.text('Update'), findsNothing);
      handle.dispose();
    });

    testWidgets('alignment and margin place the pill', (tester) async {
      await _pump(
        tester,
        theme: minimal.copyWith(
          minimalAlignment: Alignment.topLeft,
          minimalMargin: const EdgeInsets.all(8),
        ),
      );
      final pill = find
          .ancestor(
            of: find.byType(TextButton),
            matching: find.byType(Material),
          )
          .first;
      expect(tester.getTopLeft(pill), const Offset(8, 8));
    });

    testWidgets('a progress ring while downloading and installing', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      final fake = await _pump(tester, theme: minimal);
      await tester.tap(find.text('Update'));
      await tester.pump();
      fake.onProgress!(62, 100);
      await tester.pump();
      final ring = tester.widget<CircularProgressIndicator>(
        find.byType(CircularProgressIndicator),
      );
      expect(ring.value, 0.62);
      expect(find.text('62%'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Downloading the update… 62%'),
        findsOneWidget,
      );
      expect(
        tester.getSemantics(
          find.bySemanticsLabel('Downloading the update… 62%'),
        ),
        isSemantics(isLiveRegion: true, label: 'Downloading the update… 62%'),
      );
      expect(find.byIcon(Icons.close), findsNothing);

      fake.downloading.complete(File('update.apk'));
      await tester.pump();
      await tester.pump();
      expect(find.bySemanticsLabel('Installing the update…'), findsOneWidget);
      expect(
        tester
            .widget<CircularProgressIndicator>(
              find.byType(CircularProgressIndicator),
            )
            .value,
        isNull,
      );

      fake.installing.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('Update'), findsOneWidget);
      handle.dispose();
    });

    testWidgets('a failure turns it red and offers to retry', (tester) async {
      final handle = tester.ensureSemantics();
      final fake = await _pump(tester, theme: minimal);
      await tester.tap(find.text('Update'));
      await tester.pump();
      fake.downloading.completeError(_failure);
      await tester.pump();
      await tester.pump();
      final pill = find
          .ancestor(
            of: find.byType(TextButton),
            matching: find.byType(Material),
          )
          .first;
      expect(
        tester.widget<Material>(pill).color,
        _theme(tester).colorScheme.errorContainer,
      );
      expect(find.byIcon(Icons.refresh), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(TextButton)),
        isSemantics(
          isButton: true,
          isLiveRegion: true,
          label: 'Incomplete file.\nTry again',
        ),
      );
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));

      fake.downloading = Completer();
      await tester.tap(find.text('Try again'));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      handle.dispose();
    });

    testWidgets('a custom banner sits below the app, untouched by the theme', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => UpdateGate(
            distribution: FakeDistribution(fakeRelease()),
            theme: minimal.copyWith(transition: UpdateBannerTransition.size),
            bannerBuilder: (context, update) => const Text('custom'),
            child: child!,
          ),
          home: const Scaffold(body: Text('app')),
        ),
      );
      await tester.pump();
      expect(
        tester.getBottomLeft(find.text('custom')).dy,
        tester.view.physicalSize.height / tester.view.devicePixelRatio,
      );
      expect(
        find.ancestor(
          of: find.text('custom'),
          matching: find.byType(AnimatedSwitcher),
        ),
        findsNothing,
      );
    });
  });

  testWidgets('200% text on a small phone: nothing overflows', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);

    for (final layout in [
      UpdateBannerLayout.compact,
      UpdateBannerLayout.minimal,
    ]) {
      final fake = await _pump(tester, theme: UpdateGateTheme(layout: layout));
      expect(tester.takeException(), isNull);
      expect(find.text('Update').hitTestable(), findsOneWidget);
      if (layout == UpdateBannerLayout.compact) {
        // The line wraps instead of cutting the buttons off.
        expect(
          tester.getSize(find.byType(Wrap)).height,
          greaterThan(kMinInteractiveDimension),
        );
      }
      await tester.tap(find.text('Update'));
      await tester.pump();
      fake.onProgress!(62, 100);
      await tester.pump();
      expect(tester.takeException(), isNull);
      fake.downloading.completeError(_failure);
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.close).hitTestable(), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }

    await _pump(
      tester,
      theme: const UpdateGateTheme(layout: UpdateBannerLayout.compact),
      release: fakeRelease(notes: List.filled(40, '- A change.').join('\n')),
    );
    await tester.tap(find.text('1.1.0 (43.0 MB)'));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byType(SingleChildScrollView), findsOneWidget);
    expect(tester.getSize(find.byType(Scaffold)).height, greaterThan(200));
  });

  testWidgets('a long failure at 200% text keeps the buttons on screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    final handle = tester.ensureSemantics();
    // An http error with the APK's whole link, on a bad connection.
    final error = UpdateException(
      UpdateFailure.network,
      'Connection closed while receiving data, uri = '
      'https://cdn.example.com/${'a' * 240}.apk',
    );

    for (final layout in [
      UpdateBannerLayout.standard,
      UpdateBannerLayout.compact,
    ]) {
      final fake = await _pump(tester, theme: UpdateGateTheme(layout: layout));
      await tester.tap(find.text('Update'));
      await tester.pump();
      fake.downloading.completeError(error);
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull, reason: layout.name);
      for (final button in ['Try again', 'Not now']) {
        expect(
          find.bySemanticsLabel(button).hitTestable(),
          findsOneWidget,
          reason: '${layout.name}: $button',
        );
      }
      // Cut short on screen, read out in full.
      expect(_reads(error.message), 1, reason: layout.name);
      await tester.pumpWidget(const SizedBox());
    }
    handle.dispose();
  });

  testWidgets('the compact version and the pill\'s percent are texts', (
    tester,
  ) async {
    final texts = UpdateTexts(
      shortVersion: (r) => '${r.semver} · 43,0 MB',
      percent: (p) => '$p %',
    );
    await _pump(
      tester,
      texts: texts,
      theme: const UpdateGateTheme(layout: UpdateBannerLayout.compact),
    );
    expect(find.text('1.1.0 · 43,0 MB'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    final fake = await _pump(
      tester,
      texts: texts,
      theme: const UpdateGateTheme(layout: UpdateBannerLayout.minimal),
    );
    await tester.tap(find.text('Update'));
    await tester.pump();
    fake.onProgress!(62, 100);
    await tester.pump();
    expect(find.text('62 %'), findsOneWidget);
  });
}
