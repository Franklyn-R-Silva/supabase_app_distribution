import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/src/publisher/signing.dart';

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

  group('findApksigner', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('apksigner_'));
    tearDown(() => dir.deleteSync(recursive: true));

    String tool(String sdk, String version) {
      final name = Platform.isWindows ? 'apksigner.bat' : 'apksigner';
      return (File(
        '${dir.path}/$sdk/build-tools/$version/$name',
      )..createSync(recursive: true)).path;
    }

    test('picks the newest build-tools by number, not by text', () {
      tool('sdk', '9.0.0');
      final newest = tool('sdk', '34.0.0');
      expect(
        findApksigner(dir.path, {'ANDROID_HOME': '${dir.path}/sdk'}),
        newest,
      );
    });

    test('falls back to sdk.dir of android/local.properties', () {
      final found = tool('from_properties', '35.0.1');
      File('${dir.path}/android/local.properties')
        ..createSync(recursive: true)
        ..writeAsStringSync('sdk.dir=${dir.path}/from_properties\n');
      expect(findApksigner(dir.path, {}), found);
      expect(findApksigner('${dir.path}/nowhere', {}), isNull);
    });
  });
}
