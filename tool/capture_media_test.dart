// Renders the frames of the README images from the package's own code: the
// UpdateGate widget, and the publisher's real `--dry-run` output.
//
// Run by hand from the repository root (CI does not: it needs DejaVu Sans
// Mono and writes files):
//
//   flutter test tool/capture_media_test.dart
//   python3 tool/build_media.py
//
// Frames land in screenshots/frames/<scene>/, one PNG per frame.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/src/publisher/cli.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

final _framesRoot = Directory('screenshots/frames');
const _monoFont = '/usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono.ttf';
const _signingKey =
    '89ba2f39c6af8a4343d57ee257af0e9c9b435909b500e219276a3649b1688a4b';
const _apkBytes = 32610304; // 31.1 MB
const _notes =
    '- Fixes the login on slow networks.\n'
    '- Drafts sync when the connection returns.';

ReleaseManifest _release({int? minSupportedBuild}) => ReleaseManifest(
  semver: '1.4.0',
  build: 12,
  url:
      'https://<project-ref>.supabase.co/storage/v1/object/public/'
      'downloads_app/com.example.app/1.4.0/12/app-release.apk',
  sha256: 'unused',
  sizeBytes: _apkBytes,
  notes: _notes,
  minSupportedBuild: minSupportedBuild,
);

void main() {
  setUpAll(_loadFonts);

  testWidgets('update flow', (tester) async {
    final recorder = await _Recorder.start(tester, 'update_flow', _phone);
    final fake = _FakeDistribution(_release())..checking = Completer();
    await recorder.pumpApp(_SampleApp(distribution: fake));
    await recorder.hold(const Duration(milliseconds: 900), fps: 10);

    fake.checking!.complete(fake.release);
    await recorder.hold(const Duration(milliseconds: 1800), fps: 10);

    await recorder.tap(find.text('Update'));
    const steps = 30;
    for (var i = 1; i <= steps; i++) {
      final t = Curves.easeInOut.transform(i / steps);
      fake.onProgress!((_apkBytes * t).round(), _apkBytes);
      await tester.pump(const Duration(milliseconds: 80));
      await recorder.shot(ms: 80);
    }
    await recorder.hold(const Duration(milliseconds: 500), fps: 10);

    fake.downloading.complete(File('app-release.apk'));
    await recorder.hold(const Duration(milliseconds: 1600), fps: 15);
    await recorder.finish();
  });

  testWidgets('update states', (tester) async {
    final optional = _FakeDistribution(_release());
    final downloading = _FakeDistribution(_release());
    final failed = _FakeDistribution(_release());
    final required = _FakeDistribution(_release(minSupportedBuild: 12));
    final recorder = await _Recorder.start(
      tester,
      'still_states',
      const Size(1656, 872),
      pixelRatio: 1.5,
    );
    await recorder.pumpApp(
      _Showcase(
        phones: {
          'Optional update': optional,
          'Downloading': downloading,
          'Download failed': failed,
          'Required update': required,
        },
      ),
    );
    await tester.pump();

    Finder update(int phone) => find.descendant(
      of: find.byKey(ValueKey(phone)),
      matching: find.text('Update'),
    );
    await tester.tap(update(1));
    await tester.tap(update(2));
    await tester.pump();
    downloading.onProgress!(62, 100);
    failed.downloading.completeError(
      const UpdateException(
        UpdateFailure.corrupted,
        'The downloaded file is incomplete. Try again to download it again.',
      ),
    );
    await recorder.pumpFor(const Duration(milliseconds: 600));
    await recorder.shot();
    await recorder.finish();
  });

  testWidgets('update layouts', (tester) async {
    final styled = _FakeDistribution(_release());
    final compact = _FakeDistribution(_release());
    final minimal = _FakeDistribution(_release());
    final ring = _FakeDistribution(_release());
    // Clear of the sample app's floating action button.
    const pill = UpdateGateTheme(
      layout: UpdateBannerLayout.minimal,
      minimalMargin: EdgeInsetsDirectional.only(end: 16, bottom: 88),
    );
    final recorder = await _Recorder.start(
      tester,
      'still_layouts',
      const Size(1656, 872),
      pixelRatio: 1.5,
    );
    await recorder.pumpApp(
      _Showcase(
        phones: {
          'Styled': styled,
          'Compact': compact,
          'Minimal': minimal,
          'Minimal, downloading': ring,
        },
        themes: {
          'Styled': _brand,
          'Compact': const UpdateGateTheme(layout: UpdateBannerLayout.compact),
          'Minimal': pill,
          'Minimal, downloading': pill,
        },
      ),
    );
    // The styled banner slides in.
    await recorder.pumpFor(const Duration(milliseconds: 600));

    for (final phone in [0, 3]) {
      await tester.tap(
        find.descendant(
          of: find.byKey(ValueKey(phone)),
          matching: find.text('Update'),
        ),
      );
    }
    await tester.pump();
    styled.onProgress!(62, 100);
    ring.onProgress!(62, 100);
    await recorder.pumpFor(const Duration(milliseconds: 600));
    await recorder.shot();
    await recorder.finish();
  });

  testWidgets('publisher dry run', (tester) async {
    final output = (await tester.runAsync(_dryRun))!;
    final recorder = await _Recorder.start(
      tester,
      'publish',
      const Size(860, 650),
    );
    final lines = ValueNotifier<List<String>>([]);
    await recorder.pumpApp(_Terminal(lines: lines));
    await recorder.hold(const Duration(milliseconds: 600), fps: 5);

    const command = 'dart run supabase_app_distribution --dry-run';
    for (var i = 1; i <= command.length; i++) {
      lines.value = ['\$ ${command.substring(0, i)}'];
      await tester.pump();
      await recorder.shot(ms: 45);
    }
    await recorder.hold(const Duration(milliseconds: 500), fps: 5);

    // The manifest is one write in the CLI, so it appears at once here too.
    final json = output.indexOf('  {');
    final chunks = [
      ...output.substring(0, json).trimRight().split('\n'),
      output.substring(json, output.lastIndexOf('  }') + 3),
      ...output
          .substring(output.lastIndexOf('  }') + 4)
          .trimRight()
          .split('\n'),
    ];
    for (final chunk in chunks) {
      lines.value = [...lines.value, ...chunk.split('\n')];
      await tester.pump();
      await recorder.shot(ms: chunk.contains('\n') ? 700 : 260);
    }
    lines.value = [...lines.value, '\$ '];
    await recorder.hold(const Duration(milliseconds: 3000), fps: 1);
    await recorder.finish();
  });
}

const _phone = Size(360, 720);

/// The styled variant of the example app: brand colors with white text (over
/// 4.5:1), a thick rounded bar and a slide-in.
final _brand = UpdateGateTheme(
  bannerColor: const Color(0xFF0B3D2E),
  bannerFailedColor: const Color(0xFF5C1A1A),
  foregroundColor: Colors.white,
  titleStyle: const TextStyle(fontWeight: FontWeight.w600),
  bannerShape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
  ),
  bannerElevation: 4,
  progressColor: const Color(0xFF3DDC97),
  progressTrackColor: Colors.white24,
  progressHeight: 6,
  progressBorderRadius: BorderRadius.circular(3),
  updateButtonStyle: FilledButton.styleFrom(
    backgroundColor: const Color(0xFF3DDC97),
    foregroundColor: const Color(0xFF0B3D2E),
  ),
  laterButtonStyle: TextButton.styleFrom(foregroundColor: Colors.white),
  transition: UpdateBannerTransition.slide,
  animateProgress: true,
);

/// Runs the real publisher with `--dry-run` against an in-memory Storage that
/// already holds release 1.3.2+11; returns what it printed.
Future<String> _dryRun() async {
  final app = await Directory.systemTemp.createTemp('app_distribution_media');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final host = 'http://127.0.0.1:${server.port}';
  final published = ReleaseManifest(
    semver: '1.3.2',
    build: 11,
    url:
        '$host/storage/v1/object/public/'
        'downloads_app/com.example.app/1.3.2/11/app-release.apk',
    sha256: '0' * 64,
    sizeBytes: _apkBytes,
    notes: '- First release.',
    signingCertSha256: _signingKey,
  );
  server.listen((request) {
    final latest = request.uri.path.endsWith('/latest.json');
    request.response
      ..statusCode = latest ? 200 : 400
      ..write(latest ? published.encode() : '{"error":"not_found"}')
      ..close();
  });
  try {
    File(
      '${app.path}/pubspec.yaml',
    ).writeAsStringSync('name: my_app\nversion: 1.4.0+11\n');
    File('${app.path}/CHANGELOG.md').writeAsStringSync('## 1.4.0\n\n$_notes\n');
    File('${app.path}/android/app/build.gradle.kts')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        'android {\n  defaultConfig {\n'
        '    applicationId = "com.example.app"\n  }\n}\n',
      );
    File('${app.path}/$defaultApkPath')
      ..createSync(recursive: true)
      ..writeAsBytesSync(Uint8List(_apkBytes));

    final out = StringBuffer();
    final code = await HttpOverrides.runWithHttpOverrides(
      () => Publisher(
        root: app.path,
        environment: {'SUPABASE_URL': host},
        out: out,
        err: out,
        signingCert: (_) async => _signingKey,
        apkBadging: (_) async =>
            (package: 'com.example.app', versionCode: 11, minSdk: null),
      ).run(['--dry-run']),
      // flutter_test answers every request with HTTP 400; this one is real.
      _RealHttp(),
    );
    expect(code, 0, reason: '$out');
    return '$out'.replaceAll(host, 'https://<project-ref>.supabase.co');
  } finally {
    await server.close(force: true);
    app.deleteSync(recursive: true);
  }
}

class _RealHttp extends HttpOverrides {}

class _FakeDistribution implements SupabaseAppDistribution {
  _FakeDistribution(this.release);

  final ReleaseManifest release;
  Completer<ReleaseManifest?>? checking;
  final downloading = Completer<File>();
  void Function(int received, int total)? onProgress;

  @override
  Future<ReleaseManifest?> checkForUpdate() async =>
      checking == null ? release : checking!.future;

  @override
  Future<int> installedBuild() async => 11;

  @override
  Future<bool> isDownloaded(ReleaseManifest release) async => false;

  @override
  Future<File> download(
    ReleaseManifest release, {
    void Function(int received, int total)? onProgress,
  }) {
    this.onProgress = onProgress;
    return downloading.future;
  }

  // Android's installer takes over from here: the gate stays on "Installing".
  @override
  Future<void> install(File apk) => Completer<void>().future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A small notes app behind the gate.
class _SampleApp extends StatelessWidget {
  const _SampleApp({required this.distribution, this.theme});

  final SupabaseAppDistribution distribution;
  final UpdateGateTheme? theme;

  static const _items = [
    ('Grocery list', 'Today', Icons.shopping_basket_outlined),
    ('Team meeting', 'Yesterday', Icons.groups_outlined),
    ('Trip to the coast', 'Mon', Icons.beach_access_outlined),
    ('Books to read', 'Sun', Icons.menu_book_outlined),
    ('Workout plan', 'Sat', Icons.fitness_center_outlined),
    ('Lemon pasta recipe', 'Fri', Icons.restaurant_outlined),
    ('Garden to-dos', 'Thu', Icons.yard_outlined),
    ('Gift ideas', 'Wed', Icons.redeem_outlined),
  ];

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF0E7C86),
        splashFactory: InkRipple.splashFactory,
      ),
      builder: (context, child) =>
          UpdateGate(distribution: distribution, theme: theme, child: child!),
      home: Scaffold(
        appBar: AppBar(title: const Text('Notes')),
        body: ListView(
          children: [
            for (final (title, day, icon) in _items)
              ListTile(
                leading: CircleAvatar(child: Icon(icon)),
                title: Text(title),
                subtitle: Text(day),
              ),
          ],
        ),
        floatingActionButton: FloatingActionButton(
          onPressed: () {},
          child: const Icon(Icons.add),
        ),
      ),
    );
  }
}

/// Phones side by side, each with its own app and gate, and a caption.
class _Showcase extends StatelessWidget {
  const _Showcase({required this.phones, this.themes = const {}});

  final Map<String, SupabaseAppDistribution> phones;

  /// The gate's theme of each phone, by caption.
  final Map<String, UpdateGateTheme> themes;

  @override
  Widget build(BuildContext context) {
    final entries = phones.entries.toList();
    return Directionality(
      textDirection: TextDirection.ltr,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFFEEF0FF), Color(0xFFE2DEFA)],
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var i = 0; i < entries.length; i++) ...[
              if (i > 0) const SizedBox(width: 40),
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    key: ValueKey(i),
                    width: _phone.width,
                    height: _phone.height,
                    clipBehavior: Clip.antiAlias,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(28),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x33281E5A),
                          blurRadius: 32,
                          offset: Offset(0, 12),
                        ),
                      ],
                    ),
                    child: _SampleApp(
                      distribution: entries[i].value,
                      theme: themes[entries[i].key],
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    entries[i].key,
                    style: const TextStyle(
                      fontFamily: 'Roboto',
                      fontSize: 22,
                      fontWeight: FontWeight.w500,
                      color: Color(0xFF334155),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// A terminal window showing [lines], wrapped at its width like a terminal.
class _Terminal extends StatelessWidget {
  const _Terminal({required this.lines});

  final ValueNotifier<List<String>> lines;

  static const _columns = 98;
  static const _text = TextStyle(
    fontFamily: 'Mono',
    fontSize: 13,
    height: 1.45,
    color: Color(0xFFCBD5E1),
  );

  @override
  Widget build(BuildContext context) {
    Widget dot(int color) => Container(
      width: 12,
      height: 12,
      margin: const EdgeInsets.only(right: 8),
      decoration: BoxDecoration(color: Color(color), shape: BoxShape.circle),
    );
    return Directionality(
      textDirection: TextDirection.ltr,
      child: ColoredBox(
        color: const Color(0xFF0D1117),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: const Color(0xFF0A0F1E),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0x29E2E8F0)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                  child: Row(
                    children: [
                      dot(0xFFFF5F57),
                      dot(0xFFFEBC2E),
                      dot(0xFF28C840),
                      Expanded(
                        child: Text(
                          '~/my_app',
                          textAlign: TextAlign.center,
                          style: _text.copyWith(color: const Color(0xFF64748B)),
                        ),
                      ),
                      const SizedBox(width: 60),
                    ],
                  ),
                ),
                const Divider(height: 1, color: Color(0x29E2E8F0)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  child: ValueListenableBuilder<List<String>>(
                    valueListenable: lines,
                    builder: (context, value, _) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final line in value)
                          for (
                            var i = 0;
                            i < line.length || i == 0;
                            i += _columns
                          )
                            _line(
                              line.substring(
                                i,
                                (i + _columns).clamp(0, line.length),
                              ),
                              first: i == 0,
                              whole: line,
                            ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _line(String text, {required bool first, required String whole}) {
    if (first && text.startsWith(r'$ ')) {
      return Text.rich(
        TextSpan(
          children: [
            const TextSpan(
              text: r'$ ',
              style: TextStyle(color: Color(0xFF2DD4BF)),
            ),
            TextSpan(
              text: text.substring(2),
              style: const TextStyle(
                color: Color(0xFFF8FAFC),
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        style: _text,
      );
    }
    final color = whole.startsWith('  ')
        ? const Color(0xFF94A3B8)
        : whole.startsWith('--dry-run:')
        ? const Color(0xFF2DD4BF)
        : RegExp(r'^(version|apk|sha256|target) ').hasMatch(whole)
        ? const Color(0xFFC4B5FD)
        : null;
    return Text(text, softWrap: false, style: _text.copyWith(color: color));
  }
}

class _Recorder {
  _Recorder._(this.tester, this.directory, this.pixelRatio);

  static Future<_Recorder> start(
    WidgetTester tester,
    String name,
    Size size, {
    double pixelRatio = 2,
  }) async {
    tester.view
      ..physicalSize = size * pixelRatio
      ..devicePixelRatio = pixelRatio;
    // flutter_test draws shadows as thin black outlines; draw them for real.
    debugDisableShadows = false;
    addTearDown(tester.view.reset);
    final directory = Directory('${_framesRoot.path}/$name');
    await tester.runAsync(() async {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
      directory.createSync(recursive: true);
    });
    return _Recorder._(tester, directory, pixelRatio);
  }

  final WidgetTester tester;
  final Directory directory;
  final double pixelRatio;
  final GlobalKey _boundary = GlobalKey();
  final ValueNotifier<Offset?> _touch = ValueNotifier(null);
  final List<int> _durations = [];
  int _frame = 0;

  Future<void> pumpApp(Widget app) async {
    await tester.pumpWidget(
      RepaintBoundary(
        key: _boundary,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Stack(
            children: [
              Positioned.fill(child: app),
              // Android's "show taps" dot, so the GIF shows what was pressed.
              ValueListenableBuilder<Offset?>(
                valueListenable: _touch,
                builder: (context, at, _) => at == null
                    ? const SizedBox.shrink()
                    : Positioned(
                        left: at.dx - 22,
                        top: at.dy - 22,
                        child: IgnorePointer(
                          child: Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: const Color(0x55FFFFFF),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: const Color(0x66000000),
                                width: 2,
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> pumpFor(Duration duration) async {
    const step = Duration(milliseconds: 50);
    for (var elapsed = Duration.zero; elapsed < duration; elapsed += step) {
      await tester.pump(step);
    }
  }

  Future<void> hold(Duration duration, {int fps = 15}) async {
    final frames = duration.inMilliseconds * fps ~/ 1000;
    for (var f = 0; f < frames; f++) {
      await tester.pump(Duration(milliseconds: 1000 ~/ fps));
      await shot(ms: 1000 ~/ fps);
    }
  }

  /// Taps [finder] with a visible touch dot.
  Future<void> tap(Finder finder) async {
    _touch.value = tester.getCenter(finder);
    await hold(const Duration(milliseconds: 400), fps: 10);
    await tester.tap(finder);
    await tester.pump();
    await shot(ms: 150);
    _touch.value = null;
    await tester.pump();
  }

  /// Captures one frame, shown for [ms] milliseconds in the GIF.
  Future<void> shot({int ms = 100}) async {
    _durations.add(ms);
    final boundary =
        _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final name =
        '${directory.path}/${(_frame++).toString().padLeft(4, '0')}.png';
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: pixelRatio);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      File(name).writeAsBytesSync(bytes!.buffer.asUint8List());
    });
  }

  Future<void> finish() async {
    await tester.runAsync(() async {
      File(
        '${directory.path}/durations.txt',
      ).writeAsStringSync(_durations.join(' '));
    });
    // Let gesture timers run out before the test ends.
    await pumpFor(const Duration(seconds: 1));
    debugDisableShadows = true;
  }
}

Future<void> _loadFonts() async {
  final fonts = '${_flutterRoot()}/bin/cache/artifacts/material_fonts';
  Future<ByteData> bytes(String path) async =>
      ByteData.sublistView(await File(path).readAsBytes());

  final roboto = FontLoader('Roboto');
  // The SDK's file names, case included: Linux file systems tell them apart.
  for (final weight in ['Regular', 'Medium', 'Bold']) {
    roboto.addFont(bytes('$fonts/Roboto-$weight.ttf'));
  }
  await roboto.load();
  await (FontLoader(
    'MaterialIcons',
  )..addFont(bytes('$fonts/MaterialIcons-Regular.otf'))).load();

  if (!File(_monoFont).existsSync()) {
    throw StateError('Install DejaVu Sans Mono: $_monoFont is missing.');
  }
  await (FontLoader('Mono')
        ..addFont(bytes(_monoFont))
        ..addFont(bytes(_monoFont.replaceFirst('.ttf', '-Bold.ttf'))))
      .load();
}

String _flutterRoot() {
  final fromEnv = Platform.environment['FLUTTER_ROOT'];
  if (fromEnv != null && Directory(fromEnv).existsSync()) return fromEnv;
  // .../bin/cache/artifacts/engine/<platform>/flutter_tester
  var dir = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 5; i++) {
    dir = dir.parent;
  }
  return dir.path;
}
