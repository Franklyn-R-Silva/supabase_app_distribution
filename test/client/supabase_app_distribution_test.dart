import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

const _channel = MethodChannel('supabase_app_distribution');
const _apkUrl = 'https://cdn.example.com/app-release.apk';
final _apkBytes = List<int>.generate(1000, (i) => i % 256);

ReleaseManifest _release({
  int build = 8,
  int? size,
  String? sha,
  int? minSupportedBuild,
}) => ReleaseManifest(
  semver: '1.1.0',
  build: build,
  url: _apkUrl,
  sha256: sha ?? sha256.convert(_apkBytes).toString(),
  sizeBytes: size ?? _apkBytes.length,
  minSupportedBuild: minSupportedBuild,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Its own client never runs: the manifest and the APK go through package:http.
  final supabase = SupabaseClient(
    'https://abc.supabase.co',
    'key',
    httpClient: MockClient((_) => throw StateError('unexpected request')),
  );
  late Directory cache;
  late List<MethodCall> calls;
  Object? Function(MethodCall call)? onInstall;

  setUp(() {
    cache = Directory.systemTemp.createTempSync('sad_test');
    calls = [];
    onInstall = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          calls.add(call);
          return switch (call.method) {
            'appInfo' => {
              'packageName': 'com.example.app',
              'build': 7,
              'cacheDir': cache.path,
            },
            'install' => onInstall?.call(call),
            'canRequestInstalls' || 'openInstallSettings' => true,
            _ => null,
          };
        });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    cache.deleteSync(recursive: true);
  });

  group('checkForUpdate', () {
    Future<(ReleaseManifest?, Uri?)> check(
      http.Response Function() respond, {
      SupabaseAppDistribution? distribution,
    }) async {
      Uri? asked;
      final release = await http.runWithClient(
        () => (distribution ?? SupabaseAppDistribution(supabase))
            .checkForUpdate(),
        () => MockClient((request) async {
          asked = request.url;
          return respond();
        }),
      );
      return (release, asked);
    }

    test('reads latest.json of the application id in downloads_app', () async {
      final (release, url) = await check(
        () => http.Response(_release().encode(), 200),
      );
      expect(release?.build, 8);
      expect(
        url.toString(),
        'https://abc.supabase.co/storage/v1/object/public/'
        'downloads_app/com.example.app/latest.json',
      );
    });

    test('uses a custom bucket and folder', () async {
      final (_, url) = await check(
        () => http.Response(_release().encode(), 200),
        distribution: SupabaseAppDistribution(
          supabase,
          bucket: 'releases',
          folder: 'acme-staging',
        ),
      );
      expect(
        url.toString(),
        'https://abc.supabase.co/storage/v1/object/public/'
        'releases/acme-staging/latest.json',
      );
    });

    test('is null when the published build is not newer', () async {
      for (final build in [6, 7]) {
        final (release, _) = await check(
          () => http.Response(_release(build: build).encode(), 200),
        );
        expect(release, isNull, reason: 'build $build');
      }
    });

    test('deletes leftover downloads once up to date', () async {
      final apk = File('${cache.path}/supabase_app_distribution.apk')
        ..writeAsBytesSync(_apkBytes);
      final part = File('${apk.path}.part')..writeAsBytesSync([1, 2]);
      await check(() => http.Response(_release(build: 7).encode(), 200));
      expect(apk.existsSync(), isFalse);
      expect(part.existsSync(), isFalse);
    });

    test('is null while nothing is published (Storage answers 400)', () async {
      final (release, _) = await check(
        () => http.Response(
          '{"statusCode":"404","error":"not_found","message":"Object not found"}',
          400,
        ),
      );
      expect(release, isNull);
    });

    test('reports a bucket that does not exist', () async {
      await expectLater(
        check(
          () => http.Response(
            '{"statusCode":"404","error":"Bucket not found"}',
            400,
          ),
        ),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.failure,
            'failure',
            UpdateFailure.network,
          ),
        ),
      );
    });

    test('reports an HTML page served instead of the manifest', () async {
      await expectLater(
        check(() => http.Response('<!doctype html><html></html>', 200)),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.failure,
            'failure',
            UpdateFailure.invalidManifest,
          ),
        ),
      );
    });

    group('offline', () {
      http.Response offline() => throw http.ClientException('offline');
      Matcher failsOnNetwork() => throwsA(
        isA<UpdateException>().having(
          (e) => e.failure,
          'failure',
          UpdateFailure.network,
        ),
      );

      test('a forced update seen before still blocks', () async {
        final forced = _release(build: 9, minSupportedBuild: 9);
        await check(() => http.Response(forced.encode(), 200));
        final (release, _) = await check(offline);
        expect(release?.build, 9);
        expect(release?.isRequiredFor(7), isTrue);
      });

      test('an optional update seen before does not', () async {
        await check(() => http.Response(_release().encode(), 200));
        await expectLater(check(offline), failsOnNetwork());
      });

      test('the last manifest read is what counts', () async {
        await check(
          () => http.Response(
            _release(build: 9, minSupportedBuild: 9).encode(),
            200,
          ),
        );
        // Mirrored as is: the publisher never lowers the floor itself.
        await check(() => http.Response(_release(build: 10).encode(), 200));
        await expectLater(check(offline), failsOnNetwork());
      });
    });

    test('is null outside Android, without touching the platform', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final (release, url) = await check(() => http.Response('', 500));
      expect(release, isNull);
      expect(url, isNull);
      expect(calls, isEmpty);
      expect(await SupabaseAppDistribution(supabase).installedBuild(), 0);
    });
  });

  group('download', () {
    Future<File> download(
      ReleaseManifest release,
      http.Response Function() respond, {
      List<int>? progress,
    }) => http.runWithClient(
      () => SupabaseAppDistribution(supabase).download(
        release,
        onProgress: (received, total) => progress?.add(received * 100 ~/ total),
      ),
      () => MockClient((request) async {
        expect(request.url.toString(), _apkUrl);
        return respond();
      }),
    );

    Matcher fails(UpdateFailure failure) => throwsA(
      isA<UpdateException>().having((e) => e.failure, 'failure', failure),
    );

    test('saves a verified APK and reports progress', () async {
      final progress = <int>[];
      final apk = await download(
        _release(),
        () => http.Response.bytes(_apkBytes, 200),
        progress: progress,
      );
      expect(apk.readAsBytesSync(), _apkBytes);
      expect(progress.last, 100);
      expect(File('${apk.path}.part').existsSync(), isFalse);
    });

    test('reuses an intact APK without downloading it again', () async {
      File(
        '${cache.path}/supabase_app_distribution.apk',
      ).writeAsBytesSync(_apkBytes);
      final apk = await download(
        _release(),
        () => throw StateError('downloaded again'),
      );
      expect(apk.readAsBytesSync(), _apkBytes);
    });

    test('rejects a truncated download and keeps nothing', () async {
      await expectLater(
        download(
          _release(),
          () => http.Response.bytes(_apkBytes.sublist(0, 500), 200),
        ),
        fails(UpdateFailure.corrupted),
      );
      expect(cache.listSync(), isEmpty);
    });

    test('rejects a file whose SHA-256 differs', () async {
      await expectLater(
        download(
          _release(sha: 'f' * 64),
          () => http.Response.bytes(_apkBytes, 200),
        ),
        fails(UpdateFailure.corrupted),
      );
      expect(cache.listSync(), isEmpty);
    });

    test('tells a missing APK (4xx) from a server error (5xx)', () async {
      await expectLater(
        download(_release(), () => http.Response('', 400)),
        fails(UpdateFailure.apkUnavailable),
      );
      await expectLater(
        download(_release(), () => http.Response('', 503)),
        fails(UpdateFailure.network),
      );
    });
  });

  group('platform channel', () {
    final distribution = SupabaseAppDistribution(supabase);

    test('installs the file by its path', () async {
      await distribution.install(File('/cache/update.apk'));
      expect(calls.single.method, 'install');
      expect(calls.single.arguments, {'path': '/cache/update.apk'});
    });

    test('tells a signature mismatch from other failures', () async {
      onInstall = (_) => throw PlatformException(
        code: 'STATUS_5',
        message: 'INSTALL_FAILED_UPDATE_INCOMPATIBLE: signatures do not match',
      );
      await expectLater(
        distribution.install(File('/a.apk')),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.failure,
            'failure',
            UpdateFailure.signatureMismatch,
          ),
        ),
      );
      onInstall = (_) =>
          throw PlatformException(code: 'STATUS_3', message: 'Aborted');
      await expectLater(
        distribution.install(File('/a.apk')),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.failure,
            'failure',
            UpdateFailure.installFailed,
          ),
        ),
      );
    });

    test('reads the installed build and the install permission', () async {
      expect(await distribution.installedBuild(), 7);
      expect(await distribution.canRequestInstalls(), isTrue);
      expect(await distribution.openInstallSettings(), isTrue);
    });

    test('refuses to install outside Android', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      await expectLater(
        distribution.install(File('/a.apk')),
        throwsUnsupportedError,
      );
    });
  });
}
