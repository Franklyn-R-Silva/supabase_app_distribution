import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

void main() {
  final manifest = ReleaseManifest(
    semver: '1.4.0',
    build: 12,
    url:
        'https://x.supabase.co/storage/v1/object/public/downloads_app/a/1.4.0/12/app-release.apk',
    sha256: 'abc',
    sizeBytes: 42,
    publishedAt: DateTime(2026, 12, 7, 21),
    notes: '- Faster sync',
    minSupportedBuild: 10,
    signingCertSha256: 'def',
  );

  test('round-trips through encode and decode', () {
    final text = manifest.encode();
    expect(text, contains('"publishedAt": "2026-12-07"'));
    expect(text, endsWith('}\n'));
    final back = ReleaseManifest.decode(text);
    expect(back.toJson(), manifest.toJson());
    expect(back.version, '1.4.0+12');
  });

  test('round-trips the APK of each ABI, and omits the map without', () {
    final split = ReleaseManifest.fromJson({
      ...manifest.toJson(),
      'apks': {
        'arm64-v8a': {'url': 'a64', 'sha256': 'AA', 'sizeBytes': 40},
        'armeabi-v7a': {'url': 'a32', 'sha256': 'bb', 'sizeBytes': '30'},
      },
    });
    expect(split.apks, {
      'arm64-v8a': (url: 'a64', sha256: 'aa', sizeBytes: 40),
      'armeabi-v7a': (url: 'a32', sha256: 'bb', sizeBytes: 30),
    });
    expect(ReleaseManifest.decode(split.encode()).toJson(), split.toJson());
    expect(manifest.toJson(), isNot(contains('apks')));
  });

  test('drops an ABI entry it cannot use instead of the release', () {
    final m = ReleaseManifest.fromJson({
      ...manifest.toJson(),
      'apks': {
        'arm64-v8a': {'url': 'a64', 'sha256': ' '},
        'x86_64': 'x',
        'armeabi-v7a': {'url': 'a32', 'sha256': 'bb'},
      },
    });
    expect(m.apks.keys, ['armeabi-v7a']);
    expect(m.apks['armeabi-v7a']!.sizeBytes, 0);
    expect(
      ReleaseManifest.fromJson({...manifest.toJson(), 'apks': []}).apks,
      isEmpty,
    );
  });

  test('accepts a build typed as text by a hand edit', () {
    final m = ReleaseManifest.fromJson({
      'semver': '1.0.0',
      'build': ' 7 ',
      'url': 'u',
      'sha256': 'ABC',
    });
    expect(m.build, 7);
    expect(m.sha256, 'abc');
    expect(m.minSupportedBuild, isNull);
    expect(m.isRequiredFor(1), isFalse);
    expect(m.publishedAt, isNull);
    expect(m.apks, isEmpty); // A manifest from before per-ABI APKs.
  });

  test('rejects missing, blank and non-integer required fields', () {
    expect(
      () =>
          ReleaseManifest.fromJson({'semver': '1.0.0', 'build': 1, 'url': ' '}),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('url, sha256'),
        ),
      ),
    );
    expect(
      () => ReleaseManifest.fromJson({
        'semver': '1',
        'build': '1.5',
        'url': 'u',
        'sha256': 's',
      }),
      throwsFormatException,
    );
    expect(() => ReleaseManifest.decode('[]'), throwsFormatException);
  });

  test('isRequiredFor follows minSupportedBuild', () {
    expect(manifest.isRequiredFor(9), isTrue); // below minSupportedBuild
    expect(manifest.isRequiredFor(10), isFalse); // optional update
    expect(manifest.isRequiredFor(12), isFalse); // already on it
    // A mandatory release: the floor is the release itself.
    final mandatory = ReleaseManifest.fromJson({
      ...manifest.toJson(),
      'minSupportedBuild': 12,
    });
    expect(mandatory.isRequiredFor(11), isTrue);
    expect(mandatory.isRequiredFor(12), isFalse);
  });

  test('StorageLayout paths', () {
    expect(StorageLayout.defaultBucket, 'downloads_app');
    expect(StorageLayout.latest('com.acme.app'), 'com.acme.app/latest.json');
    expect(StorageLayout.release('a', '1.0.0', 7), 'a/1.0.0/7/release.json');
    expect(StorageLayout.apk('a', '1.0.0', 7), 'a/1.0.0/7/app-release.apk');
    expect(
      StorageLayout.apk('a', '1.0.0', 7, abi: 'arm64-v8a'),
      'a/1.0.0/7/app-arm64-v8a-release.apk',
    );
  });
}
