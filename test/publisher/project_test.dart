import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/src/publisher/cli.dart';
import 'package:supabase_app_distribution/src/publisher/project.dart';

void main() {
  group('parseDotEnv', () {
    test('reads KEY=value, quotes, export, comments, and = inside values', () {
      final env = parseDotEnv('''
# comment
SUPABASE_URL=https://x.supabase.co
export SUPABASE_ANON_KEY="abc.def=="
SUPABASE_PUBLISHER_EMAIL = 'me@example.com'
SUPABASE_PUBLISHER_PASSWORD="pa#ss" # the CI publisher
SUPABASE_SERVICE_ROLE_KEY=key # unused
PLACEHOLDER= # set in CI
HASHED=#abc
not a pair
=novalue
''');
      expect(env, {
        'SUPABASE_URL': 'https://x.supabase.co',
        'SUPABASE_ANON_KEY': 'abc.def==',
        'SUPABASE_PUBLISHER_EMAIL': 'me@example.com',
        'SUPABASE_PUBLISHER_PASSWORD': 'pa#ss',
        'SUPABASE_SERVICE_ROLE_KEY': 'key',
        'PLACEHOLDER': '',
        'HASHED': '#abc',
      });
    });

    test('the environment wins over .env, only when not empty', () {
      final merged = mergeSettings(
        {'SUPABASE_URL': 'file', 'OTHER': 'kept', 'SUPABASE_ANON_KEY': 'file'},
        {'SUPABASE_URL': 'env', 'SUPABASE_ANON_KEY': '', 'PATH': '/bin'},
      );
      expect(merged, {
        'SUPABASE_URL': 'env',
        'OTHER': 'kept',
        'SUPABASE_ANON_KEY': 'file',
      });
    });
  });

  group('chooseAuth', () {
    const login = {
      'SUPABASE_ANON_KEY': 'a',
      'SUPABASE_PUBLISHER_EMAIL': 'e',
      'SUPABASE_PUBLISHER_PASSWORD': 'p',
    };

    test('prefers the publisher login over the service role', () {
      expect(
        chooseAuth({...login, 'SUPABASE_SERVICE_ROLE_KEY': 's'}, ''),
        AuthMode.publisherLogin,
      );
      expect(
        chooseAuth({'SUPABASE_SERVICE_ROLE_KEY': 's'}, ''),
        AuthMode.serviceRole,
      );
    });

    test('explains what is missing without printing values', () {
      expect(
        () => chooseAuth({...login, 'SUPABASE_ANON_KEY': ''}, 'X, Y'),
        throwsA(
          isA<PublishException>().having(
            (e) => e.message,
            'message',
            allOf(contains('SUPABASE_ANON_KEY'), contains('X, Y')),
          ),
        ),
      );
      expect(
        () => chooseAuth({'SUPABASE_PUBLISHER_EMAIL': 'secret@x'}, 'KEYS'),
        throwsA(
          isA<PublishException>().having(
            (e) => e.message,
            'message',
            allOf(contains('No credentials'), isNot(contains('secret@x'))),
          ),
        ),
      );
    });
  });

  group('pubspec version', () {
    test('parses semver and build', () {
      expect(readPubspecVersion('name: a\nversion: 1.2.3+45\n'), (
        semver: '1.2.3',
        build: 45,
      ));
      expect(readPubspecVersion("version: '2.0.0-beta.1'"), (
        semver: '2.0.0-beta.1',
        build: null,
      ));
    });

    test('ignores indented version keys and rejects bad values', () {
      expect(
        () => readPubspecVersion('dependencies:\n  x:\n    version: 1.0.0\n'),
        throwsA(isA<PublishException>()),
      );
      expect(
        () => readPubspecVersion('version: 1.2\n'),
        throwsA(isA<PublishException>()),
      );
    });

    test('rewrites only the version value, keeping the rest of the file', () {
      const before =
          'name: app\r\nversion: "1.0.0+3" # bumped by CI\r\n'
          'dependencies:\r\n  x:\r\n    version: 9.9.9\r\n';
      expect(
        writePubspecVersion(before, '1.0.0+8'),
        'name: app\r\nversion: "1.0.0+8" # bumped by CI\r\n'
        'dependencies:\r\n  x:\r\n    version: 9.9.9\r\n',
      );
    });

    test('nextBuild keeps a build above the published one, else raises it', () {
      expect(nextBuild(local: 5, published: null), 5);
      expect(nextBuild(local: null, published: null), 1);
      expect(nextBuild(local: 9, published: 7), 9);
      expect(nextBuild(local: 7, published: 7), 8);
      expect(nextBuild(local: 3, published: 7), 8);
      expect(nextBuild(local: null, published: 7), 8);
    });

    test('explainStaleBuild refuses equal, lower and missing builds', () {
      expect(
        explainStaleBuild(local: 8, published: 7, publishedVersion: '1+7'),
        isNull,
      );
      expect(
        explainStaleBuild(local: 7, published: 7, publishedVersion: '1.0.0+7'),
        allOf(contains('already published (1.0.0+7)'), contains('+8')),
      );
      expect(
        explainStaleBuild(local: 2, published: 7, publishedVersion: '1.0.0+7'),
        contains('below the published one'),
      );
      expect(
        explainStaleBuild(local: null, published: null, publishedVersion: null),
        contains('no `+N`'),
      );
    });
  });

  test('carryMinSupportedBuild never lowers the published value', () {
    expect(carryMinSupportedBuild(), isNull);
    expect(carryMinSupportedBuild(requested: 4), 4);
    expect(carryMinSupportedBuild(published: 9), 9);
    expect(carryMinSupportedBuild(requested: 4, published: 9), 9);
    expect(carryMinSupportedBuild(requested: 12, published: 9), 12);
  });

  group('notesFromChangelog', () {
    const changelog = '''
# Changelog

## 1.10.0 - Unreleased

- New thing

## [1.2.0](https://github.com/o/r/compare/v1.1.0...v1.2.0) (2026-11-01)

### Features

* **sync:** faster sync of a long list that wraps
  onto a second line ([abc1234](https://github.com/o/r/commit/abc1234))
* plain item

### Bug Fixes

* fixed a crash

## 1.1.0

- older
''';

    test('takes the section items, joins wrapped lines, drops commit links', () {
      expect(
        notesFromChangelog(changelog, '1.2.0'),
        '- **sync:** faster sync of a long list that wraps onto a second line\n'
        '- plain item\n'
        '- fixed a crash',
      );
    });

    test('skips the heading suffix and matches the exact version', () {
      expect(notesFromChangelog(changelog, '1.10.0'), '- New thing');
      expect(notesFromChangelog(changelog, '1.1.0'), '- older');
      expect(notesFromChangelog(changelog, '1.1'), isNull);
      expect(notesFromChangelog(changelog, '0.9.0'), isNull);
      expect(
        notesFromChangelog('## 2.0.0\n\nSome prose only.\n', '2.0.0'),
        null,
      );
    });
  });

  group('applicationIdFrom', () {
    test('reads Kotlin and Groovy declarations', () {
      expect(
        applicationIdFrom('defaultConfig {\n  applicationId = "com.a.b"\n}'),
        'com.a.b',
      );
      expect(applicationIdFrom("applicationId 'com.a.c'"), 'com.a.c');
      expect(
        applicationIdFrom(
          '// applicationId "com.old"\napplicationId "com.a.d"\n'
          'productFlavors { prod { dimension "env" } }',
        ),
        'com.a.d',
      );
    });

    test('refuses to guess with flavors, variables or nothing', () {
      expect(
        applicationIdFrom(
          'applicationId = "com.a"\nproductFlavors {\n'
          '  create("dev") { applicationIdSuffix = ".dev" }\n}',
        ),
        isNull,
      );
      expect(
        applicationIdFrom(
          'applicationId "com.a"\nproductFlavors { x { applicationId "com.b" } }',
        ),
        isNull,
      );
      expect(applicationIdFrom(r'applicationId = "${base}.app"'), isNull);
      expect(applicationIdFrom('applicationId = appId'), isNull);
      expect(applicationIdFrom('android {}'), isNull);
    });
  });

  group('readPubspecOptions', () {
    test('reads the section and is empty without it', () {
      expect(readPubspecOptions('name: a\n'), isEmpty);
      expect(
        readPubspecOptions('''
name: a
supabase_app_distribution:
  bucket: releases
  build_command: make apk
  apk_path: out/app.apk
  split_per_abi: true
  private_channels: false
'''),
        {
          'bucket': 'releases',
          'build_command': 'make apk',
          'apk_path': 'out/app.apk',
          'split_per_abi': 'true',
          'private_channels': 'false',
        },
      );
      expect(
        readPubspecOptions('supabase_app_distribution:\n  prune_keep: 3\n'),
        {'prune_keep': '3'},
      );
    });

    test('refuses unknown keys and non-text values', () {
      expect(
        () => readPubspecOptions('supabase_app_distribution:\n  buckt: x\n'),
        throwsA(
          isA<PublishException>().having(
            (e) => e.message,
            'message',
            contains('Unknown key `buckt`'),
          ),
        ),
      );
      expect(
        () => readPubspecOptions('supabase_app_distribution:\n  folder: 12\n'),
        throwsA(isA<PublishException>()),
      );
      expect(
        () => readPubspecOptions('supabase_app_distribution: [a]\n'),
        throwsA(isA<PublishException>()),
      );
      for (final key in ['split_per_abi', 'private_channels']) {
        expect(
          () =>
              readPubspecOptions('supabase_app_distribution:\n  $key: "yes"\n'),
          throwsA(isA<PublishException>()),
        );
      }
    });
  });

  test('sqlForBucket renames the bucket of the shipped SQL', () {
    final sql = File('supabase/app_distribution.sql').readAsStringSync();
    final renamed = sqlForBucket(sql, 'releases', 'downloads_app');
    expect(renamed, contains("'releases'::text"));
    expect(renamed, isNot(contains('downloads_app')));
    // Derived from the public one, so renaming that one renames both.
    expect(
      File('supabase/app_distribution_private_channels.sql').readAsStringSync(),
      allOf(
        isNot(contains('downloads_app')),
        contains("public.app_distribution_bucket() || '_private'"),
      ),
    );
  });

  test('sqlForBucket replaces the bucket literal', () {
    const sql = "select 'downloads_app'; -- downloads_app";
    expect(sqlForBucket(sql, 'downloads_app', 'downloads_app'), sql);
    expect(
      sqlForBucket(sql, 'releases', 'downloads_app'),
      "select 'releases'; -- downloads_app",
    );
    expect(
      () => sqlForBucket('select 1', 'releases', 'downloads_app'),
      throwsA(isA<PublishException>()),
    );
  });

  group('parseArguments', () {
    test('reads flags, options in both forms and init', () {
      final p = parseArguments([
        '--dry-run',
        '--notes',
        '- a',
        '--min-build=4',
        '-h',
      ]);
      expect(p.command, isNull);
      expect(p.flags, {'--dry-run', '--help'});
      expect(p.options, {'--notes': '- a', '--min-build': '4'});
      expect(parseArguments(['init', '--bucket', 'b']).command, 'init');
      expect(
        parseArguments(['prune', '--keep', '2', '--yes']).command,
        'prune',
      );
      expect(parseArguments(['link', '--bucket', 'b']).command, 'link');
      final rollout = parseArguments(['rollout', '50', '--dry-run']);
      expect(rollout.command, 'rollout');
      expect(rollout.options, {'--rollout': '50'});
      expect(parseArguments(['promote', '--dry-run']).command, 'promote');
      expect(parseArguments(['halt', '--bucket', 'b']).command, 'halt');
      expect(parseArguments(['--rollout', '10']).options, {'--rollout': '10'});
    });

    test('refuses unknown options, stray arguments and misplaced flags', () {
      for (final args in [
        ['--dryrun'],
        ['publish'],
        ['--apk'],
        ['init', '--dry-run'],
        ['init', 'init'],
        ['prune', '--notes', 'x'],
        ['--keep', '2'],
        ['--yes'],
        ['link', '--notes', 'x'],
        ['link', 'init'],
        ['rollout', '50', '60'],
        ['halt', '50'],
        ['promote', '--yes'],
        ['halt', '--no-notify'],
        ['link', '--no-notify'],
        ['prune', '--rollout', '5', '--keep', '2'],
        ['--rollout', '10', '--mandatory'],
        ['--rollout', '10', '--min-build', '3'],
      ]) {
        expect(
          () => parseArguments(args),
          throwsFormatException,
          reason: '$args',
        );
      }
    });
  });
}
