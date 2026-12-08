import 'dart:io';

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

/// A [tool] of the Android SDK build-tools (`apksigner`, `aapt2`), preferring
/// the newest build-tools.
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

  final name = !Platform.isWindows
      ? tool
      : tool == 'apksigner'
      ? '$tool.bat'
      : '$tool.exe';
  for (final root in roots) {
    final tools = Directory('$root/build-tools');
    if (!tools.existsSync()) continue;
    // Numeric order by major: as text, `9.0.0` would beat `37.0.0`.
    final versions = tools.listSync().whereType<Directory>().toList()
      ..sort((a, b) => _major(b.path).compareTo(_major(a.path)));
    for (final version in versions) {
      final file = File('${version.path}/$name');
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

Map<String, String> _withJava(Map<String, String> environment, String java) {
  final env = {...environment};
  if (java == 'java' || java == 'java.exe') {
    // The Java on PATH works: drop a JAVA_HOME that may point elsewhere.
    env['JAVA_HOME'] = '';
    return env;
  }
  final bin = File(java).absolute.parent;
  env['JAVA_HOME'] = bin.parent.path;
  // The Unix apksigner launcher calls `java` from PATH and ignores JAVA_HOME.
  final pathKey = env.keys.firstWhere(
    (k) => k.toUpperCase() == 'PATH',
    orElse: () => 'PATH',
  );
  env[pathKey] =
      '${bin.path}${Platform.isWindows ? ';' : ':'}${env[pathKey] ?? ''}';
  return env;
}

Future<bool> _runs(String java) async {
  try {
    return (await Process.run(java, ['-version'])).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// An environment where apksigner finds a working Java: JAVA_HOME, PATH, or
/// the JDK Flutter uses (Android Studio's), only for that subprocess.
Future<Map<String, String>> _apksignerEnvironment(
  Map<String, String> environment,
) async {
  final javaHome = environment['JAVA_HOME'] ?? '';
  final name = Platform.isWindows ? 'java.exe' : 'java';
  for (final java in [if (javaHome.isNotEmpty) '$javaHome/bin/$name', name]) {
    if (await _runs(java)) return _withJava(environment, java);
  }
  try {
    final doctor = await Process.run('flutter', [
      'doctor',
      '-v',
    ], runInShell: true);
    final java = javaFromFlutterDoctor('${doctor.stdout}');
    if (java != null && File(java).existsSync() && await _runs(java)) {
      return _withJava(environment, java);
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
  final apksigner = findBuildTool(appRoot, environment, 'apksigner');
  if (apksigner == null) {
    throw const BuildToolUnavailable('apksigner not found. $_sdkHint');
  }
  final result = await Process.run(
    apksigner,
    ['verify', '--print-certs', apk.path],
    environment: await _apksignerEnvironment(environment),
    runInShell: true,
  );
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
/// `aapt2 dump badging`, or `null` when the output has none.
({String package, int versionCode})? parseBadging(String output) {
  final line = RegExp(r'^package:.*$', multiLine: true).firstMatch(output)?[0];
  if (line == null) return null;
  final name = RegExp(r"\bname='([^']+)'").firstMatch(line)?[1];
  final code = RegExp(r"\bversionCode='(\d+)'").firstMatch(line)?[1];
  return name == null || code == null
      ? null
      : (package: name, versionCode: int.parse(code));
}

/// The package name and versionCode of [apk], read with aapt2 from the same
/// build-tools as apksigner (aapt2 is native: no Java needed).
Future<({String package, int versionCode})> readApkBadging(
  File apk, {
  required String appRoot,
  required Map<String, String> environment,
}) async {
  final aapt2 = findBuildTool(appRoot, environment, 'aapt2');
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
/// the folder is the applicationId, so the package must be the same.
String? explainApkMismatch({
  required ({String package, int versionCode}) badging,
  required int? build,
  required String folder,
  required bool folderFromGradle,
}) {
  if (build != null && badging.versionCode != build) {
    return 'The APK has versionCode ${badging.versionCode}, but this publish '
        'is build $build.\nDevices would install it, still report '
        '${badging.versionCode}, and be offered the same update forever\n'
        '(with a forced update, the blocking screen would never clear).\n'
        'Either the APK is stale (--apk or --no-build on an older build, or '
        'an apk_path\nthe build_command did not rebuild, such as another '
        'flavor), or the build_command\nsets its own --build-number. Build it '
        'so it carries +$build from pubspec.yaml.';
  }
  if (folderFromGradle && badging.package != folder) {
    return 'The APK is ${badging.package}, but the applicationId in '
        'android/app/build.gradle(.kts)\nis $folder, the folder it would be '
        'published to. The app looks for its releases\nunder its own package '
        'name, so it would never see this one. Publish the right APK,\nor set '
        '`folder:` under `supabase_app_distribution:` in pubspec.yaml.';
  }
  return null;
}
