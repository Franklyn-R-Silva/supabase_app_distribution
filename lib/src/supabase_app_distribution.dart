import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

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

  /// Android refused the installation for another reason, such as storage;
  /// [UpdateException.reason] says which, when known.
  installFailed,
}

/// Why an update was not installed, for an app that shows its own text for
/// each cause. More may be added: end a `switch` on it with a default case.
enum InstallFailureReason {
  /// Not enough free storage: free some space, then try again.
  storage,

  /// The update does not run on this device, such as a release with no APK
  /// for its processor. Trying again does not help.
  incompatible,

  /// Android's developer verification refused it. Only whoever publishes the
  /// app can fix it.
  developerNotVerified,

  /// Something on the device, such as a policy or a verifier, refused it.
  /// Android does not say which.
  blocked,

  /// The installer did not finish in time: trying again can work.
  timeout,
}

/// A failure of [SupabaseAppDistribution]; [failure] says who can fix it.
class UpdateException implements Exception {
  /// Creates an exception.
  const UpdateException(this.failure, this.message, {this.reason, this.code});

  /// What went wrong.
  final UpdateFailure failure;

  /// An English sentence for the user, saying what to do next.
  final String message;

  /// Why the update was not installed, when known; `null` otherwise.
  final InstallFailureReason? reason;

  /// The code the installation failed with, such as `STATUS_2` (Android's
  /// `PackageInstaller.STATUS_FAILURE_BLOCKED`), for a log or a support
  /// request; `null` when Android gave none.
  final String? code;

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
  ///
  /// With a [channel], such as `'beta'`, the app also reads that release
  /// channel's pointer and takes the higher build of the two (see
  /// [checkForUpdate]); with [privateChannels], from the private bucket, as
  /// the signed-in user.
  SupabaseAppDistribution(
    this.client, {
    this.bucket = StorageLayout.defaultBucket,
    this.folder,
    this.reportCheckIns = false,
    this.channel,
    this.privateChannels = false,
  });

  /// The Supabase project the releases are published to.
  final SupabaseClient client;

  /// The public Storage bucket.
  final String bucket;

  /// The folder of this app in [bucket]; `null` means the application id.
  final String? folder;

  /// Whether this install tells [client]'s project which build it runs and
  /// why its last update failed, for `dart run supabase_app_distribution
  /// status`. Off by default.
  ///
  /// It calls `app_distribution_check_in` from the SQL setup after each
  /// [checkForUpdate], and after a download or install that `UpdateGate`
  /// runs fails, at most once an hour unless what it reports changed. It
  /// sends a random install id, the folder, the build and version, the
  /// Android SDK level, and the kind of the last failed update with the build
  /// it was to: no user, device model or hardware id. Nothing is awaited and
  /// every error is ignored, so it never slows or breaks an update. See
  /// "Fleet view" in docs/in-app-updates.md.
  final bool reportCheckIns;

  /// The release channel this app follows besides production
  /// (`<folder>/channels/<channel>/latest.json`), or `null` for production
  /// only. Which users get which channel is up to the app.
  final String? channel;

  /// Whether [channel] is published to the private bucket
  /// (`private_channels: true` in the publisher's settings). The app then
  /// reads it with [client]'s session, which Storage answers only for a
  /// tester of the channel, and downloads its APK through a signed URL valid
  /// for a minute. Signed out, or not a tester, the app gets production.
  final bool privateChannels;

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
  /// A staged rollout (`candidate.json`) above `latest.json` is offered
  /// instead when this install is in its group
  /// ([ReleaseManifest.isInRollout], by a random id the app keeps in its
  /// private files).
  ///
  /// With a [channel], its release is offered instead of `latest.json`'s
  /// when its build is higher, so a tester never falls behind production;
  /// it is then required when either one is ([ReleaseManifest.minSupportedBuild]
  /// is the higher of the two). A channel that is missing or cannot be read
  /// falls back to production.
  ///
  /// When the check fails but the last manifest read (of `latest.json` or
  /// the channel, never `candidate.json`) is required for the installed
  /// build ([ReleaseManifest.isRequiredFor]), that one is returned instead,
  /// so a forced update holds offline too.
  ///
  /// A release this device can never install, one whose
  /// [ReleaseManifest.minSdk] is above its Android version or one published
  /// per ABI with no APK for its processor, is never returned, online or
  /// offline: it would block the app for good if it were required. The app
  /// stays on its build until a release it can install.
  ///
  /// Throws [UpdateException].
  Future<ReleaseManifest?> checkForUpdate() async {
    if (!_isAndroid) return null;
    final info = await _info;
    if (reportCheckIns) _checkIn();
    final installed = info['build']! as int;
    // Not in the cache: cleaners wipe it, and a required update must hold
    // through days offline.
    final saved = File('${info['noBackupDir']}/supabase_app_distribution.json');
    // Moved from 0.1.0's place, so an app updated while offline keeps it.
    await _quietly(
      () => File(
        '${info['cacheDir']}/supabase_app_distribution.json',
      ).rename(saved.path),
    );

    final latest = _latest(info);
    // Asked at the same time, and given less time: a slow candidate.json must
    // not hold up the check, the required screen included.
    final pending = _latest(info, StorageLayout.candidate)
        .timeout(const Duration(seconds: 10))
        .then<ReleaseManifest?>((m) => m, onError: (_) => null);
    // The same for the channel: whatever fails there, production stands.
    final onChannel = _channelRelease(info)
        .timeout(const Duration(seconds: 10))
        .then<ReleaseManifest?>((m) => m, onError: (_) => null);
    final ReleaseManifest? production;
    try {
      production = await latest;
    } on UpdateException {
      final last = await _read(saved);
      if (last != null &&
          last.isRequiredFor(installed) &&
          _installable(last, info)) {
        return _forDevice(last, info);
      }
      rethrow;
    }
    // A channel release this device cannot install leaves production's.
    final tested = await onChannel;
    final release = _above(
      production,
      tested != null && _installable(tested, info) ? tested : null,
    );
    if (release == null) {
      // A required release withdrawn by deleting latest.json must not keep
      // blocking the app offline.
      await _quietly(saved.delete);
    } else {
      // Mirrors latest.json (or the channel above it), never the candidate:
      // the publisher never lowers minSupportedBuild, and a channel takes
      // production's when higher, so this never loosens a forced update.
      final text = release.encode();
      // Only when it changed, not on every resume; and through a copy renamed
      // over it, so a kill or a full disk mid-write never leaves it empty.
      if ((await _read(saved))?.encode() != text) {
        await _quietly(() async {
          final copy = File('${saved.path}.tmp');
          await copy.writeAsString(text, flush: true);
          await copy.rename(saved.path);
        });
      }
    }
    // Through _above too: a candidate never drops the channel's floor.
    final offer = _above(
      release,
      await _candidate(info, pending, above: release?.build ?? 0),
    );
    if (offer == null) return null;
    // The device's own APK, so the size shown is the one it downloads.
    if (offer.build > installed) {
      return _installable(offer, info) ? _forDevice(offer, info) : null;
    }
    // Up to date: the APK of the update just installed, and any download cut
    // short, are dead weight.
    final apk = _apk(info);
    await _quietly(apk.delete);
    // Not the part and the lock of a live download (a rollback, say).
    final look = await _look(apk);
    if (look == null || _dead(look)) {
      await _quietly(
        () => _leftovers(apk).asyncMap((file) => file.delete()).drain<void>(),
      );
    }
    return null;
  }

  // The staged rollout [pending] (candidate.json, null on any failure) when
  // it is above [above] and this install is in its group, else null: a
  // broken candidate must never hold back the release every device gets.
  Future<ReleaseManifest?> _candidate(
    Map<String, Object?> info,
    Future<ReleaseManifest?> pending, {
    required int above,
  }) async {
    try {
      final candidate = await pending;
      if (candidate == null || candidate.build <= above) return null;
      return candidate.isInRollout(await _installId(info)) &&
              _installable(candidate, info)
          ? candidate
          : null;
    } on Exception {
      return null; // The install id could not be kept.
    }
  }

  // Whether this device can install [release]. One that needs a newer Android
  // or has no APK for its processor fails on every try, and would block the
  // app for good if required, so it is not offered (#104); download() still
  // refuses the second.
  static bool _installable(ReleaseManifest release, Map<String, Object?> info) {
    final sdk = info['sdk'] as int?;
    final abis = info['supportedAbis'] as List<Object?>? ?? const [];
    String? why;
    if (sdk != null && sdk < (release.minSdk ?? 0)) {
      why = 'it needs Android API ${release.minSdk}, this device has $sdk';
    } else if (release.apks.isNotEmpty &&
        abis.isNotEmpty &&
        !abis.any(release.apks.containsKey)) {
      why = 'it has no APK for the ABIs of this device (${abis.join(', ')})';
    }
    if (why != null) {
      debugPrint(
        'supabase_app_distribution: build ${release.build} not offered: $why.',
      );
    }
    return why == null;
  }

  // Asked once per instance, so a check and a check-in never make two; a
  // failed write is tried again on the next call.
  Future<String>? _id;
  Future<String> _installId(Map<String, Object?> info) => _id ??= () async {
    try {
      return await _keepInstallId(info);
    } on Object {
      _id = null;
      rethrow;
    }
  }();

  // The release of [channel], `null` without one or while nothing is
  // published to it. Throws as [_latest] does.
  Future<ReleaseManifest?> _channelRelease(Map<String, Object?> info) async {
    final name = channel;
    if (name == null) return null;
    if (!privateChannels) {
      return _latest(info, (folder) => StorageLayout.channel(folder, name));
    }
    // Through the API, with the user's session: Storage serves it to the
    // channel's testers only, and anything else fails.
    final folder = StorageLayout.privateFolder(
      this.folder ?? info['packageName']! as String,
      name,
    );
    final bytes = await client.storage
        .from(StorageLayout.privateBucket(bucket))
        .download(StorageLayout.latest(folder));
    return ReleaseManifest.decode(utf8.decode(bytes));
  }

  // Where to download [release] from. A private channel's APK has no public
  // URL: Storage signs one for the signed-in tester, valid for a minute,
  // enough to start the download; a resume asks for a new one.
  Future<String> _downloadUrl(ReleaseManifest release) async {
    final bucket = StorageLayout.privateBucket(this.bucket);
    final marker = '/storage/v1/object/authenticated/$bucket/';
    final at = release.url.indexOf(marker);
    if (at < 0) return release.url;
    try {
      return await client.storage
          .from(bucket)
          .createSignedUrl(release.url.substring(at + marker.length), 60)
          .timeout(_timeout);
    } on Exception catch (e) {
      throw UpdateException(
        UpdateFailure.network,
        'Could not get the link to download version ${release.semver}. '
        'Try again later. ($e)',
      );
    }
  }

  // [channel] when its build is above [production], with the higher
  // minSupportedBuild of the two: a channel never skips production's forced
  // update. Else [production].
  static ReleaseManifest? _above(
    ReleaseManifest? production,
    ReleaseManifest? channel,
  ) {
    if (channel == null || channel.build <= (production?.build ?? 0)) {
      return production;
    }
    final floors = [?channel.minSupportedBuild, ?production?.minSupportedBuild];
    return ReleaseManifest.fromJson({
      ...channel.toJson(),
      'minSupportedBuild': floors.isEmpty ? null : floors.reduce(max),
    });
  }

  // 128 random bits, written once. In noBackupDir, which Android leaves out
  // of backups: a phone restored from one must not share the old one's id.
  // shortcut: two isolates creating it at the same moment may each use their
  // own for that one check; lock it if a later feature needs it exact.
  static Future<String> _keepInstallId(Map<String, Object?> info) async {
    final file = File(
      '${info['noBackupDir']}/supabase_app_distribution_install_id',
    );
    try {
      final id = await file.readAsString();
      if (RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) return id;
    } on FileSystemException {
      // None yet.
    }
    final random = Random.secure();
    final id = [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    // Not quietly: an id that cannot be kept would move the device in and out
    // of the group on every check.
    await file.writeAsString(id, flush: true);
    return id;
  }

  // `null` while nothing is published.
  Future<ReleaseManifest?> _latest(
    Map<String, Object?> info, [
    String Function(String folder) pointer = StorageLayout.latest,
  ]) async {
    final path = pointer(folder ?? info['packageName']! as String);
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
  static Future<void> _quietly(Future<void> Function() io) async {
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
    // Not r.body: a bad charset or Content-Type there throws past
    // checkForUpdate's offline fallback.
    final body = utf8.decode(r.bodyBytes, allowMalformed: true).toLowerCase();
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
  /// Of a release published per ABI, takes the APK of the first ABI the
  /// device supports that was published; when the device supports none of
  /// them, throws [UpdateFailure.installFailed] before downloading anything.
  ///
  /// [onProgress] gets the bytes received and the total (`0` when unknown).
  /// An APK already downloaded and intact is returned without downloading
  /// it again, and a download cut short resumes where it stopped when the
  /// server honours HTTP `Range` requests.
  ///
  /// Safe to call twice at the same time, for example from the UI and a
  /// background isolate: the second call waits for the first one to end,
  /// reporting its progress, then returns its APK (or downloads it, when the
  /// first one failed).
  ///
  /// The APK of a [privateChannels] release is downloaded through a URL
  /// Storage signs for the signed-in user, valid for a minute.
  ///
  /// Throws [UpdateException].
  Future<File> download(
    ReleaseManifest release, {
    void Function(int received, int total)? onProgress,
  }) async {
    updateStarts.add(this);
    release = _forDevice(release, await _info);
    final abis = (await _info)['supportedAbis'] as List<Object?>? ?? const [];
    // Before downloading: the top-level APK would not install either.
    if (release.apks.isNotEmpty &&
        abis.isNotEmpty &&
        !abis.any(release.apks.containsKey)) {
      throw const UpdateException(
        UpdateFailure.installFailed,
        _noAbi,
        reason: InstallFailureReason.incompatible,
      );
    }
    // It names the part file, so it has to be a plain digest.
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(release.sha256)) {
      throw UpdateException(
        UpdateFailure.invalidManifest,
        'Version ${release.semver} has no valid SHA-256 to check it with.',
      );
    }
    final apk = _apk(await _info);
    // Named after the release, so the part of another one is never continued.
    final part = File('${apk.path}.${release.sha256}.part');
    final token = '$pid ${Random().nextInt(1 << 32)}';
    final lock = File('${apk.path}.lock');
    Timer? heartbeat;
    try {
      await _lock(apk, token, () async {
        final stat = await part.stat();
        if (stat.type != FileSystemEntityType.notFound) {
          onProgress?.call(stat.size, release.sizeBytes);
        }
      });
      // Tells the others this download lives while the network stalls; an
      // isolate stopped mid-download never reaches the finally below.
      heartbeat = Timer.periodic(lockHeartbeat, (_) {
        _quietly(() async {
          if (String.fromCharCodes(await lock.readAsBytes()) == token) {
            await lock.setLastModified(DateTime.now());
          }
        });
      });
      final file = await _download(apk, part, release, onProgress);
      // Lets isDownloaded() answer without hashing the APK again.
      await _quietly(() => _marker(apk).writeAsString(release.sha256));
      return file;
    } on FileSystemException catch (e) {
      // A full disk, or Android clearing the cache mid-download.
      throw UpdateException(
        UpdateFailure.network,
        'The download could not be saved. Try again later. (${e.message})',
      );
    } finally {
      heartbeat?.cancel();
      await _unlock(lock, token);
    }
  }

  // Three missed heartbeats: a live download touches its lock even while the
  // network stalls.
  static Duration get _staleAfter => lockHeartbeat * 3;

  // The lock holds `<pid> <random>`. Its owner is dead once that process is
  // gone, or once the lock's heartbeat and the parts stay unchanged for
  // [_staleAfter] (an isolate stopped in a live process): a Stopwatch, which
  // stops while the device sleeps like the owner's timers do; the wall clock
  // judges only a lock seen for the first time.
  static Future<void> _lock(
    File apk,
    String token,
    Future<void> Function() onWait,
  ) async {
    final lock = File('${apk.path}.lock');
    final quiet = Stopwatch();
    (String, int, DateTime)? seen;
    while (true) {
      try {
        await lock.create(exclusive: true);
        await lock.writeAsString(token);
        return;
      } on PathExistsException {
        final look = await _look(apk); // null: gone, so try again.
        if (look != null) {
          final (owner, _, size, beat) = look;
          if (_dead(look, clock: seen == null) ||
              ((owner, size, beat) == seen && quiet.elapsed >= _staleAfter)) {
            await _unlock(lock, owner);
            continue;
          }
          if ((owner, size, beat) != seen) {
            seen = (owner, size, beat);
            quiet
              ..reset()
              ..start();
          }
        }
        await onWait();
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
  }

  // The lock's content, how far from now the latest change to the lock or a
  // part is (either way: the clock may have been set back), the parts' total
  // size, and the lock's heartbeat; null when the lock is gone.
  static Future<(String, Duration, int, DateTime)?> _look(File apk) async {
    final lock = File('${apk.path}.lock');
    try {
      final owner = String.fromCharCodes(await lock.readAsBytes());
      final now = DateTime.now();
      final beat = await lock.lastModified();
      var age = now.difference(beat).abs();
      var size = 0;
      await for (final file in _leftovers(apk)) {
        final stat = await file.stat();
        final since = now.difference(stat.modified).abs();
        if (since < age) age = since;
        size += stat.size;
      }
      return (owner, age, size, beat);
    } on FileSystemException {
      return null;
    }
  }

  static bool _dead(
    (String, Duration, int, DateTime) look, {
    bool clock = true,
  }) {
    final owner = look.$1.split(' ').first;
    return (owner.isNotEmpty &&
            owner != '$pid' &&
            !Directory('/proc/$owner').existsSync()) ||
        (clock && look.$2 >= _staleAfter);
  }

  // Only while it holds [token]: a lock taken over belongs to someone else.
  static Future<void> _unlock(File lock, String token) async {
    try {
      final held = String.fromCharCodes(await lock.readAsBytes());
      if (held == token) await lock.delete();
    } on FileSystemException {
      // Gone already.
    }
  }

  // The lock and the parts a download leaves next to the APK.
  static Stream<File> _leftovers(File apk) => apk.parent
      .list()
      .where((file) => file.path.startsWith('${apk.path}.'))
      .map((file) => File(file.path));

  Future<File> _download(
    File apk,
    File part,
    ReleaseManifest release,
    void Function(int received, int total)? onProgress,
  ) async {
    if (await _matches(apk, release)) return apk;

    await for (final file in _leftovers(apk)) {
      if (file.path.endsWith('.part') && file.path != part.path) {
        await _quietly(file.delete);
      }
    }
    var received = await part.exists() ? await part.length() : 0;
    // Longer than the APK: not a piece of it, so it starts over.
    if (release.sizeBytes > 0 && received > release.sizeBytes) received = 0;

    final client = http.Client();
    try {
      final request = http.Request(
        'GET',
        Uri.parse(await _downloadUrl(release)),
      );
      if (received > 0) request.headers['Range'] = 'bytes=$received-';
      final response = await client.send(request).timeout(_timeout);
      final status = response.statusCode;
      // 416: the part already holds the whole file, or garbage; the check
      // below tells which.
      if (status != 416 || received == 0) {
        if (status >= 400 && status < 500) {
          throw UpdateException(
            UpdateFailure.apkUnavailable,
            'Version ${release.semver} was announced, but the server does not '
            'have its file (HTTP $status). Trying again will not help; it has '
            'to be published again.',
          );
        }
        if (status != 200 && status != 206) {
          throw UpdateException(
            UpdateFailure.network,
            'The download failed (HTTP $status). Try again later.',
          );
        }
        // 200: the server ignored the Range, so the part starts over.
        if (status == 200) received = 0;
        // A 206 of another range would graft the wrong bytes onto the part.
        final range = response.headers['content-range'] ?? '';
        if (status == 206 && !range.startsWith('bytes $received-')) {
          await _quietly(part.delete);
          throw const UpdateException(
            UpdateFailure.network,
            'The server sent the wrong piece of the file. Try again.',
          );
        }
        final total =
            received + (response.contentLength ?? release.sizeBytes - received);
        final file = await part.open(
          mode: received > 0 ? FileMode.append : FileMode.write,
        );
        try {
          await for (final chunk in response.stream.timeout(_timeout)) {
            // Awaited, not an IOSink: that one drops the rest after a full
            // disk and says so only at close, the whole APK downloaded later.
            await file.writeFrom(chunk);
            received += chunk.length;
            onProgress?.call(received, total);
          }
        } finally {
          await file.close();
        }
      }
    } on UpdateException {
      rethrow;
    } on FileSystemException {
      rethrow; // download() says the disk, not the network, failed.
    } on Exception catch (e) {
      throw UpdateException(
        UpdateFailure.network,
        'The download did not finish. Try again with a better connection. '
        // Not the URL a ClientException names: a signed one is a credential.
        '(${e is http.ClientException ? e.message : e})',
      );
    } finally {
      client.close();
    }

    // Deleted when wrong: kept, the next try would install the same bad file.
    if (!await _matches(part, release)) {
      await _quietly(part.delete);
      throw const UpdateException(
        UpdateFailure.corrupted,
        'The downloaded file is incomplete. Try again to download it again.',
      );
    }
    // Gone until download() notes the new APK: never next to another one.
    await _quietly(_marker(apk).delete);
    return part.rename(apk.path);
  }

  static const _noAbi =
      "This update was not built for this device's processor. Ask for a "
      'version that supports it.';

  // Android lists the device's ABIs in its order of preference: a 64-bit-only
  // phone never lists armeabi-v7a, so it never gets an APK it cannot run.
  static ReleaseManifest _forDevice(
    ReleaseManifest release,
    Map<String, Object?> info,
  ) {
    for (final abi in info['supportedAbis'] as List<Object?>? ?? const []) {
      final apk = release.apks[abi];
      if (apk != null) {
        return ReleaseManifest.fromJson({
          ...release.toJson(),
          'url': apk.url,
          'sha256': apk.sha256,
          'sizeBytes': apk.sizeBytes,
        });
      }
    }
    return release;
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

  // The SHA-256 of the APK [download] last verified. Named like the parts,
  // so checkForUpdate() deletes it with them.
  static File _marker(File apk) => File('${apk.path}.sha256');

  /// Whether [download] already saved the APK of [release], for example in a
  /// background job, so it only has to verify it: a cheap check for a "ready
  /// to install" UI.
  ///
  /// It reads what [download] noted after verifying the APK and compares the
  /// file's size, without hashing it; [download] still verifies it in full.
  /// Always `false` outside Android.
  Future<bool> isDownloaded(ReleaseManifest release) async {
    if (!_isAndroid) return false;
    final info = await _info;
    // The APK download() would take, as with a manifest published per ABI.
    release = _forDevice(release, info);
    final apk = _apk(info);
    try {
      // Sync: one stat and a 64-byte file.
      final size = apk.lengthSync();
      return (release.sizeBytes == 0 || size == release.sizeBytes) &&
          _marker(apk).readAsStringSync() == release.sha256;
    } on FileSystemException {
      return false;
    }
  }

  /// Hands [apk] to Android's package installer.
  ///
  /// On Android 12+ with "Install unknown apps" allowed, the update is silent
  /// and Android closes the app to replace it, so this may never return. The
  /// plugin then posts a "tap to open" notification (Android 13+: only with
  /// the app's `POST_NOTIFICATIONS` permission), and reopens the app only when
  /// it holds "Display over other apps": Android 10+ blocks the rest (see
  /// "Reopening after the update" in docs/in-app-updates.md). Otherwise this
  /// returns once the system's confirmation is on screen, which waits for
  /// the app to come back when it is in the background; a cancel or a
  /// failure after that is shown by Android, not reported here.
  ///
  /// Throws [UpdateException], or [UnsupportedError] outside Android.
  Future<void> install(File apk) async {
    if (!_isAndroid) {
      throw UnsupportedError('Only an Android app can install an APK.');
    }
    updateStarts.add(this);
    try {
      // The answer comes from a system broadcast; one that never arrives must
      // not leave the update stuck at "installing".
      await _channel
          .invokeMethod<void>('install', {
            'path': apk.path,
            if (Zone.current[_silentOnly] == true) 'silentOnly': true,
            if (Zone.current[_background] == true) 'background': true,
            if (Zone.current[_ignoreForegroundService] == true)
              'ignoreForegroundService': true,
          })
          .timeout(const Duration(minutes: 5));
    } on TimeoutException {
      throw const UpdateException(
        UpdateFailure.installFailed,
        'The installer did not answer. Try again.',
        reason: InstallFailureReason.timeout,
      );
    } on PlatformException catch (e) {
      if (e.code == 'NEEDS_CONFIRMATION' || e.code == 'IN_USE') {
        throw const NeedsConfirmation();
      }
      final text = '${e.code} ${e.message}';
      // The code is stable across Android versions; the sentence around it
      // is not.
      if (text.contains('INSTALL_FAILED_UPDATE_INCOMPATIBLE')) {
        throw UpdateException(
          UpdateFailure.signatureMismatch,
          'The update is signed with another key, so it cannot replace the '
          'installed app. Uninstall the app and install the new version by '
          'hand; updates work again after that.',
          code: e.code,
        );
      }
      // An APK for another processor: the release has no APK for this device.
      if (text.contains('NO_MATCHING_ABIS')) {
        throw UpdateException(
          UpdateFailure.installFailed,
          _noAbi,
          reason: InstallFailureReason.incompatible,
          code: e.code,
        );
      }
      // Android's verdict, or a full disk while the APK is copied into the
      // installer's session ("Failed to allocate 1234 because only ...").
      if (e.code == 'STATUS_6' ||
          RegExp(
            r'INSUFFICIENT_STORAGE|ENOSPC|allocate \d|Failed to free',
          ).hasMatch(text)) {
        throw UpdateException(
          UpdateFailure.installFailed,
          'There is not enough free storage to install the update.',
          reason: InstallFailureReason.storage,
          code: e.code,
        );
      }
      // Android's developer verification refused it: the plugin appends
      // PackageInstaller's DEVELOPER_VERIFICATION_FAILED_REASON_*, and 2 is
      // DEVELOPER_BLOCKED. Other reasons reach the app through Android's
      // own screen, not here.
      if (e.code == 'DEVELOPER_VERIFICATION_2') {
        throw UpdateException(
          UpdateFailure.installFailed,
          'Android blocked the update because the app is not registered by a '
          'verified developer. Contact whoever publishes it.',
          reason: InstallFailureReason.developerNotVerified,
          code: e.code,
        );
      }
      // Android files a verifier's refusal under STATUS_3 (aborted), not 2.
      // Neither says what blocked it, so neither does the message.
      if (e.code == 'STATUS_2' ||
          (e.code == 'STATUS_3' &&
              text.contains('INSTALL_FAILED_VERIFICATION_FAILURE'))) {
        throw UpdateException(
          UpdateFailure.installFailed,
          'This device blocked the update. Contact whoever manages the device '
          'or publishes the app.',
          reason: InstallFailureReason.blocked,
          code: e.code,
        );
      }
      // Not STATUS_5 (a conflict): it has other causes than the signing key,
      // whose message tells the user to uninstall the app and lose its data.
      throw UpdateException(
        UpdateFailure.installFailed,
        'The installation failed: ${e.message ?? e.code}',
        reason: switch (e.code) {
          'STATUS_7' => InstallFailureReason.incompatible,
          'STATUS_8' => InstallFailureReason.timeout,
          _ => null,
        },
        code: e.code,
      );
    }
  }

  /// Installs [apk], downloaded by a background job while the app is closed,
  /// when Android will not ask to confirm, and answers whether it did. Off
  /// unless called: without it, the job only downloads.
  ///
  /// Only a silent update installs (Android 12+, "Install unknown apps"
  /// allowed, `UPDATE_PACKAGES_WITHOUT_USER_ACTION` kept, a recent enough
  /// `targetSdk`; see "Silent updates" in docs/in-app-updates.md), and only
  /// when the app is not in use, since the update ends it: no screen of the
  /// app open, even in the background or behind a screen that is off, and no
  /// foreground service of it running. Otherwise nothing shows: it answers
  /// `false` and the APK stays downloaded for the next start, as without it.
  ///
  /// With [ignoreForegroundService], a foreground service of the app no longer
  /// counts as the app in use, for one that runs all day, such as a push
  /// connection, and starts again by itself after the update (on
  /// `MY_PACKAGE_REPLACED`): otherwise the update would never install. An
  /// open screen still does.
  ///
  /// Once installed, Android ends the app, so this may never return; the app
  /// is not reopened, and no "tap to open" notification is posted. Always
  /// `false` outside Android.
  ///
  /// Throws [UpdateException].
  Future<bool> installInBackground(
    File apk, {
    bool ignoreForegroundService = false,
  }) async {
    if (!_isAndroid || !await canUpdateSilently()) return false;
    try {
      await runZoned(
        () => installSilently(this, apk),
        zoneValues: {
          _background: true,
          if (ignoreForegroundService) _ignoreForegroundService: true,
        },
      );
      return true;
    } on NeedsConfirmation {
      return false;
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

  /// Whether Android lets the app open itself again after an update, that
  /// is, whether it holds "Display over other apps".
  ///
  /// Always `true` below Android 10, which does not need it. `false` outside
  /// Android, when the app does not declare `SYSTEM_ALERT_WINDOW` in its
  /// manifest, and on Android Go (low-RAM) devices, which have no such
  /// setting. See "Reopening after the update" in docs/in-app-updates.md.
  Future<bool> canReopenAfterUpdate() async =>
      _isAndroid &&
      (await _channel.invokeMethod<bool>('canReopenAfterUpdate') ?? false);

  /// Opens the "Display over other apps" setting and answers, once the user
  /// is back, whether the app may reopen itself now.
  ///
  /// Android 10 opens this app's page; Android 11+ opens the list of apps,
  /// where the user picks this one. Opens nothing and answers
  /// [canReopenAfterUpdate] at once when it is already `true`, or when the
  /// setting cannot help: the app does not declare `SYSTEM_ALERT_WINDOW`, the
  /// device runs Android Go, or it has no such screen.
  Future<bool> openReopenSettings() async =>
      _isAndroid &&
      (await _channel.invokeMethod<bool>('openReopenSettings') ?? false);

  /// Whether asking the user for "Display over other apps" helps now, for an
  /// app that draws its own prompt instead of `UpdateGate.askToReopen`.
  ///
  /// `true` only on Android 10+ with "Install unknown apps" allowed, when the
  /// app declares `SYSTEM_ALERT_WINDOW`, the device is not Android Go, and
  /// the app cannot reopen yet; on Android 12+ also only when updates are
  /// silent (`UPDATE_PACKAGES_WITHOUT_USER_ACTION` kept). Remembering that
  /// the user was asked is up to the app.
  Future<bool> shouldAskToReopen() async =>
      _isAndroid &&
      (await _info)['canAskToReopen'] == true &&
      await canRequestInstalls() &&
      !await canReopenAfterUpdate();

  /// The publisher's "check now" notices for this app, over Realtime
  /// Broadcast: what `UpdateGate.listenForReleases` listens to.
  ///
  /// Listening subscribes to the public topic of [folder]
  /// ([StorageLayout.releaseTopic]) through [client]; cancelling removes the
  /// channel. A notice comes for each broadcast, whatever it carries, and
  /// after the channel joins again following a disconnect, since one may
  /// have been missed. Only [checkForUpdate] says whether a release is out.
  ///
  /// Never emits outside Android. A project that allows only private
  /// channels refuses the join: the stream reports the first failure before
  /// a join as an error, and no notice comes.
  Stream<void> releaseNotices() {
    RealtimeChannel? channel;
    late final StreamController<void> notices;
    notices = StreamController<void>(
      onListen: () async {
        if (!_isAndroid) return;
        final String app;
        try {
          app = folder ?? (await _info)['packageName']! as String;
        } on Object catch (e) {
          notices.addError(e);
          return;
        }
        if (!notices.hasListener) return; // Cancelled meanwhile.
        var joined = false;
        var missed = false;
        channel = client.channel(StorageLayout.releaseTopic(app))
          ..onBroadcast(
            event: StorageLayout.releaseEvent,
            callback: (_) => notices.add(null),
          )
          ..subscribe((status, error) {
            if (status == RealtimeSubscribeStatus.subscribed) {
              if (missed) notices.add(null);
              joined = true;
              missed = false;
            } else if (status != RealtimeSubscribeStatus.closed) {
              // A join refused at once, such as PrivateOnly, would leave the
              // stream silent: report the first failure.
              if (!joined &&
                  !missed &&
                  status == RealtimeSubscribeStatus.channelError) {
                notices.addError(error ?? status);
              }
              // An error or a timeout: the client joins again by itself.
              missed = true;
            }
          });
      },
      onCancel: () async {
        final joined = channel;
        channel = null;
        if (joined != null) await client.removeChannel(joined);
      },
    );
    return notices.stream;
  }

  // The check-ins of [reportCheckIns], one after the other: two at once would
  // read and write their file over each other.
  Future<void> _checkIns = Future.value();

  // [failure]: its kind and the build of the release it hit.
  void _checkIn([(UpdateFailure, int)? failure]) =>
      _checkIns = _checkIns.then((_) => _sendCheckIn(failure));

  // Never throws: the fleet view must not cost an update.
  Future<void> _sendCheckIn((UpdateFailure, int)? failure) async {
    try {
      final info = await _info;
      final build = info['build']! as int;
      // What was sent last and when, and the last failure until an update
      // gets past it. Out of backups, like the install id.
      final file = File(
        '${info['noBackupDir']}/supabase_app_distribution_check_in.json',
      );
      var state = <String, Object?>{};
      try {
        state = jsonDecode(await file.readAsString()) as Map<String, Object?>;
      } on Object {
        // None yet, or cut short by a kill: start over.
      }
      if (failure != null) {
        state = {
          ...state,
          'failure': failure.$1.name,
          'failureBuild': failure.$2,
        };
      }
      // The device installed that build, or a later one, since.
      if ((state['failureBuild'] as int? ?? 0) <= build) {
        state
          ..remove('failure')
          ..remove('failureBuild');
      }
      final version = info['versionName'] as String? ?? '';
      final params = {
        'p_install_id': await _installId(info),
        'p_folder': folder ?? info['packageName'],
        'p_build': build,
        // The SQL refuses any other, which would drop the whole check-in.
        'p_semver': RegExp(r'^[0-9A-Za-z.+_-]{1,64}$').hasMatch(version)
            ? version
            : null,
        'p_android_sdk': info['sdk'],
        'p_failure': state['failure'],
        'p_failure_build': state['failureBuild'],
      };
      final sent = jsonEncode(params);
      final now = DateTime.now().millisecondsSinceEpoch;
      // abs(): the clock may have been set back.
      final since = (now - (state['at'] as int? ?? 0)).abs();
      if (sent == state['sent'] && since < Duration.millisecondsPerHour) return;
      // Noted before the call: the attempt starts the hour, as a full table
      // or a missing migration fails every time, and a failure stays here
      // until an update gets past it. Through a copy renamed over it, so a
      // kill mid-write never loses one.
      final copy = File('${file.path}.tmp');
      await copy.writeAsString(
        jsonEncode({...state, 'at': now, 'sent': sent}),
        flush: true,
      );
      await copy.rename(file.path);
      await client
          .rpc<void>('app_distribution_check_in', params: params)
          .timeout(_timeout);
    } on Object catch (e) {
      debugPrint('supabase_app_distribution: check-in failed: $e');
    }
  }
}

/// How often a download touches its lock; one left untouched three times as
/// long is taken over. Package-internal, hidden from the export: tests
/// shorten it.
@visibleForTesting
Duration lockHeartbeat = const Duration(seconds: 15);

/// Each distribution whose [SupabaseAppDistribution.download] or
/// [SupabaseAppDistribution.install] is called, for
/// `UpdateGate.allowLaterWhileDownloading`; package-internal, hidden from the
/// export.
final updateStarts = StreamController<SupabaseAppDistribution>.broadcast();

/// Where `UpdateGate.askToReopen` keeps its answer; package-internal, hidden
/// from the export.
Future<File> reopenAnswer(SupabaseAppDistribution d) async => File(
  '${(await d._info)['noBackupDir']}/supabase_app_distribution_reopen_asked',
);

/// Reports that `UpdateGate` could not install [release] because of [error],
/// when [d] reports check-ins; package-internal, hidden from the export.
///
/// shortcut: only the gate reports failures, as `install()` does not know
/// the build; give apps with their own UI a public call when one asks.
void reportFailure(
  SupabaseAppDistribution d,
  ReleaseManifest release,
  Object error,
) {
  try {
    if (error is UpdateException && d.reportCheckIns) {
      d._checkIn((error.failure, release.build));
    }
  } on Object {
    // A fake in the app's own tests, with nothing to report with.
  }
}

/// Whether the device's network is metered, such as mobile data, or there is
/// none, for `UpdateGate.autoUpdate`; package-internal, hidden from the
/// export. `true` when the plugin cannot tell.
Future<bool> isNetworkMetered() => _ask('isNetworkMetered', orElse: true);

/// Whether Android will install the next update without its confirmation
/// ("Silent updates" in docs/in-app-updates.md), for `UpdateGate.autoUpdate`;
/// package-internal, hidden from the export. `false` when the plugin cannot
/// tell.
Future<bool> canUpdateSilently() => _ask('canUpdateSilently', orElse: false);

/// What [installSilently] throws when Android would have asked to confirm the
/// update, or, from [SupabaseAppDistribution.installInBackground], when the
/// app is in use: the plugin dropped it instead. Package-internal, hidden from
/// the export.
class NeedsConfirmation implements Exception {
  /// Creates the exception.
  const NeedsConfirmation();
}

final _silentOnly = Object();
final _background = Object();
final _ignoreForegroundService = Object();

/// [SupabaseAppDistribution.install] for `UpdateGate.autoUpdate`, except that
/// an update Android would ask to confirm is dropped and [NeedsConfirmation]
/// thrown; package-internal, hidden from the export.
// Through a zone, not a parameter: install()'s signature is public, and
// hand-written fakes implement it.
Future<void> installSilently(SupabaseAppDistribution d, File apk) =>
    runZoned(() => d.install(apk), zoneValues: {_silentOnly: true});

Future<bool> _ask(String method, {required bool orElse}) async {
  try {
    return await SupabaseAppDistribution._channel.invokeMethod<bool>(method) ??
        orElse;
  } on Exception {
    return orElse; // No plugin, as outside Android or in a widget test.
  }
}
