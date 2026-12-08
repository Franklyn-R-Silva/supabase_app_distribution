import 'dart:convert';
import 'dart:math';

import 'package:yaml/yaml.dart';

/// A publish that must stop, with a message for the person running it.
class PublishException implements Exception {
  /// Creates the exception with its [message].
  const PublishException(this.message);

  /// What went wrong and what to do about it.
  final String message;

  @override
  String toString() => message;
}

/// The settings read from the environment and `.env`; the environment wins,
/// so CI can pass them without a file.
const List<String> settingKeys = [
  'SUPABASE_URL',
  'SUPABASE_ANON_KEY',
  'SUPABASE_PUBLISHER_EMAIL',
  'SUPABASE_PUBLISHER_PASSWORD',
  'SUPABASE_SERVICE_ROLE_KEY',
];

/// The keys accepted under `supabase_app_distribution:` in pubspec.yaml.
const List<String> pubspecOptionKeys = [
  'bucket',
  'folder',
  'signing_sha256',
  'build_command',
  'apk_path',
  'prune_keep',
  'split_per_abi',
  'private_channels',
];

/// Reads a `.env` file of `KEY=value` lines.
///
/// `flutter_dotenv` cannot be used here: it reads the file as a Flutter asset,
/// and there is no asset bundle under `dart run`.
Map<String, String> parseDotEnv(String text) {
  final values = <String, String>{};
  for (final raw in const LineSplitter().convert(text)) {
    var line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    if (line.startsWith('export ')) line = line.substring(7).trimLeft();
    // Split on the first '=' only: JWT keys end in '=' padding.
    final cut = line.indexOf('=');
    if (cut <= 0) continue;
    final rest = line.substring(cut + 1);
    final value = rest.trim();
    // Quotes are optional, but people writing .env by hand often add them.
    // ` # ...` after a value is a comment, as Docker Compose and
    // python-dotenv read it; so is `KEY= # set in CI`, an empty value.
    final quoted = RegExp(r'''^(["'])(.*?)\1(\s+#.*)?$''').firstMatch(value);
    values[line.substring(0, cut).trim()] =
        quoted?[2] ?? rest.replaceFirst(RegExp(r'\s+#.*'), '').trim();
  }
  return values;
}

/// [dotEnv] with the non-empty [settingKeys] of [environment] on top.
Map<String, String> mergeSettings(
  Map<String, String> dotEnv,
  Map<String, String> environment,
) => {
  ...dotEnv,
  for (final key in settingKeys)
    if ((environment[key] ?? '').isNotEmpty) key: environment[key]!,
};

/// How the publisher signs in to Storage.
enum AuthMode {
  /// A Supabase Auth user listed as publisher: RLS limits it to the bucket.
  publisherLogin,

  /// The service role key, which bypasses RLS on the whole database.
  serviceRole,
}

/// Picks the credential from [settings]; [dotEnvKeys] describes what the
/// `.env` holds (names only, never values) for the error message.
///
/// The login wins when both are set: a leaked `.env` with the service role
/// gives away the whole database, while a publisher can only write the bucket
/// and is revoked with one `delete`.
AuthMode chooseAuth(Map<String, String> settings, String dotEnvKeys) {
  bool has(String key) => (settings[key] ?? '').isNotEmpty;
  if (has('SUPABASE_PUBLISHER_EMAIL') && has('SUPABASE_PUBLISHER_PASSWORD')) {
    if (!has('SUPABASE_ANON_KEY')) {
      throw PublishException(
        'SUPABASE_ANON_KEY is missing: the publisher login needs it.\n'
        'In .env: $dotEnvKeys',
      );
    }
    return AuthMode.publisherLogin;
  }
  if (has('SUPABASE_SERVICE_ROLE_KEY')) return AuthMode.serviceRole;
  throw PublishException(
    'No credentials to publish with.\n'
    'In .env: $dotEnvKeys\n\n'
    'Add a publisher login (preferred, it respects RLS):\n'
    '  SUPABASE_ANON_KEY=sb_publishable_...\n'
    '  SUPABASE_PUBLISHER_EMAIL=...\n'
    '  SUPABASE_PUBLISHER_PASSWORD=...\n'
    'The user must be in public.app_distribution_publishers '
    '(see `dart run supabase_app_distribution init`).\n\n'
    'Or the secret key:\n'
    '  SUPABASE_SERVICE_ROLE_KEY=sb_secret_...',
  );
}

final _versionLine = RegExp(
  r'''^(version:[ \t]*)(["']?)([^\s"'#]+)\2''',
  multiLine: true,
);

/// The `version:` of pubspec.yaml split into semver and build number
/// (`1.2.0+7` gives `1.2.0` and `7`; no `+N` gives a null build).
///
/// pubspec.yaml is the single source of the version: Gradle takes
/// `versionName` and `versionCode` from it.
({String semver, int? build}) readPubspecVersion(String pubspec) {
  final line = _versionLine.firstMatch(pubspec);
  if (line == null) {
    throw const PublishException(
      'pubspec.yaml has no `version:` line. Add one, such as '
      '`version: 1.0.0+1`.',
    );
  }
  final parts = RegExp(
    r'^(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)(?:\+(\d{1,10}))?$',
  ).firstMatch(line[3]!);
  if (parts == null) {
    throw PublishException(
      'The pubspec.yaml version "${line[3]}" is not `X.Y.Z+N`.',
    );
  }
  return (semver: parts[1]!, build: int.tryParse(parts[2] ?? ''));
}

/// [pubspec] with only the value of its `version:` line replaced, keeping
/// quotes, spacing, comments and every other line as they were.
String writePubspecVersion(String pubspec, String version) => pubspec
    .replaceFirstMapped(_versionLine, (m) => '${m[1]}${m[2]}$version${m[2]}');

/// The build number to publish: the local one when it is above the published
/// one, otherwise the published one plus one.
///
/// The build is what decides an update, not the semver: the app compares it
/// with its installed `versionCode`, and Android refuses one that does not
/// grow.
int nextBuild({required int? local, required int? published}) {
  final floor = (published ?? 0) + 1;
  return local != null && local >= floor ? local : floor;
}

/// Why an APK that is already built cannot be published, or `null` when it
/// can.
String? explainStaleBuild({
  required int? local,
  required int? published,
  required String? publishedVersion,
}) {
  if (local != null && local > (published ?? 0)) return null;
  final next = nextBuild(local: local, published: published);
  return [
    if (local == null)
      'The pubspec.yaml version has no `+N` build number.'
    else if (local == published)
      'Build $local is already published ($publishedVersion).'
    else
      'Build $local is below the published one ($publishedVersion).',
    '',
    'Publishing it would reach no device: the app updates only when `build`',
    'is above its installed versionCode, and Android refuses a versionCode',
    'that does not grow. The fleet would fall behind without any error.',
    '',
    'Drop --no-build/--apk so the build number is raised to $next and the APK',
    'is built again, or set `+$next` in pubspec.yaml and rebuild.',
  ].join('\n');
}

/// The `minSupportedBuild` to publish: the highest of the [requested] one and
/// the [published] one, so a forced update survives a later optional release.
int? carryMinSupportedBuild({int? requested, int? published}) {
  final values = [?requested, ?published];
  return values.isEmpty ? null : values.reduce(max);
}

/// The release notes of [semver] in a CHANGELOG.md, or `null` when it has no
/// section with items for it.
///
/// Takes the `## [X.Y.Z]` or `## X.Y.Z` section up to the next `## `, one
/// `- item` per line.
String? notesFromChangelog(String changelog, String semver) {
  final heading = RegExp(
    '^##[ \\t]+\\[?${RegExp.escape(semver)}(?![\\w.-])',
    multiLine: true,
  ).firstMatch(changelog);
  if (heading == null) return null;
  // Skip the rest of the heading line: `## 1.0.0 - Unreleased` is no item.
  final lineEnd = changelog.indexOf('\n', heading.end);
  if (lineEnd < 0) return null;
  final rest = changelog.substring(lineEnd + 1);
  final next = RegExp(r'^##[ \t]', multiLine: true).firstMatch(rest);
  final section = next == null ? rest : rest.substring(0, next.start);

  final items = <String>[];
  for (final raw in const LineSplitter().convert(section)) {
    final line = raw.trim();
    if (line.startsWith('* ') || line.startsWith('- ')) {
      items.add(line.substring(2).trim());
    } else if (line.isNotEmpty && !line.startsWith('#') && items.isNotEmpty) {
      // A loose line after an item continues it: release-please wraps long
      // items, and dropping the rest would cut sentences in half.
      items.last = '${items.last} $line';
    }
  }
  if (items.isEmpty) return null;
  // The `([abc1234](https://…))` release-please appends is noise in the app.
  final commitLink = RegExp(r'\s*\(\[[0-9a-f]{6,}\]\([^)]*\)\)\s*$');
  return items
      .map((i) => '- ${i.replaceAll(commitLink, '').trim()}')
      .join('\n');
}

/// The Android `applicationId` declared in a `build.gradle(.kts)`, or `null`
/// when it cannot be told without guessing: missing, computed, or changed per
/// flavor (several values, or an `applicationIdSuffix`).
String? applicationIdFrom(String gradle) {
  final code = const LineSplitter()
      .convert(gradle)
      .where((l) => !l.trimLeft().startsWith('//'))
      .join('\n');
  if (code.contains('applicationIdSuffix')) return null;
  final ids = RegExp(
    r'''\bapplicationId\s*=?\s*["']([^"'$]+)["']''',
  ).allMatches(code).map((m) => m[1]!).toSet();
  return ids.length == 1 ? ids.single : null;
}

/// The `supabase_app_distribution:` section of pubspec.yaml, empty when the
/// section is absent.
Map<String, String> readPubspecOptions(String pubspec) {
  final Object? doc;
  try {
    doc = loadYaml(pubspec);
  } on YamlException catch (e) {
    throw PublishException('pubspec.yaml is not valid YAML: ${e.message}');
  }
  final section = doc is Map<Object?, Object?>
      ? doc['supabase_app_distribution']
      : null;
  if (section == null) return const {};
  if (section is! Map<Object?, Object?>) {
    throw const PublishException(
      '`supabase_app_distribution:` in pubspec.yaml must be a map of options.',
    );
  }
  final options = <String, String>{};
  for (final MapEntry(:key, :value) in section.entries) {
    if (!pubspecOptionKeys.contains(key)) {
      throw PublishException(
        'Unknown key `$key` under `supabase_app_distribution:` in '
        'pubspec.yaml. Known keys: ${pubspecOptionKeys.join(', ')}.',
      );
    }
    // A switch, not a text: kept as `true` or `false` with the other options.
    if (key == 'split_per_abi' || key == 'private_channels') {
      if (value is! bool) {
        throw PublishException(
          '`$key` under `supabase_app_distribution:` in pubspec.yaml must be '
          'true or false.',
        );
      }
      options[key as String] = '$value';
      continue;
    }
    // A count may be a YAML number; other values stay text, as 1.10 is 1.1.
    final text = key == 'prune_keep' && value is int ? '$value' : value;
    if (text is! String || text.trim().isEmpty) {
      throw PublishException(
        '`$key` under `supabase_app_distribution:` in pubspec.yaml must be a '
        'non-empty text (quote it).',
      );
    }
    options[key! as String] = text.trim();
  }
  return options;
}

/// The SQL setup with its bucket literal replaced by [bucket].
///
/// The packaged SQL names the default bucket in one replaceable literal.
String sqlForBucket(String sql, String bucket, String defaultBucket) {
  if (bucket == defaultBucket) return sql;
  if (!sql.contains("'$defaultBucket'")) {
    throw PublishException(
      "The packaged SQL has no '$defaultBucket' literal to replace with "
      "'$bucket'. Please report it.",
    );
  }
  return sql.replaceAll("'$defaultBucket'", "'$bucket'");
}

/// [text] on one line and at most 300 characters: an nginx error is a whole
/// HTML page, and dumping it would bury the message instead of explaining it.
String cut(String text) {
  final flat = text.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (flat.isEmpty) return '(empty response)';
  return flat.length <= 300 ? flat : '${flat.substring(0, 300)}…';
}
