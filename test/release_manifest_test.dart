import 'dart:math';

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

  test('reads packageName, and skips fields it does not know, as 0.1.x '
      'apps do', () {
    final m = ReleaseManifest.fromJson({
      ...manifest.toJson(),
      'packageName': 'com.acme.app',
      'addedLater': {'any': 'shape'},
    });
    expect(m.packageName, 'com.acme.app');
    expect(m.build, 12);
    expect(ReleaseManifest.decode(m.encode()).toJson(), m.toJson());
    // Absent, not null, when unknown: older manifests stay as they were.
    expect(manifest.toJson(), isNot(contains('packageName')));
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
    expect(m.minSdk, isNull); // And from before minSdk.
  });

  test('round-trips minSdk, and leaves it out when unknown', () {
    final m = ReleaseManifest.fromJson({...manifest.toJson(), 'minSdk': '24'});
    expect(m.minSdk, 24);
    expect(ReleaseManifest.decode(m.encode()).minSdk, 24);
    expect(manifest.minSdk, isNull);
    expect(manifest.toJson(), isNot(contains('minSdk')));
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

  group('staged rollout', () {
    ReleaseManifest at(int percent, {int build = 12}) =>
        ReleaseManifest.fromJson({
          ...manifest.toJson(),
          'build': build,
          'rolloutPercent': percent,
        });
    final random = Random(59);
    final ids = [
      for (var i = 0; i < 10000; i++)
        [
          for (var b = 0; b < 16; b++)
            random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ].join(),
    ];

    test('round-trips rolloutPercent, and omits it without', () {
      expect(ReleaseManifest.decode(at(10).encode()).rolloutPercent, 10);
      expect(manifest.toJson(), isNot(contains('rolloutPercent')));
      expect(manifest.rolloutPercent, isNull);
    });

    test('about 10% of installs are in a 10% rollout', () {
      final inside = ids.where(at(10).isInRollout).length;
      expect(inside, inInclusiveRange(900, 1100));
    });

    test('the same install and build always get the same answer; raising '
        'only adds installs', () {
      for (final id in ids.take(1000)) {
        expect(at(30).isInRollout(id), at(30).isInRollout(id));
        if (at(10).isInRollout(id)) expect(at(50).isInRollout(id), isTrue);
      }
      expect(ids.where(at(0).isInRollout), isEmpty);
      expect(ids.every(at(100).isInRollout), isTrue);
      // Not a staged rollout: no install is in a group.
      expect(ids.where(manifest.isInRollout), isEmpty);
    });

    test('each build picks another group to go first', () {
      final first = ids.where(at(10).isInRollout).toSet();
      final next = ids.where(at(10, build: 13).isInRollout).toSet();
      // Independent groups of ~1000 share ~100.
      expect(first.intersection(next).length, lessThan(200));
    });
  });

  test('StorageLayout paths', () {
    expect(StorageLayout.defaultBucket, 'downloads_app');
    expect(StorageLayout.latest('com.acme.app'), 'com.acme.app/latest.json');
    expect(
      StorageLayout.candidate('com.acme.app'),
      'com.acme.app/candidate.json',
    );
    expect(StorageLayout.release('a', '1.0.0', 7), 'a/1.0.0/7/release.json');
    expect(StorageLayout.apk('a', '1.0.0', 7), 'a/1.0.0/7/app-release.apk');
    expect(
      StorageLayout.apk('a', '1.0.0', 7, abi: 'arm64-v8a'),
      'a/1.0.0/7/app-arm64-v8a-release.apk',
    );
  });
}
