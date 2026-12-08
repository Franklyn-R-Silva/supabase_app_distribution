import 'package:flutter_test/flutter_test.dart';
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
}
