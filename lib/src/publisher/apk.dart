import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'project.dart';

/// An Android build tool (apksigner, aapt2) cannot run on this machine, as
/// opposed to an APK it rejects.
class BuildToolUnavailable implements Exception {
  /// Creates the exception with its [message].
  const BuildToolUnavailable(this.message);

  /// What is missing and how to provide it.
  final String message;

  @override
  String toString() => message;
}

/// A certificate fingerprint as lowercase hex without separators.
///
/// apksigner prints `ab12cd…` while keytool and docs write `AB:12:CD:…`: the
/// same value, which a raw text comparison would call different.
String normalizeFingerprint(String raw) =>
    raw.replaceAll(RegExp('[^0-9a-fA-F]'), '').toLowerCase();

/// Why the APK must not be published with the [found] signing key, or `null`
/// when it matches the [pinned] one. [pinSource] says where the pin came from.
String? explainSigningMismatch({
  required String pinned,
  required String found,
  required String pinSource,
}) {
  if (normalizeFingerprint(pinned) == normalizeFingerprint(found)) return null;
  return 'The APK is signed with a DIFFERENT key from the installed apps.\n'
      '  expected: ${normalizeFingerprint(pinned)} ($pinSource)\n'
      '  in APK:   ${normalizeFingerprint(found)}\n\n'
      'Publishing it breaks every update: Android refuses the replacement with\n'
      'INSTALL_FAILED_UPDATE_INCOMPATIBLE, and each user would have to\n'
      'uninstall the app by hand. There is no remote fix.\n\n'
      'The usual cause is a release build without the release keystore, which\n'
      'makes Gradle fall back to the debug key. Build again with the original\n'
      'keystore. Only if every device is being moved to a new key on purpose\n'
      '(each one reinstalls by hand), rerun with --allow-new-signing-key.';
}

/// A [tool] of the Android SDK build-tools (such as `aapt2` or
/// `lib/apksigner.jar`), preferring the newest build-tools.
///
/// Looks in `ANDROID_SDK_ROOT`, `ANDROID_HOME` and the `sdk.dir` of
/// `android/local.properties`, which Flutter writes in every checkout that
/// has built once.
String? findBuildTool(
  String appRoot,
  Map<String, String> environment,
  String tool,
) {
  final roots = [
    for (final key in ['ANDROID_SDK_ROOT', 'ANDROID_HOME'])
      if ((environment[key] ?? '').isNotEmpty) environment[key]!,
  ];
  final local = File('$appRoot/android/local.properties');
  if (local.existsSync()) {
    // Java properties escape the backslash of Windows paths.
    final sdk = parseDotEnv(
      local.readAsStringSync(),
    )['sdk.dir']?.replaceAll(r'\\', r'\');
    if (sdk != null && sdk.isNotEmpty) roots.add(sdk);
  }

  for (final root in roots) {
    final tools = Directory('$root/build-tools');
    if (!tools.existsSync()) continue;
    // Numeric order by major: as text, `9.0.0` would beat `37.0.0`.
    final versions = tools.listSync().whereType<Directory>().toList()
      ..sort((a, b) => _major(b.path).compareTo(_major(a.path)));
    for (final version in versions) {
      final file = File('${version.path}/$tool');
      if (file.existsSync()) return file.path;
    }
  }
  return null;
}

int _major(String path) =>
    int.tryParse(path.split(RegExp(r'[/\\]')).last.split('.').first) ?? 0;

/// The Java that `flutter doctor -v` reports, which may be Android Studio's
/// bundled JDK.
String? javaFromFlutterDoctor(String output) => RegExp(
  r'Java binary at:\s*([^\r\n]+)',
).firstMatch(output)?.group(1)?.trim();

Future<bool> _runs(String java) async {
  try {
    return (await Process.run(java, ['-version'])).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// A Java that runs apksigner: JAVA_HOME's, the one on PATH, or the JDK
/// Flutter uses (Android Studio's).
Future<String> _java(Map<String, String> environment) async {
  final javaHome = environment['JAVA_HOME'] ?? '';
  final name = Platform.isWindows ? 'java.exe' : 'java';
  for (final java in [if (javaHome.isNotEmpty) '$javaHome/bin/$name', name]) {
    if (await _runs(java)) return java;
  }
  try {
    final doctor = await Process.run('flutter', [
      'doctor',
      '-v',
    ], runInShell: true);
    final java = javaFromFlutterDoctor('${doctor.stdout}');
    if (java != null && File(java).existsSync() && await _runs(java)) {
      return java;
    }
  } on ProcessException {
    // Falls through to the explanation below.
  }
  throw const BuildToolUnavailable(
    'No Java to run apksigner: set JAVA_HOME to a JDK or put java on PATH.\n'
    '`flutter doctor -v` shows the JDK the build uses.',
  );
}

/// The SHA-256 of the certificate that signed [apk], lowercase hex.
///
/// Uses apksigner, not `keytool -printcert -jarfile`: modern AGP signs with v2
/// and v3 only, and keytool reads only v1 (JAR) signatures, so on a current
/// APK it prints nothing instead of a fingerprint.
Future<String> readSigningCert(
  File apk, {
  required String appRoot,
  required Map<String, String> environment,
}) async {
  // The jar, not the apksigner launcher: on Windows that is a .bat, which
  // only runs through cmd, and cmd splits paths with spaces or "&".
  final apksigner = findBuildTool(appRoot, environment, 'lib/apksigner.jar');
  if (apksigner == null) {
    throw const BuildToolUnavailable('apksigner not found. $_sdkHint');
  }
  final result = await Process.run(await _java(environment), [
    '-jar',
    apksigner,
    'verify',
    '--print-certs',
    apk.path,
  ]);
  final output = '${result.stdout}\n${result.stderr}';
  final digest = RegExp(
    r'certificate SHA-256 digest:\s*([0-9a-fA-F]{64})',
  ).firstMatch(output);
  if (result.exitCode != 0 || digest == null) {
    throw PublishException(
      'apksigner could not read the signature of ${apk.path} '
      '(exit ${result.exitCode}).\nAn unsigned APK installs nowhere: check '
      'that the build finished.\n${cut(output)}',
    );
  }
  return digest[1]!.toLowerCase();
}

const _sdkHint =
    'It ships with the Android SDK, in build-tools/<version>/;\npoint '
    'ANDROID_HOME (or ANDROID_SDK_ROOT) at the SDK, or build once so Flutter\n'
    'writes sdk.dir to android/local.properties.';

/// The package name and versionCode on the `package:` line of
/// `aapt2 dump badging`, with the minSdk of its `sdkVersion:` line (`null`
/// without one), or `null` when the output has no package line.
({String package, int versionCode, int? minSdk})? parseBadging(String output) {
  final line = RegExp(r'^package:.*$', multiLine: true).firstMatch(output)?[0];
  if (line == null) return null;
  final name = RegExp(r"\bname='([^']+)'").firstMatch(line)?[1];
  final code = RegExp(r"\bversionCode='(\d+)'").firstMatch(line)?[1];
  // A preview SDK's codename is no number: unknown.
  final sdk = RegExp(
    r"^sdkVersion:'(\d+)'",
    multiLine: true,
  ).firstMatch(output)?[1];
  return name == null || code == null
      ? null
      : (
          package: name,
          versionCode: int.parse(code),
          minSdk: sdk == null ? null : int.parse(sdk),
        );
}

/// The package name, versionCode and minSdk of [apk], read with aapt2 from
/// the same build-tools as apksigner (aapt2 is native: no Java needed).
Future<({String package, int versionCode, int? minSdk})> readApkBadging(
  File apk, {
  required String appRoot,
  required Map<String, String> environment,
}) async {
  final aapt2 = findBuildTool(
    appRoot,
    environment,
    Platform.isWindows ? 'aapt2.exe' : 'aapt2',
  );
  if (aapt2 == null) {
    throw const BuildToolUnavailable('aapt2 not found. $_sdkHint');
  }
  final ProcessResult result;
  try {
    result = await Process.run(aapt2, ['dump', 'badging', apk.path]);
  } on ProcessException catch (e) {
    throw BuildToolUnavailable('aapt2 at $aapt2 could not run: ${e.message}');
  }
  final badging = parseBadging('${result.stdout}');
  if (result.exitCode != 0 || badging == null) {
    throw PublishException(
      'aapt2 could not read ${apk.path} (exit ${result.exitCode}): check that '
      'the build finished.\n${cut('${result.stderr}\n${result.stdout}')}',
    );
  }
  return badging;
}

/// Why [badging] does not fit the release being published, or `null` when it
/// does. A null [build] skips the versionCode check; [folderFromGradle] means
/// the folder is the applicationId, so the package must be the same, as it
/// must be [publishedPackage], the package of the release in the folder.
String? explainApkMismatch({
  required ({String package, int versionCode, int? minSdk}) badging,
  required int? build,
  required String folder,
  required bool folderFromGradle,
  String? publishedPackage,
}) {
  if (build != null && badging.versionCode != build) {
    return 'The APK has versionCode ${badging.versionCode}, but this publish '
        'is build $build.\nDevices would install it, still report '
        '${badging.versionCode}, and be offered the same update forever\n'
        '(with a forced update, the blocking screen would never clear).\n'
        'Either the APK is stale (--apk or --no-build on an older build, or '
        'an apk_path\nthe build_command did not rebuild, such as another '
        'flavor), or the build_command\nsets its own --build-number, or splits '
        'per ABI without -Pforce-version-code-ignoring-abi=true\n(Flutter then '
        'adds 1000 x the ABI code). Build it so it carries +$build from '
        'pubspec.yaml.';
  }
  if (folderFromGradle && badging.package != folder) {
    return 'The APK is ${badging.package}, but the applicationId in '
        'android/app/build.gradle(.kts)\nis $folder, the folder it would be '
        'published to. The app looks for its releases\nunder its own package '
        'name, so it would never see this one. Publish the right APK,\nor set '
        '`folder:` under `supabase_app_distribution:` in pubspec.yaml.';
  }
  if (publishedPackage != null && badging.package != publishedPackage) {
    return 'The APK is ${badging.package}, but the release published to '
        '$folder is\n$publishedPackage. The installed apps would download it '
        'and fail to install it, as\nthey only install their own package '
        '(with a forced update, none could be used).\nPublish the APK of '
        '$publishedPackage (with flavors, its own --apk or apk_path),\nor '
        'publish this one to another `folder:` under '
        '`supabase_app_distribution:`.';
  }
  return null;
}

/// The text of the [name] entry of the zip [file], such as a file an APK
/// carries, or `null` when it has none.
///
/// Reads only the end of the file, its central directory and that entry: an
/// APK of 100 MB is not loaded in RAM. Fails closed: a directory it cannot
/// walk to its end (ZIP64, damaged) throws instead of reading as no entry.
Future<String?> readZipText(File file, String name) async {
  final zip = await file.open();
  PublishException unreadable() => PublishException(
    '${file.path}: its zip directory cannot be read (ZIP64 or damaged), so '
    'its $name\nwas not checked.',
  );
  try {
    final size = await zip.length();
    Future<Uint8List> read(int position, int length) async {
      // Never past the end: a damaged size must not allocate gigabytes.
      if (position < 0 || length < 0 || position + length > size) {
        throw unreadable();
      }
      await zip.setPosition(position);
      return zip.read(length);
    }

    int u16(Uint8List b, int at) =>
        ByteData.sublistView(b).getUint16(at, Endian.little);
    int u32(Uint8List b, int at) =>
        ByteData.sublistView(b).getUint32(at, Endian.little);

    // The end of central directory record closes the file, followed only by
    // the comment (up to 64 KB) whose length it states.
    final tail = await read(max(0, size - 22 - 0xffff), min(size, 22 + 0xffff));
    var end = tail.length - 22;
    while (end >= 0 &&
        (u32(tail, end) != 0x06054b50 ||
            end + 22 + u16(tail, end + 20) != tail.length)) {
      end--;
    }
    if (end < 0) {
      throw PublishException('${file.path} is not an APK (not a zip file).');
    }
    // ZIP64 puts 0xffff… in these fields and the real values elsewhere.
    const zip64 = 0xffffffff;
    final directorySize = u32(tail, end + 12);
    final directoryOffset = u32(tail, end + 16);
    if (u16(tail, end + 10) == 0xffff ||
        directorySize == zip64 ||
        directoryOffset == zip64) {
      throw unreadable();
    }
    final directory = await read(directoryOffset, directorySize);
    // Each entry: a 46-byte header, then its name, extra field and comment.
    var at = 0;
    while (at < directory.length) {
      if (u32(directory, at) != 0x02014b50) throw unreadable();
      final compressed = u32(directory, at + 20);
      final length = u32(directory, at + 24);
      final offset = u32(directory, at + 42);
      if (compressed == zip64 || length == zip64 || offset == zip64) {
        throw unreadable();
      }
      final nameEnd = at + 46 + u16(directory, at + 28);
      final entry = utf8.decode(
        directory.sublist(at + 46, nameEnd),
        allowMalformed: true,
      );
      if (entry == name) {
        // The data follows the local header, whose name and extra field may
        // differ in length from the central directory's; with a data
        // descriptor, its sizes are 0, so the directory's are used.
        final local = await read(offset, 30);
        final data = await read(
          offset + 30 + u16(local, 26) + u16(local, 28),
          compressed,
        );
        final bytes = switch (u16(directory, at + 10)) {
          0 => data,
          8 => ZLibDecoder(raw: true).convert(data),
          final method => throw PublishException(
            '${file.path}: $name is compressed with method $method, which '
            'cannot be checked.',
          ),
        };
        if (bytes.length != length) throw unreadable();
        return utf8.decode(bytes, allowMalformed: true);
      }
      at = nameEnd + u16(directory, at + 30) + u16(directory, at + 32);
    }
    if (directory.isEmpty || at != directory.length) throw unreadable();
    return null;
  } on RangeError {
    throw unreadable();
  } on FormatException {
    throw unreadable();
  } finally {
    await zip.close();
  }
}
