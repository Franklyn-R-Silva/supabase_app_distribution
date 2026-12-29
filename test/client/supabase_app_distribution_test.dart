import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_app_distribution/src/supabase_app_distribution.dart'
    show
        NeedsConfirmation,
        installSilently,
        lockHeartbeat,
        reportFailure,
        updateStarts;
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

const _channel = MethodChannel('supabase_app_distribution');
const _apkUrl = 'https://cdn.example.com/app-release.apk';
final _apkBytes = List<int>.generate(1000, (i) => i % 256);
const _deadPid = 999999999; // Above Linux's largest pid.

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

const _arm32Url = 'https://cdn.example.com/app-armeabi-v7a-release.apk';
final _arm32 = List<int>.filled(300, 3);

// Published with --split-per-abi: arm64-v8a is also the top-level APK.
final _split = ReleaseManifest(
  semver: '1.1.0',
  build: 8,
  url: _apkUrl,
  sha256: '${sha256.convert(_apkBytes)}',
  sizeBytes: _apkBytes.length,
  apks: {
    'arm64-v8a': (
      url: _apkUrl,
      sha256: '${sha256.convert(_apkBytes)}',
      sizeBytes: _apkBytes.length,
    ),
    'armeabi-v7a': (
      url: _arm32Url,
      sha256: '${sha256.convert(_arm32)}',
      sizeBytes: _arm32.length,
    ),
  },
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
  late Directory noBackup;
  late int installed;
  late List<MethodCall> calls;
  Object? Function(MethodCall call)? onInstall;
  List<String>? supportedAbis;
  int? sdk;
  late bool silent;

  setUp(() {
    cache = Directory.systemTemp.createTempSync('sad_test');
    noBackup = Directory.systemTemp.createTempSync('sad_test');
    installed = 7;
    calls = [];
    onInstall = null;
    supportedAbis = null;
    sdk = null;
    silent = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          calls.add(call);
          return switch (call.method) {
            'appInfo' => {
              'packageName': 'com.example.app',
              'build': installed,
              'cacheDir': cache.path,
              'noBackupDir': noBackup.path,
              'supportedAbis': supportedAbis,
              'sdk': sdk,
              'versionName': '1.0.0',
            },
            'install' => onInstall?.call(call),
            'canRequestInstalls' || 'openInstallSettings' => true,
            'canUpdateSilently' => silent,
            _ => null,
          };
        });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    cache.deleteSync(recursive: true);
    noBackup.deleteSync(recursive: true);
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
          asked ??= request.url;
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

    test('gives the APK of the device ABI, so its size is shown', () async {
      supportedAbis = ['armeabi-v7a', 'armeabi'];
      final (release, _) = await check(
        () => http.Response(_split.encode(), 200),
      );
      expect(release?.url, _arm32Url);
      expect(release?.sizeBytes, _arm32.length);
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
      File('${apk.path}.part').writeAsBytesSync([1, 2]); // 0.1.0's name
      File('${apk.path}.${'a' * 64}.part').writeAsBytesSync([1, 2]);
      File('${apk.path}.sha256').writeAsStringSync('a' * 64);
      final lock = File('${apk.path}.lock')..writeAsStringSync('$pid 1');
      File('${cache.path}/other.txt').createSync();
      List<String> files() =>
          cache.listSync().map((f) => f.uri.pathSegments.last).toList();

      // A live download (the lock's process runs) keeps its part and lock.
      await check(() => http.Response(_release(build: 7).encode(), 200));
      expect(
        files(),
        unorderedEquals([
          'other.txt',
          'supabase_app_distribution.apk.part',
          'supabase_app_distribution.apk.${'a' * 64}.part',
          'supabase_app_distribution.apk.lock',
          'supabase_app_distribution.apk.sha256',
        ]),
      );

      lock.writeAsStringSync('$_deadPid 1');
      await check(() => http.Response(_release(build: 7).encode(), 200));
      expect(files(), ['other.txt']);
    });

    test('is null while nothing is published (Storage: 400 or 404)', () async {
      for (final status in [400, 404]) {
        final (release, _) = await check(
          () => http.Response(
            '{"statusCode":"404","error":"not_found","message":"Object not found"}',
            status,
          ),
        );
        expect(release, isNull, reason: 'HTTP $status');
      }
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

      test('a forced update holds through a badly encoded answer', () async {
        final forced = _release(build: 9, minSupportedBuild: 9);
        await check(() => http.Response(forced.encode(), 200));
        // A captive portal's Latin-1 page labelled UTF-8.
        final (release, _) = await check(
          () => http.Response.bytes(
            [0xC3, 0x28],
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        );
        expect(release?.build, 9);
      });

      test('a forced update survives a cache clear', () async {
        final forced = _release(build: 9, minSupportedBuild: 9);
        await check(() => http.Response(forced.encode(), 200));
        for (final file in cache.listSync()) {
          file.deleteSync(recursive: true);
        }
        final (release, _) = await check(offline);
        expect(release?.build, 9);
      });

      test('a forced update cached by 0.1.0 is moved, not lost', () async {
        final old = File(
          '${cache.path}/supabase_app_distribution.json',
        )..writeAsStringSync(_release(build: 9, minSupportedBuild: 9).encode());
        final (release, _) = await check(offline);
        expect(release?.build, 9);
        expect(old.existsSync(), isFalse);
      });

      test('the installed build is never asked to update to itself', () async {
        // A floor above the release's own build: 8 is still below it.
        await check(
          () => http.Response(_release(minSupportedBuild: 10).encode(), 200),
        );
        installed = 8;
        await expectLater(check(offline), failsOnNetwork());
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

      test('a forced update survives a save cut short', () async {
        await check(
          () => http.Response(
            _release(build: 9, minSupportedBuild: 9).encode(),
            200,
          ),
        );
        // A newer one, whose save a kill or a full disk cuts short.
        await IOOverrides.runWithIOOverrides(
          () => check(
            () => http.Response(
              _release(build: 10, minSupportedBuild: 10).encode(),
              200,
            ),
          ),
          _CutShort(noBackup.path),
        );
        final (release, _) = await check(offline);
        expect(release?.build, 9);
      });

      test('a forced update since withdrawn does not', () async {
        await check(
          () => http.Response(
            _release(build: 9, minSupportedBuild: 9).encode(),
            200,
          ),
        );
        // Withdrawn by deleting latest.json: nothing is published.
        await check(() => http.Response('{"error":"not_found"}', 400));
        await expectLater(check(offline), failsOnNetwork());
      });
    });

    group('a required release the device cannot install', () {
      http.Response offline() => throw http.ClientException('offline');

      test('is not offered when it needs a newer Android, online or '
          'offline', () async {
        final forced = ReleaseManifest.fromJson({
          ..._release(build: 9, minSupportedBuild: 9).toJson(),
          'minSdk': 26,
        });
        sdk = 24;
        final (online, _) = await check(
          () => http.Response(forced.encode(), 200),
        );
        expect(online, isNull);
        await expectLater(check(offline), throwsA(isA<UpdateException>()));

        // The same saved manifest, on a device that can install it.
        sdk = 26;
        final (release, _) = await check(offline);
        expect(release?.isRequiredFor(7), isTrue);
      });

      test('is not offered without an APK for the device ABIs, online or '
          'offline', () async {
        final forced = ReleaseManifest.fromJson({
          ..._split.toJson(),
          'minSupportedBuild': 8,
        });
        supportedAbis = ['x86_64'];
        final (online, _) = await check(
          () => http.Response(forced.encode(), 200),
        );
        expect(online, isNull);
        await expectLater(check(offline), throwsA(isA<UpdateException>()));

        supportedAbis = ['armeabi-v7a', 'armeabi'];
        final (release, _) = await check(offline);
        expect(release?.url, _arm32Url);
        expect(release?.isRequiredFor(7), isTrue);
      });
    });

    group('staged rollout', () {
      const notFound = '{"statusCode":"404","error":"not_found"}';
      File idFile() =>
          File('${noBackup.path}/supabase_app_distribution_install_id');
      ReleaseManifest candidate({int build = 9, int percent = 50}) {
        final json = _release(build: build).toJson();
        return ReleaseManifest.fromJson({...json, 'rolloutPercent': percent});
      }

      // An install id in (or out of) the group of [candidate].
      String id({required bool inGroup}) {
        for (var i = 0; ; i++) {
          final id = '$i'.padLeft(32, '0');
          if (candidate().isInRollout(id) == inGroup) return id;
        }
      }

      // Answers latest.json and candidate.json; a missing one is not found.
      Future<ReleaseManifest?> checkBoth({
        ReleaseManifest? latest,
        http.Response? candidateAnswer,
      }) => http.runWithClient(
        () => SupabaseAppDistribution(supabase).checkForUpdate(),
        () => MockClient((request) async {
          if (request.url.path.endsWith('/candidate.json')) {
            return candidateAnswer ?? http.Response(notFound, 400);
          }
          return latest == null
              ? http.Response(notFound, 400)
              : http.Response(latest.encode(), 200);
        }),
      );

      test('a device in the group gets the candidate, one outside gets '
          'latest.json', () async {
        final answer = http.Response(candidate().encode(), 200);
        idFile().writeAsStringSync(id(inGroup: true));
        final inside = await checkBoth(
          latest: _release(),
          candidateAnswer: answer,
        );
        expect(inside?.build, 9);
        expect(inside?.rolloutPercent, 50);

        idFile().writeAsStringSync(id(inGroup: false));
        final outside = await checkBoth(
          latest: _release(),
          candidateAnswer: answer,
        );
        expect(outside?.build, 8);
        // Before any latest.json, the candidate alone.
        expect(await checkBoth(candidateAnswer: answer), isNull);
        idFile().writeAsStringSync(id(inGroup: true));
        expect((await checkBoth(candidateAnswer: answer))?.build, 9);
      });

      test('the install id is made once, in the files kept out of '
          'backups', () async {
        final answer = http.Response(candidate().encode(), 200);
        await checkBoth(latest: _release(), candidateAnswer: answer);
        final first = idFile().readAsStringSync();
        expect(first, matches(RegExp(r'^[0-9a-f]{32}$')));
        final offered = await checkBoth(
          latest: _release(),
          candidateAnswer: answer,
        );
        expect(idFile().readAsStringSync(), first);
        expect(offered?.build, candidate().isInRollout(first) ? 9 : 8);
        expect(cache.listSync().where((f) => f.path.contains('_id')), isEmpty);

        // Garbage, such as a cut write, is replaced.
        idFile().writeAsStringSync('xyz');
        await checkBoth(latest: _release(), candidateAnswer: answer);
        expect(idFile().readAsStringSync(), isNot(anyOf('xyz', first)));
      });

      test('a candidate that is not above latest.json, or that cannot be '
          'read, leaves latest.json', () async {
        // At 100% every install is in the group.
        for (final answer in [
          http.Response(candidate(build: 8, percent: 100).encode(), 200),
          http.Response('<html></html>', 200),
          http.Response('', 500),
          // Without a percentage, no device.
          http.Response(_release(build: 9).encode(), 200),
        ]) {
          final release = await checkBoth(
            latest: _release(),
            candidateAnswer: answer,
          );
          expect(release?.build, 8, reason: answer.body);
        }
      });

      test('asks for candidate.json alongside latest.json, not after '
          'it', () async {
        final candidateAsked = Completer<void>();
        final release = await http.runWithClient(
          () => SupabaseAppDistribution(supabase).checkForUpdate(),
          () => MockClient((request) async {
            if (request.url.path.endsWith('/candidate.json')) {
              candidateAsked.complete();
              return http.Response(notFound, 400);
            }
            // Answered only once candidate.json is asked too.
            await candidateAsked.future.timeout(const Duration(seconds: 5));
            return http.Response(_release().encode(), 200);
          }),
        );
        expect(release?.build, 8);
      });

      test(
        'a candidate the device cannot install leaves latest.json',
        () async {
          sdk = 24;
          final release = await checkBoth(
            latest: _release(),
            candidateAnswer: http.Response(
              ReleaseManifest.fromJson({
                ...candidate(percent: 100).toJson(),
                'minSdk': 26,
              }).encode(),
              200,
            ),
          );
          expect(release?.build, 8);
        },
      );

      test('a forced update offline comes from latest.json only', () async {
        final forced = _release(minSupportedBuild: 8);
        final online = await checkBoth(
          latest: forced,
          candidateAnswer: http.Response(candidate(percent: 100).encode(), 200),
        );
        expect(online?.build, 9);
        final (offline, _) = await check(
          () => throw http.ClientException('offline'),
        );
        expect(offline?.build, 8);
        expect(offline?.isRequiredFor(7), isTrue);
      });
    });

    group('channel', () {
      const notFound = '{"statusCode":"404","error":"not_found"}';
      // A new one each time: it keeps the app info of the test it first ran in.
      SupabaseAppDistribution beta() =>
          SupabaseAppDistribution(supabase, channel: 'beta');
      late List<String> asked;
      setUp(() => asked = []);

      // Answers latest.json and the beta channel's; a missing one, and
      // candidate.json, are not found.
      Future<ReleaseManifest?> checkBeta({
        ReleaseManifest? latest,
        http.Response? channelAnswer,
        http.Response? candidateAnswer,
      }) => http.runWithClient(
        beta().checkForUpdate,
        () => MockClient((request) async {
          final path = request.url.path;
          asked.add(path);
          if (path.endsWith('/com.example.app/channels/beta/latest.json')) {
            return channelAnswer ?? http.Response(notFound, 400);
          }
          if (path.endsWith('/com.example.app/candidate.json')) {
            return candidateAnswer ?? http.Response(notFound, 400);
          }
          if (path.endsWith('/com.example.app/latest.json') && latest != null) {
            return http.Response(latest.encode(), 200);
          }
          return http.Response(notFound, 400);
        }),
      );
      http.Response channel(int build, {int? minSupportedBuild}) =>
          http.Response(
            _release(
              build: build,
              minSupportedBuild: minSupportedBuild,
            ).encode(),
            200,
          );

      test('takes the higher build of the channel and latest.json', () async {
        expect(
          (await checkBeta(
            latest: _release(),
            channelAnswer: channel(9),
          ))?.build,
          9,
        );
        expect(
          asked,
          contains(
            '/storage/v1/object/public/downloads_app/com.example.app/'
            'channels/beta/latest.json',
          ),
        );
        // Production passed the channel: testers never fall behind it.
        expect(
          (await checkBeta(
            latest: _release(build: 10),
            channelAnswer: channel(9),
          ))?.build,
          10,
        );
        // Nothing in production yet.
        expect((await checkBeta(channelAnswer: channel(9)))?.build, 9);
      });

      test(
        'a missing or unreadable channel falls back to production',
        () async {
          for (final answer in [
            http.Response(notFound, 400),
            http.Response('', 500),
            http.Response('<html></html>', 200),
            http.Response('{"error":"Bucket not found"}', 400),
          ]) {
            final release = await checkBeta(
              latest: _release(),
              channelAnswer: answer,
            );
            expect(release?.build, 8, reason: answer.body);
          }
        },
      );

      test('a channel release this device cannot install leaves '
          "production's", () async {
        sdk = 24;
        final release = await checkBeta(
          latest: _release(),
          channelAnswer: http.Response(
            ReleaseManifest.fromJson({
              ..._release(build: 9).toJson(),
              'minSdk': 26,
            }).encode(),
            200,
          ),
        );
        expect(release?.build, 8);
      });

      test("a forced update of production stays forced on the channel's "
          'higher build, and the channel has its own', () async {
        final release = await checkBeta(
          latest: _release(minSupportedBuild: 8),
          channelAnswer: channel(9),
        );
        expect(release?.build, 9);
        expect(release?.minSupportedBuild, 8);
        expect(release?.isRequiredFor(7), isTrue);

        final forced = await checkBeta(
          latest: _release(),
          channelAnswer: channel(9, minSupportedBuild: 9),
        );
        expect(forced?.minSupportedBuild, 9);

        // A staged rollout above the channel keeps its floor too.
        final staged = await checkBeta(
          latest: _release(),
          channelAnswer: channel(9, minSupportedBuild: 9),
          candidateAnswer: http.Response(
            ReleaseManifest.fromJson({
              ..._release(build: 10).toJson(),
              'rolloutPercent': 100,
            }).encode(),
            200,
          ),
        );
        expect(staged?.build, 10);
        expect(staged?.isRequiredFor(7), isTrue);
      });

      test('a forced channel release holds offline, until a check falls '
          'back to production', () async {
        Future<ReleaseManifest?> offline() async => (await check(
          () => throw http.ClientException('offline'),
          distribution: beta(),
        )).$1;
        await checkBeta(
          latest: _release(),
          channelAnswer: channel(9, minSupportedBuild: 9),
        );
        expect((await offline())?.build, 9);

        // Removed from the testers: the channel is refused.
        await checkBeta(
          latest: _release(),
          channelAnswer: http.Response('{"statusCode":"403"}', 400),
        );
        await expectLater(offline(), throwsA(isA<UpdateException>()));
      });
    });

    group('private channel', () {
      const apk =
          'https://abc.supabase.co/storage/v1/object/authenticated/'
          'downloads_app_private/beta/com.example.app/1.1.0/9/app-release.apk';
      final private = ReleaseManifest.fromJson({
        ..._release(build: 9).toJson(),
        'url': apk,
      });
      late List<String> api;
      setUp(() => api = []);

      // The user's client: Storage's API answers [answer].
      SupabaseAppDistribution tester(http.Response answer) =>
          SupabaseAppDistribution(
            SupabaseClient(
              'https://abc.supabase.co',
              'key',
              httpClient: MockClient((request) async {
                api.add(
                  '${request.method} ${request.url.path} ${request.body}',
                );
                return answer;
              }),
            ),
            channel: 'beta',
            privateChannels: true,
          );

      test("reads the channel from the private bucket with the user's "
          'session; refused, production', () async {
        Future<ReleaseManifest?> checkWith(http.Response answer) =>
            http.runWithClient(
              tester(answer).checkForUpdate,
              () => MockClient(
                (request) async =>
                    request.url.path.endsWith('/com.example.app/latest.json')
                    ? http.Response(_release().encode(), 200)
                    : http.Response('{"error":"not_found"}', 400),
              ),
            );
        final release = await checkWith(http.Response(private.encode(), 200));
        expect(release?.build, 9);
        expect(release?.url, apk);
        expect(api, [
          'GET /storage/v1/object/downloads_app_private/beta/com.example.app/'
              'latest.json ',
        ]);
        // Not a tester, signed out, or nothing there: production.
        for (final answer in [
          http.Response('{"statusCode":"404","error":"not_found"}', 400),
          http.Response('{"statusCode":"403","error":"Unauthorized"}', 400),
          http.Response('', 500),
        ]) {
          expect((await checkWith(answer))?.build, 8, reason: answer.body);
        }
      });

      test('downloads the APK through a signed URL valid for a minute, '
          'checked as any other', () async {
        const signed =
            '/object/sign/downloads_app_private/beta/com.example.app/1.1.0/9/'
            'app-release.apk?token=t';
        final distribution = tester(
          http.Response(jsonEncode({'signedURL': signed}), 200),
        );
        final file = await http.runWithClient(
          () => distribution.download(private),
          () => MockClient((request) async {
            expect(
              request.url.toString(),
              'https://abc.supabase.co/storage/v1$signed',
            );
            return http.Response.bytes(_apkBytes, 200);
          }),
        );
        expect(file.readAsBytesSync(), _apkBytes);
        expect(api, [
          'POST /storage/v1/object/sign/downloads_app_private/beta/'
              'com.example.app/1.1.0/9/app-release.apk {"expiresIn":60}',
        ]);

        // A connection cut short: the error never shows the signed URL.
        File('${cache.path}/supabase_app_distribution.apk').deleteSync();
        await expectLater(
          http.runWithClient(
            () => distribution.download(private),
            () => MockClient(
              (request) =>
                  throw http.ClientException('Connection reset', request.url),
            ),
          ),
          throwsA(
            isA<UpdateException>().having(
              (e) => e.message,
              'message',
              allOf(contains('Connection reset'), isNot(contains('token='))),
            ),
          ),
        );

        // A tester removed since: no link, no download.
        await expectLater(
          http.runWithClient(
            () => tester(
              http.Response('{"statusCode":"404","error":"not_found"}', 400),
            ).download(private),
            () => MockClient((_) => throw StateError('downloaded')),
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

    test(
      'isDownloaded tells the APK of a release without hashing it',
      () async {
        final distribution = SupabaseAppDistribution(supabase);
        expect(await distribution.isDownloaded(_release()), isFalse);
        await download(_release(), () => http.Response.bytes(_apkBytes, 200));
        expect(await distribution.isDownloaded(_release()), isTrue);

        // A new release replaces the APK of the old one.
        final newer = _apkBytes.reversed.toList();
        final release = _release(
          build: 9,
          sha: sha256.convert(newer).toString(),
        );
        expect(await distribution.isDownloaded(release), isFalse);
        final apk = await download(
          release,
          () => http.Response.bytes(newer, 200),
        );
        expect(apk.readAsBytesSync(), newer);
        expect(await distribution.isDownloaded(release), isTrue);
        expect(await distribution.isDownloaded(_release()), isFalse);

        // Other bytes of the same size pass the cheap check, not download().
        apk.writeAsBytesSync(_apkBytes);
        expect(await distribution.isDownloaded(release), isTrue);
        final again = await download(
          release,
          () => http.Response.bytes(newer, 200),
        );
        expect(again.readAsBytesSync(), newer);

        apk.writeAsBytesSync([1, 2, 3]);
        expect(await distribution.isDownloaded(release), isFalse);
      },
    );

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

    test('takes the APK of the first ABI the device supports, else the '
        'top-level one', () async {
      Future<String> downloadedOn(List<String>? abis) async {
        supportedAbis = abis;
        Uri? asked;
        final apk = await http.runWithClient(
          () => SupabaseAppDistribution(supabase).download(_split),
          () => MockClient((request) async {
            asked = request.url;
            return http.Response.bytes(
              request.url.toString() == _arm32Url ? _arm32 : _apkBytes,
              200,
            );
          }),
        );
        // Downloaded again by the next device.
        await apk.delete();
        await File('${apk.path}.sha256').delete();
        return '$asked';
      }

      // A 32-bit-only device.
      expect(await downloadedOn(['armeabi-v7a', 'armeabi']), _arm32Url);
      // A 64-bit one prefers its 64-bit APK.
      expect(
        await downloadedOn(['arm64-v8a', 'armeabi-v7a', 'armeabi']),
        _apkUrl,
      );
      // No APK for the device: refused before downloading anything.
      await expectLater(
        downloadedOn(['x86']),
        throwsA(
          isA<UpdateException>()
              .having((e) => e.failure, 'failure', UpdateFailure.installFailed)
              .having(
                (e) => e.reason,
                'reason',
                InstallFailureReason.incompatible,
              )
              .having((e) => e.code, 'code', isNull),
        ),
      );
      expect(cache.listSync(), isEmpty);
      // A plugin that reports no ABI gets the top-level APK.
      expect(await downloadedOn(null), _apkUrl);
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

    test('refuses a SHA-256 that is not a digest', () async {
      await expectLater(
        download(_release(sha: '../x'), () => throw StateError('requested')),
        fails(UpdateFailure.invalidManifest),
      );
    });

    group('resuming', () {
      File part([ReleaseManifest? release]) => File(
        '${cache.path}/supabase_app_distribution.apk.'
        '${(release ?? _release()).sha256}.part',
      );

      // Serves the APK in 100-byte chunks and honours Range. [cut] drops the
      // connection after that byte; [ignoreRange] answers 200 anyway;
      // [wrongRange] sends another range than the one asked for.
      MockClient server(
        List<String?> ranges, {
        int? cut,
        bool ignoreRange = false,
        bool wrongRange = false,
      }) => MockClient.streaming((request, _) async {
        final range = request.headers['range'];
        ranges.add(range);
        final from = range == null || ignoreRange
            ? 0
            : int.parse(range.substring(6, range.length - 1));
        if (from >= _apkBytes.length) {
          return http.StreamedResponse(const Stream.empty(), 416);
        }
        final end = cut ?? _apkBytes.length;
        Stream<List<int>> body() async* {
          for (var i = from; i < end; i += 100) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
            yield _apkBytes.sublist(i, min(i + 100, end));
          }
          if (cut != null) throw http.ClientException('Connection lost');
        }

        final size = _apkBytes.length;
        return http.StreamedResponse(
          body(),
          from > 0 ? 206 : 200,
          contentLength: size - from,
          headers: {
            if (from > 0)
              'content-range':
                  'bytes ${wrongRange ? 0 : from}-${size - 1}/$size',
          },
        );
      });

      Future<File> fetch(
        List<String?> ranges, {
        int? cut,
        bool ignoreRange = false,
        bool wrongRange = false,
        List<int>? progress,
      }) => http.runWithClient(
        () => SupabaseAppDistribution(supabase).download(
          _release(),
          onProgress: (received, total) =>
              progress?.add(received * 100 ~/ total),
        ),
        () => server(
          ranges,
          cut: cut,
          ignoreRange: ignoreRange,
          wrongRange: wrongRange,
        ),
      );

      File lock() => File('${cache.path}/supabase_app_distribution.apk.lock');

      List<String> files() =>
          cache.listSync().map((f) => f.uri.pathSegments.last).toList()..sort();

      // What a finished download leaves.
      const apkAndMarker = [
        'supabase_app_distribution.apk',
        'supabase_app_distribution.apk.sha256',
      ];

      test('continues an interrupted download where it stopped', () async {
        final ranges = <String?>[];
        await expectLater(
          fetch(ranges, cut: 600),
          fails(UpdateFailure.network),
        );
        expect(part().lengthSync(), 600);

        final progress = <int>[];
        final apk = await fetch(ranges, progress: progress);
        expect(ranges, [null, 'bytes=600-']);
        expect(apk.readAsBytesSync(), _apkBytes);
        expect(progress, [70, 80, 90, 100]);
        expect(files(), apkAndMarker);
      });

      test('resumes the APK of the device ABI from its own part', () async {
        supportedAbis = ['armeabi-v7a', 'armeabi'];
        File(
          '${cache.path}/supabase_app_distribution.apk.'
          '${sha256.convert(_arm32)}.part',
        ).writeAsBytesSync(_arm32.sublist(0, 120));
        final asked = <String>[];
        final apk = await http.runWithClient(
          () => SupabaseAppDistribution(supabase).download(_split),
          () => MockClient((request) async {
            asked.add('${request.url} ${request.headers['range']}');
            return http.Response.bytes(
              _arm32.sublist(120),
              206,
              headers: {'content-range': 'bytes 120-299/300'},
            );
          }),
        );
        expect(asked, ['$_arm32Url bytes=120-']);
        expect(apk.readAsBytesSync(), _arm32);
        expect(files(), apkAndMarker);
        expect(
          await SupabaseAppDistribution(supabase).isDownloaded(_split),
          isTrue,
        );
      });

      test('starts over when the server ignores the Range (200)', () async {
        part().writeAsBytesSync(_apkBytes.sublist(0, 600));
        final ranges = <String?>[];
        final apk = await fetch(ranges, ignoreRange: true);
        expect(ranges, ['bytes=600-']);
        expect(apk.readAsBytesSync(), _apkBytes);
      });

      test('drops the part when a 206 is for another range', () async {
        part().writeAsBytesSync(_apkBytes.sublist(0, 600));
        await expectLater(
          fetch([], wrongRange: true),
          fails(UpdateFailure.network),
        );
        expect(files(), isEmpty);
      });

      test('keeps a complete part on 416, deletes a wrong one', () async {
        final ranges = <String?>[];
        part().writeAsBytesSync(_apkBytes);
        expect((await fetch(ranges)).readAsBytesSync(), _apkBytes);
        expect(ranges, ['bytes=1000-']);

        for (final name in apkAndMarker) {
          File('${cache.path}/$name').deleteSync();
        }
        part().writeAsBytesSync(_apkBytes.reversed.toList());
        await expectLater(fetch(ranges), fails(UpdateFailure.corrupted));
        expect(files(), isEmpty);
      });

      test('never continues another release, nor a part too long', () async {
        part(_release(sha: 'a' * 64)).writeAsBytesSync(_apkBytes);
        File(
          '${cache.path}/supabase_app_distribution.apk.part',
        ).writeAsBytesSync(_apkBytes); // 0.1.0's name
        part().writeAsBytesSync([..._apkBytes, 0]);
        final ranges = <String?>[];
        final apk = await fetch(ranges);
        expect(ranges, [null]);
        expect(apk.readAsBytesSync(), _apkBytes);
        expect(files(), apkAndMarker);
      });

      test('two calls at the same time share one download', () async {
        final ranges = <String?>[];
        final apks = await http.runWithClient(
          () => Future.wait([
            SupabaseAppDistribution(supabase).download(_release()),
            SupabaseAppDistribution(supabase).download(_release()),
          ]),
          () => server(ranges),
        );
        expect(ranges, [null]);
        for (final apk in apks) {
          expect(apk.readAsBytesSync(), _apkBytes);
        }
        expect(files(), apkAndMarker);
      });

      test('waits for a live lock, showing its progress', () async {
        lock().writeAsStringSync('$pid 1');
        part().writeAsBytesSync(_apkBytes.sublist(0, 600));
        final progress = <int>[];
        final done = fetch([], progress: progress);
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(progress, allOf(isNotEmpty, everyElement(60)));
        lock().deleteSync(); // The other download ends.
        expect((await done).readAsBytesSync(), _apkBytes);
        expect(progress.last, 100);
      });

      test('takes over the lock of a process that was killed', () async {
        lock().writeAsStringSync('$_deadPid 1');
        expect((await fetch([])).readAsBytesSync(), _apkBytes);
        expect(files(), apkAndMarker);
      });

      test('takes over a lock dated after now (clock set back)', () async {
        lock()
          ..writeAsStringSync('$pid 1')
          ..setLastModifiedSync(DateTime.now().add(const Duration(days: 1)));
        expect((await fetch([])).readAsBytesSync(), _apkBytes);
        expect(files(), apkAndMarker);
      });

      group('with a heartbeat of 1 s', () {
        setUp(() => lockHeartbeat = const Duration(seconds: 1));
        tearDown(() => lockHeartbeat = const Duration(seconds: 15));

        test('takes over a lock left by an isolate that stopped', () async {
          // Back on the required screen, or a background job Android stopped:
          // the process lives on, and the finally that frees the lock never
          // ran.
          lock().writeAsStringSync('$pid 1');
          final apk = await fetch([]).timeout(const Duration(seconds: 10));
          expect(apk.readAsBytesSync(), _apkBytes);
        });

        test('never takes over the lock of a download that stalls', () async {
          final ranges = <String?>[];
          final apks = await http.runWithClient(
            () => Future.wait([
              SupabaseAppDistribution(supabase).download(_release()),
              SupabaseAppDistribution(supabase).download(_release()),
            ]),
            () => MockClient((request) async {
              ranges.add(request.headers['range']);
              // Longer than a lock may stay untouched.
              await Future<void>.delayed(const Duration(seconds: 5));
              return http.Response.bytes(_apkBytes, 200);
            }),
          );
          expect(ranges, [null]);
          for (final apk in apks) {
            expect(apk.readAsBytesSync(), _apkBytes);
          }
        });
      });

      test('stops at the first write a full disk refuses', () async {
        // Every write to /dev/full fails with ENOSPC, as on a full disk.
        Link(part().path).createSync('/dev/full');
        final progress = <int>[];
        await expectLater(
          fetch([], progress: progress),
          throwsA(
            isA<UpdateException>().having(
              (e) => e.message,
              'message',
              contains('could not be saved'),
            ),
          ),
        );
        // Not the rest of the APK, only to fail at the end.
        expect(progress, isEmpty);
      }, skip: Platform.isLinux ? false : 'Needs /dev/full.');

      test('leaves alone a lock someone else took over', () async {
        await download(_release(), () {
          lock().writeAsStringSync('someone else');
          return http.Response.bytes(_apkBytes, 200);
        });
        expect(lock().readAsStringSync(), 'someone else');
      });

      test('reports a disk error as an UpdateException', () async {
        cache.deleteSync(recursive: true);
        await expectLater(fetch([]), fails(UpdateFailure.network));
        cache.createSync();
      });
    });
  });

  group('platform channel', () {
    final distribution = SupabaseAppDistribution(supabase);

    test('installs the file by its path', () async {
      await distribution.install(File('/cache/update.apk'));
      expect(calls.single.method, 'install');
      expect(calls.single.arguments, {'path': '/cache/update.apk'});
    });

    test('download and install tell UpdateGate an update started', () async {
      final started = <SupabaseAppDistribution>[];
      final listening = updateStarts.stream.listen(started.add);
      addTearDown(listening.cancel);
      await distribution.install(File('/cache/update.apk'));
      // Refused before any request, but started all the same.
      await expectLater(
        distribution.download(_release(sha: 'not a digest')),
        throwsA(isA<UpdateException>()),
      );
      await pumpEventQueue();
      expect(started, [distribution, distribution]);
    });

    test(
      'an automatic install asks the plugin to drop a confirmation',
      () async {
        await installSilently(distribution, File('/cache/update.apk'));
        expect(calls.single.arguments, {
          'path': '/cache/update.apk',
          'silentOnly': true,
        });

        onInstall = (_) => throw PlatformException(code: 'NEEDS_CONFIRMATION');
        await expectLater(
          installSilently(distribution, File('/a.apk')),
          throwsA(isA<NeedsConfirmation>()),
        );
      },
    );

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
      onInstall = (_) => throw PlatformException(
        code: 'STATUS_7',
        message: 'INSTALL_FAILED_NO_MATCHING_ABIS: Failed to extract native',
      );
      await expectLater(
        distribution.install(File('/a.apk')),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.message,
            'message',
            contains("device's processor"),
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

    test('reports a full disk as such, also while copying the APK', () async {
      // Android's verdict, then the copy into the session: its allocation
      // (two sources), the cache it could not free, and a write.
      for (final message in [
        'INSTALL_FAILED_INSUFFICIENT_STORAGE: Failed to override installation',
        'Failed to allocate 104857600 because only 52428800 allocatable',
        "Well this is embarassing; we can't allocate 104857600 for /data/a",
        'Failed to free 104857600 on storage device at /data',
        'write failed: ENOSPC (No space left on device)',
      ]) {
        onInstall = (_) =>
            throw PlatformException(code: 'SESSION_FAILED', message: message);
        await expectLater(
          distribution.install(File('/a.apk')),
          throwsA(
            isA<UpdateException>().having(
              (e) => e.message,
              'message',
              contains('not enough free storage'),
            ),
          ),
          reason: message,
        );
      }
    });

    test('explains a developer verification block', () async {
      Matcher says(String text) => throwsA(
        isA<UpdateException>()
            .having((e) => e.failure, 'failure', UpdateFailure.installFailed)
            .having((e) => e.message, 'message', contains(text)),
      );
      onInstall = (_) => throw PlatformException(
        code: 'DEVELOPER_VERIFICATION_2',
        message:
            'INSTALL_FAILED_VERIFICATION_FAILURE: '
            'Verifier rejected the installation',
      );
      await expectLater(
        distribution.install(File('/a.apk')),
        says('verified developer'),
      );
      onInstall = (_) => throw PlatformException(
        code: 'DEVELOPER_VERIFICATION_1',
        message:
            'INSTALL_FAILED_VERIFICATION_FAILURE: Verification cannot be '
            'completed because of unavailable network.',
      );
      // Any other reason keeps Android's own message.
      await expectLater(
        distribution.install(File('/a.apk')),
        says('The installation failed: INSTALL_FAILED_VERIFICATION_FAILURE'),
      );
    });

    test('gives the reason and the code of a refused install', () async {
      const failed = UpdateFailure.installFailed;
      const incompatible = InstallFailureReason.incompatible;
      const storage = InstallFailureReason.storage;
      const mismatch = 'INSTALL_FAILED_UPDATE_INCOMPATIBLE: signatures';
      for (final (code, message, failure, reason, says) in [
        ('STATUS_6', null, failed, storage, 'not enough free storage'),
        ('SESSION_FAILED', 'ENOSPC', failed, storage, 'free storage'),
        // The specific text wins over the generic status.
        ('STATUS_2', 'ENOSPC', failed, storage, 'free storage'),
        ('STATUS_7', 'NO_MATCHING_ABIS', failed, incompatible, 'processor'),
        // Not always the processor: Android's own message stays.
        ('STATUS_7', 'OLDER_SDK', failed, incompatible, 'failed: OLDER_SDK'),
        (
          'DEVELOPER_VERIFICATION_2',
          'Rejected',
          failed,
          InstallFailureReason.developerNotVerified,
          'verified developer',
        ),
        ('DEVELOPER_VERIFICATION_1', 'Offline', failed, null, 'Offline'),
        (
          'STATUS_2',
          'Raw text',
          failed,
          InstallFailureReason.blocked,
          'This device blocked the update',
        ),
        // A verifier's refusal; any other abort stays unknown.
        (
          'STATUS_3',
          'INSTALL_FAILED_VERIFICATION_FAILURE: Rejected',
          failed,
          InstallFailureReason.blocked,
          'This device blocked the update',
        ),
        ('STATUS_3', 'Aborted', failed, null, 'failed: Aborted'),
        ('STATUS_8', 'Slow', failed, InstallFailureReason.timeout, 'Slow'),
        for (final code in ['STATUS_2', 'STATUS_5', 'STATUS_6', 'STATUS_7'])
          (
            code,
            mismatch,
            UpdateFailure.signatureMismatch,
            null,
            'another key',
          ),
        // A conflict alone must not tell the user to uninstall the app.
        ('STATUS_5', 'Conflict', failed, null, 'failed: Conflict'),
        ('STATUS_99', null, failed, null, 'failed: STATUS_99'),
      ]) {
        onInstall = (_) =>
            throw PlatformException(code: code, message: message);
        await expectLater(
          distribution.install(File('/a.apk')),
          throwsA(
            isA<UpdateException>()
                .having((e) => e.failure, 'failure', failure)
                .having((e) => e.reason, 'reason', reason)
                .having((e) => e.code, 'code', code)
                .having((e) => e.message, 'message', contains(says)),
          ),
          reason: '$code $message',
        );
      }
    });

    testWidgets('gives up on an installer silent for 5 minutes', (
      tester,
    ) async {
      onInstall = (_) => Completer<void>().future;
      Object? error;
      unawaited(
        distribution
            .install(File('/a.apk'))
            .then((_) {}, onError: (Object e) => error = e),
      );
      await tester.pump(const Duration(minutes: 4));
      expect(error, isNull);
      await tester.pump(const Duration(minutes: 1));
      expect(
        error,
        isA<UpdateException>()
            .having((e) => e.failure, 'failure', UpdateFailure.installFailed)
            .having((e) => e.reason, 'reason', InstallFailureReason.timeout)
            .having((e) => e.code, 'code', isNull),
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

  group('installInBackground', () {
    // The background download recipe of docs/in-app-updates.md, with the
    // line that installs, or without it as before.
    Future<bool> job({
      bool andInstall = true,
      bool ignoreForegroundService = false,
    }) => http.runWithClient(
      () async {
        final updates = SupabaseAppDistribution(supabase);
        final release = await updates.checkForUpdate();
        if (release == null) return false;
        final apk = await updates.download(release);
        return andInstall &&
            await updates.installInBackground(
              apk,
              ignoreForegroundService: ignoreForegroundService,
            );
      },
      () => MockClient(
        (request) async => request.url.toString() == _apkUrl
            ? http.Response.bytes(_apkBytes, 200)
            : request.url.path.endsWith('/latest.json')
            ? http.Response(_release().encode(), 200)
            : http.Response('{"error":"not_found"}', 400),
      ),
    );
    List<Object?> installs() => [
      for (final call in calls)
        if (call.method == 'install') call.arguments,
    ];

    test(
      'installs a silent update, telling the plugin it is unasked',
      () async {
        silent = true;
        expect(await job(), isTrue);
        expect(installs(), [
          {
            'path': '${cache.path}/supabase_app_distribution.apk',
            'silentOnly': true,
            'background': true,
          },
        ]);
      },
    );

    test('ignoreForegroundService reaches the plugin, only when set', () async {
      silent = true;
      expect(await job(ignoreForegroundService: true), isTrue);
      expect(installs(), [
        {
          'path': '${cache.path}/supabase_app_distribution.apk',
          'silentOnly': true,
          'background': true,
          'ignoreForegroundService': true,
        },
      ]);
    });

    test('keeps the APK when Android would ask or the app is in use', () async {
      expect(await job(), isFalse);
      expect(installs(), isEmpty, reason: 'not silent: not even tried');
      silent = true;
      for (final code in ['NEEDS_CONFIRMATION', 'IN_USE']) {
        onInstall = (_) => throw PlatformException(code: code);
        expect(await job(), isFalse, reason: code);
      }
      expect(
        await SupabaseAppDistribution(supabase).isDownloaded(_release()),
        isTrue,
      );
      // Other failures still reach the job.
      onInstall = (_) => throw PlatformException(code: 'STATUS_4');
      await expectLater(job(), throwsA(isA<UpdateException>()));
    });

    test('does nothing once the new build runs', () async {
      silent = true;
      installed = 8; // The job retried after the update ended the process.
      expect(await job(), isFalse);
      expect(installs(), isEmpty);
    });

    test('without it, the job only downloads, as before', () async {
      silent = true;
      expect(await job(andInstall: false), isFalse);
      expect(
        calls.map((call) => call.method),
        isNot(anyOf(contains('install'), contains('canUpdateSilently'))),
      );
      expect(
        await SupabaseAppDistribution(supabase).isDownloaded(_release()),
        isTrue,
      );
    });

    test('answers false outside Android', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      silent = true;
      expect(
        await SupabaseAppDistribution(
          supabase,
        ).installInBackground(File('/a.apk')),
        isFalse,
      );
      expect(calls, isEmpty);
    });
  });

  group('check-ins', () {
    late List<http.Request> sent;
    late Future<http.Response> Function(http.Request request) answer;
    File state() =>
        File('${noBackup.path}/supabase_app_distribution_check_in.json');
    Map<String, Object?> saved() =>
        jsonDecode(state().readAsStringSync()) as Map<String, Object?>;
    Map<String, Object?> body(int i) =>
        jsonDecode(sent[i].body) as Map<String, Object?>;

    setUp(() {
      sent = [];
      answer = (_) async => http.Response('', 204);
      sdk = 34;
    });

    SupabaseClient recording() => SupabaseClient(
      'https://abc.supabase.co',
      'key',
      httpClient: MockClient((request) async {
        sent.add(request);
        final response = await answer(request);
        // With its request, as a real one: postgrest reads it.
        return http.Response(
          response.body,
          response.statusCode,
          request: request,
        );
      }),
    );
    SupabaseAppDistribution distribution() =>
        SupabaseAppDistribution(recording(), reportCheckIns: true);

    // A check that finds build 8 in latest.json.
    Future<ReleaseManifest?> check(SupabaseAppDistribution d) =>
        http.runWithClient(
          d.checkForUpdate,
          () => MockClient(
            (request) async => request.url.path.endsWith('/latest.json')
                ? http.Response(_release().encode(), 200)
                : http.Response(
                    '{"statusCode":"404","error":"not_found"}',
                    400,
                  ),
          ),
        );

    // Check-ins are never awaited, and write real files.
    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 500 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(done(), isTrue);
    }

    // Until the [n]th check-in is sent, and noted as sent.
    Future<void> settled(int n) => until(() {
      try {
        return sent.length == n &&
            mapEquals(
              jsonDecode(saved()['sent']! as String) as Map<String, Object?>,
              body(n - 1),
            );
      } on Object {
        return false; // Not written yet, or being written.
      }
    });

    // As if the last call were an hour old.
    void age() => state().writeAsStringSync(
      jsonEncode({
        ...saved(),
        'at': DateTime.now()
            .subtract(const Duration(minutes: 61))
            .millisecondsSinceEpoch,
      }),
    );

    const mismatch = UpdateException(UpdateFailure.signatureMismatch, 'x');

    test('the SQL takes every UpdateFailure, and no other name', () {
      // A name the SQL lacks would make every check-in of a failed device
      // fail, and the device vanish from `status` when it matters most.
      final sql = File('supabase/app_distribution.sql').readAsStringSync();
      final list = RegExp(r'p_failure not in \(([^)]*)\)').firstMatch(sql)!;
      expect(RegExp(r"'(\w+)'").allMatches(list[1]!).map((m) => m[1]).toSet(), {
        for (final failure in UpdateFailure.values) failure.name,
      });
    });

    test('are off by default', () async {
      final d = SupabaseAppDistribution(recording());
      expect((await check(d))?.build, 8);
      reportFailure(d, _release(build: 9), mismatch);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(sent, isEmpty);
      expect(state().existsSync(), isFalse);
    });

    test('go after a check and after a failure, once an hour unless what '
        'they say changed', () async {
      // Cut short by a kill: started over.
      state().writeAsStringSync('{"at": 1');
      final d = distribution();
      expect((await check(d))?.build, 8);
      await settled(1);
      expect(
        sent.single.url.toString(),
        'https://abc.supabase.co/rest/v1/rpc/app_distribution_check_in',
      );
      final id = File(
        '${noBackup.path}/supabase_app_distribution_install_id',
      ).readAsStringSync();
      expect(id, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(body(0), {
        'p_install_id': id,
        'p_folder': 'com.example.app',
        'p_build': 7,
        'p_semver': '1.0.0',
        'p_android_sdk': 34,
        'p_failure': null,
        'p_failure_build': null,
      });

      // The same again within the hour is not sent; a failure is, after it.
      await check(d);
      reportFailure(d, _release(build: 9), mismatch);
      await settled(2);
      expect(body(1), {
        ...body(0),
        'p_failure': 'signatureMismatch',
        'p_failure_build': 9,
      });

      // An hour later the same goes again, failure included.
      age();
      await check(d);
      await settled(3);
      expect(body(2), body(1));

      // Updated to build 9: a new build is sent at once, and the failure is
      // over.
      installed = 9;
      expect(await check(distribution()), isNull);
      await settled(4);
      expect(body(3), {...body(0), 'p_build': 9});
    });

    test('never hold up or break a check; after a failed call, wait for the '
        'next hour, keeping the failure', () async {
      final never = Completer<http.Response>();
      answer = (_) => never.future;
      expect(
        (await check(
          distribution(),
        ).timeout(const Duration(seconds: 5)))?.build,
        8,
      );
      await until(() => sent.length == 1);

      // Refused for good (a full table), a proxy's page, no connection.
      final failing = <Future<http.Response> Function(http.Request)>[
        (_) async => http.Response('{"code":"54000","message":"full"}', 400),
        (_) async => http.Response('<html>Bad gateway</html>', 502),
        (_) async => throw http.ClientException('offline'),
      ];
      for (final (i, fail) in failing.indexed) {
        answer = fail;
        age();
        expect((await check(distribution()))?.build, 8, reason: '$i');
        await until(() => sent.length == 2 + i);
      }
      final d = distribution();
      reportFailure(d, _release(build: 9), mismatch);
      await until(() => sent.length == 5);
      expect(body(4), containsPair('p_failure', 'signatureMismatch'));

      // Within the hour of that attempt, nothing goes, even once it would
      // get through.
      await check(d);
      answer = (_) async => http.Response('', 204);
      await check(distribution());
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(sent, hasLength(5));
      age();
      await check(distribution());
      await settled(6);
      expect(body(5), body(4));
      never.complete(http.Response('', 204));
    });

    test('a test double without them, as apps write, is left alone', () {
      final fake = _NoCheckIns();
      expect(() => reportFailure(fake, _release(), mismatch), returnsNormally);
    });
  });
}

// Like an app's own test double: everything it lacks throws.
class _NoCheckIns implements SupabaseAppDistribution {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// Cuts short every write to a file in [dir], as a kill or a full disk does:
// the file is left empty, and the write fails.
final class _CutShort extends IOOverrides {
  _CutShort(this.dir);

  final String dir;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.startsWith('$dir/') ? _CutShortFile(file) : file;
  }
}

class _CutShortFile implements File {
  _CutShortFile(this._file);

  final File _file;

  @override
  String get path => _file.path;

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _file.readAsString(encoding: encoding);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await _file.writeAsString('');
    throw FileSystemException('No space left on device', path);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
