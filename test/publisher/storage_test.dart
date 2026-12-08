import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/src/publisher/project.dart';
import 'package:supabase_app_distribution/src/publisher/storage.dart';

void main() {
  group('explainHttpError', () {
    test('413 says which layer answered', () {
      final message = explainHttpError(
        413,
        '<html><body>413 Request Entity Too Large</body></html>',
        50 * 1024 * 1024,
        'releases',
      );
      expect(message, contains('50.0 MB'));
      expect(message, contains('bucket `releases`'));
      expect(message, contains('HTML = nginx/proxy'));
      expect(message, contains('Request Entity Too Large'));
    });

    test('reads the real status Storage hides in a 400 body', () {
      expect(
        explainHttpError(
          400,
          '{"statusCode":"403","error":"Unauthorized",'
              '"message":"new row violates row-level security policy"}',
          1,
          'b',
        ),
        allOf(
          contains('app_distribution_publishers'),
          contains('row-level security'),
        ),
      );
      expect(
        explainHttpError(
          400,
          '{"statusCode":"404","error":"Bucket not found"}',
          1,
          'b',
        ),
        contains('bucket `b` not found'),
      );
      expect(explainHttpError(500, 'boom', 1, 'b'), contains('HTTP 500'));
    });

    test('an existing file is a duplicate only for an upload', () {
      for (final (status, body) in [
        (400, '{"statusCode":"409","error":"Duplicate"}'),
        // The TUS create, with no 409 inside.
        (400, 'Asset Already Exists'),
      ]) {
        expect(
          explainHttpError(status, body, 1, 'b', upload: true),
          contains('the file already exists'),
          reason: body,
        );
      }
      // Such as creating a bucket that exists.
      expect(
        explainHttpError(409, '{"error":"Duplicate"}', 0, 'b'),
        allOf(contains('HTTP 409 from Storage'), isNot(contains('build'))),
      );
    });
  });

  group('explainApkCheck', () {
    test('passes when the server states the expected size or none', () {
      expect(
        explainApkCheck(
          status: 206,
          contentRange: 'bytes 0-0/1234',
          contentLength: 1,
          expected: 1234,
        ),
        isNull,
      );
      expect(
        explainApkCheck(
          status: 200,
          contentRange: null,
          contentLength: 1234,
          expected: 1234,
        ),
        isNull,
      );
      expect(
        explainApkCheck(
          status: 206,
          contentRange: null,
          contentLength: 1,
          expected: 1234,
        ),
        isNull,
      );
    });

    test('refuses a missing or truncated object', () {
      expect(
        explainApkCheck(
          status: 400,
          contentRange: null,
          contentLength: -1,
          expected: 10,
        ),
        contains('NOT reachable'),
      );
      expect(
        explainApkCheck(
          status: 206,
          contentRange: 'bytes 0-0/9',
          contentLength: 1,
          expected: 10,
        ),
        contains('has 9 bytes'),
      );
    });
  });

  group('explainLoginRefusal', () {
    test('a refused API key asks for the publishable key', () {
      for (final body in [
        '{"message":"Legacy API keys are disabled"}',
        '{"message":"Invalid API key"}',
        '{"message":"No API key found in request"}',
      ]) {
        expect(
          explainLoginRefusal(401, body, 'me@example.com'),
          allOf(
            contains('SUPABASE_ANON_KEY'),
            contains('sb_publishable_'),
            isNot(contains('SUPABASE_PUBLISHER_PASSWORD')),
          ),
          reason: body,
        );
      }
    });

    test('wrong credentials still point at the e-mail and password', () {
      expect(
        explainLoginRefusal(
          400,
          '{"error_code":"invalid_credentials","msg":"Invalid login credentials"}',
          'me@example.com',
        ),
        allOf(
          contains('SUPABASE_PUBLISHER_PASSWORD'),
          isNot(contains('sb_publishable_')),
        ),
      );
    });
  });

  test('useServiceRole sends a secret key on apikey only, a legacy JWT on '
      'both headers', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seen = <({String? authorization, String? apikey})>[];
    server.listen((r) {
      seen.add((
        authorization: r.headers.value('authorization'),
        apikey: r.headers.value('apikey'),
      ));
      r.response
        ..write('{"public":true}')
        ..close();
    });
    for (final key in ['sb_secret_abc', 'eyJhbGciOi.legacy.jwt']) {
      final storage = Storage(
        'http://127.0.0.1:${server.port}',
        'b',
        StringBuffer(),
      )..useServiceRole(key);
      await storage.bucketIsPublic();
      storage.close();
    }
    expect(seen, [
      (authorization: null, apikey: 'sb_secret_abc'),
      (
        authorization: 'Bearer eyJhbGciOi.legacy.jwt',
        apikey: 'eyJhbGciOi.legacy.jwt',
      ),
    ]);
  });

  test('readPublic: a missing object is null, a missing bucket an error', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) {
      r.response
        ..statusCode = 400
        ..write(
          r.uri.path.contains('/public/b/')
              ? '{"statusCode":"404","error":"not_found","message":"Object not found"}'
              : '{"statusCode":"404","error":"Bucket not found","message":"Bucket not found"}',
        )
        ..close();
    });
    Storage storage(String bucket) =>
        Storage('http://127.0.0.1:${server.port}', bucket, StringBuffer());

    final good = storage('b');
    addTearDown(good.close);
    expect(await good.readPublic('app/latest.json'), isNull);
    final typo = storage('bb');
    addTearDown(typo.close);
    await expectLater(
      typo.readPublic('app/latest.json'),
      throwsA(
        isA<PublishException>().having(
          (e) => e.message,
          'message',
          contains('The bucket "bb" was not found through its public URL'),
        ),
      ),
    );
    await expectLater(
      typo.readPublic('app/latest.json', signedIn: true),
      throwsA(
        isA<PublishException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('The bucket "bb" was not found: it is missing'),
            isNot(contains('public')),
          ),
        ),
      ),
    );
  });

  test('a stalled server ends in a timeout error, not a hang', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((r) {
      // The first never answers; the second sends its headers and part of
      // the body, then nothing; the rest never answer.
      if (++requests == 2) {
        r.response
          ..write('[')
          ..flush();
      }
    });
    final storage = Storage(
      'http://127.0.0.1:${server.port}',
      'b',
      StringBuffer(),
      timeout: const Duration(milliseconds: 200),
    );
    addTearDown(storage.close);
    for (var i = 0; i < 2; i++) {
      await expectLater(
        storage.uploadText('app/release.json', '{}', 'application/json'),
        throwsA(
          isA<PublishException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('No answer from'),
              contains('while uploading app/release.json'),
            ),
          ),
        ),
      );
    }
    expect(requests, 2);
    // A read is tried three times.
    await expectLater(
      storage.readPublic('app/latest.json'),
      throwsA(isA<PublishException>()),
    );
    expect(requests, 5);
  });

  test('a slow answer gets more time the larger the body sent', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      await r.drain<void>();
      // Past the timeout, within the 500 ms share of an 8000-byte body.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      r.response
        ..write('{}')
        ..close();
    });
    final storage = Storage(
      'http://127.0.0.1:${server.port}',
      'b',
      StringBuffer(),
      timeout: const Duration(milliseconds: 100),
    );
    addTearDown(storage.close);
    await storage.uploadText('app/a.json', 'x' * 8000, 'application/json');
    await expectLater(
      storage.uploadText('app/b.json', 'x', 'application/json'),
      throwsA(isA<PublishException>()),
    );
  });
}
