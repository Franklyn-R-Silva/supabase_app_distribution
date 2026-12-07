import 'dart:io';

import 'project.dart';

/// apksigner cannot run on this machine (no Android SDK or no Java), as
/// opposed to an APK it rejects.
class ApksignerUnavailable implements Exception {
  /// Creates the exception with its [message].
  const ApksignerUnavailable(this.message);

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

/// The apksigner of the Android SDK, preferring the newest build-tools.
///
/// Looks in `ANDROID_SDK_ROOT`, `ANDROID_HOME` and the `sdk.dir` of
/// `android/local.properties`, which Flutter writes in every checkout that
/// has built once.
String? findApksigner(String appRoot, Map<String, String> environment) {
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

  final name = Platform.isWindows ? 'apksigner.bat' : 'apksigner';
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
  throw const ApksignerUnavailable(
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
  final apksigner = findApksigner(appRoot, environment);
  if (apksigner == null) {
    throw const ApksignerUnavailable(
      'apksigner not found. It ships with the Android SDK, in '
      'build-tools/<version>/;\npoint ANDROID_HOME (or ANDROID_SDK_ROOT) at '
      'the SDK, or build once so Flutter\nwrites sdk.dir to '
      'android/local.properties.',
    );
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
