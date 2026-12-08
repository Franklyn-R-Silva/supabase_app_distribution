import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'project.dart';

/// Chunk of the resumable upload. Supabase requires exactly 6 MB.
const int tusChunkSize = 6 * 1024 * 1024;

const _apkType = 'application/vnd.android.package-archive';

/// The Supabase REST calls the publisher makes: Auth login, Storage uploads
/// and public reads, and bucket setup.
class Storage {
  /// A client for the project at [url] (no trailing slash) and [bucket],
  /// printing progress to [out].
  Storage(
    this.url,
    this.bucket,
    this.out, {
    this.timeout = const Duration(minutes: 2),
  });

  /// The project URL, such as `https://abc.supabase.co`.
  final String url;

  /// The Storage bucket.
  final String bucket;

  /// Where progress goes.
  final StringSink out;

  /// How long one request may go without an answer: sending it up to its
  /// response headers (plus 1 ms per 16 bytes of body, so a 6 MB chunk still
  /// goes through at about 128 kbit/s), then each part of the response body.
  /// A stalled connection fails after it instead of holding the job until CI
  /// kills it. Retries of reads wait 1/60 of it, then 2/60.
  final Duration timeout;

  final _client = HttpClient()..connectionTimeout = const Duration(seconds: 30);

  // `apikey` is what the gateway requires to let a request in; Authorization
  // is who RLS sees. With the publisher login they differ.
  var _auth = <String, String>{};

  /// The public URL of an object of the bucket.
  String publicUrl(String path) =>
      '$url/storage/v1/object/public/$bucket/$path';

  /// The URL of an object of the bucket for a signed-in user: the address of
  /// an APK in the private bucket of private channels.
  String authenticatedUrl(String path) =>
      '$url/storage/v1/object/authenticated/$bucket/$path';

  /// Sends the credentials [other] has now, as for another bucket of the
  /// same project.
  void useCredentialsOf(Storage other) => _auth = other._auth;

  /// Closes the connections, cutting any a timeout left hanging.
  void close() => _client.close(force: true);

  /// Sends the service role [key] from now on: a secret key (`sb_secret_…`)
  /// on `apikey` only, since it is no JWT and Bearer refuses it; a legacy
  /// service_role JWT on both headers.
  void useServiceRole(String key) => _auth = {
    if (!key.startsWith('sb_')) 'authorization': 'Bearer $key',
    'apikey': key,
  };

  /// Trades the publisher's e-mail and password for an access token.
  ///
  /// The password is never echoed: only GoTrue's error body is shown, and it
  /// does not contain it.
  Future<void> login({
    required String anonKey,
    required String email,
    required String password,
  }) => _net('signing in', retry: true, () async {
    final response = await _open(
      'POST',
      Uri.parse('$url/auth/v1/token?grant_type=password'),
      {'apikey': anonKey, 'content-type': 'application/json'},
      utf8.encode(jsonEncode({'email': email, 'password': password})),
    );
    final body = await _read(response);
    if (response.statusCode != 200) {
      throw PublishException(
        explainLoginRefusal(response.statusCode, body, email),
      );
    }
    final token = _decode(
      body,
      (json) => (json as Map<String, Object?>)['access_token'],
    );
    if (token is! String || token.isEmpty) {
      throw const PublishException('Auth answered 200 without access_token.');
    }
    _auth = {'authorization': 'Bearer $token', 'apikey': anonKey};
  });

  /// Whether the signed-in user is a publisher, or `null` when the SQL setup
  /// that answers it is not applied.
  ///
  /// Asked right after the login, so a missing grant fails before the build
  /// instead of as a 403 in the middle of the upload.
  Future<bool?> isPublisher() =>
      _net('checking publisher rights', retry: true, () async {
        final response = await _open(
          'POST',
          Uri.parse('$url/rest/v1/rpc/app_distribution_is_publisher'),
          {..._auth, 'content-type': 'application/json'},
          utf8.encode('{}'),
        );
        final body = await _read(response);
        if (response.statusCode == 200) {
          return _decode(body, (json) => json as bool);
        }
        if (response.statusCode == 404) return null;
        throw PublishException(
          'Could not check the publisher rights (HTTP '
          '${response.statusCode}).\n${cut(body)}',
        );
      });

  /// The text of a public object, or `null` when it does not exist.
  ///
  /// Reads through the same public URL the app polls, without credentials:
  /// a bucket the devices cannot read fails here too. With [signedIn],
  /// through the authenticated endpoint instead. Either way past the CDN:
  /// what the bucket holds now, not a copy it may serve for up to 60 s after
  /// it changed.
  Future<String?> readPublic(String path, {bool signedIn = false}) =>
      _net('reading $path', retry: true, () async {
        final uri =
            Uri.parse(
              signedIn
                  ? '$url/storage/v1/object/authenticated/$bucket/$path'
                  : publicUrl(path),
            ).replace(
              // Supabase's documented Smart CDN bypass: a new query is a new
              // cache entry, fetched from the bucket.
              queryParameters: {
                'cacheNonce': '${DateTime.now().microsecondsSinceEpoch}',
              },
            );
        final response = await _open('GET', uri, {
          if (signedIn) ..._auth,
          // Objects are cached for 60 s: a proxy could answer with the
          // previous publish otherwise.
          'cache-control': 'no-cache',
        });
        final body = await _read(response);
        if (response.statusCode == 200) return body;
        // Also 404 inside, but a wrong bucket must not read as "nothing
        // published yet".
        if (body.toLowerCase().contains('bucket not found')) {
          throw PublishException(
            'The bucket "$bucket" was not found'
            '${signedIn ? '' : ' through its public URL'}: it is missing, '
            'misspelled${signedIn ? '' : '\nor not public'}. Check --bucket or '
            '`bucket:` under `supabase_app_distribution:` in\npubspec.yaml, '
            'or run `dart run supabase_app_distribution init`.',
          );
        }
        if (_status(response.statusCode, body) == 404) return null;
        throw PublishException(
          'Could not read $uri (HTTP ${response.statusCode}).\n${cut(body)}',
        );
      });

  /// Uploads the APK [file] to [path], failing if it exists.
  ///
  /// Above one chunk it goes through TUS, as dragging a file into Studio does:
  /// a single large POST is refused with 413 by nginx or the storage API.
  Future<void> uploadApk(String path, File file) async {
    final size = file.lengthSync();
    if (size > tusChunkSize) return _uploadResumable(path, file, size);
    await _upload(path, file.openRead(), size, _apkType, overwrite: false);
    out.writeln('  uploaded $path');
  }

  /// Uploads [text] to [path], failing if it exists unless [overwrite].
  Future<void> uploadText(
    String path,
    String text,
    String contentType, {
    bool overwrite = false,
  }) {
    final bytes = utf8.encode(text);
    return _upload(
      path,
      Stream.value(bytes),
      bytes.length,
      contentType,
      overwrite: overwrite,
    );
  }

  Future<void> _upload(
    String path,
    Stream<List<int>> body,
    int size,
    String contentType, {
    required bool overwrite,
  }) => _net('uploading $path', () async {
    final response = await _open(
      'POST',
      Uri.parse('$url/storage/v1/object/$bucket/$path'),
      {
        ..._auth,
        'content-type': contentType,
        // Without it an existing file is a 409: two publishes of one build
        // cannot replace each other's files.
        if (overwrite) 'x-upsert': 'true',
        // Short, because republishing during tests is routine: with the
        // default hour the CDN would serve the old file for the rest of it.
        'cache-control': 'max-age=60',
      },
      body,
      size,
    );
    final text = await _read(response);
    if (response.statusCode >= 300) {
      throw PublishException(
        explainHttpError(response.statusCode, text, size, bucket, upload: true),
      );
    }
  });

  /// TUS upload: a POST creates the upload, then one PATCH per chunk. The
  /// offset always comes from the server's answer, not a local count, which
  /// is what lets the protocol re-anchor if a chunk is half accepted.
  Future<void> _uploadResumable(String path, File file, int size) =>
      _net('uploading $path', () async {
        final endpoint = Uri.parse('$url/storage/v1/upload/resumable');
        String b64(String v) => base64.encode(utf8.encode(v));
        final created = await _open('POST', endpoint, {
          ..._auth,
          'tus-resumable': '1.0.0',
          'upload-length': '$size',
          'upload-metadata': [
            'bucketName ${b64(bucket)}',
            'objectName ${b64(path)}',
            'contentType ${b64(_apkType)}',
            'cacheControl ${b64('60')}',
          ].join(','),
        });
        final createdBody = await _read(created);
        if (created.statusCode != 201) {
          throw PublishException(
            explainHttpError(
              created.statusCode,
              createdBody,
              size,
              bucket,
              upload: true,
            ),
          );
        }
        final location = created.headers.value('location');
        if (location == null || location.isEmpty) {
          throw const PublishException(
            'Storage created the upload but sent no Location header.',
          );
        }
        // Location may be relative; resolving covers both.
        final target = endpoint.resolve(location);

        var offset = 0;
        while (offset < size) {
          final end = min(offset + tusChunkSize, size);
          final response = await _open(
            'PATCH',
            target,
            {
              ..._auth,
              'tus-resumable': '1.0.0',
              'upload-offset': '$offset',
              'content-type': 'application/offset+octet-stream',
            },
            file.openRead(offset, end),
            end - offset,
          );
          final body = await _read(response);
          if (response.statusCode != 204) {
            throw PublishException(
              explainHttpError(
                response.statusCode,
                body,
                end - offset,
                bucket,
                upload: true,
              ),
            );
          }
          final confirmed = int.tryParse(
            response.headers.value('upload-offset') ?? '',
          );
          if (confirmed == null || confirmed <= offset) {
            throw PublishException(
              'Storage accepted a chunk but answered Upload-Offset '
              '"${response.headers.value('upload-offset')}": the upload '
              'would not move forward.',
            );
          }
          offset = confirmed;
          out.writeln('  uploading $path: ${offset * 100 ~/ size}%');
        }
      });

  /// Checks that the public URL serves an object of [size] bytes.
  ///
  /// The upload order protects against uploads that fail, not against one the
  /// server accepts and does not keep: a bucket once had latest.json pointing
  /// at an empty version folder, and every device asked for a missing APK on
  /// each start. Reading back through the manifest's URL catches it before
  /// the pointer moves.
  ///
  /// `Range: bytes=0-0` because HEAD answered 400 on a self-hosted instance,
  /// and Content-Range carries the total size for free. With [signedIn],
  /// through [authenticatedUrl], as the private bucket has no public URL.
  Future<void> verifyApk(String path, int size, {bool signedIn = false}) =>
      _net('checking $path', retry: true, () async {
        final response = await _open(
          'GET',
          Uri.parse(signedIn ? authenticatedUrl(path) : publicUrl(path)),
          {
            if (signedIn) ..._auth,
            'range': 'bytes=0-0',
            'cache-control': 'no-cache',
          },
        );
        final ok = response.statusCode >= 200 && response.statusCode < 300;
        // On success, do not download the APK a server ignoring Range sends.
        final body = ok ? '' : await _read(response);
        if (ok) await response.listen(null).cancel();
        final problem = explainApkCheck(
          status: response.statusCode,
          contentRange: response.headers.value('content-range'),
          contentLength: response.headers.contentLength,
          expected: size,
        );
        if (problem != null) {
          throw PublishException('$problem\n${publicUrl(path)}\n${cut(body)}');
        }
      });

  /// The entries right under [prefix] (ending in `/`), every page of them:
  /// files with their size, folders with a `null` size.
  Future<List<({String name, int? size})>> list(String prefix) async {
    const limit = 100;
    final entries = <({String name, int? size})>[];
    for (var offset = 0; ; offset += limit) {
      final page = await _net('listing $prefix', retry: true, () async {
        final response = await _open(
          'POST',
          Uri.parse('$url/storage/v1/object/list/$bucket'),
          {..._auth, 'content-type': 'application/json'},
          utf8.encode(
            jsonEncode({
              'prefix': prefix,
              'limit': limit,
              'offset': offset,
              'sortBy': {'column': 'name', 'order': 'asc'},
            }),
          ),
        );
        final body = await _read(response);
        if (response.statusCode != 200) {
          throw PublishException(
            explainHttpError(response.statusCode, body, 0, bucket),
          );
        }
        return _decode(body, (json) {
          final rows = <({String name, int? size})>[];
          for (final entry
              in (json as List<Object?>).cast<Map<String, Object?>>()) {
            // Storage lists a folder as an entry without id.
            final metadata = entry['metadata'] as Map<String, Object?>?;
            rows.add((
              name: entry['name']! as String,
              size: entry['id'] == null
                  ? null
                  : (metadata?['size'] as num?)?.toInt() ?? 0,
            ));
          }
          return rows;
        });
      });
      entries.addAll(page);
      if (page.length < limit) return entries;
    }
  }

  /// Copies the object [from] of this bucket to [to] in the bucket
  /// [toBucket], on the server: the bytes stay the same.
  ///
  /// An object already at [to], left by an earlier copy that stopped before
  /// its end, is kept: the caller checks its size.
  Future<void> copy(String from, String toBucket, String to) =>
      _net('copying $from', () async {
        final response = await _open(
          'POST',
          Uri.parse('$url/storage/v1/object/copy'),
          {..._auth, 'content-type': 'application/json'},
          utf8.encode(
            jsonEncode({
              'bucketId': bucket,
              'sourceKey': from,
              'destinationBucket': toBucket,
              'destinationKey': to,
            }),
          ),
        );
        final body = await _read(response);
        if (response.statusCode < 300 ||
            _status(response.statusCode, body) == 409 ||
            body.toLowerCase().contains('already exists')) {
          return;
        }
        throw PublishException(
          explainHttpError(response.statusCode, body, 0, toBucket),
        );
      });

  /// Deletes [paths] in one request, and fails unless Storage deleted all of
  /// them.
  Future<void> delete(List<String> paths) =>
      _net('deleting ${paths.first}', () async {
        final response = await _open(
          'DELETE',
          Uri.parse('$url/storage/v1/object/$bucket'),
          {..._auth, 'content-type': 'application/json'},
          utf8.encode(jsonEncode({'prefixes': paths})),
        );
        final body = await _read(response);
        if (response.statusCode != 200) {
          throw PublishException(
            explainHttpError(response.statusCode, body, 0, bucket),
          );
        }
        // RLS hides what it refuses: a denied delete is a 200 with fewer rows.
        final deleted = _decode(body, (json) => (json as List<Object?>).length);
        if (deleted != paths.length) {
          throw PublishException(
            'Storage deleted $deleted of the ${paths.length} files of '
            '${paths.first.substring(0, paths.first.lastIndexOf('/'))}.\n'
            '${cut(body)}',
          );
        }
      });

  /// The fleet view of [folder]: its devices of the last 30 days, counted
  /// per build, whether they checked in within 7 days, and their last failed
  /// update; `null` when the SQL setup has no fleet view.
  ///
  /// shortcut: one request, so a project's "Max rows" (1000 by default) cuts
  /// a folder with that many combinations of build and failure; page it if
  /// one ever comes close.
  Future<
    List<
      ({
        int build,
        String? semver,
        bool recent,
        String? failure,
        int? failureBuild,
        int devices,
      })
    >?
  >
  fleet(String folder) => _net('reading the fleet view', retry: true, () async {
    final uri = Uri.parse('$url/rest/v1/app_distribution_fleet').replace(
      queryParameters: {
        'select':
            'build,semver,seen_in_7_days,last_failure,last_failure_build,'
            'devices',
        'folder': 'eq.$folder',
      },
    );
    final response = await _open('GET', uri, _auth);
    final body = await _read(response);
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) {
      throw PublishException(
        'Could not read the fleet view (HTTP ${response.statusCode}).\n'
        '${cut(body)}',
      );
    }
    return _decode(body, (json) {
      return [
        for (final row in (json as List<Object?>).cast<Map<String, Object?>>())
          (
            build: row['build']! as int,
            semver: row['semver'] as String?,
            recent: row['seen_in_7_days']! as bool,
            failure: row['last_failure'] as String?,
            failureBuild: row['last_failure_build'] as int?,
            devices: row['devices']! as int,
          ),
      ];
    });
  });

  /// Whether the bucket is public, or `null` when it does not exist.
  Future<bool?> bucketIsPublic() =>
      _net('reading bucket $bucket', retry: true, () async {
        final response = await _open(
          'GET',
          Uri.parse('$url/storage/v1/bucket/$bucket'),
          _auth,
        );
        final body = await _read(response);
        if (response.statusCode == 200) {
          return _decode(
            body,
            (json) => (json as Map<String, Object?>)['public'] == true,
          );
        }
        if (_status(response.statusCode, body) == 404) return null;
        throw PublishException(
          explainHttpError(response.statusCode, body, 0, bucket),
        );
      });

  /// Creates the bucket, public so the app downloads by plain URL, with the
  /// file types of the SQL setup (which keeps those of an existing bucket).
  Future<void> createBucket() => _net('creating bucket $bucket', () async {
    final bucketJson = {
      'id': bucket,
      'name': bucket,
      'public': true,
      'allowed_mime_types': [_apkType, 'application/json'],
    };
    final response = await _open('POST', Uri.parse('$url/storage/v1/bucket'), {
      ..._auth,
      'content-type': 'application/json',
    }, utf8.encode(jsonEncode(bucketJson)));
    final body = await _read(response);
    if (response.statusCode >= 300) {
      throw PublishException(
        explainHttpError(response.statusCode, body, 0, bucket),
      );
    }
  });

  /// Sends the Realtime Broadcast [event] on the public [topic], with an
  /// empty payload, through the REST endpoint and the credentials in use.
  ///
  /// One attempt, given 10 s, and no retry: the release is out already, and
  /// the apps find it on their next check anyway.
  Future<void> broadcast(String topic, String event) {
    Future<void> send() async {
      final response = await _open(
        'POST',
        Uri.parse('$url/realtime/v1/api/broadcast'),
        {..._auth, 'content-type': 'application/json'},
        utf8.encode(
          jsonEncode({
            'messages': [
              {'topic': topic, 'event': event, 'payload': <String, Object?>{}},
            ],
          }),
        ),
      );
      final body = await _read(response);
      // 202 Accepted, empty, is the only success.
      if (response.statusCode != 202) {
        throw PublishException(
          'Realtime answered HTTP ${response.statusCode}. ${cut(body)}',
        );
      }
    }

    return send().timeout(const Duration(seconds: 10));
  }

  Future<HttpClientResponse> _open(
    String method,
    Uri uri,
    Map<String, String> headers, [
    Object? body,
    int? length,
  ]) async {
    final request = await _client.openUrl(method, uri);
    headers.forEach(request.headers.set);
    Future<HttpClientResponse> send() async {
      if (body is List<int>) {
        request.contentLength = body.length;
        request.add(body);
      } else if (body is Stream<List<int>>) {
        // Streamed with a fixed length: an APK of 100 MB is not loaded in RAM.
        request.contentLength = length!;
        await request.addStream(body);
      } else {
        request.contentLength = 0;
      }
      return request.close();
    }

    // Per request, not per upload: a TUS upload of 100 MB is many requests.
    // The body's share keeps a slow link that does move from timing out.
    final limit = timeout + Duration(milliseconds: (length ?? 0) ~/ 16);
    return send().timeout(
      limit,
      onTimeout: () {
        request.abort();
        throw TimeoutException(null, limit);
      },
    );
  }

  Future<String> _read(HttpClientResponse response) => response
      .timeout(timeout)
      .transform(const Utf8Decoder(allowMalformed: true))
      .join();

  /// What [read] makes of the JSON [body], or an error quoting the body: a
  /// proxy or captive portal may answer 200 with an HTML page.
  T _decode<T>(String body, T Function(Object? json) read) {
    try {
      return read(jsonDecode(body));
    } on Object catch (e) {
      // FormatException: not JSON; TypeError: JSON of another shape.
      if (e is! FormatException && e is! TypeError) rethrow;
      throw PublishException(
        '$url answered with something other than the JSON of Supabase (a '
        'proxy in the way?):\n${cut(body)}',
      );
    }
  }

  /// Runs [action], turning transport failures into an explanation. With
  /// [retry], a TLS or socket failure or a [timeout] is tried three times
  /// first.
  ///
  /// Only transport failures are retried: a flaky TLS handshake used to cost
  /// a whole publish after minutes of build, while a wrong password or a 413
  /// does not change by insisting.
  Future<T> _net<T>(
    String what,
    Future<T> Function() action, {
    bool retry = false,
  }) async {
    const attempts = 3;
    for (var i = 1; ; i++) {
      try {
        return await action();
      } on Exception catch (e) {
        if (e is! IOException && e is! TimeoutException) rethrow;
        final transport =
            e is HandshakeException ||
            e is SocketException ||
            e is TimeoutException;
        if (transport && retry && i < attempts) {
          out.writeln('  $what failed ($e); attempt ${i + 1} of $attempts');
          // 2 s, then 4 s with the default timeout.
          await Future<void>.delayed(timeout ~/ 60 * i);
          continue;
        }
        throw PublishException(switch (e) {
          // Turning verification off would be the easy and wrong fix: the
          // credentials travel on this channel.
          HandshakeException() =>
            'TLS failed while $what at $url:\n$e\nA self-hosted instance '
                'with its own CA needs that CA installed in the system.',
          SocketException() ||
          HttpException() => 'Could not connect to $url while $what:\n$e',
          TimeoutException(:final duration) =>
            'No answer from $url within ${duration?.inSeconds} s while '
                '$what.\nRun again; if it keeps happening, check the network '
                'and any proxy in between.',
          _ => '$what failed: $e',
        });
      }
    }
  }
}

/// The status Storage means: it often answers HTTP 400 with the real one
/// (`"statusCode":"404"`, `"403"`) inside the JSON body.
int _status(int http, String body) {
  final inner = RegExp(r'"statusCode"\s*:\s*"?(\d{3})').firstMatch(body);
  return http == 400 && inner != null ? int.parse(inner[1]!) : http;
}

/// Explains an error status from Storage in terms of what to check; with
/// [upload], one for a file of the build being published.
String explainHttpError(
  int status,
  String body,
  int size,
  String bucket, {
  bool upload = false,
}) {
  final mb = (size / 1024 / 1024).toStringAsFixed(1);
  final real = _status(status, body);
  // Only the pointers, latest.json and candidate.json, are uploaded with
  // upsert, and the build number is above every build folder listed: a
  // build's file that exists is a race. TUS may answer "400 Asset Already
  // Exists", with no 409 inside.
  if (upload &&
      (real == 409 || body.toLowerCase().contains('already exists'))) {
    return 'HTTP $real: the file already exists, and a published build is '
        'never overwritten.\nAnother publish of the same build is running. '
        'Run again once it ends, without\n--no-build or --apk: the build '
        'number then goes above it. In CI, a `concurrency:`\ngroup runs one '
        'publish at a time.\n${cut(body)}';
  }
  return switch (real) {
    // On self-hosted the cut can come from three places; the BODY says which:
    // nginx answers HTML, the storage API answers JSON.
    413 =>
      'HTTP 413: the file ($mb MB) is above a size limit on the way.\n'
          'Check, in order: the file size limit of bucket `$bucket`, the '
          'FILE_SIZE_LIMIT of\nthe storage API, and client_max_body_size of '
          'the nginx/proxy in front of it.\n'
          'Who answered (HTML = nginx/proxy, JSON = storage API):\n${cut(body)}',
    // The login can succeed and the WRITE be refused: the policy is the
    // likelier suspect.
    401 || 403 =>
      'HTTP $status: Storage refused the request.\n'
          'With the publisher login, the user must be a publisher:\n'
          '  insert into public.app_distribution_publishers (user_id)\n'
          "  select id from auth.users where email = lower('…');\n"
          'and the policies of `dart run supabase_app_distribution init` must '
          'be applied.\n'
          'With SUPABASE_SERVICE_ROLE_KEY, check it is the secret key '
          '(sb_secret_…) of this project.\n'
          '${cut(body)}',
    404 =>
      'HTTP $status: bucket `$bucket` not found in this project.\n'
          'Create it with `dart run supabase_app_distribution init`.\n'
          '${cut(body)}',
    _ => 'HTTP $status from Storage.\n${cut(body)}',
  };
}

/// Why the APK is not served as published, or `null` when it is.
///
/// The size is compared when the server states one (Content-Range of a 206,
/// or Content-Length of a full 200); otherwise existing is enough, and the
/// SHA-256 in the manifest stays the strong check, on the device.
String? explainApkCheck({
  required int status,
  required String? contentRange,
  required int contentLength,
  required int expected,
}) {
  if (status < 200 || status >= 300) {
    return 'The APK is NOT reachable at its public URL (HTTP $status), so '
        'latest.json was NOT updated.\nDevices stay on the previous release, '
        'which is right: pointing them at a missing\nfile would fail the '
        'download on every start. Check that the upload reached the bucket, '
        'that the bucket is public, and run again.';
  }
  final slash = contentRange?.lastIndexOf('/') ?? -1;
  final total = slash < 0
      ? (status == 200 && contentLength >= 0 ? contentLength : null)
      : int.tryParse(contentRange!.substring(slash + 1).trim());
  if (total != null && total != expected) {
    return 'The APK on the server has $total bytes, but the one published has '
        '$expected: the upload did not arrive whole.\nlatest.json was NOT '
        'updated; run again.';
  }
  return null;
}

/// Explains a refused login: a refused API key is not a wrong password.
String explainLoginRefusal(int status, String body, String email) {
  // "Legacy API keys are disabled", "Invalid API key", "No API key found".
  final apiKey =
      (status == 401 || status == 403) &&
      RegExp('api key', caseSensitive: false).hasMatch(body);
  return apiKey
      ? 'Login refused for $email (HTTP $status): Supabase refused the API '
            'key, not the password.\nSet SUPABASE_ANON_KEY to the publishable '
            'key of the project (sb_publishable_…, under\nProject Settings > '
            'API Keys); a legacy anon key works only while legacy keys are '
            'enabled.\n${cut(body)}'
      : 'Login refused for $email (HTTP $status).\n'
            'Check SUPABASE_PUBLISHER_EMAIL and SUPABASE_PUBLISHER_PASSWORD.\n'
            '${cut(body)}';
}
