import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

/// Where a release lives in Supabase Storage.
///
/// ```text
/// downloads_app/<folder>/latest.json                       <- the pointer apps read
/// downloads_app/<folder>/candidate.json                    <- a staged rollout, if any
/// downloads_app/<folder>/channels/<name>/latest.json       <- a release channel
/// downloads_app/<folder>/<semver>/<build>/release.json     <- history, same content
///                                                             (a channel's: with production's floor)
/// downloads_app/<folder>/<semver>/<build>/app-release.apk
/// downloads_app/<folder>/<semver>/<build>/app-<abi>-release.apk <- --split-per-abi
///
/// downloads_app_private/<name>/<folder>/...  <- a private channel, laid out
///                                               as above, readable by its testers
/// ```
///
/// One folder per build, never overwritten: a new build of the same semver
/// replacing the APK in place would pair a cached old latest.json with the
/// new bytes, and devices would reject the download as corrupted.
///
/// `<folder>` defaults to the Android application id, which both sides know
/// without configuration: the publisher reads it from
/// `android/app/build.gradle(.kts)`, the app from its own package.
abstract final class StorageLayout {
  /// The default public bucket. A Supabase project has one, whatever its
  /// name, shared by all its apps: one folder per app.
  static const String defaultBucket = 'downloads_app';

  /// The fixed address apps poll, overwritten on every publish.
  static String latest(String folder) => '$folder/latest.json';

  /// The staged rollout: a newer release that only the share of devices in
  /// its [ReleaseManifest.rolloutPercent] gets, until it is promoted to
  /// [latest]. Apps on 0.1.x never read it.
  static String candidate(String folder) => '$folder/candidate.json';

  /// The pointer of the release channel [name], such as `beta`, which only
  /// the apps set to that channel read, besides [latest]. Its builds live
  /// next to the others, so `promote --from <name>` moves [latest] to the
  /// same APK.
  static String channel(String folder, String name) =>
      '$folder/channels/$name/latest.json';

  /// The private bucket next to [bucket], for private channels.
  static String privateBucket(String bucket) => '${bucket}_private';

  /// Where the private channel [name] keeps [folder]'s releases in
  /// [privateBucket], laid out as in the public bucket (its [latest], its
  /// builds). The channel comes first: that folder is what the Storage
  /// policies let its testers read.
  static String privateFolder(String folder, String name) => '$name/$folder';

  /// The manifest kept next to each build's APK.
  static String release(String folder, String semver, int build) =>
      '$folder/$semver/$build/release.json';

  /// The APK of one build; with [abi], its APK for that ABI only.
  static String apk(String folder, String semver, int build, {String? abi}) =>
      '$folder/$semver/$build/app-${abi == null ? '' : '$abi-'}release.apk';

  /// The public Realtime Broadcast topic on which the publisher tells the
  /// apps of [folder] to check now, once [latest] has moved.
  static String releaseTopic(String folder) => 'app_distribution:$folder';

  /// The Broadcast event sent on [releaseTopic]. It carries no data:
  /// [latest] stays the only source of truth.
  static const String releaseEvent = 'release';
}

/// The manifest the publisher writes and the app reads.
///
/// `build` is what decides which release is newer: it is the Android
/// `versionCode`, which only grows, while comparing `1.9.0` with `1.10.0` as
/// text gives the wrong answer.
class ReleaseManifest {
  /// Creates a manifest.
  const ReleaseManifest({
    required this.semver,
    required this.build,
    required this.url,
    required this.sha256,
    this.sizeBytes = 0,
    this.publishedAt,
    this.notes = '',
    this.minSupportedBuild,
    this.signingCertSha256,
    this.packageName,
    this.minSdk,
    this.apks = const {},
    this.rolloutPercent,
  });

  // The fields without which the manifest is useless.
  static const List<String> _requiredFields = [
    'semver',
    'build',
    'url',
    'sha256',
  ];

  /// Reads a manifest, throwing [FormatException] when a required field is
  /// missing, blank or of the wrong type.
  ///
  /// Lenient where a hand edit in Supabase Studio would otherwise stop the
  /// whole fleet from updating: `"7"` is accepted as build 7.
  factory ReleaseManifest.fromJson(Map<String, Object?> json) {
    final missing = _requiredFields.where((f) => _text(json[f]) == null);
    if (missing.isNotEmpty) {
      throw FormatException(
        'The release manifest is missing: ${missing.join(', ')}.',
      );
    }
    final build = _int(json['build']);
    if (build == null) {
      throw FormatException(
        'The release manifest build is not an integer: "${json['build']}".',
      );
    }
    return ReleaseManifest(
      semver: _text(json['semver'])!,
      build: build,
      url: _text(json['url'])!,
      sha256: _text(json['sha256'])!.toLowerCase(),
      // Zero means "not stated": the SHA-256 is the real check.
      sizeBytes: _int(json['sizeBytes']) ?? 0,
      // A bad date is display only, not a reason to drop the update.
      publishedAt: DateTime.tryParse(_text(json['publishedAt']) ?? ''),
      notes: _text(json['notes']) ?? '',
      // Absent means optional: only a release someone marked blocks the app.
      minSupportedBuild: _int(json['minSupportedBuild']),
      signingCertSha256: _text(json['signingCertSha256'])?.toLowerCase(),
      packageName: _text(json['packageName']),
      minSdk: _int(json['minSdk']),
      apks: {
        if (json['apks'] case final Map<String, Object?> apks)
          for (final MapEntry(:key, :value) in apks.entries)
            // An entry without url or sha256 is dropped, not fatal: the device
            // then takes the top-level APK instead of no update at all.
            if (value case final Map<String, Object?> apk
                when _text(apk['url']) != null && _text(apk['sha256']) != null)
              key: (
                url: _text(apk['url'])!,
                sha256: _text(apk['sha256'])!.toLowerCase(),
                sizeBytes: _int(apk['sizeBytes']) ?? 0,
              ),
      },
      rolloutPercent: _int(json['rolloutPercent']),
    );
  }

  /// Parses the text of a `latest.json` or `release.json`.
  factory ReleaseManifest.decode(String source) {
    final json = jsonDecode(source);
    if (json is! Map<String, Object?>) {
      throw const FormatException('The release manifest is not a JSON object.');
    }
    return ReleaseManifest.fromJson(json);
  }

  /// Human version, such as `1.4.0`.
  final String semver;

  /// Android `versionCode`; the number that is compared.
  final int build;

  /// Public URL of the APK.
  final String url;

  /// SHA-256 of the APK, lowercase hex.
  final String sha256;

  /// APK size in bytes, `0` when unknown.
  final int sizeBytes;

  /// Local calendar date of the publication.
  final DateTime? publishedAt;

  /// Release notes shown to the user.
  final String notes;

  /// Builds below this one must update before they can be used. A mandatory
  /// release sets it to its own [build]; the publisher never lowers it, so a
  /// forced update stays forced after a newer optional release.
  final int? minSupportedBuild;

  /// SHA-256 of the signing certificate, so the next publish can refuse an
  /// APK signed with another key (Android would refuse to install it).
  final String? signingCertSha256;

  /// The Android package of the APK, such as `com.example.app`, so the next
  /// publish to the same folder can refuse another app's APK (the app would
  /// download it and fail to install it). Absent from manifests published
  /// before it, or without aapt2.
  final String? packageName;

  /// The lowest Android API level the APK installs on (its `minSdkVersion`),
  /// `null` when unknown. A device below it never gets this release from
  /// `checkForUpdate()`, so a required one cannot block it.
  final int? minSdk;

  /// The APK of each ABI (`arm64-v8a`, `armeabi-v7a`, `x86_64`) when the
  /// release was published with `--split-per-abi`, else empty. In the
  /// published manifest, [url], [sha256] and [sizeBytes] are then the
  /// `arm64-v8a` one, which apps older than this field download; in the one
  /// `checkForUpdate()` returns, they are the device's own.
  final Map<String, ({String url, String sha256, int sizeBytes})> apks;

  /// The share of devices, in percent, that get this release while it is a
  /// staged rollout (`candidate.json`); `null` in `latest.json` and
  /// `release.json`, which every device gets.
  final int? rolloutPercent;

  /// `semver+build`, as in pubspec.yaml.
  String get version => '$semver+$build';

  /// Whether an app running [installedBuild] has to update before use.
  bool isRequiredFor(int installedBuild) =>
      installedBuild < build &&
      minSupportedBuild != null &&
      installedBuild < minSupportedBuild!;

  /// Whether the install [installId] is among the [rolloutPercent] % of
  /// devices this staged rollout goes to; `false` without a
  /// [rolloutPercent].
  ///
  /// The SHA-256 of `<installId>:<build>`, read as one big-endian number,
  /// modulo 100, must be below [rolloutPercent]. So a device always gets the
  /// same answer for a release, raising the percentage only adds devices,
  /// and each release picks another group to go first.
  bool isInRollout(String installId) {
    final percent = rolloutPercent;
    if (percent == null) return false;
    final digest = crypto.sha256.convert(utf8.encode('$installId:$build'));
    return digest.bytes.fold(0, (n, byte) => (n * 256 + byte) % 100) < percent;
  }

  /// The JSON object written to Storage.
  Map<String, Object?> toJson() => {
    'version': version,
    'semver': semver,
    'build': build,
    'url': url,
    'sizeBytes': sizeBytes,
    'sha256': sha256,
    'publishedAt': publishedAt == null ? null : _date(publishedAt!),
    'notes': notes,
    'minSupportedBuild': minSupportedBuild,
    'signingCertSha256': signingCertSha256,
    'packageName': ?packageName,
    'minSdk': ?minSdk,
    if (apks.isNotEmpty)
      'apks': {
        for (final MapEntry(:key, :value) in apks.entries)
          key: {
            'url': value.url,
            'sha256': value.sha256,
            'sizeBytes': value.sizeBytes,
          },
      },
    if (rolloutPercent != null) 'rolloutPercent': rolloutPercent,
  };

  /// The file content: indented JSON ending in a newline.
  String encode() =>
      '${const JsonEncoder.withIndent('  ').convert(toJson())}\n';

  // `YYYY-MM-DD` in local time: at 9 p.m. in Brazil UTC is already tomorrow.
  static String _date(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  static String? _text(Object? value) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? null : text;
  }

  static int? _int(Object? value) => switch (value) {
    final int v => v,
    final double v when v == v.roundToDouble() => v.round(),
    final String v => int.tryParse(v.trim()),
    _ => null,
  };
}
