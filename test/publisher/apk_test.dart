import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/src/publisher/apk.dart';

void main() {
  test('normalizeFingerprint makes keytool and apksigner forms equal', () {
    expect(normalizeFingerprint('AB:CD:12:ef'), 'abcd12ef');
    expect(normalizeFingerprint(' abcd12EF\n'), 'abcd12ef');
  });

  test('explainSigningMismatch passes the same key in any form', () {
    final key = 'ab' * 32;
    expect(
      explainSigningMismatch(
        pinned: key.toUpperCase(),
        found: key,
        pinSource: 's',
      ),
      isNull,
    );
    expect(
      explainSigningMismatch(
        pinned: key,
        found: 'cd' * 32,
        pinSource: 'signing_sha256 in pubspec.yaml',
      ),
      allOf(
        contains('INSTALL_FAILED_UPDATE_INCOMPATIBLE'),
        contains('signing_sha256 in pubspec.yaml'),
        contains('--allow-new-signing-key'),
      ),
    );
  });

  test('javaFromFlutterDoctor reads the JDK Flutter uses', () {
    expect(
      javaFromFlutterDoctor(
        '[✓] Android toolchain\n'
        '    • Java binary at: /opt/android-studio/jbr/bin/java\r\n'
        '    • Java version OpenJDK 21',
      ),
      '/opt/android-studio/jbr/bin/java',
    );
    expect(javaFromFlutterDoctor('no java here'), isNull);
  });

  group('findBuildTool', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('apksigner_'));
    tearDown(() => dir.deleteSync(recursive: true));

    String tool(String sdk, String version) {
      return (File(
        '${dir.path}/$sdk/build-tools/$version/lib/apksigner.jar',
      )..createSync(recursive: true)).path;
    }

    test('picks the newest build-tools by number, not by text', () {
      tool('sdk', '9.0.0');
      final newest = tool('sdk', '34.0.0');
      expect(
        findBuildTool(dir.path, {
          'ANDROID_HOME': '${dir.path}/sdk',
        }, 'lib/apksigner.jar'),
        newest,
      );
    });

    test('falls back to sdk.dir of android/local.properties', () {
      final found = tool('from_properties', '35.0.1');
      File('${dir.path}/android/local.properties')
        ..createSync(recursive: true)
        ..writeAsStringSync('sdk.dir=${dir.path}/from_properties\n');
      expect(findBuildTool(dir.path, {}, 'lib/apksigner.jar'), found);
      expect(
        findBuildTool('${dir.path}/nowhere', {}, 'lib/apksigner.jar'),
        isNull,
      );
    });
  });

  test('parseBadging reads the package line of aapt2 and the minSdk', () {
    expect(
      parseBadging(
        "package: name='com.example.shop' versionCode='13' "
        "versionName='1.4.0' platformBuildVersionName='15'\n"
        "sdkVersion:'21'\n"
        "targetSdkVersion:'35'\n",
      ),
      (package: 'com.example.shop', versionCode: 13, minSdk: 21),
    );
    expect(parseBadging("package: name='a' versionCode='1'\n"), (
      package: 'a',
      versionCode: 1,
      minSdk: null,
    ));
    expect(parseBadging("sdkVersion:'21'\n"), isNull);
    expect(parseBadging("package: name='a' versionName='1'\n"), isNull);
  });

  test('explainApkMismatch checks the versionCode, then the package', () {
    const badging = (package: 'com.a', versionCode: 12, minSdk: 21);
    String? explain(int? build, String folder, {bool gradle = true}) =>
        explainApkMismatch(
          badging: badging,
          build: build,
          folder: folder,
          folderFromGradle: gradle,
        );
    expect(explain(12, 'com.a'), isNull);
    expect(explain(null, 'com.a'), isNull);
    expect(explain(13, 'com.a'), contains('versionCode 12, but this publish'));
    expect(explain(12, 'com.b'), contains('The APK is com.a'));
    expect(explain(12, 'custom', gradle: false), isNull);
    expect(
      explainApkMismatch(
        badging: badging,
        build: 12,
        folder: 'custom',
        folderFromGradle: false,
        publishedPackage: 'com.b',
      ),
      contains('The APK is com.a, but the release published to custom'),
    );
  });

  test('findBuildTool finds aapt2 next to apksigner', () {
    final dir = Directory.systemTemp.createTempSync('aapt2_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final name = Platform.isWindows ? 'aapt2.exe' : 'aapt2';
    final aapt2 = File('${dir.path}/build-tools/35.0.0/$name')
      ..createSync(recursive: true);
    expect(
      findBuildTool('/nowhere', {'ANDROID_HOME': dir.path}, name),
      aapt2.path,
    );
  });
}
