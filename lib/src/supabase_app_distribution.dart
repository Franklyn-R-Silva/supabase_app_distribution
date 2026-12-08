import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:supabase/supabase.dart';

import 'release_manifest.dart';

/// Why an update could not be checked, downloaded or installed.
enum UpdateFailure {
  /// No connection, a timeout or a server error: trying later can work.
  network,

  /// `latest.json` is there but is not a release manifest. Only a new
  /// publish fixes it.
  invalidManifest,

  /// The manifest points at an APK the server refuses (HTTP 4xx). Only a new
  /// publish fixes it; retrying never does.
  apkUnavailable,

  /// The download does not match the manifest's size or SHA-256, almost
  /// always a truncated transfer. The next try downloads it again.
  corrupted,

  /// The APK is signed with another key, so Android will not replace the
  /// app. The user has to uninstall it and install the new version by hand.
  signatureMismatch,

  /// Android refused the installation for another reason, such as storage.
  installFailed,
}

/// A failure of [SupabaseAppDistribution]; [failure] says who can fix it.
class UpdateException implements Exception {
  /// Creates an exception.
  const UpdateException(this.failure, this.message);

  /// What went wrong.
  final UpdateFailure failure;

  /// An English sentence for the user, saying what to do next.
  final String message;

  @override
  String toString() => 'UpdateException(${failure.name}): $message';
}

/// Checks, downloads and installs updates of this Android app published to
/// Supabase Storage.
///
/// Everywhere else (iOS, web, desktop) [checkForUpdate] returns `null`.
class SupabaseAppDistribution {
  /// Reads releases from `<bucket>/<folder>/latest.json` in [client]'s
  /// project.
  ///
  /// [folder] defaults to the app's application id, the publisher's default
  /// too; pass the same [bucket] and [folder] the publisher used when they
  /// differ, for example per flavor.
  SupabaseAppDistribution(
    this.client, {
    this.bucket = StorageLayout.defaultBucket,
    this.folder,
  });

  /// The Supabase project the releases are published to.
  final SupabaseClient client;

  /// The public Storage bucket.
  final String bucket;

  /// The folder of this app in [bucket]; `null` means the application id.
  final String? folder;

  static const _channel = MethodChannel('supabase_app_distribution');

  // Long enough for a slow mobile network; applied between download chunks,
  // so it stops a stalled transfer without capping a long one.
  static const _timeout = Duration(seconds: 60);

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  // packageName, build (versionCode) and cacheDir never change while the
  // process lives.
  Future<Map<String, Object?>>? _appInfo;
  Future<Map<String, Object?>> get _info => _appInfo ??= _channel
      .invokeMapMethod<String, Object?>('appInfo')
      .then((m) => m!);

  /// The installed `versionCode`; `0` outside Android.
  Future<int> installedBuild() async =>
      _isAndroid ? (await _info)['build']! as int : 0;

  /// The published release when it is newer than the installed build, else
  /// `null` (also outside Android and when nothing is published yet).
  ///
  /// When the check fails but the last manifest read is required for the
  /// installed build ([ReleaseManifest.isRequiredFor]), that one is returned
  /// instead, so a forced update holds offline too.
  ///
  /// Throws [UpdateException].
  Future<ReleaseManifest?> checkForUpdate() async {
    if (!_isAndroid) return null;
    final info = await _info;
    final installed = info['build']! as int;
    final saved = File('${info['cacheDir']}/supabase_app_distribution.json');

    final ReleaseManifest? release;
    try {
      release = await _latest(info);
    } on UpdateException {
      final last = await _read(saved);
      if (last != null && last.isRequiredFor(installed)) return last;
      rethrow;
    }
    if (release == null) return null;

    // Mirrors the latest manifest: the publisher never lowers
    // minSupportedBuild, so this never loosens a forced update.
    final text = release.encode();
    await _quietly(() => saved.writeAsString(text));
    if (release.build > installed) return release;
    // Up to date: the APK of the update just installed, and any download cut
    // short, are dead weight.
    final apk = _apk(info);
    await _quietly(apk.delete);
    await _quietly(File('${apk.path}.part').delete);
    return null;
  }

  // `null` while nothing is published.
  Future<ReleaseManifest?> _latest(Map<String, Object?> info) async {
    final path = StorageLayout.latest(folder ?? info['packageName']! as String);
    final url = Uri.parse(client.storage.from(bucket).getPublicUrl(path));

    final http.Response response;
    try {
      // A plain GET instead of the Supabase client: the bucket is public, and
      // sending the user's session to it would leak it for nothing. no-cache:
      // a proxy could otherwise serve the previous manifest for a while.
      response = await http
          .get(url, headers: const {'Cache-Control': 'no-cache'})
          .timeout(_timeout);
    } on Exception catch (e) {
      throw UpdateException(
        UpdateFailure.network,
        'Could not check for updates: $e',
      );
    }

    if (_notPublished(response)) return null;
    if (response.statusCode != 200) {
      throw UpdateException(
        UpdateFailure.network,
        'Storage answered HTTP ${response.statusCode} for $url.',
      );
    }
    try {
      return ReleaseManifest.decode(utf8.decode(response.bodyBytes));
    } on FormatException catch (e) {
      // The known case is a proxy answering with an HTML page and a 200.
      throw UpdateException(
        UpdateFailure.invalidManifest,
        '$url is not a release manifest: ${e.message}',
      );
    }
  }

  static Future<ReleaseManifest?> _read(File file) async {
    try {
      return ReleaseManifest.decode(await file.readAsString());
    } on Exception {
      return null; // Never saved, or unreadable.
    }
  }

  // Cache files are a convenience: a disk error must never break the check.
  static Future<void> _quietly(Future<Object?> Function() io) async {
    try {
      await io();
    } on FileSystemException {
      // Ignored.
    }
  }

  // Storage answers a missing object with HTTP 400 and `"error":"not_found"`
  // in the body (404 on newer versions). Nothing published yet is not an
  // error, but a wrong bucket name must surface.
  static bool _notPublished(http.Response r) {
    final body = r.body.toLowerCase();
    if (body.contains('bucket not found')) return false;
    return r.statusCode == 404 ||
        (r.statusCode == 400 && body.contains('not_found'));
  }

  // One fixed name: a new download replaces the old one instead of piling up
  // a copy per release. Internal cache: no storage permission, and no other
  // app can swap the file before it is installed.
  static File _apk(Map<String, Object?> info) =>
      File('${info['cacheDir']}/supabase_app_distribution.apk');

  /// Downloads the APK of [release], checking its size and SHA-256.
  ///
  /// [onProgress] gets the bytes received and the total (`0` when unknown).
  /// An APK already downloaded and intact is returned without downloading
  /// it again. Do not call it twice at the same time.
  ///
  /// Throws [UpdateException].
  Future<File> download(
    ReleaseManifest release, {
    void Function(int received, int total)? onProgress,
  }) async {
    final apk = _apk(await _info);
    if (await _matches(apk, release)) return apk;

    final part = File('${apk.path}.part');
    final client = http.Client();
    try {
      final response = await client
          .send(http.Request('GET', Uri.parse(release.url)))
          .timeout(_timeout);
      final status = response.statusCode;
      if (status >= 400 && status < 500) {
        throw UpdateException(
          UpdateFailure.apkUnavailable,
          'Version ${release.semver} was announced, but the server does not '
          'have its file (HTTP $status). Trying again will not help; it has '
          'to be published again.',
        );
      }
      if (status != 200) {
        throw UpdateException(
          UpdateFailure.network,
          'The download failed (HTTP $status). Try again later.',
        );
      }
      final total = response.contentLength ?? release.sizeBytes;
      var received = 0;
      final sink = part.openWrite();
      try {
        await for (final chunk in response.stream.timeout(_timeout)) {
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(received, total);
        }
      } finally {
        await sink.close();
      }
    } on UpdateException {
      rethrow;
    } on Exception catch (e) {
      throw UpdateException(
        UpdateFailure.network,
        'The download did not finish. Try again with a better connection. '
        '($e)',
      );
    } finally {
      client.close();
    }

    // Deleted when wrong: kept, the next try would install the same bad file.
    if (!await _matches(part, release)) {
      await part.delete();
      throw const UpdateException(
        UpdateFailure.corrupted,
        'The downloaded file is incomplete. Try again to download it again.',
      );
    }
    return part.rename(apk.path);
  }

  static Future<bool> _matches(File file, ReleaseManifest release) async {
    if (!await file.exists()) return false;
    // Size first: free, and it catches a truncated file without hashing it.
    if (release.sizeBytes > 0 && await file.length() != release.sizeBytes) {
      return false;
    }
    // Streamed: reading a 100 MB APK at once costs 100 MB of RAM.
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString() == release.sha256;
  }

  /// Hands [apk] to Android's package installer.
  ///
  /// On Android 12+ with "Install unknown apps" allowed, the update is silent
  /// and Android closes the app to replace it, so this may never return. The
  /// plugin then posts a "tap to open" notification (Android 13+: only with
  /// the app's `POST_NOTIFICATIONS` permission), and reopens the app only when
  /// it holds "Display over other apps": Android 10+ blocks the rest (see
  /// "Reopening after the update" in docs/in-app-updates.md). Otherwise this
  /// returns once the system's confirmation is on screen; a cancel or a
  /// failure after that is shown by Android, not reported here.
  ///
  /// Throws [UpdateException], or [UnsupportedError] outside Android.
  Future<void> install(File apk) async {
    if (!_isAndroid) {
      throw UnsupportedError('Only an Android app can install an APK.');
    }
    try {
      // The answer comes from a system broadcast; one that never arrives must
      // not leave the update stuck at "installing".
      await _channel
          .invokeMethod<void>('install', {'path': apk.path})
          .timeout(const Duration(minutes: 5));
    } on TimeoutException {
      throw const UpdateException(
        UpdateFailure.installFailed,
        'The installer did not answer. Try again.',
      );
    } on PlatformException catch (e) {
      final text = '${e.code} ${e.message}';
      // The code is stable across Android versions; the sentence around it
      // is not.
      if (text.contains('INSTALL_FAILED_UPDATE_INCOMPATIBLE')) {
        throw const UpdateException(
          UpdateFailure.signatureMismatch,
          'The update is signed with another key, so it cannot replace the '
          'installed app. Uninstall the app and install the new version by '
          'hand; updates work again after that.',
        );
      }
      if (text.contains('INSUFFICIENT_STORAGE')) {
        throw const UpdateException(
          UpdateFailure.installFailed,
          'There is not enough free storage to install the update.',
        );
      }
      throw UpdateException(
        UpdateFailure.installFailed,
        'The installation failed: ${e.message ?? e.code}',
      );
    }
  }

  /// Whether the user allowed this app to "Install unknown apps".
  ///
  /// Updating works without it (Android asks through its own screens); with
  /// it, Android 12+ updates without asking at all.
  Future<bool> canRequestInstalls() async =>
      _isAndroid &&
      (await _channel.invokeMethod<bool>('canRequestInstalls') ?? false);

  /// Opens this app's "Install unknown apps" setting and answers, once the
  /// user is back, whether it is allowed now.
  Future<bool> openInstallSettings() async =>
      _isAndroid &&
      (await _channel.invokeMethod<bool>('openInstallSettings') ?? false);
}
