import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/src/publisher/apk.dart';
import 'package:supabase_app_distribution/src/publisher/cli.dart';
import 'package:supabase_app_distribution/src/publisher/project.dart';
import 'package:supabase_app_distribution/src/publisher/storage.dart';
import 'package:supabase_app_distribution/src/release_manifest.dart';

/// Storage, Auth and the publisher RPC of a Supabase project, in memory.
class FakeSupabase {
  late final HttpServer _server;

  /// Objects by `<bucket>/<path>`.
  final objects = <String, List<int>>{};
  final contentTypes = <String, String>{};

  /// The Cache-Control each upload asked for, by key.
  final cacheControls = <String, String?>{};
  final buckets = <String, bool>{};
  final log = <String>[];

  /// The paths of each delete request.
  final deletes = <List<String>>[];

  /// When set, every delete answers 200 with this body and deletes nothing.
  String? deleteReply;

  /// What the public URL serves instead of the object, by key: a CDN that
  /// has not caught up yet (a `cacheNonce` query gets past it), or an upload
  /// the server did not keep whole.
  final stale = <String, List<int>>{};

  /// Like [stale], but served to a `cacheNonce` query too: a CDN that keeps
  /// its copy whatever the query string.
  final cached = <String, List<int>>{};

  /// Stored objects a read answers 404 for: `public/<key>` through the public
  /// URL, `authenticated/<key>` when a policy hides it from the publisher.
  final hidden = <String>{};
  bool publisher = true;

  /// Runs once, right after the first signed-in read of its key: another
  /// publish moving a pointer while a command runs.
  final afterFirstRead = <String, void Function()>{};

  /// A path that answers 200 with an HTML page, as a proxy may.
  String? proxied;

  /// The Realtime broadcasts received, with the keys they came with, and
  /// the status they get.
  final broadcasts = <Map<String, Object?>>[];
  int broadcastStatus = 202;

  /// The rows of the view app_distribution_fleet; `null` before the SQL
  /// that adds it is applied.
  List<Map<String, Object?>>? fleet;
  final _uploads =
      <({String key, String type, int length, BytesBuilder data})>[];

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<FakeSupabase> start() async {
    final fake = FakeSupabase();
    fake._server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fake._server.listen(fake._handle);
    return fake;
  }

  Future<void> close() => _server.close(force: true);

  ReleaseManifest manifest(String key) =>
      ReleaseManifest.decode(utf8.decode(objects[key]!));

  Future<void> _handle(HttpRequest r) async {
    final body = (await r.fold<BytesBuilder>(
      BytesBuilder(),
      (b, d) => b..add(d),
    )).takeBytes();
    final path = r.uri.path;
    final res = r.response;
    final authorized = [
      'Bearer user-token',
      'Bearer service-key',
    ].contains(r.headers.value('authorization'));
    log.add('${r.method} $path');
    Future<void> reply(
      int status, [
      String text = '',
      Map<String, String> headers = const {},
    ]) {
      res.statusCode = status;
      headers.forEach(res.headers.set);
      res.write(text);
      return res.close();
    }

    if (path == proxied) return reply(200, '<html><body>Hi!</body></html>');
    const public = '/storage/v1/object/public/';
    const object = '/storage/v1/object/';
    const tus = '/storage/v1/upload/resumable';
    const notFound = '{"statusCode":"404","error":"not_found"}';
    const duplicate =
        '{"statusCode":"409","error":"Duplicate",'
        '"message":"The resource already exists"}';
    switch (r.method) {
      case 'POST' when path == '/auth/v1/token':
        final login = jsonDecode(utf8.decode(body)) as Map<String, Object?>;
        return login['password'] == 'pw' && r.headers.value('apikey') == 'anon'
            ? reply(200, '{"access_token":"user-token"}')
            : reply(400, '{"error":"invalid_grant"}');
      case 'POST' when path == '/rest/v1/rpc/app_distribution_is_publisher':
        return reply(200, '$publisher');
      case 'POST' when path == '/realtime/v1/api/broadcast':
        broadcasts.add({
          'apikey': r.headers.value('apikey'),
          'authorization': r.headers.value('authorization'),
          'body': jsonDecode(utf8.decode(body)),
        });
        return reply(broadcastStatus);
      case 'GET' when path == '/rest/v1/app_distribution_fleet' && authorized:
        if (fleet == null) {
          return reply(
            404,
            '{"code":"PGRST205","message":"Could not find '
            'the table public.app_distribution_fleet"}',
          );
        }
        final query = r.uri.queryParameters;
        return reply(
          200,
          jsonEncode([
            for (final row in fleet!)
              if (query['folder'] == 'eq.${row['folder']}')
                {
                  for (final column in query['select']!.split(','))
                    column: row[column],
                },
          ]),
        );
      case 'GET' when path.startsWith(public):
        final key = path.substring(public.length);
        if (hidden.contains('public/$key')) return reply(400, notFound);
        final nonce = r.uri.queryParameters.containsKey('cacheNonce');
        final data = cached[key] ?? (nonce ? null : stale[key]) ?? objects[key];
        if (data == null) return reply(400, notFound);
        if (r.headers.value('range') == 'bytes=0-0') {
          res
            ..statusCode = 206
            ..headers.set('content-range', 'bytes 0-0/${data.length}')
            ..add(data.sublist(0, 1));
          return res.close();
        }
        res.add(data);
        return res.close();
      case 'GET' when path.startsWith('${object}authenticated/') && authorized:
        final key = path.substring('${object}authenticated/'.length);
        final data = hidden.contains('authenticated/$key')
            ? null
            : objects[key];
        afterFirstRead.remove(key)?.call();
        return data == null
            ? reply(400, notFound)
            : reply(200, utf8.decode(data));
      // Before the upload case, whose prefix it shares.
      case 'POST' when path.startsWith('${object}list/') && authorized:
        final query = jsonDecode(utf8.decode(body)) as Map<String, Object?>;
        final prefix = '${path.split('/').last}/${query['prefix']}';
        final sizes = <String, int?>{};
        for (final MapEntry(:key, :value) in objects.entries) {
          if (!key.startsWith(prefix)) continue;
          final rest = key.substring(prefix.length);
          final slash = rest.indexOf('/');
          if (slash < 0) {
            sizes[rest] = value.length;
          } else {
            sizes[rest.substring(0, slash)] = null;
          }
        }
        final names = sizes.keys.toList()..sort();
        return reply(
          200,
          jsonEncode([
            for (final name
                in names
                    .skip(query['offset']! as int)
                    .take(query['limit']! as int))
              sizes[name] == null
                  ? {'name': name, 'id': null, 'metadata': null}
                  : {
                      'name': name,
                      'id': 'id-$name',
                      'metadata': {'size': sizes[name]},
                    },
          ]),
        );
      // A copy on the server, as from the private bucket to the public one.
      case 'POST' when path == '${object}copy' && authorized:
        final copy = jsonDecode(utf8.decode(body)) as Map<String, Object?>;
        final from = '${copy['bucketId']}/${copy['sourceKey']}';
        final to = '${copy['destinationBucket']}/${copy['destinationKey']}';
        if (!objects.containsKey(from)) return reply(400, notFound);
        if (objects.containsKey(to)) return reply(400, duplicate);
        objects[to] = objects[from]!;
        return reply(200, '{"Key":"$to"}');
      case 'DELETE' when path.startsWith(object) && authorized:
        final bucket = path.substring(object.length);
        final paths =
            ((jsonDecode(utf8.decode(body)) as Map)['prefixes'] as List)
                .cast<String>();
        deletes.add(paths);
        if (deleteReply != null) return reply(200, deleteReply!);
        return reply(
          200,
          jsonEncode([
            for (final p in paths)
              if (objects.remove('$bucket/$p') != null) {'name': p},
          ]),
        );
      case 'POST' when path.startsWith(object) && authorized:
        final key = path.substring(object.length);
        // As the hosted API answered before it moved to a real 409.
        if (objects.containsKey(key) && r.headers.value('x-upsert') != 'true') {
          return reply(400, duplicate);
        }
        objects[key] = body;
        contentTypes[key] = r.headers.value('content-type')!;
        cacheControls[key] = r.headers.value('cache-control');
        return reply(200, '{"Key":"$key"}');
      case 'POST' when path == tus && authorized:
        final meta = {
          for (final pair in r.headers.value('upload-metadata')!.split(','))
            pair.split(' ').first: utf8.decode(
              base64.decode(pair.split(' ').last),
            ),
        };
        final key = '${meta['bucketName']}/${meta['objectName']}';
        if (objects.containsKey(key) && r.headers.value('x-upsert') != 'true') {
          return reply(409, 'The resource already exists');
        }
        _uploads.add((
          key: key,
          type: meta['contentType']!,
          length: int.parse(r.headers.value('upload-length')!),
          data: BytesBuilder(),
        ));
        // Relative, as some servers answer.
        return reply(201, '', {'location': '$tus/${_uploads.length - 1}'});
      case 'PATCH' when path.startsWith('$tus/') && authorized:
        final upload = _uploads[int.parse(path.split('/').last)];
        expect(r.headers.value('upload-offset'), '${upload.data.length}');
        upload.data.add(body);
        if (upload.data.length == upload.length) {
          objects[upload.key] = upload.data.toBytes();
          contentTypes[upload.key] = upload.type;
        }
        return reply(204, '', {'upload-offset': '${upload.data.length}'});
      case 'GET' when path.startsWith('/storage/v1/bucket/') && authorized:
        final isPublic = buckets[path.split('/').last];
        return isPublic == null
            ? reply(400, notFound)
            : reply(200, jsonEncode({'public': isPublic}));
      case 'POST' when path == '/storage/v1/bucket' && authorized:
        final bucket = jsonDecode(utf8.decode(body)) as Map<String, Object?>;
        expect(bucket['allowed_mime_types'], [apkType, 'application/json']);
        buckets[bucket['id']! as String] = bucket['public'] == true;
        return reply(200, '{}');
    }
    return reply(400, '{"statusCode":"403","error":"Unauthorized"}');
  }
}

const keyA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const keyB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const folder = 'com.example.shop';
const apkType = 'application/vnd.android.package-archive';

String abiApk(String abi) =>
    defaultApkPath.replaceFirst('app-release', 'app-$abi-release');

/// A zip, as an APK is, of [files]: deflated, or stored; with [descriptor],
/// the sizes follow the data instead of being in the local header.
Uint8List zipOf(
  Map<String, String> files, {
  bool deflate = true,
  bool descriptor = false,
}) {
  Uint8List header(int length, Map<int, int> u16, Map<int, int> u32) {
    final data = ByteData(length);
    u16.forEach((at, v) => data.setUint16(at, v, Endian.little));
    u32.forEach((at, v) => data.setUint32(at, v, Endian.little));
    return data.buffer.asUint8List();
  }

  final entries = BytesBuilder();
  final directory = BytesBuilder();
  final method = deflate ? 8 : 0;
  final flags = descriptor ? 8 : 0;
  for (final MapEntry(:key, :value) in files.entries) {
    final name = utf8.encode(key);
    final raw = utf8.encode(value);
    final data = deflate ? ZLibEncoder(raw: true).convert(raw) : raw;
    directory
      ..add(
        header(
          46,
          {8: flags, 10: method, 28: name.length},
          {0: 0x02014b50, 20: data.length, 24: raw.length, 42: entries.length},
        ),
      )
      ..add(name);
    // zipalign pads the local header's extra field, which the central
    // directory does not repeat.
    entries
      ..add(
        header(
          30,
          {6: flags, 8: method, 26: name.length, 28: 3},
          {
            0: 0x04034b50,
            18: descriptor ? 0 : data.length,
            22: descriptor ? 0 : raw.length,
          },
        ),
      )
      ..add(name)
      ..add([0, 0, 0])
      ..add(data);
    if (descriptor) {
      entries.add(
        header(16, {}, {0: 0x08074b50, 8: data.length, 12: raw.length}),
      );
    }
  }
  final end = header(
    22,
    {8: files.length, 10: files.length},
    {0: 0x06054b50, 12: directory.length, 16: entries.length},
  );
  return Uint8List.fromList([
    ...entries.takeBytes(),
    ...directory.takeBytes(),
    ...end,
  ]);
}

void main() {
  late FakeSupabase fake;
  late Directory app;
  late StringBuffer out;
  late StringBuffer err;
  late List<String> builds;

  setUp(() async {
    fake = await FakeSupabase.start();
    app = Directory.systemTemp.createTempSync('app_');
    File('${app.path}/android/app/build.gradle.kts')
      ..createSync(recursive: true)
      ..writeAsStringSync('defaultConfig {\n  applicationId = "$folder"\n}\n');
    out = StringBuffer();
    err = StringBuffer();
    builds = [];
  });

  tearDown(() async {
    await fake.close();
    app.deleteSync(recursive: true);
  });

  String pubspec([String text = 'name: shop\nversion: 1.0.0+3\n']) {
    final file = File('${app.path}/pubspec.yaml');
    if (text.isNotEmpty) file.writeAsStringSync(text);
    return file.readAsStringSync();
  }

  void publish(ReleaseManifest manifest) =>
      fake.objects['downloads_app/$folder/latest.json'] = utf8.encode(
        manifest.encode(),
      );

  Future<int> run(
    List<String> args, {
    Map<String, String>? env,
    String cert = keyA,
    int apkBytes = 1000,
    String apkPath = defaultApkPath,
    int? versionCode,
    String package = folder,
    bool aapt2 = true,
    bool apksigner = true,
    String? answer,
    // With --split-per-abi: the ABIs the build writes, and what differs per
    // APK file name.
    List<String> abis = const [],
    Map<String, int> versionCodes = const {},
    Map<String, String> certs = const {},
    Map<String, int> minSdks = const {},
    // Another publish uploading while this one builds.
    void Function()? duringBuild,
  }) => Publisher(
    root: app.path,
    environment:
        env ??
        {
          'SUPABASE_URL': '${fake.url}/',
          'SUPABASE_ANON_KEY': 'anon',
          'SUPABASE_PUBLISHER_EMAIL': 'me@example.com',
          'SUPABASE_PUBLISHER_PASSWORD': 'pw',
        },
    out: out,
    err: err,
    runCommand: (commandLine) async {
      builds.add(commandLine);
      duringBuild?.call();
      final paths = abis.isEmpty ? [apkPath] : abis.map(abiApk);
      for (final (i, path) in paths.indexed) {
        File('${app.path}/$path')
          ..createSync(recursive: true)
          ..writeAsBytesSync(List.filled(apkBytes + i, 7));
      }
      return 0;
    },
    signingCert: (apk) async => apksigner
        ? certs[apk.uri.pathSegments.last] ?? cert
        : throw const BuildToolUnavailable('apksigner not found.'),
    // By default the APK carries the version pubspec.yaml has when it is read,
    // as a real build does.
    apkBadging: (apk) async => aapt2
        ? (
            package: package,
            versionCode:
                versionCodes[apk.uri.pathSegments.last] ??
                versionCode ??
                readPubspecVersion(pubspec('')).build!,
            minSdk: minSdks[apk.uri.pathSegments.last],
          )
        : throw const BuildToolUnavailable('aapt2 not found.'),
    readLine: () => answer,
  ).run(args);

  test('first publish: builds, uploads the APK, then release.json, then '
      'latest.json', () async {
    pubspec();
    expect(await run(['--notes', '- First']), 0, reason: '$err');

    expect(builds, ['flutter build apk --release']);
    const base = 'downloads_app/$folder';
    final latest = fake.manifest('$base/latest.json');
    expect(
      utf8.decode(fake.objects['$base/1.0.0/3/release.json']!),
      latest.encode(),
    );
    expect(latest.version, '1.0.0+3');
    expect(latest.notes, '- First');
    expect(latest.sizeBytes, 1000);
    expect(latest.sha256, '${sha256.convert(List.filled(1000, 7))}');
    expect(latest.signingCertSha256, keyA);
    expect(latest.minSupportedBuild, isNull);
    expect(
      latest.url,
      '${fake.url}/storage/v1/object/public/$base/1.0.0/3/app-release.apk',
    );
    expect(fake.contentTypes, {
      '$base/1.0.0/3/app-release.apk': apkType,
      '$base/1.0.0/3/release.json': 'application/json',
      '$base/latest.json': 'application/json',
    });
    final uploads = fake.log.where(
      (l) => l.startsWith('POST /storage/v1/object/$base/'),
    );
    expect(uploads, [
      'POST /storage/v1/object/$base/1.0.0/3/app-release.apk',
      'POST /storage/v1/object/$base/1.0.0/3/release.json',
      'POST /storage/v1/object/$base/latest.json',
    ]);
    // The pointer moves only after the APK was read back.
    expect(
      fake.log.indexOf(
        'GET /storage/v1/object/public/$base/1.0.0/3/app-release.apk',
      ),
      lessThan(fake.log.indexOf('POST /storage/v1/object/$base/latest.json')),
    );
    expect(pubspec(''), 'name: shop\nversion: 1.0.0+3\n');
  });

  test(
    'split_per_abi publishes one APK per ABI, arm64-v8a also on top',
    () async {
      pubspec('''
name: shop
version: 1.0.0+3
supabase_app_distribution:
  split_per_abi: true
''');
      const abis = ['arm64-v8a', 'armeabi-v7a', 'x86_64'];
      expect(await run(['--notes', 'x'], abis: abis), 0, reason: '$err');

      expect(builds, [
        'flutter build apk --release --split-per-abi '
            '-Pforce-version-code-ignoring-abi=true',
      ]);
      const base = 'downloads_app/$folder/1.0.0/3';
      final latest = fake.manifest('downloads_app/$folder/latest.json');
      for (final (i, abi) in abis.indexed) {
        final bytes = List.filled(1000 + i, 7);
        expect(fake.objects['$base/app-$abi-release.apk'], bytes);
        expect(latest.apks[abi], (
          url:
              '${fake.url}/storage/v1/object/public/$base/app-$abi-release.apk',
          sha256: '${sha256.convert(bytes)}',
          sizeBytes: bytes.length,
        ));
      }
      expect(latest.apks.keys, abis);
      // What apps without per-ABI support download.
      expect((
        url: latest.url,
        sha256: latest.sha256,
        sizeBytes: latest.sizeBytes,
      ), latest.apks['arm64-v8a']);
      expect(
        fake.log.where(
          (l) => l.startsWith('POST /storage/v1/object/downloads_app/'),
        ),
        [
          for (final abi in abis)
            'POST /storage/v1/object/$base/app-$abi-release.apk',
          'POST /storage/v1/object/$base/release.json',
          'POST /storage/v1/object/downloads_app/$folder/latest.json',
        ],
      );
    },
  );

  test('--split-per-abi refuses a versionCode that differs, another key, or '
      'no arm64-v8a', () async {
    pubspec();
    const both = ['arm64-v8a', 'armeabi-v7a'];
    Future<int> split({
      List<String> abis = both,
      Map<String, int> versionCodes = const {},
      Map<String, String> certs = const {},
      List<String> extra = const [],
    }) => run(
      ['--split-per-abi', '--notes', 'x', ...extra],
      abis: abis,
      versionCodes: versionCodes,
      certs: certs,
    );

    // Built without -Pforce-version-code-ignoring-abi=true.
    expect(await split(versionCodes: {'app-armeabi-v7a-release.apk': 1003}), 1);
    expect(
      err.toString(),
      allOf(
        contains('versionCode 1003'),
        contains('-Pforce-version-code-ignoring-abi=true'),
      ),
    );
    expect(await split(certs: {'app-armeabi-v7a-release.apk': keyB}), 1);
    expect(err.toString(), contains('signed with different keys'));
    expect(await split(extra: ['--apk', 'some.apk']), 1);
    pubspec('''
name: shop
version: 1.0.0+3
supabase_app_distribution:
  apk_path: out/app.apk
''');
    expect(await split(), 1);
    expect(
      RegExp('--apk and apk_path name one APK').allMatches('$err'),
      hasLength(2),
    );
    pubspec();
    expect(fake.objects, isEmpty);

    // The earlier runs' arm64-v8a APK is cleared before the build.
    expect(await split(abis: ['armeabi-v7a']), 1);
    expect(err.toString(), contains('No APK at ${abiApk('arm64-v8a')}'));

    // An ABI left out of the build is left out of the release, even when an
    // older build left its APK, with the same versionCode, behind.
    File('${app.path}/${abiApk('x86_64')}').writeAsBytesSync([1]);
    expect(await split(), 0, reason: '$err');
    expect(fake.objects.keys.where((k) => k.contains('x86_64')), isEmpty);
    expect(fake.manifest('downloads_app/$folder/latest.json').apks.keys, both);
  });

  test('records the minSdk of the APK, the same for every ABI', () async {
    pubspec();
    const latest = 'downloads_app/$folder/latest.json';
    expect(
      await run(['--notes', 'x'], minSdks: {'app-release.apk': 24}),
      0,
      reason: '$err',
    );
    expect(fake.manifest(latest).minSdk, 24);

    // Unknown: left out, as in the manifests from before it.
    expect(await run(['--notes', 'x']), 0, reason: '$err');
    expect(utf8.decode(fake.objects[latest]!), isNot(contains('minSdk')));

    // The app checks one minSdk for the whole release.
    expect(
      await run(
        ['--split-per-abi', '--notes', 'x'],
        abis: ['arm64-v8a', 'armeabi-v7a'],
        minSdks: {
          'app-arm64-v8a-release.apk': 24,
          'app-armeabi-v7a-release.apk': 21,
        },
      ),
      1,
    );
    expect(err.toString(), contains('need different Android versions'));
  });

  test('warns when a per-ABI release leaves out armeabi-v7a, louder when '
      'older builds must update', () async {
    pubspec();
    Future<int> split(List<String> abis, [List<String> extra = const []]) =>
        run(['--split-per-abi', '--notes', 'x', ...extra], abis: abis);

    expect(await split(['arm64-v8a', 'armeabi-v7a']), 0, reason: '$err');
    expect(await run(['--notes', 'x']), 0, reason: '$err'); // A single APK.
    expect(out.toString(), isNot(contains('no armeabi-v7a APK')));

    expect(await split(['arm64-v8a', 'x86_64']), 0, reason: '$err');
    expect(
      out.toString(),
      contains(
        'warning: no armeabi-v7a APK. Devices that run only 32-bit ARM code',
      ),
    );
    expect(out.toString(), isNot(contains('WARNING')));

    expect(await split(['arm64-v8a'], ['--mandatory']), 0, reason: '$err');
    expect(
      out.toString(),
      allOf(
        contains(
          'WARNING: builds below 6 must update, but there is no '
          'armeabi-v7a APK.',
        ),
        contains('no update screen'),
      ),
    );
  });

  test('raises the build above the published one and keeps the signing pin '
      'and the forced update', () async {
    publish(
      const ReleaseManifest(
        semver: '1.0.0',
        build: 7,
        url: 'u',
        sha256: 's',
        minSupportedBuild: 5,
        signingCertSha256: keyA,
      ),
    );
    pubspec('name: shop\nversion: 1.1.0+7 # keep\n');
    File(
      '${app.path}/CHANGELOG.md',
    ).writeAsStringSync('## 1.1.0\n\n- Faster\n\n## 1.0.0\n\n- Old\n');

    expect(await run(['--min-build', '4']), 0, reason: '$err');

    expect(pubspec(''), 'name: shop\nversion: 1.1.0+8 # keep\n');
    final latest = fake.manifest('downloads_app/$folder/latest.json');
    expect(latest.version, '1.1.0+8');
    expect(latest.notes, '- Faster');
    expect(latest.minSupportedBuild, 5);
    expect(out.toString(), contains('minSupportedBuild stays at 5'));
  });

  test('--mandatory makes every older build update', () async {
    publish(
      const ReleaseManifest(semver: '1.0.0', build: 2, url: 'u', sha256: 's'),
    );
    pubspec('name: shop\nversion: 1.0.1+3\n');
    expect(await run(['--mandatory', '--notes', 'x']), 0, reason: '$err');
    expect(
      fake.manifest('downloads_app/$folder/latest.json').minSupportedBuild,
      3,
    );
  });

  test('uploads a large APK in 6 MB TUS chunks', () async {
    pubspec();
    expect(
      await run(['--notes', 'x'], apkBytes: tusChunkSize + 1000),
      0,
      reason: '$err',
    );
    const key = 'downloads_app/$folder/1.0.0/3/app-release.apk';
    expect(fake.objects[key]!.length, tusChunkSize + 1000);
    expect(fake.contentTypes[key], apkType);
    expect(fake.log.where((l) => l.startsWith('PATCH')), hasLength(2));
  });

  test('--dry-run checks everything without credentials and changes '
      'nothing', () async {
    publish(
      const ReleaseManifest(semver: '1.0.0', build: 7, url: 'u', sha256: 's'),
    );
    pubspec('name: shop\nversion: 1.0.0+7\n');
    File('${app.path}/$defaultApkPath')
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3]);

    expect(
      await run(['--dry-run', '--notes', 'x'], env: {'SUPABASE_URL': fake.url}),
      0,
      reason: '$err',
    );

    expect(builds, isEmpty);
    expect(pubspec(''), 'name: shop\nversion: 1.0.0+7\n');
    expect(fake.log, [
      'GET /storage/v1/object/public/downloads_app/$folder/latest.json',
    ]);
    expect(
      out.toString(),
      allOf(
        contains('Would set the pubspec.yaml version to 1.0.0+8'),
        contains('Would run: flutter build apk --release'),
        contains('"build": 8'),
        contains(
          'Would broadcast "release" on the Realtime topic '
          'app_distribution:$folder.',
        ),
        contains('nothing was built, edited or uploaded'),
      ),
    );
  });

  test('tells the apps listening for releases once latest.json moved, '
      'unless --no-notify', () async {
    pubspec();
    expect(await run(['--notes', 'x']), 0, reason: '$err');

    expect(fake.broadcasts, [
      {
        'apikey': 'anon',
        'authorization': 'Bearer user-token',
        'body': {
          'messages': [
            {
              'topic': 'app_distribution:$folder',
              'event': 'release',
              'payload': <String, Object?>{},
            },
          ],
        },
      },
    ]);
    expect(
      fake.log.indexOf('POST /realtime/v1/api/broadcast'),
      greaterThan(
        fake.log.indexOf(
          'POST /storage/v1/object/downloads_app/$folder/'
          'latest.json',
        ),
      ),
    );
    expect(
      out.toString(),
      contains('Notified the apps listening on the Realtime topic'),
    );

    expect(await run(['--notes', 'y', '--no-notify']), 0, reason: '$err');
    expect(fake.manifest('downloads_app/$folder/latest.json').build, 4);
    expect(fake.broadcasts, hasLength(1));
  });

  test('a failed Realtime notice only warns: the release is out', () async {
    pubspec();
    fake.broadcastStatus = 500;
    expect(await run(['--notes', 'x']), 0, reason: '$err');

    expect(fake.manifest('downloads_app/$folder/latest.json').build, 3);
    expect(fake.broadcasts, hasLength(1));
    expect(
      out.toString(),
      allOf(
        contains(
          'warning: the Realtime notice on app_distribution:$folder failed: '
          'Realtime answered HTTP 500.',
        ),
        contains('apps find it on their next check'),
      ),
    );
  });

  test('refuses an APK signed with another key unless told to', () async {
    publish(
      const ReleaseManifest(
        semver: '1.0.0',
        build: 7,
        url: 'u',
        sha256: 's',
        signingCertSha256: keyA,
      ),
    );
    pubspec('name: shop\nversion: 1.1.0+8\n');

    expect(await run(['--notes', 'x'], cert: keyB), 1);
    expect(err.toString(), contains('INSTALL_FAILED_UPDATE_INCOMPATIBLE'));
    expect(fake.objects.keys, ['downloads_app/$folder/latest.json']);

    expect(
      await run(['--notes', 'x', '--allow-new-signing-key'], cert: keyB),
      0,
      reason: '$err',
    );
    expect(
      fake.manifest('downloads_app/$folder/latest.json').signingCertSha256,
      keyB,
    );
  });

  test('a new build of the same version never touches the published '
      'one', () async {
    const old = 'downloads_app/$folder/1.4.0/12';
    final before = {
      '$old/app-release.apk': [1, 2, 3],
      '$old/release.json': utf8.encode('{"build": 12}'),
    };
    fake.objects.addAll(before);
    publish(
      const ReleaseManifest(
        semver: '1.4.0',
        build: 12,
        url: 'u',
        sha256: 's',
        signingCertSha256: keyA,
      ),
    );
    pubspec('name: shop\nversion: 1.4.0+12\n');

    expect(await run(['--notes', 'x']), 0, reason: '$err');

    for (final MapEntry(:key, :value) in before.entries) {
      expect(fake.objects[key], value);
    }
    expect(fake.log.where((l) => l.contains('/1.4.0/12/')), isEmpty);
    expect(
      fake.manifest('downloads_app/$folder/latest.json').url,
      endsWith('/downloads_app/$folder/1.4.0/13/app-release.apk'),
    );
  });

  test('the build goes above every build folder: after a rollback, and '
      'without latest.json', () async {
    const base = 'downloads_app/$folder';
    for (final b in [12, 13]) {
      fake.objects['$base/1.4.0/$b/app-release.apk'] = [1];
    }
    // 13 was bad, and latest.json was pointed back at 12.
    publish(
      const ReleaseManifest(semver: '1.4.0', build: 12, url: 'u', sha256: 's'),
    );
    pubspec('name: shop\nversion: 1.4.0+13\n');
    expect(await run(['--dry-run', '--notes', 'x']), 0, reason: '$err');
    expect(out.toString(), contains('version to 1.4.0+14'));
    // Signed in, and still uploads nothing.
    expect(
      fake.log.where(
        (l) => l.startsWith('POST /storage/v1/object/downloads_app/'),
      ),
      isEmpty,
    );
    expect(await run(['--notes', 'x']), 0, reason: '$err');
    expect(fake.manifest('$base/latest.json').build, 14);
    expect(fake.objects['$base/1.4.0/13/app-release.apk'], [1]);

    fake.objects.remove('$base/latest.json');
    pubspec('name: shop\nversion: 1.4.0+3\n');
    expect(await run(['--notes', 'x']), 0, reason: '$err');
    expect(fake.manifest('$base/latest.json').build, 15);
  });

  test('reads latest.json past the CDN: a forced update published a moment '
      'ago stays', () async {
    const base = 'downloads_app/$folder';
    publish(
      const ReleaseManifest(
        semver: '1.0.0',
        build: 8,
        url: 'u',
        sha256: 's',
        minSupportedBuild: 8,
      ),
    );
    // The CDN still serves the release before that --mandatory one.
    fake.stale['$base/latest.json'] = utf8.encode(
      const ReleaseManifest(
        semver: '1.0.0',
        build: 7,
        url: 'u',
        sha256: 's',
      ).encode(),
    );
    pubspec('name: shop\nversion: 1.0.0+9\n');
    expect(await run(['--notes', 'x']), 0, reason: '$err');
    expect(fake.manifest('$base/latest.json').minSupportedBuild, 8);
  });

  test('signed in, reads latest.json from the bucket: a CDN that ignores '
      'cacheNonce cannot lower the floor', () async {
    const base = 'downloads_app/$folder';
    publish(
      const ReleaseManifest(
        semver: '1.0.0',
        build: 8,
        url: 'u',
        sha256: 's',
        minSupportedBuild: 8,
      ),
    );
    // The release before that --mandatory one, whatever the query.
    fake.cached['$base/latest.json'] = utf8.encode(
      const ReleaseManifest(
        semver: '1.0.0',
        build: 7,
        url: 'u',
        sha256: 's',
      ).encode(),
    );
    pubspec('name: shop\nversion: 1.0.0+8\n');
    expect(await run(['--notes', 'x']), 0, reason: '$err');
    final latest = fake.manifest('$base/latest.json');
    expect(latest.build, 9);
    expect(latest.minSupportedBuild, 8);
    // The public URL is still read: it tells whether devices can.
    expect(
      fake.log,
      contains('GET /storage/v1/object/public/$base/latest.json'),
    );
  });

  test('a policy that hides latest.json from the publisher keeps the public '
      'copy, and one only the publisher sees stops the publish', () async {
    const base = 'downloads_app/$folder';
    publish(
      const ReleaseManifest(
        semver: '1.0.0',
        build: 8,
        url: 'u',
        sha256: 's',
        minSupportedBuild: 8,
        signingCertSha256: keyA,
      ),
    );
    fake.hidden.add('authenticated/$base/latest.json');
    pubspec('name: shop\nversion: 1.0.0+9\n');
    expect(await run(['--notes', 'x'], cert: keyB), 1);
    expect(err.toString(), contains('INSTALL_FAILED_UPDATE_INCOMPATIBLE'));
    expect(await run(['--notes', 'x']), 0, reason: '$err');
    expect(fake.manifest('$base/latest.json').minSupportedBuild, 8);

    fake.hidden
      ..clear()
      ..add('public/$base/latest.json');
    expect(await run(['--notes', 'x']), 1);
    expect(err.toString(), contains('devices cannot read'));
    expect(fake.manifest('$base/latest.json').build, 9);
  });

  test('without latest.json, the newest release.json keeps the signing pin '
      'and the forced update', () async {
    const base = 'downloads_app/$folder';
    fake.objects['$base/1.0.0/5/release.json'] = utf8.encode(
      const ReleaseManifest(
        semver: '1.0.0',
        build: 5,
        url: 'u',
        sha256: 's',
        minSupportedBuild: 5,
        signingCertSha256: keyA,
      ).encode(),
    );
    // A publish that stopped before its release.json.
    fake.objects['$base/1.0.0/6/app-release.apk'] = [1];
    pubspec();

    expect(await run(['--notes', 'x'], cert: keyB), 1);
    expect(err.toString(), contains('INSTALL_FAILED_UPDATE_INCOMPATIBLE'));
    expect(await run(['--notes', 'x']), 0, reason: '$err');
    final latest = fake.manifest('$base/latest.json');
    expect(latest.build, 7);
    expect(latest.minSupportedBuild, 5);
    expect(latest.signingCertSha256, keyA);
  });

  test('latest.json does not move when another publish took a build as high '
      'under another semver', () async {
    const base = 'downloads_app/$folder';
    publish(
      const ReleaseManifest(semver: '1.4.0', build: 7, url: 'u', sha256: 's'),
    );
    final latest = fake.objects['$base/latest.json'];
    // The same build under another semver is no 409; a higher one would send
    // the pointer back.
    for (final rival in ['1.5.0/8', '1.4.1/9']) {
      fake.objects.removeWhere((key, _) => !key.endsWith('latest.json'));
      pubspec('name: shop\nversion: 1.4.1+8\n');
      expect(
        await run(
          ['--notes', 'x'],
          duringBuild: () => fake.objects['$base/$rival/app-release.apk'] = [1],
        ),
        1,
      );
      expect(err.toString(), contains('uploaded $rival while this one ran'));
      expect(fake.objects['$base/latest.json'], latest);
    }
  });

  test('an APK or release.json that already exists stops the publish before '
      'latest.json', () async {
    const base = 'downloads_app/$folder';
    publish(
      const ReleaseManifest(semver: '1.0.0', build: 2, url: 'u', sha256: 's'),
    );
    final latest = fake.objects['$base/latest.json'];
    for (final (file, bytes) in [
      ('app-release.apk', 1000),
      ('app-release.apk', tusChunkSize + 1000),
      ('release.json', 1000),
    ]) {
      pubspec();
      fake.objects.removeWhere((key, _) => key.startsWith('$base/1.0.0/3/'));
      expect(
        await run(
          ['--notes', 'x'],
          apkBytes: bytes,
          duringBuild: () => fake.objects['$base/1.0.0/3/$file'] = [1],
        ),
        1,
      );
      expect(err.toString(), contains('HTTP 409: the file already exists'));
      expect(fake.objects['$base/1.0.0/3/$file'], [1]);
      expect(fake.objects['$base/latest.json'], latest);
    }
    expect(fake.log.where((l) => l.startsWith('PATCH')), isEmpty);
  });

  test('refuses an APK whose versionCode is not the build published', () async {
    publish(
      const ReleaseManifest(semver: '1.4.0', build: 12, url: 'u', sha256: 's'),
    );
    pubspec('name: shop\nversion: 1.4.0+13\n');
    File('${app.path}/old.apk').writeAsBytesSync([1]);

    expect(await run(['--apk', 'old.apk', '--notes', 'x'], versionCode: 12), 1);
    expect(
      err.toString(),
      allOf(contains('versionCode 12'), contains('build 13')),
    );
    expect(fake.objects.keys, ['downloads_app/$folder/latest.json']);
  });

  test('refuses an APK of another package than the applicationId', () async {
    pubspec();
    expect(await run(['--notes', 'x'], package: 'com.example.other'), 1);
    expect(err.toString(), contains('The APK is com.example.other'));
  });

  test('records the APK package and refuses another one in the same '
      'folder', () async {
    const latest = 'downloads_app/$folder/latest.json';
    // With folder: set, the applicationId is not compared.
    pubspec(
      'name: shop\nversion: 1.0.0+3\n'
      'supabase_app_distribution:\n  folder: $folder\n',
    );
    expect(await run(['--notes', 'x']), 0, reason: '$err');
    expect(fake.manifest(latest).packageName, folder);

    // A flavor's APK, published to the production folder.
    expect(await run(['--notes', 'x'], package: '$folder.dev'), 1);
    expect(
      err.toString(),
      contains('The APK is $folder.dev, but the release published'),
    );
    expect(fake.manifest(latest).build, 3);
  });

  test('without aapt2, stops once a release is out or when the APK may not '
      'carry the build, and warns before', () async {
    // A first release from a prebuilt APK, per ABI, or a build_command.
    pubspec();
    File('${app.path}/old.apk').writeAsBytesSync([1]);
    expect(await run(['--apk', 'old.apk', '--notes', 'x'], aapt2: false), 1);
    final split = ['--split-per-abi', '--notes', 'x'];
    expect(await run(split, aapt2: false, abis: ['arm64-v8a']), 1);
    pubspec(
      'name: shop\nversion: 1.0.0+3\n'
      'supabase_app_distribution:\n  build_command: make apk\n',
    );
    expect(await run(['--notes', 'x'], aapt2: false), 1);
    expect(
      RegExp('cannot be checked without aapt2').allMatches('$err'),
      hasLength(3),
    );
    expect(fake.objects, isEmpty);

    pubspec();
    expect(await run(['--notes', 'x'], aapt2: false), 0, reason: '$err');
    expect(out.toString(), contains('versionCode of the APK was not checked'));

    pubspec('name: shop\nversion: 1.0.0+4\n');
    expect(await run(['--notes', 'x'], aapt2: false), 1);
    expect(err.toString(), contains('cannot be checked without aapt2'));
  });

  test('without apksigner, stops once a key is pinned and warns '
      'before', () async {
    const latest = 'downloads_app/$folder/latest.json';
    pubspec();
    expect(await run(['--notes', 'x'], apksigner: false), 0, reason: '$err');
    expect(out.toString(), contains('The signing key is not recorded'));

    // Pinned by the published release, or only by pubspec.yaml.
    for (final (published, config) in [
      (keyA, ''),
      (null, 'supabase_app_distribution:\n  signing_sha256: $keyA\n'),
    ]) {
      publish(
        ReleaseManifest(
          semver: '1.0.0',
          build: 3,
          url: 'u',
          sha256: 's',
          signingCertSha256: published,
        ),
      );
      final before = fake.objects[latest];
      pubspec('name: shop\nversion: 1.0.0+4\n$config');
      expect(await run(['--notes', 'x'], apksigner: false), 1);
      expect(fake.objects[latest], before);
    }
    expect(
      RegExp('cannot be checked without apksigner').allMatches('$err'),
      hasLength(2),
    );
    expect(fake.objects.keys.where((k) => k.contains('/1.0.0/4/')), isEmpty);
  });

  test('the APK must match both signing_sha256 in pubspec.yaml and the '
      'published key, and a malformed pin stops the publish', () async {
    const latest = 'downloads_app/$folder/latest.json';
    publish(
      const ReleaseManifest(
        semver: '1.0.0',
        build: 2,
        url: 'u',
        sha256: 's',
        signingCertSha256: keyB,
      ),
    );
    final before = fake.objects[latest];
    String pinned(String pin) =>
        'name: shop\nversion: 1.0.0+3\n'
        'supabase_app_distribution:\n  signing_sha256: "$pin"\n';
    // Upper case with colons, as keytool prints it.
    final colons = RegExp('..').allMatches(keyA.toUpperCase()).map((m) => m[0]);

    pubspec(pinned('not-a-sha'));
    expect(await run(['--notes', 'x']), 1);
    expect(err.toString(), contains('signing_sha256 in pubspec.yaml is not'));
    // Only the pin is stale: nothing to allow.
    pubspec(pinned(keyA));
    expect(
      await run(['--notes', 'x', '--allow-new-signing-key'], cert: keyB),
      1,
    );
    expect(
      err.toString(),
      contains(
        'signing_sha256 in pubspec.yaml is $keyA, but the APK and the '
        'installed apps have\n$keyB: set it to that key, or remove it.',
      ),
    );
    // The pin pasted from the refused APK: the fleet still runs keyB.
    err.clear();
    expect(await run(['--notes', 'x']), 1);
    expect(
      err.toString(),
      allOf(
        contains('expected: $keyB (the published release, the key installed'),
        contains('in APK:   $keyA'),
      ),
    );
    expect(fake.objects.keys, [latest]);
    expect(fake.objects[latest], before);

    // Moving the fleet on purpose.
    pubspec(pinned(colons.join(':')));
    expect(
      await run(['--notes', 'x', '--allow-new-signing-key']),
      0,
      reason: '$err',
    );
    expect(fake.manifest(latest).signingCertSha256, keyA);
    // The pin already has the new key.
    expect(out.toString(), isNot(contains('Update signing_sha256')));
    expect(await run(['--notes', 'x']), 0, reason: '$err');
    expect(out.toString(), contains('Signing key OK'));
  });

  test('an APK the public URL serves with another size leaves both '
      'manifests untouched', () async {
    const base = 'downloads_app/$folder';
    publish(
      const ReleaseManifest(semver: '1.0.0', build: 2, url: 'u', sha256: 's'),
    );
    final before = fake.objects['$base/latest.json'];
    pubspec();
    fake.stale['$base/1.0.0/3/app-release.apk'] = List.filled(999, 7);

    expect(await run(['--notes', 'x']), 1);
    expect(err.toString(), contains('has 999 bytes'));
    expect(fake.objects['$base/latest.json'], before);
    expect(fake.objects.keys, isNot(contains('$base/1.0.0/3/release.json')));
  });

  test('--no-build refuses a build that is already published', () async {
    publish(
      const ReleaseManifest(semver: '1.0.0', build: 7, url: 'u', sha256: 's'),
    );
    pubspec('name: shop\nversion: 1.0.0+7\n');
    expect(await run(['--no-build', '--notes', 'x']), 1);
    expect(err.toString(), contains('Build 7 is already published'));
    expect(builds, isEmpty);
    expect(pubspec(''), 'name: shop\nversion: 1.0.0+7\n');
  });

  test('runs build_command, reads apk_path, and --bucket wins', () async {
    pubspec('''
name: shop
version: 1.0.0+1
supabase_app_distribution:
  bucket: releases
  build_command: make apk
  apk_path: out/app.apk
''');
    expect(
      await run(['--notes', 'x', '--bucket', 'other'], apkPath: 'out/app.apk'),
      0,
      reason: '$err',
    );
    expect(builds, ['make apk']);
    expect(
      fake.objects.keys,
      contains('other/$folder/1.0.0/1/app-release.apk'),
    );
  });

  test('runCommandLine runs build_command as a shell line', () async {
    // A command with an argument, as `fvm flutter build apk` is.
    expect(await runCommandLine('exit 3'), 3);
  });

  test('lists the APKs it finds when the build writes elsewhere', () async {
    pubspec();
    const flavored = 'build/app/outputs/flutter-apk/app-prod-release.apk';
    expect(await run(['--notes', 'x'], apkPath: flavored), 1);
    expect(
      err.toString(),
      allOf(contains('app-prod-release.apk'), contains('apk_path:')),
    );
  });

  test('stops before the build and the pubspec edit when the user is not a '
      'publisher', () async {
    publish(
      const ReleaseManifest(semver: '1.0.0', build: 3, url: 'u', sha256: 's'),
    );
    pubspec();
    fake.publisher = false;
    expect(await run(['--notes', 'x']), 1);
    expect(pubspec(''), 'name: shop\nversion: 1.0.0+3\n');
    expect(
      err.toString(),
      contains(
        "select id from auth.users where email = lower('me@example.com')",
      ),
    );
    expect(builds, isEmpty);
  });

  test('a secret key that cannot see the bucket fails before the '
      'build', () async {
    pubspec();
    final env = {
      'SUPABASE_URL': fake.url,
      'SUPABASE_SERVICE_ROLE_KEY': 'service-key',
    };
    // As for a publishable key: RLS hides the bucket, and the listing is [].
    expect(await run(['--notes', 'x'], env: env), 1);
    expect(
      err.toString(),
      contains('the publishable/anon key, not the secret key'),
    );
    expect(builds, isEmpty);

    fake.buckets['downloads_app'] = true;
    expect(await run(['--notes', 'x'], env: env), 0, reason: '$err');
  });

  test('a 200 HTML answer to the sign-in, the publisher check or the '
      'listing stops with a readable error', () async {
    pubspec();
    for (final path in [
      '/auth/v1/token',
      '/rest/v1/rpc/app_distribution_is_publisher',
      '/storage/v1/object/list/downloads_app',
    ]) {
      fake.proxied = path;
      expect(await run(['--notes', 'x']), 1, reason: path);
      expect(
        err.toString(),
        allOf(
          contains('something other than the JSON of Supabase'),
          contains('<html><body>Hi!</body></html>'),
        ),
      );
    }
    expect(builds, isEmpty);
  });

  test('refuses to publish without release notes', () async {
    pubspec();
    expect(await run([]), 1);
    expect(err.toString(), contains('No release notes for 1.0.0'));
    expect(await run(['--notes', ' \n ']), 1);
    expect(RegExp('No release notes').allMatches(err.toString()), hasLength(2));
    expect(builds, isEmpty);
  });

  group('.env as a Flutter asset', () {
    const bundled = 'assets/flutter_assets/.env';
    void dotEnv(String text) =>
        File('${app.path}/.env').writeAsStringSync(text);
    void assets(String entries) =>
        pubspec('name: shop\nversion: 1.0.0+3\nflutter:\n  assets:\n$entries');

    test('refuses to publish the password or secret key in it', () async {
      dotEnv('SUPABASE_PUBLISHER_PASSWORD=pw\n');
      for (final entries in [
        '    - .env\n',
        '    - path: .env\n      flavors: [production]\n',
        '    - ./\n',
      ]) {
        assets(entries);
        err.clear();
        expect(await run(['--notes', 'x']), 1, reason: entries);
        expect(
          err.toString(),
          contains(
            '.env holds SUPABASE_PUBLISHER_PASSWORD, and pubspec.yaml lists '
            '.env under `flutter: assets:`',
          ),
        );
      }
      // Commented out, the line still ships inside the APK.
      dotEnv('  # SUPABASE_SERVICE_ROLE_KEY=service-key\n');
      err.clear();
      expect(await run(['--notes', 'x']), 1);
      expect(
        err.toString(),
        contains('error: .env holds SUPABASE_SERVICE_ROLE_KEY'),
      );
      expect(builds, isEmpty);
      expect(fake.log, isEmpty);

      // A dry run uploads nothing: it goes on, with a warning.
      err.clear();
      expect(await run(['--dry-run', '--notes', 'x']), 0, reason: '$err');
      expect(
        err.toString(),
        contains('warning: .env holds SUPABASE_SERVICE_ROLE_KEY'),
      );
    });

    test('refuses an APK built before that still carries the password in '
        'its .env, an asset then or still', () async {
      dotEnv('SUPABASE_ANON_KEY=anon\n');
      assets('    - .env\n');
      Future<int> publishApk(List<int> zip, {List<String> extra = const []}) {
        File('${app.path}/old.apk').writeAsBytesSync(zip);
        return run(['--apk', 'old.apk', '--notes', 'x', ...extra]);
      }

      // Built while .env held it, commented out or not.
      const leaked = {
        'AndroidManifest.xml': 'x',
        bundled: 'SUPABASE_ANON_KEY=anon\n# SUPABASE_PUBLISHER_PASSWORD=pw\n',
      };
      const leak =
          'old.apk carries a .env that holds SUPABASE_PUBLISHER_PASSWORD';
      for (final zip in [
        zipOf(leaked),
        zipOf(leaked, deflate: false),
        zipOf(leaked, descriptor: true),
      ]) {
        err.clear();
        expect(await publishApk(zip), 1);
        expect(err.toString(), contains(leak));
      }
      // .env taken out of the assets since that build.
      pubspec();
      err.clear();
      expect(await publishApk(zipOf(leaked)), 1);
      expect(err.toString(), contains(leak));
      expect(fake.objects, isEmpty);
      // A dry run uploads nothing: it goes on, with a warning.
      expect(await publishApk(zipOf(leaked), extra: ['--dry-run']), 0);
      expect(err.toString(), contains('warning: old.apk carries a .env'));

      expect(
        await publishApk(zipOf({bundled: 'SUPABASE_ANON_KEY=anon\n'})),
        0,
        reason: '$err',
      );
    });

    test('refuses an APK whose zip directory it cannot read', () async {
      pubspec();
      final clean = zipOf({'AndroidManifest.xml': 'x', 'classes.dex': 'y'});
      final end = clean.length - 22;
      final size = ByteData.sublistView(
        clean,
      ).getUint32(end + 12, Endian.little);
      Uint8List damaged(int field, int value) {
        final zip = Uint8List.fromList(clean);
        ByteData.sublistView(zip).setUint32(end + field, value, Endian.little);
        return zip;
      }

      // A comment holding a decoy of the record: the real one states the
      // comment's length.
      final leaked = zipOf({bundled: 'SUPABASE_PUBLISHER_PASSWORD=pw\n'});
      final decoy = ByteData(22)
        ..setUint32(0, 0x06054b50, Endian.little)
        ..setUint32(16, 0xffffffff, Endian.little);
      final commented = Uint8List.fromList([
        ...leaked,
        ...decoy.buffer.asUint8List(),
        ...[0, 0, 0, 0],
      ]);
      ByteData.sublistView(
        commented,
      ).setUint16(leaked.length - 2, 26, Endian.little);

      const unreadable = 'its zip directory cannot be read';
      for (final (zip, message) in [
        (damaged(16, 0xffffffff), unreadable), // ZIP64
        (damaged(16, clean.length), unreadable), // past the end
        (damaged(12, size - 1), unreadable), // cut short
        (commented, 'old.apk carries a .env'),
      ]) {
        File('${app.path}/old.apk').writeAsBytesSync(zip);
        err.clear();
        expect(await run(['--apk', 'old.apk', '--notes', 'x']), 1);
        expect(err.toString(), contains(message));
      }
      expect(fake.objects, isEmpty);
    });

    test('publishes when .env is not an asset, or holds no password or '
        'secret key', () async {
      dotEnv('SUPABASE_PUBLISHER_PASSWORD=pw\n');
      assets('    - assets/\n    - .env.example\n');
      expect(await run(['--notes', 'x']), 0, reason: '$err');

      // A placeholder is no password.
      dotEnv('SUPABASE_ANON_KEY=anon\nSUPABASE_PUBLISHER_PASSWORD= # in CI\n');
      assets('    - .env\n');
      expect(await run(['--notes', 'y']), 0, reason: '$err');
      expect(builds, hasLength(2));
      expect(err.toString(), isNot(contains('.env holds')));
    });
  });

  test(
    'warns when SUPABASE_URL is http to another host than this one',
    () async {
      pubspec();
      // No credentials: it stops right after the URL, before any request.
      Future<int> publishTo(String url) =>
          run(['--notes', 'x'], env: {'SUPABASE_URL': url});

      expect(await publishTo('http://db.example.com'), 1);
      expect(
        err.toString(),
        contains('warning: SUPABASE_URL is http, not https'),
      );

      for (final url in [
        'http://localhost:54321',
        'http://127.0.0.1:54321',
        'http://127.0.0.2:54321',
        'http://[::1]:54321',
        'http://[0:0:0:0:0:0:0:1]:54321',
      ]) {
        err.clear();
        expect(await publishTo(url), 1);
        expect(err.toString(), isNot(contains('warning')), reason: url);
        expect(err.toString(), contains('No credentials'), reason: url);
      }
    },
  );

  group('prune', () {
    const base = 'downloads_app/$folder';

    void addBuild(
      String semver,
      int build, {
      List<String> files = const ['app-release.apk', 'release.json'],
      int bytes = 10,
    }) {
      for (final file in files) {
        fake.objects['$base/$semver/$build/$file'] = List.filled(bytes, 1);
      }
    }

    test('keeps the newest n and the build latest.json points at, and '
        'deletes each other build whole', () async {
      pubspec();
      // Two pages of listing (100 each) in one semver folder.
      for (var b = 1; b <= 105; b++) {
        addBuild('0.1.0', b);
      }
      addBuild('1.9.0', 106);
      addBuild('1.9.0', 107);
      addBuild(
        '1.9.0',
        108,
        files: [
          'app-arm64-v8a-release.apk',
          'app-armeabi-v7a-release.apk',
          'release.json',
        ],
      );
      addBuild('1.10.0', 109);
      addBuild('1.10.0', 110);
      // After a rollback: the pointer sits on an old build.
      publish(
        const ReleaseManifest(
          semver: '1.9.0',
          build: 107,
          url: 'u',
          sha256: 's',
        ),
      );
      const untouched = [
        '$base/notes/1/readme.txt',
        '$base/1.0/7/app-release.apk',
        '$base/1.9.0/beta/app-release.apk',
        'downloads_app/com.example.other/0.1.0/1/app-release.apk',
      ];
      for (final key in untouched) {
        fake.objects[key] = [1];
      }

      expect(await run(['prune', '--keep', '2', '--yes']), 0, reason: '$err');

      expect(fake.objects.keys.toSet(), {
        '$base/latest.json',
        ...untouched,
        for (final b in ['1.9.0/107', '1.10.0/109', '1.10.0/110'])
          for (final f in ['app-release.apk', 'release.json']) '$base/$b/$f',
      });
      // One request per build, holding all of its files.
      expect(fake.deletes, hasLength(107));
      expect(
        fake.deletes,
        contains(
          unorderedEquals([
            '$folder/1.9.0/108/app-arm64-v8a-release.apk',
            '$folder/1.9.0/108/app-armeabi-v7a-release.apk',
            '$folder/1.9.0/108/release.json',
          ]),
        ),
      );
      expect(out.toString(), contains('keep    1.9.0/107  (latest.json)'));
    });

    test('--dry-run shows what would go and the space; without --yes it '
        'asks', () async {
      pubspec();
      addBuild('1.0.0', 1, bytes: 512 * 1024);
      addBuild('1.0.0', 2, bytes: 512 * 1024);
      addBuild('1.0.0', 3);
      addBuild('1.0.0', 4);
      publish(
        const ReleaseManifest(semver: '1.0.0', build: 4, url: 'u', sha256: 's'),
      );
      final before = fake.objects.keys.toList();

      expect(await run(['prune', '--keep', '2', '--dry-run']), 0);
      expect(
        out.toString(),
        allOf(
          contains('delete  1.0.0/1  (2 files, 1.0 MB)'),
          contains('frees 2.0 MB'),
          contains('--dry-run: nothing was deleted'),
        ),
      );
      expect(await run(['prune', '--keep', '2'], answer: 'n'), 0);
      expect(out.toString(), contains('Nothing was deleted.'));
      // No terminal to answer (CI, a pipe): an error, not a silent success.
      expect(await run(['prune', '--keep', '2']), 1);
      expect(err.toString(), contains('pass --yes'));
      expect(fake.objects.keys, before);
      expect(fake.deletes, isEmpty);

      expect(await run(['prune', '--keep', '2'], answer: 'y'), 0);
      expect(fake.objects.keys, hasLength(5));
    });

    test('refuses --keep 0 or 1, a missing --keep, and --keep without '
        'prune', () async {
      pubspec();
      addBuild('1.0.0', 1);
      expect(await run(['prune', '--keep', '0', '--yes']), 1);
      expect(err.toString(), contains('--keep needs a positive integer'));
      expect(await run(['prune', '--yes']), 1);
      expect(err.toString(), contains('prune needs --keep'));
      // As prune_keep: 1, below.
      expect(await run(['prune', '--keep', '1', '--yes']), 1);
      expect(err.toString(), contains('--keep must be 2 or more'));
      expect(await run(['--keep', '1']), 64);
      // Devices may hold the previous latest.json for 60 s after a publish.
      pubspec(
        'name: shop\nversion: 1.0.0+3\n'
        'supabase_app_distribution:\n  prune_keep: 1\n',
      );
      expect(await run(['--notes', 'x']), 1);
      expect(err.toString(), contains('prune_keep must be 2 or more'));
      expect(builds, isEmpty);
      expect(fake.objects, hasLength(2));
    });

    test('deletes nothing without a readable latest.json', () async {
      pubspec();
      for (var b = 9; b <= 12; b++) {
        addBuild('1.0.0', b);
      }
      // Deleted, or the bucket made private: both read as missing.
      expect(await run(['prune', '--keep', '2', '--yes']), 1);
      expect(err.toString(), contains('latest.json not found'));
      fake.objects['$base/latest.json'] = utf8.encode('{"build": ');
      expect(await run(['prune', '--keep', '2', '--yes']), 1);
      expect(err.toString(), contains('not a valid manifest'));
      expect(fake.deletes, isEmpty);
    });

    test('reads latest.json from the bucket, not a stale CDN copy', () async {
      pubspec();
      for (var b = 10; b <= 13; b++) {
        addBuild('1.0.0', b);
      }
      // Rolled back to 10 a moment ago; the CDN still serves 13.
      publish(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 10,
          url: 'u',
          sha256: 's',
        ),
      );
      fake.stale['$base/latest.json'] = utf8.encode(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 13,
          url: 'u',
          sha256: 's',
        ).encode(),
      );
      expect(await run(['prune', '--keep', '2', '--yes']), 0, reason: '$err');
      expect(fake.deletes, [
        ['$folder/1.0.0/11/app-release.apk', '$folder/1.0.0/11/release.json'],
      ]);
    });

    test('also keeps the build folder the url of latest.json names', () async {
      pubspec();
      for (var b = 9; b <= 12; b++) {
        addBuild('1.0.0', b);
      }
      // A hand edit that moved the url back to 9 but not the build number.
      publish(
        ReleaseManifest(
          semver: '1.0.0',
          build: 12,
          url:
              '${fake.url}/storage/v1/object/public/$base/1.0.0/9/'
              'app-release.apk',
          sha256: 's',
        ),
      );
      expect(await run(['prune', '--keep', '2', '--yes']), 0, reason: '$err');
      expect(fake.deletes, [
        ['$folder/1.0.0/10/app-release.apk', '$folder/1.0.0/10/release.json'],
      ]);
    });

    test(
      'runs, with a warning, while a bundled .env holds the password',
      () async {
        pubspec(
          'name: shop\nversion: 1.0.0+3\nflutter:\n  assets:\n    - .env\n',
        );
        File(
          '${app.path}/.env',
        ).writeAsStringSync('SUPABASE_PUBLISHER_PASSWORD=pw\n');
        for (var b = 1; b <= 3; b++) {
          addBuild('1.0.0', b);
        }
        publish(
          const ReleaseManifest(
            semver: '1.0.0',
            build: 3,
            url: 'u',
            sha256: 's',
          ),
        );
        expect(await run(['prune', '--keep', '2', '--yes']), 0, reason: '$err');
        expect(fake.deletes, [
          ['$folder/1.0.0/1/app-release.apk', '$folder/1.0.0/1/release.json'],
        ]);
        expect(
          err.toString(),
          contains('warning: .env holds SUPABASE_PUBLISHER_PASSWORD'),
        );
      },
    );

    test('also keeps the build folders of the per-ABI APKs', () async {
      pubspec();
      for (var b = 8; b <= 12; b++) {
        addBuild('1.0.0', b);
      }
      String apk(int build, String abi) =>
          '${fake.url}/storage/v1/object/public/$base/1.0.0/$build/'
          'app-$abi-release.apk';
      // A hand edit that sent the 32-bit APK back to build 9.
      publish(
        ReleaseManifest(
          semver: '1.0.0',
          build: 12,
          url: apk(12, 'arm64-v8a'),
          sha256: 's',
          apks: {
            'arm64-v8a': (url: apk(12, 'arm64-v8a'), sha256: 's', sizeBytes: 1),
            'armeabi-v7a': (
              url: apk(9, 'armeabi-v7a'),
              sha256: 's',
              sizeBytes: 1,
            ),
          },
        ),
      );
      expect(await run(['prune', '--keep', '2', '--yes']), 0, reason: '$err');
      expect(fake.deletes, [
        ['$folder/1.0.0/10/app-release.apk', '$folder/1.0.0/10/release.json'],
        ['$folder/1.0.0/8/app-release.apk', '$folder/1.0.0/8/release.json'],
      ]);
    });

    test('also keeps the build of a staged rollout', () async {
      pubspec();
      for (var b = 9; b <= 13; b++) {
        addBuild('1.0.0', b);
      }
      // Rolled back to 9, with 10 rolling out to some devices.
      publish(
        const ReleaseManifest(semver: '1.0.0', build: 9, url: 'u', sha256: 's'),
      );
      fake.objects['$base/candidate.json'] = utf8.encode(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 10,
          url: 'u',
          sha256: 's',
          rolloutPercent: 10,
        ).encode(),
      );
      expect(await run(['prune', '--keep', '2', '--yes']), 0, reason: '$err');
      expect(fake.deletes, [
        ['$folder/1.0.0/11/app-release.apk', '$folder/1.0.0/11/release.json'],
      ]);
      expect(out.toString(), contains('keep    1.0.0/10  (candidate.json)'));
    });

    test('also keeps the build each channel points at', () async {
      pubspec();
      for (var b = 9; b <= 13; b++) {
        addBuild('1.0.0', b);
      }
      publish(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 13,
          url: 'u',
          sha256: 's',
        ),
      );
      fake.objects['$base/channels/beta/latest.json'] = utf8.encode(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 10,
          url: 'u',
          sha256: 's',
        ).encode(),
      );
      expect(await run(['prune', '--keep', '2', '--yes']), 0, reason: '$err');
      expect(fake.deletes, [
        ['$folder/1.0.0/11/app-release.apk', '$folder/1.0.0/11/release.json'],
        ['$folder/1.0.0/9/app-release.apk', '$folder/1.0.0/9/release.json'],
      ]);
      expect(
        out.toString(),
        contains('keep    1.0.0/10  (channels/beta/latest.json)'),
      );
    });

    test('an incomplete delete fails prune, and only warns after a '
        'publish', () async {
      pubspec();
      addBuild('1.0.0', 1);
      addBuild('1.0.0', 2);
      addBuild('1.0.0', 3);
      publish(
        const ReleaseManifest(semver: '1.0.0', build: 3, url: 'u', sha256: 's'),
      );
      fake.deleteReply = '[{"name": "x"}]';
      expect(await run(['prune', '--keep', '2', '--yes']), 1);
      expect(err.toString(), contains('Storage deleted 1 of the 2 files'));

      // A proxy answering 200 with HTML after latest.json moved: exit 0, or
      // CI would run the publish again.
      fake.deleteReply = '<html>bad gateway</html>';
      pubspec(
        'name: shop\nversion: 1.0.0+3\n'
        'supabase_app_distribution:\n  prune_keep: 2\n',
      );
      expect(await run(['--notes', 'x']), 0, reason: '$err');
      expect(fake.manifest('$base/latest.json').build, 4);
      expect(out.toString(), contains('warning: prune_keep failed'));
    });

    test('prune_keep keeps the release latest.json named before the '
        'publish', () async {
      pubspec(
        'name: shop\nversion: 1.0.0+12\n'
        'supabase_app_distribution:\n  prune_keep: 2\n',
      );
      addBuild('1.0.0', 11);
      addBuild('1.0.0', 12);
      // A publish that stopped after its APK, above the live release.
      addBuild('1.0.0', 13, files: ['app-release.apk']);
      publish(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 12,
          url: 'u',
          sha256: 's',
        ),
      );

      expect(await run(['--notes', 'x']), 0, reason: '$err');

      expect(fake.manifest('$base/latest.json').build, 14);
      // Devices may still read latest.json -> 12 from the CDN.
      expect(fake.deletes, [
        ['$folder/1.0.0/11/app-release.apk', '$folder/1.0.0/11/release.json'],
      ]);
      expect(out.toString(), contains('keep    1.0.0/12  (previous release)'));
    });

    test('prune_keep keeps the staged rollout a publish ends', () async {
      pubspec(
        'name: shop\nversion: 1.0.0+3\n'
        'supabase_app_distribution:\n  prune_keep: 2\n',
      );
      addBuild('1.0.0', 10);
      addBuild('1.0.0', 11);
      addBuild('1.0.0', 12);
      // A publish that stopped after its APK.
      addBuild('1.0.0', 13, files: ['app-release.apk']);
      publish(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 11,
          url: 'u',
          sha256: 's',
        ),
      );
      fake.objects['$base/candidate.json'] = utf8.encode(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 12,
          url: 'u',
          sha256: 's',
          rolloutPercent: 10,
        ).encode(),
      );

      expect(await run(['--notes', 'x']), 0, reason: '$err');

      expect(fake.manifest('$base/latest.json').build, 14);
      // Devices in the rollout may still read candidate.json -> 12 from the
      // CDN for 60 s.
      expect(fake.deletes, [
        ['$folder/candidate.json'],
        ['$folder/1.0.0/10/app-release.apk', '$folder/1.0.0/10/release.json'],
      ]);
      expect(
        out.toString(),
        contains('keep    1.0.0/12  (previous candidate)'),
      );
    });

    test('prune_keep prunes right after latest.json moves', () async {
      pubspec(
        'name: shop\nversion: 1.0.0+3\n'
        'supabase_app_distribution:\n  prune_keep: 2\n',
      );
      addBuild('1.0.0', 1);
      addBuild('1.0.0', 2);
      publish(
        const ReleaseManifest(semver: '1.0.0', build: 2, url: 'u', sha256: 's'),
      );

      expect(await run(['--notes', 'x']), 0, reason: '$err');

      expect(fake.manifest('$base/latest.json').build, 3);
      expect(fake.objects.keys.toSet(), {
        '$base/latest.json',
        for (final b in [2, 3]) ...[
          '$base/1.0.0/$b/app-release.apk',
          '$base/1.0.0/$b/release.json',
        ],
      });
      // Public and signed in before the publish; after it, the pointer just
      // written, not a re-read the CDN may serve stale.
      expect(
        fake.log.where(
          (l) => l.endsWith('/latest.json') && l.startsWith('GET'),
        ),
        hasLength(2),
      );
    });
  });

  group('staged rollout', () {
    const base = 'downloads_app/$folder';
    const latestKey = '$base/latest.json';
    const candidateKey = '$base/candidate.json';

    setUp(() {
      publish(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 2,
          url: 'u',
          sha256: 's',
          minSupportedBuild: 1,
          signingCertSha256: keyA,
        ),
      );
      pubspec('name: shop\nversion: 1.1.0+3\n');
    });

    test('apps that read only latest.json, as 0.1.x does, see nothing move '
        'until promote', () async {
      final before = fake.objects[latestKey];
      expect(await run(['--rollout', '10', '--notes', 'x']), 0, reason: '$err');
      final candidate = fake.manifest(candidateKey);
      expect(candidate.version, '1.1.0+3');
      expect(candidate.rolloutPercent, 10);
      expect(candidate.minSupportedBuild, 1);
      final release = fake.manifest('$base/1.1.0/3/release.json');
      expect(release.rolloutPercent, isNull);
      expect(fake.objects[latestKey], before);
      expect(out.toString(), contains('Published 1.1.0+3 to 10% of devices.'));
      expect(fake.broadcasts, hasLength(1));

      expect(await run(['rollout', '50']), 0, reason: '$err');
      expect(fake.manifest(candidateKey).rolloutPercent, 50);
      expect(fake.objects[latestKey], before);
      expect(fake.broadcasts, hasLength(2));
      // Only up: halt is the way back.
      expect(await run(['rollout', '30']), 1);
      expect(err.toString(), contains('A rollout only goes up'));
      expect(await run(['rollout', '50']), 0, reason: '$err');
      expect(out.toString(), contains('Already at 50%'));
      expect(fake.manifest(candidateKey).rolloutPercent, 50);
      expect(fake.objects[latestKey], before);
      expect(fake.broadcasts, hasLength(2));

      expect(await run(['promote', '--no-notify']), 0, reason: '$err');
      expect(fake.manifest(latestKey).toJson(), release.toJson());
      expect(fake.objects.containsKey(candidateKey), isFalse);
      expect(fake.broadcasts, hasLength(2));
    });

    test('rollout 100 promotes, keeping a forced update latest.json gained '
        'since', () async {
      expect(await run(['--rollout', '10', '--notes', 'x']), 0, reason: '$err');
      // Raised by hand in Supabase Studio meanwhile.
      publish(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 2,
          url: 'u',
          sha256: 's',
          minSupportedBuild: 2,
          signingCertSha256: keyA,
        ),
      );
      expect(await run(['rollout', '100']), 0, reason: '$err');
      expect(fake.broadcasts, hasLength(2));
      final latest = fake.manifest(latestKey);
      expect(latest.version, '1.1.0+3');
      expect(latest.minSupportedBuild, 2);
      expect(latest.rolloutPercent, isNull);
      expect(fake.objects.containsKey(candidateKey), isFalse);
    });

    test('--dry-run changes nothing for --rollout, rollout, promote and '
        'halt', () async {
      expect(await run(['--rollout', '10', '--notes', 'x']), 0, reason: '$err');
      final before = {
        for (final MapEntry(:key, :value) in fake.objects.entries)
          key: [...value],
      };
      for (final args in [
        ['--rollout', '20', '--dry-run', '--notes', 'x'],
        ['--dry-run', '--notes', 'x'],
        ['rollout', '50', '--dry-run'],
        ['promote', '--dry-run'],
        ['halt', '--dry-run'],
      ]) {
        expect(await run(args), 0, reason: '$args $err');
      }
      expect(fake.objects, before);
      expect(builds, hasLength(1));
      expect(
        out.toString(),
        allOf(
          contains('replaces the staged rollout of 1.1.0+3 (at 10%)'),
          contains('$folder/candidate.json (plus "rolloutPercent": 20):'),
          contains('Would then delete candidate.json.'),
          contains('would raise it to 50%'),
          contains('would point latest.json at 1.1.0+3'),
          contains('would delete candidate.json'),
        ),
      );
    });

    test('halt deletes candidate.json and nothing else; without one, the '
        'commands say so', () async {
      for (final command in ['halt', 'promote']) {
        expect(await run([command]), 1);
        expect(err.toString(), contains('No staged rollout'));
      }
      expect(await run(['--rollout', '10', '--notes', 'x']), 0, reason: '$err');
      final before = fake.objects[latestKey];
      expect(await run(['halt']), 0, reason: '$err');
      expect(out.toString(), contains('Halted.'));
      expect(fake.objects.containsKey(candidateKey), isFalse);
      expect(fake.objects[latestKey], before);
      expect(fake.objects.containsKey('$base/1.1.0/3/release.json'), isTrue);
      expect(await run(['rollout', '50']), 1);

      // Broken by a hand edit: deleted all the same.
      fake.objects[candidateKey] = utf8.encode('{"build": ');
      expect(await run(['halt']), 0, reason: '$err');
      expect(fake.objects.containsKey(candidateKey), isFalse);
      // Only the publish told the apps: a halt has nothing to offer.
      expect(fake.broadcasts, hasLength(1));
    });

    test('rollout and promote write nothing when a pointer moved while they '
        'ran', () async {
      expect(await run(['--rollout', '10', '--notes', 'x']), 0, reason: '$err');
      ReleaseManifest at(int percent) {
        final json = fake.manifest(candidateKey).toJson();
        return ReleaseManifest.fromJson({...json, 'rolloutPercent': percent});
      }

      // Another `rollout 60` lands between the read and the write.
      fake.afterFirstRead[candidateKey] = () {
        fake.objects[candidateKey] = utf8.encode(at(60).encode());
      };
      expect(await run(['rollout', '50']), 1);
      expect(err.toString(), contains('changed while this ran'));
      expect(fake.manifest(candidateKey).rolloutPercent, 60);

      // CI publishes a forced 4 while a laptop promotes 3.
      final forced = ReleaseManifest.fromJson({
        ...fake.manifest('$base/1.1.0/3/release.json').toJson(),
        'build': 4,
        'minSupportedBuild': 4,
      });
      fake.afterFirstRead[latestKey] = () {
        fake.objects[latestKey] = utf8.encode(forced.encode());
      };
      expect(await run(['promote']), 1);
      expect(fake.manifest(latestKey).toJson(), forced.toJson());
      expect(fake.objects.containsKey(candidateKey), isTrue);
    });

    test('a new publish replaces a live rollout, or ends it, and says '
        'so', () async {
      expect(await run(['--rollout', '10', '--notes', 'x']), 0, reason: '$err');
      expect(await run(['--rollout', '20', '--notes', 'x']), 0, reason: '$err');
      expect(
        out.toString(),
        contains('replaces the staged rollout of 1.1.0+3 (at 10%)'),
      );
      expect(fake.manifest(candidateKey).version, '1.1.0+4');
      expect(fake.manifest(candidateKey).rolloutPercent, 20);

      expect(await run(['--notes', 'x']), 0, reason: '$err');
      expect(out.toString(), contains('ends the staged rollout of 1.1.0+4'));
      expect(fake.manifest(latestKey).version, '1.1.0+5');
      expect(fake.objects.containsKey(candidateKey), isFalse);
    });

    test('refuses a rollout of a required update, a percentage out of range '
        'and a candidate not above latest.json', () async {
      for (final args in [
        ['--rollout', '10', '--mandatory'],
        ['--rollout', '10', '--min-build', '2'],
      ]) {
        expect(await run([...args, '--notes', 'x']), 64);
        expect(err.toString(), contains('has to reach every device'));
      }
      for (final args in [
        ['--rollout', '100', '--notes', 'x'],
        ['--rollout', '0', '--notes', 'x'],
        ['rollout', '101'],
        ['rollout', '0'],
      ]) {
        expect(await run(args), 1, reason: '$args');
      }
      // --no-build cannot raise the build, so 2 stays 2: refused.
      pubspec('name: shop\nversion: 1.1.0+2\n');
      File('${app.path}/$defaultApkPath')
        ..createSync(recursive: true)
        ..writeAsBytesSync([1]);
      expect(await run(['--rollout', '10', '--no-build', '--notes', 'x']), 1);
      expect(builds, isEmpty);
      expect(fake.objects.containsKey(candidateKey), isFalse);

      // A candidate a later publish passed (one it could not delete).
      fake.objects[candidateKey] = utf8.encode(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 2,
          url: 'u',
          sha256: 's',
          rolloutPercent: 10,
        ).encode(),
      );
      final before = fake.objects[latestKey];
      for (final command in [
        ['rollout', '50'],
        ['promote'],
      ]) {
        expect(await run(command), 1);
        expect(err.toString(), contains('is not above latest.json'));
      }
      expect(fake.objects[latestKey], before);
    });
  });

  group('rollback', () {
    const base = 'downloads_app/$folder';
    const latestKey = '$base/latest.json';

    // Builds 3, 4 and 5 of 1.0.0, each published to latest.json.
    Future<void> publishBuilds(
      int count, {
      List<String> extra = const [],
    }) async {
      pubspec('name: shop\nversion: 1.0.0+3\n');
      for (var i = 0; i < count; i++) {
        expect(await run(['--notes', 'x', ...extra]), 0, reason: '$err');
      }
    }

    test('points latest.json at the release.json of --to, with the short '
        'cache, lowers a forced update of the bad build to it, and tells the '
        'apps', () async {
      await publishBuilds(1);
      final good = fake.manifest('$base/1.0.0/3/release.json');
      // The bad one, published as required.
      expect(await run(['--notes', 'x', '--mandatory']), 0, reason: '$err');
      expect(fake.manifest(latestKey).minSupportedBuild, 4);

      expect(await run(['rollback', '--to', '3']), 0, reason: '$err');
      // Devices below 3 must still update, to 3 now; dropping the floor
      // would free them.
      expect(fake.manifest(latestKey).toJson(), {
        ...good.toJson(),
        'minSupportedBuild': 3,
      });
      expect(fake.cacheControls[latestKey], 'max-age=60');
      expect(
        out.toString(),
        allOf(
          contains('latest.json: 1.0.0+4; back to 1.0.0+3.'),
          contains(
            'minSupportedBuild 4 of latest.json is above 3, so it '
            'becomes 3.',
          ),
          contains('Rolled back to 1.0.0+3.'),
        ),
      );
      expect(fake.broadcasts, hasLength(3));
      // The bad build stays in the bucket, and the fix goes above it.
      expect(fake.objects.containsKey('$base/1.0.0/4/app-release.apk'), isTrue);
      expect(await run(['--notes', 'x']), 0, reason: '$err');
      expect(fake.manifest(latestKey).build, 5);
    });

    test('without --to, lists the builds below with their day and moves '
        'nothing; a forced update at or below the target stays', () async {
      await publishBuilds(1);
      await publishBuilds(1, extra: ['--mandatory']);
      await publishBuilds(2);
      // A publish of 5 that stopped before writing release.json.
      fake.objects.remove('$base/1.0.0/5/release.json');
      final day = fake.manifest(latestKey).toJson()['publishedAt'];
      final before = fake.objects[latestKey];

      expect(await run(['rollback']), 1);
      expect(fake.objects[latestKey], before);
      expect(
        err.toString(),
        allOf(
          contains('rollback needs --to <build>'),
          contains(
            '(1.0.0+6), newest first:\n'
            '  1.0.0+5  (no release.json)\n'
            '  1.0.0+4  $day\n'
            '  1.0.0+3  $day\n',
          ),
        ),
      );
      expect(await run(['rollback', '--to', '5']), 1);
      expect(err.toString(), contains('No build 5 below latest.json'));

      expect(
        await run(['rollback', '--to', '4', '--no-notify']),
        0,
        reason: '$err',
      );
      final latest = fake.manifest(latestKey);
      expect(latest.version, '1.0.0+4');
      expect(latest.minSupportedBuild, 4);
      expect(fake.broadcasts, hasLength(4));

      fake.objects.removeWhere((key, _) => key.startsWith('$base/1.0.0/3/'));
      expect(await run(['rollback']), 1);
      expect(err.toString(), contains('No build is below latest.json'));
    });

    test('keeps the signing key and package of latest.json when the target '
        'has none', () async {
      await publishBuilds(2);
      // Published without apksigner and aapt2, or by 0.1.x.
      const releaseKey = '$base/1.0.0/3/release.json';
      final bare = fake.manifest(releaseKey).toJson()
        ..remove('signingCertSha256')
        ..remove('packageName');
      fake.objects[releaseKey] = utf8.encode(
        ReleaseManifest.fromJson(bare).encode(),
      );

      expect(await run(['rollback', '--to', '3']), 0, reason: '$err');
      final latest = fake.manifest(latestKey);
      expect(latest.signingCertSha256, keyA);
      expect(latest.packageName, folder);
      // So the next publish still refuses another key.
      expect(await run(['--notes', 'x'], cert: keyB), 1);
      expect(err.toString(), contains('DIFFERENT key'));
    });

    test('--to goes to that build, and only below latest.json', () async {
      await publishBuilds(3);
      for (final to in ['5', '9']) {
        expect(await run(['rollback', '--to', to]), 1);
        expect(
          err.toString(),
          contains('No build $to below latest.json (1.0.0+5)'),
        );
      }
      expect(await run(['rollback', '--to', 'x']), 1);
      expect(err.toString(), contains('--to needs a positive integer'));
      expect(fake.manifest(latestKey).build, 5);

      expect(await run(['rollback', '--to', '3']), 0, reason: '$err');
      expect(fake.manifest(latestKey).version, '1.0.0+3');
    });

    test('--dry-run changes nothing, and nothing moves when the APK is gone, '
        'the key differs or latest.json moved meanwhile', () async {
      await publishBuilds(2);
      Map<String, List<int>> snapshot() => {
        for (final MapEntry(:key, :value) in fake.objects.entries)
          key: [...value],
      };
      final before = snapshot();
      expect(
        await run(['rollback', '--to', '3', '--dry-run']),
        0,
        reason: '$err',
      );
      expect(fake.objects, before);
      expect(
        out.toString(),
        allOf(
          contains('--dry-run: would point latest.json at 1.0.0+3.'),
          contains('Would broadcast'),
        ),
      );

      // Pruned by hand.
      const apk = '$base/1.0.0/3/app-release.apk';
      final bytes = fake.objects.remove(apk)!;
      expect(await run(['rollback', '--to', '3']), 1);
      expect(err.toString(), contains('NOT reachable'));
      fake.objects[apk] = bytes;

      const releaseKey = '$base/1.0.0/3/release.json';
      final release = fake.objects[releaseKey]!;
      fake.objects[releaseKey] = utf8.encode(
        ReleaseManifest.fromJson({
          ...fake.manifest(releaseKey).toJson(),
          'signingCertSha256': keyB,
        }).encode(),
      );
      expect(await run(['rollback', '--to', '3']), 1);
      expect(err.toString(), contains('DIFFERENT key'));
      fake.objects[releaseKey] = release;

      // CI publishes 5 while a laptop rolls back.
      fake.afterFirstRead[latestKey] = () {
        fake.objects[latestKey] = utf8.encode(
          ReleaseManifest.fromJson({
            ...fake.manifest(latestKey).toJson(),
            'build': 5,
          }).encode(),
        );
      };
      expect(await run(['rollback', '--to', '3']), 1);
      expect(err.toString(), contains('changed while this ran'));
      expect(fake.manifest(latestKey).build, 5);
      expect(fake.broadcasts, hasLength(2));

      fake.objects.remove(latestKey);
      expect(await run(['rollback', '--to', '3']), 1);
      expect(err.toString(), contains('Nothing to roll back'));
    });

    test('--to without rollback publishes nothing', () async {
      pubspec();
      expect(await run(['--to', '3', '--notes', 'x']), 64);
      expect(err.toString(), contains('--to only goes with rollback.'));
      expect(await run(['halt', '--to', '3']), 64);
      expect(builds, isEmpty);
    });
  });

  group('channels', () {
    const base = 'downloads_app/$folder';
    const latestKey = '$base/latest.json';
    const betaKey = '$base/channels/beta/latest.json';

    setUp(() {
      publish(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 2,
          url: 'u',
          sha256: 's',
          minSupportedBuild: 1,
          signingCertSha256: keyA,
        ),
      );
      pubspec('name: shop\nversion: 1.1.0+3\n');
    });

    test('--channel publishes the build as usual and moves only the '
        "channel's pointer; production's next build goes above it", () async {
      final before = fake.objects[latestKey];
      final rollout = utf8.encode('{"a staged rollout": 1}');
      fake.objects['$base/candidate.json'] = rollout;
      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      final beta = fake.manifest(betaKey);
      expect(beta.version, '1.1.0+3');
      expect(
        beta.url,
        '${fake.url}/storage/v1/object/public/$base/1.1.0/3/app-release.apk',
      );
      // Production's floor is not copied in: the app adds it. release.json
      // has production's, which a publish without latest.json goes by.
      expect(beta.minSupportedBuild, isNull);
      expect(fake.manifest('$base/1.1.0/3/release.json').toJson(), {
        ...beta.toJson(),
        'minSupportedBuild': 1,
      });
      expect(fake.objects[latestKey], before);
      expect(fake.objects['$base/candidate.json'], rollout);
      expect(out.toString(), contains('Published 1.1.0+3 to channel beta.'));
      expect(out.toString(), isNot(contains('staged rollout')));

      fake.objects.remove('$base/candidate.json');
      expect(await run(['--notes', 'x']), 0, reason: '$err');
      expect(fake.manifest(latestKey).version, '1.1.0+4');
      expect(fake.manifest(betaKey).version, '1.1.0+3');
    });

    test('--mandatory on a channel is for its testers, and stays on its '
        'next release', () async {
      expect(
        await run(['--channel', 'beta', '--mandatory', '--notes', 'x']),
        0,
        reason: '$err',
      );
      expect(fake.manifest(betaKey).minSupportedBuild, 3);
      expect(fake.manifest(latestKey).minSupportedBuild, 1);
      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      expect(fake.manifest(betaKey).version, '1.1.0+4');
      expect(fake.manifest(betaKey).minSupportedBuild, 3);
    });

    test('promote --from points latest.json at the channel release, the same '
        'APK, uploading nothing else', () async {
      expect(
        await run(['--channel', 'beta', '--mandatory', '--notes', 'x']),
        0,
        reason: '$err',
      );
      final beta = fake.manifest(betaKey);
      fake.log.clear();
      expect(await run(['promote', '--from', 'beta']), 0, reason: '$err');
      final latest = fake.manifest(latestKey);
      expect(latest.version, '1.1.0+3');
      expect(latest.sha256, beta.sha256);
      expect(latest.url, beta.url);
      expect(latest.signingCertSha256, keyA);
      // Production keeps its own forced update.
      expect(latest.minSupportedBuild, 1);
      expect(
        fake.log.where((l) => l.startsWith('POST /storage/v1/object/down')),
        ['POST /storage/v1/object/$latestKey'],
      );
      // latest.json moved: the apps that listen check now.
      expect(fake.log.last, 'POST /realtime/v1/api/broadcast');
      expect(builds, hasLength(1));
      expect(out.toString(), contains('Promoted 1.1.0+3 from channel beta'));

      // Production has it now: nothing to promote.
      expect(await run(['promote', '--from', 'beta']), 1);
      expect(err.toString(), contains('is not above latest.json (1.1.0+3)'));
    });

    test('--dry-run changes nothing for --channel and promote --from', () async {
      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      final before = {
        for (final MapEntry(:key, :value) in fake.objects.entries)
          key: [...value],
      };
      for (final args in [
        ['--channel', 'beta', '--dry-run', '--notes', 'x'],
        ['promote', '--from', 'beta', '--dry-run'],
      ]) {
        expect(await run(args), 0, reason: '$args $err');
      }
      expect(fake.objects, before);
      expect(builds, hasLength(1));
      expect(
        out.toString(),
        allOf(
          contains(
            "$folder/channels/beta/latest.json (release.json with production's "
            'minSupportedBuild, 1):',
          ),
          contains('would point latest.json at 1.1.0+3'),
        ),
      );
    });

    test('promote --from refuses a channel without a release, and writes '
        'nothing when a pointer moved while it ran', () async {
      expect(await run(['promote', '--from', 'beta']), 1);
      expect(err.toString(), contains('Nothing to promote'));

      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      final before = fake.objects[latestKey];
      // Another publish to the channel lands between the read and the write.
      fake.afterFirstRead[betaKey] = () {
        fake.objects[betaKey] = utf8.encode(
          ReleaseManifest.fromJson({
            ...fake.manifest(betaKey).toJson(),
            'build': 4,
          }).encode(),
        );
      };
      expect(await run(['promote', '--from', 'beta']), 1);
      expect(err.toString(), contains('changed while this ran'));
      expect(fake.objects[latestKey], before);

      // Or a publish to production.
      final edited = utf8.encode(
        ReleaseManifest.fromJson({
          ...fake.manifest(latestKey).toJson(),
          'notes': 'edited',
        }).encode(),
      );
      fake.afterFirstRead[latestKey] = () => fake.objects[latestKey] = edited;
      expect(await run(['promote', '--from', 'beta']), 1);
      expect(fake.objects[latestKey], edited);
    });

    test("without latest.json, production goes by production's floor, never "
        "a channel's", () async {
      // A: the only publish so far is a required one to the channel.
      fake.objects.remove(latestKey);
      expect(
        await run(['--channel', 'beta', '--mandatory', '--notes', 'x']),
        0,
        reason: '$err',
      );
      expect(fake.manifest(betaKey).minSupportedBuild, 3);
      expect(await run(['--notes', 'x']), 0, reason: '$err');
      expect(fake.manifest(latestKey).version, '1.1.0+4');
      expect(fake.manifest(latestKey).minSupportedBuild, isNull);
    });

    test("without latest.json, production's forced update survives a "
        'channel build above it', () async {
      // B: production requires 2 (min 1 in setUp, raised here), beta is 3.
      publish(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 2,
          url: 'u',
          sha256: 's',
          minSupportedBuild: 2,
          signingCertSha256: keyA,
        ),
      );
      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      fake.objects.remove(latestKey); // Deleted by hand.
      expect(await run(['--notes', 'x']), 0, reason: '$err');
      expect(fake.manifest(latestKey).version, '1.1.0+4');
      expect(fake.manifest(latestKey).minSupportedBuild, 2);
    });

    test('promote --from refuses a release signed with another key', () async {
      expect(
        await run([
          '--channel',
          'beta',
          '--allow-new-signing-key',
          '--notes',
          'x',
        ], cert: keyB),
        0,
        reason: '$err',
      );
      final before = fake.objects[latestKey];
      expect(await run(['promote', '--from', 'beta']), 1);
      expect(
        err.toString(),
        contains('signed with a DIFFERENT key from the installed apps'),
      );
      expect(fake.objects[latestKey], before);
    });

    test('promote --from deletes a staged rollout it passes', () async {
      expect(await run(['--rollout', '10', '--notes', 'x']), 0, reason: '$err');
      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      expect(await run(['promote', '--from', 'beta']), 0, reason: '$err');
      expect(fake.manifest(latestKey).version, '1.1.0+4');
      expect(fake.objects.containsKey('$base/candidate.json'), isFalse);
      expect(out.toString(), contains('Deleted candidate.json (1.1.0+3).'));
    });

    test('refuses a bad channel name, --rollout with --channel and --from '
        'without promote', () async {
      for (final name in ['Beta', 'beta/x', '-beta', '', 'a' * 33]) {
        expect(await run(['--channel', name, '--notes', 'x']), 1, reason: name);
        expect(await run(['promote', '--from', name]), 1, reason: name);
      }
      expect(err.toString(), contains('may only have lowercase letters'));
      expect(
        await run(['--channel', 'beta', '--rollout', '10', '--notes', 'x']),
        64,
      );
      expect(err.toString(), contains('a channel has no staged rollout'));
      expect(await run(['--from', 'beta', '--notes', 'x']), 64);
      expect(await run(['halt', '--from', 'beta']), 64);
      expect(await run(['rollout', '50', '--channel', 'beta']), 64);
      expect(builds, isEmpty);
      expect(fake.objects.keys, [latestKey]);
    });
  });

  group('private channels', () {
    const base = 'downloads_app/$folder';
    const latestKey = '$base/latest.json';
    const private = 'downloads_app_private';
    const betaKey = '$private/beta/$folder/latest.json';

    setUp(() {
      publish(
        const ReleaseManifest(
          semver: '1.0.0',
          build: 2,
          url: 'u',
          sha256: 's',
          minSupportedBuild: 1,
          signingCertSha256: keyA,
        ),
      );
      pubspec(
        'name: shop\nversion: 1.1.0+3\n'
        'supabase_app_distribution:\n  private_channels: true\n',
      );
    });

    test('--channel publishes the APK and the pointer to the private bucket, '
        'under the channel; all of them share one sequence', () async {
      final before = fake.objects[latestKey];
      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      final beta = fake.manifest(betaKey);
      expect(beta.version, '1.1.0+3');
      expect(
        beta.url,
        '${fake.url}/storage/v1/object/authenticated/'
        '$private/beta/$folder/1.1.0/3/app-release.apk',
      );
      expect(
        fake.manifest('$private/beta/$folder/1.1.0/3/release.json').toJson(),
        {...beta.toJson(), 'minSupportedBuild': 1},
      );
      expect(fake.objects[latestKey], before);
      expect(fake.objects.keys.where((k) => k.startsWith(base)), [latestKey]);

      // Production goes above the private build, and another private channel
      // above both.
      expect(await run(['--notes', 'x']), 0, reason: '$err');
      expect(fake.manifest(latestKey).version, '1.1.0+4');
      expect(
        await run(['--channel', 'alpha', '--notes', 'x']),
        0,
        reason: '$err',
      );
      expect(
        fake.manifest('$private/alpha/$folder/latest.json').version,
        '1.1.0+5',
      );
    });

    test('promote --from copies the APK to the public bucket on the server '
        'and points latest.json at it, the same bytes', () async {
      expect(
        await run(['--channel', 'beta', '--mandatory', '--notes', 'x']),
        0,
        reason: '$err',
      );
      final beta = fake.manifest(betaKey);
      final apk = fake.objects['$private/beta/$folder/1.1.0/3/app-release.apk'];
      final before = {
        for (final MapEntry(:key, :value) in fake.objects.entries)
          key: [...value],
      };
      expect(
        await run(['promote', '--from', 'beta', '--dry-run']),
        0,
        reason: '$err',
      );
      expect(fake.objects, before);
      expect(
        out.toString(),
        contains('would copy 1 APK(s) to downloads_app and point latest.json'),
      );

      fake.log.clear();
      expect(await run(['promote', '--from', 'beta']), 0, reason: '$err');
      final latest = fake.manifest(latestKey);
      expect(latest.version, '1.1.0+3');
      expect(latest.sha256, beta.sha256);
      expect(
        latest.url,
        '${fake.url}/storage/v1/object/public/$base/1.1.0/3/app-release.apk',
      );
      expect(latest.minSupportedBuild, 1);
      expect(fake.objects['$base/1.1.0/3/app-release.apk'], apk);
      expect(
        fake.manifest('$base/1.1.0/3/release.json').toJson(),
        latest.toJson(),
      );
      expect(fake.log.where((l) => l.startsWith('POST /storage/v1/object/')), [
        'POST /storage/v1/object/copy',
        'POST /storage/v1/object/$base/1.1.0/3/release.json',
        'POST /storage/v1/object/$latestKey',
      ]);

      // A promote that stopped after release.json runs again to the end,
      // copying nothing.
      fake.objects[latestKey] = before[latestKey]!;
      fake.log.clear();
      expect(await run(['promote', '--from', 'beta']), 0, reason: '$err');
      expect(fake.manifest(latestKey).toJson(), latest.toJson());
      expect(fake.log, isNot(contains('POST /storage/v1/object/copy')));
    });

    test('promote --from never promotes onto another APK of the same '
        'build', () async {
      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      final before = fake.objects[latestKey];
      const releaseKey = '$base/1.1.0/3/release.json';
      fake.objects[releaseKey] = utf8.encode(
        ReleaseManifest.fromJson({
          ...fake.manifest(betaKey).toJson(),
          'sha256': 'f' * 64,
        }).encode(),
      );
      expect(await run(['promote', '--from', 'beta']), 1);
      expect(err.toString(), contains('already exists, for another APK'));
      expect(fake.objects[latestKey], before);

      // An APK there without its release.json: refused, and said how to fix.
      fake.objects.remove(releaseKey);
      fake.objects['$base/1.1.0/3/app-release.apk'] = [1, 2, 3];
      expect(await run(['promote', '--from', 'beta']), 1);
      expect(
        err.toString(),
        contains('If an earlier promote stopped after this copy, delete'),
      );
      expect(fake.objects['$base/1.1.0/3/app-release.apk'], [1, 2, 3]);
      expect(fake.objects[latestKey], before);
    });

    test('a channel-only history still pins the signing key', () async {
      fake.objects.remove(latestKey);
      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      // The channel's own next release, another private channel's, and the
      // first production release, which the beta testers get too.
      for (final args in [
        ['--channel', 'beta'],
        ['--channel', 'alpha'],
        <String>[],
      ]) {
        err.clear();
        expect(
          await run([...args, '--notes', 'x'], cert: keyB),
          1,
          reason: '$args',
        );
        expect(
          err.toString(),
          contains('signed with a DIFFERENT key from the installed apps'),
        );
      }
      expect(fake.manifest(betaKey).version, '1.1.0+3');
      expect(fake.objects.keys.where((k) => k.startsWith(base)), isEmpty);
    });

    test('promote --from copies nothing outside the build folder', () async {
      expect(
        await run(['--channel', 'beta', '--notes', 'x']),
        0,
        reason: '$err',
      );
      final beta = fake.manifest(betaKey);
      fake.objects[betaKey] = utf8.encode(
        ReleaseManifest.fromJson({
          ...beta.toJson(),
          'url': beta.url.replaceFirst('/1.1.0/3/', '/other/'),
        }).encode(),
      );
      expect(await run(['promote', '--from', 'beta']), 1);
      expect(err.toString(), contains('is not in the build folder'));
      expect(fake.objects.keys.where((k) => k.startsWith(base)), [latestKey]);
    });
  });

  test('link prints the published APK without credentials, and fails '
      'clearly before the first release', () async {
    pubspec();
    final env = {'SUPABASE_URL': fake.url};
    expect(await run(['link'], env: env), 1);
    expect(err.toString(), contains('Nothing to link: publish a release'));

    publish(
      const ReleaseManifest(
        semver: '1.2.0',
        build: 9,
        url: 'https://cdn.example.com/app-release.apk',
        sha256: keyA,
        sizeBytes: 3 * 1024 * 1024,
      ),
    );
    expect(await run(['link'], env: env), 0, reason: '$err');
    expect(out.toString(), contains('Published: 1.2.0+9\nsize     3.0 MB\n'));
    expect(
      out.toString(),
      contains('link     https://cdn.example.com/app-release.apk\n'),
    );
    // Only the public latest.json: no sign-in, no upload.
    expect(fake.log.toSet(), {
      'GET /storage/v1/object/public/downloads_app/$folder/latest.json',
    });

    // Split per ABI: arm64-v8a on top, then the others.
    const arm64 = 'https://cdn.example.com/app-arm64-v8a-release.apk';
    const arm32 = 'https://cdn.example.com/app-armeabi-v7a-release.apk';
    publish(
      const ReleaseManifest(
        semver: '1.2.0',
        build: 10,
        url: arm64,
        sha256: keyA,
        sizeBytes: 3 * 1024 * 1024,
        apks: {
          'arm64-v8a': (url: arm64, sha256: keyA, sizeBytes: 3 * 1024 * 1024),
          'armeabi-v7a': (url: arm32, sha256: keyA, sizeBytes: 2 * 1024 * 1024),
        },
      ),
    );
    expect(await run(['link'], env: env), 0, reason: '$err');
    expect(
      out.toString(),
      contains(
        'link     $arm64\n'
        '         armeabi-v7a: $arm32 (2.0 MB)\n'
        'The link is to this build',
      ),
    );
  });

  group('status', () {
    Map<String, Object?> row(
      int build,
      String semver,
      int devices, {
      bool recent = true,
      String? failure,
      String folder = folder,
    }) => {
      'folder': folder,
      'build': build,
      'semver': semver,
      'seen_in_7_days': recent,
      'last_failure': failure,
      'last_failure_build': failure == null ? null : 3,
      'devices': devices,
    };

    setUp(() => pubspec());

    test('shows the devices per build, those not seen for a week, the failed '
        'updates and the staged rollout', () async {
      publish(
        const ReleaseManifest(semver: '1.0.0', build: 2, url: 'u', sha256: 's'),
      );
      fake.objects['downloads_app/$folder/candidate.json'] = utf8.encode(
        const ReleaseManifest(
          semver: '1.1.0',
          build: 3,
          url: 'u',
          sha256: 's',
          rolloutPercent: 25,
        ).encode(),
      );
      fake.fleet = [
        row(3, '1.1.0', 1),
        row(2, '1.0.0', 2, failure: 'signatureMismatch'),
        row(2, '1.0.0', 1, failure: 'network'),
        row(1, '0.9.0', 1, recent: false),
        row(9, '9.0.0', 5, folder: 'com.example.other'),
      ];
      expect(await run(['status']), 0, reason: '$err');
      expect(
        out.toString(),
        contains(
          'Released: 1.0.0+2\n'
          'Staged rollout: 1.1.0+3 at 25% of devices.\n'
          'Devices of $folder seen within 7 days: 4\n'
          '   build  version       devices    share\n'
          '       3  1.1.0               1    25.0%\n'
          '       2  1.0.0               3    75.0%\n'
          'Not seen for 7 days or more: 1\n'
          '       1  0.9.0               1\n'
          'Failed updates, by kind (the last one of each device):\n'
          '  signatureMismatch  to build 3: 2\n'
          '  network            to build 3: 1\n',
        ),
      );
      // One request, whatever the size of the fleet.
      expect(fake.log.where((l) => l.contains('app_distribution')), [
        'POST /rest/v1/rpc/app_distribution_is_publisher',
        'GET /rest/v1/app_distribution_fleet',
      ]);
    });

    test('says when no app checks in, and when the SQL has no fleet view '
        'yet', () async {
      fake.fleet = [row(2, '1.0.0', 1, folder: 'com.example.other')];
      expect(await run(['status']), 0, reason: '$err');
      expect(
        out.toString(),
        contains(
          'Released: nothing yet\n'
          'No check-in from $folder in the last 30 days: apps check in only '
          'with\nSupabaseAppDistribution(client, reportCheckIns: true).\n',
        ),
      );

      fake.fleet = null;
      expect(await run(['status']), 1);
      expect(err.toString(), contains('This project has no fleet view yet'));
    });

    test('needs a publisher, and takes no other option', () async {
      fake.fleet = [row(2, '1.0.0', 1)];
      expect(await run(['status'], env: {'SUPABASE_URL': fake.url}), 1);
      expect(err.toString(), contains('No credentials to publish with.'));
      fake.publisher = false;
      expect(await run(['status']), 1);
      expect(err.toString(), contains('me@example.com is not a publisher.'));
      expect(
        fake.log.where((l) => l.contains('app_distribution_fleet')),
        isEmpty,
      );
      expect(await run(['status', '--keep', '3']), 64);
      expect(err.toString(), contains('status does not take --keep.'));
    });
  });

  group('init', () {
    late Directory package;
    setUp(() {
      package = Directory.systemTemp.createTempSync('package_');
    });
    tearDown(() => package.deleteSync(recursive: true));

    Future<int> init(List<String> args) => Publisher(
      root: app.path,
      environment: {
        'SUPABASE_URL': fake.url,
        'SUPABASE_SERVICE_ROLE_KEY': 'service-key',
      },
      out: out,
      err: err,
      packageRoot: package.path,
    ).run(['init', ...args]);

    test('copies the SQL for the bucket and creates the bucket', () async {
      pubspec('name: shop\nsupabase_app_distribution:\n  bucket: releases\n');
      File('${package.path}/supabase/app_distribution.sql')
        ..createSync(recursive: true)
        ..writeAsStringSync("select 'downloads_app';\n");

      expect(await init([]), 0, reason: '$err');
      final migrations = Directory(
        '${app.path}/supabase/migrations',
      ).listSync();
      expect(migrations, hasLength(1));
      expect(migrations.single.path, endsWith('_app_distribution.sql'));
      expect(
        File(migrations.single.path).readAsStringSync(),
        "select 'releases';\n",
      );
      expect(fake.buckets, {'releases': true});

      // A CRLF checkout of the same SQL is still the same migration.
      final written = File(migrations.single.path);
      written.writeAsStringSync(
        written.readAsStringSync().replaceAll('\n', '\r\n'),
      );
      expect(await init([]), 0, reason: '$err');
      expect(out.toString(), contains('Already in place'));
      expect(
        Directory('${app.path}/supabase/migrations').listSync(),
        hasLength(1),
      );
      expect(out.toString(), contains('Bucket releases exists and is public'));

      // Another bucket: the applied migration is never run again, so a new
      // one is written next to it.
      final first = migrations.single.path;
      File(first).renameSync(
        first.replaceFirst(RegExp(r'\d{14}_app'), '20000101000000_app'),
      );
      expect(await init(['--bucket', 'other']), 0, reason: '$err');
      final now = Directory('${app.path}/supabase/migrations').listSync()
        ..sort((a, b) => a.path.compareTo(b.path));
      expect(now, hasLength(2));
      expect(File(now.last.path).readAsStringSync(), "select 'other';\n");
      expect(out.toString(), contains('differs (another bucket'));
    });

    test(
      'refuses the secret key in .env when .env is a Flutter asset',
      () async {
        pubspec('name: shop\nflutter:\n  assets:\n    - .env\n');
        File(
          '${app.path}/.env',
        ).writeAsStringSync('SUPABASE_SERVICE_ROLE_KEY=service-key\n');
        expect(await init([]), 1);
        expect(
          err.toString(),
          contains('.env holds SUPABASE_SERVICE_ROLE_KEY'),
        );
        expect(Directory('${app.path}/supabase').existsSync(), isFalse);
      },
    );

    test('--private-channels appends the SQL of private channels', () async {
      pubspec();
      File('${package.path}/supabase/app_distribution.sql')
        ..createSync(recursive: true)
        ..writeAsStringSync("select 'downloads_app';\n");
      expect(await init(['--private-channels']), 1);
      expect(
        err.toString(),
        contains('app_distribution_private_channels.sql is missing'),
      );
      File(
        '${package.path}/supabase/app_distribution_private_channels.sql',
      ).writeAsStringSync('select 2;\n');
      expect(await init(['--private-channels']), 0, reason: '$err');
      final migration = Directory(
        '${app.path}/supabase/migrations',
      ).listSync().single;
      expect(
        File(migration.path).readAsStringSync(),
        "select 'downloads_app';\n\nselect 2;\n",
      );
      expect(out.toString(), contains('private_channels: true'));

      // The setting alone brings it too, as after an upgrade.
      pubspec(
        'name: shop\nsupabase_app_distribution:\n  private_channels: true\n',
      );
      File(migration.path).deleteSync();
      expect(await init([]), 0, reason: '$err');
      expect(
        File(
          Directory('${app.path}/supabase/migrations').listSync().single.path,
        ).readAsStringSync(),
        "select 'downloads_app';\n\nselect 2;\n",
      );
    });

    test('fails clearly when the package has no SQL', () async {
      pubspec();
      expect(await init([]), 1);
      expect(err.toString(), contains('app_distribution.sql is missing'));
    });
  });
}
