import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:yaml/yaml.dart';

import '../release_manifest.dart';
import 'project.dart';
import 'apk.dart';
import 'storage.dart';

/// Runs a shell command line, such as the build; returns its exit code.
typedef CommandRunner = Future<int> Function(String commandLine);

/// Where `flutter build apk --release` leaves the APK.
const String defaultApkPath = 'build/app/outputs/flutter-apk/app-release.apk';

// What `--split-per-abi` builds; the first is also the top-level APK, the one
// apps without per-ABI support download.
const _abis = ['arm64-v8a', 'armeabi-v7a', 'x86_64'];

const _flags = {
  '--dry-run',
  '--no-build',
  '--mandatory',
  '--allow-new-signing-key',
  '--yes',
  '--split-per-abi',
  '--no-notify',
  '--private-channels',
  '--help',
};
const _options = {
  '--apk',
  '--notes',
  '--min-build',
  '--bucket',
  '--keep',
  '--rollout',
  '--channel',
  '--from',
  '--to',
};

// What each command takes besides --help and --bucket.
const _commands = {
  'init': {'--private-channels'},
  'link': <String>{},
  'prune': {'--dry-run', '--yes', '--keep'},
  // `rollout 50` is read as --rollout 50.
  'rollout': {'--dry-run', '--rollout', '--no-notify'},
  'promote': {'--dry-run', '--no-notify', '--from'},
  'halt': {'--dry-run'},
  'rollback': {'--dry-run', '--to', '--no-notify'},
  'status': <String>{},
};

/// The usage printed by `--help`.
const String usage = '''
Builds, versions and publishes the Android release APK to Supabase Storage.

Usage, from the root of the Flutter app:
  dart run supabase_app_distribution [options]   build and publish
  dart run supabase_app_distribution init [--private-channels]
                                                 set up the bucket and the SQL
                                                 (and the private bucket and
                                                 testers of private channels)
  dart run supabase_app_distribution prune --keep <n> [--dry-run] [--yes]
                                                 delete all but the newest n
                                                 builds and the one latest.json
                                                 points at
  dart run supabase_app_distribution link        print the published APK's link
  dart run supabase_app_distribution rollout <percent> [--dry-run]
                                                 raise the staged rollout
  dart run supabase_app_distribution promote [--dry-run]
                                                 give it to every device (as
                                                 rollout 100)
  dart run supabase_app_distribution promote --from <channel> [--dry-run]
                                                 point latest.json at the
                                                 channel's release: the same
                                                 APK, nothing uploaded
  dart run supabase_app_distribution halt [--dry-run]
                                                 stop it; devices that
                                                 installed it keep it
  dart run supabase_app_distribution rollback --to <build> [--dry-run]
                                                 point latest.json back at an
                                                 earlier build (without --to,
                                                 list them); devices that
                                                 installed the newer one keep
                                                 it
  dart run supabase_app_distribution status      which build the devices run
                                                 and which updates failed
                                                 (apps with reportCheckIns)

Options:
  --dry-run                Check and print everything; build, edit and upload
                           nothing.
  --no-build               Publish the APK already built (no build bump).
  --apk <path>             Publish this APK (implies --no-build).
  --notes <text>           Release notes (default: the CHANGELOG.md section of
                           the version).
  --mandatory              Every older build must update (minSupportedBuild =
                           this build).
  --min-build <n>          Builds below n must update.
  --rollout <percent>      Staged rollout: only this share of devices (1-99)
                           gets the release, through candidate.json;
                           latest.json stays.
  --channel <name>         Publish to a release channel, such as beta: moves
                           channels/<name>/latest.json, which only apps set to
                           that channel read; latest.json stays. With
                           private_channels, <name>/<folder>/latest.json in
                           the private bucket, for its testers only.
  --bucket <name>          Storage bucket (default: downloads_app).
  --allow-new-signing-key  Publish an APK signed with another key: every
                           installed app has to be reinstalled by hand.
  --split-per-abi          Build and publish one APK per ABI; each device
                           downloads only its own.
  --no-notify              Send no Realtime notice to the apps that listen
                           for releases (a publish, rollout, promote and
                           rollback send one).
  --keep <n>               prune: how many of the newest builds stay (2 or
                           more).
  --to <build>             rollback: the build latest.json goes back to.
  --yes                    prune: delete without asking.
  -h, --help               This help.

Settings (environment variables, or .env in the app root):
  SUPABASE_URL
  SUPABASE_ANON_KEY (the publishable key, sb_publishable_...),
  SUPABASE_PUBLISHER_EMAIL, SUPABASE_PUBLISHER_PASSWORD
  or SUPABASE_SERVICE_ROLE_KEY (the secret key, sb_secret_...)

Optional, in pubspec.yaml:
  supabase_app_distribution:
    bucket: downloads_app
    folder: com.example.app     # default: the Android applicationId
    signing_sha256: <sha-256>   # the published release's key is checked too
    build_command: flutter build apk --release
    apk_path: build/app/outputs/flutter-apk/app-release.apk
    prune_keep: 5               # prune after every publish (default: off)
    split_per_abi: true         # as --split-per-abi
    private_channels: true      # --channel publishes to the private bucket

Docs: https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/publishing.md
''';

/// Splits [args] into the command, flags and options, refusing anything
/// unknown: a typo such as `--dryrun` must not publish for real.
({String? command, Set<String> flags, Map<String, String> options})
parseArguments(List<String> args) {
  String? command;
  final flags = <String>{};
  final options = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '-h') {
      flags.add('--help');
    } else if (!arg.startsWith('--')) {
      if (command == 'rollout' && !options.containsKey('--rollout')) {
        options['--rollout'] = arg;
      } else if (command != null || !_commands.containsKey(arg)) {
        throw FormatException('Unexpected argument "$arg".');
      } else {
        command = arg;
      }
    } else {
      final eq = arg.indexOf('=');
      final name = eq < 0 ? arg : arg.substring(0, eq);
      if (eq < 0 && _flags.contains(name)) {
        flags.add(name);
      } else if (!_options.contains(name)) {
        throw FormatException('Unknown option "$name".');
      } else if (eq >= 0) {
        options[name] = arg.substring(eq + 1);
      } else if (i + 1 < args.length) {
        options[name] = args[++i];
      } else {
        throw FormatException('$name needs a value.');
      }
    }
  }
  if (command != null) {
    final allowed = {'--help', '--bucket', ..._commands[command]!};
    final extra = {...flags, ...options.keys}.difference(allowed);
    if (extra.isNotEmpty) {
      throw FormatException('$command does not take ${extra.join(', ')}.');
    }
  } else {
    // `--keep 3` without `prune` must not build and publish.
    final extra = [
      ...flags,
      ...options.keys,
    ].where({'--keep', '--yes'}.contains);
    if (extra.isNotEmpty) {
      throw FormatException('${extra.join(', ')} only go with prune.');
    }
    // run() promotes on any --from, so without `promote` it is refused, not
    // taken as one.
    if (options.containsKey('--from')) {
      throw const FormatException('--from only goes with promote.');
    }
    // Nor would `--to 12` without `rollback` publish.
    if (options.containsKey('--to')) {
      throw const FormatException('--to only goes with rollback.');
    }
    if (options.containsKey('--rollout') && options.containsKey('--channel')) {
      throw const FormatException(
        '--rollout does not go with --channel: a channel has no staged '
        'rollout of its own (not yet).\nPublish to it without --rollout.',
      );
    }
    if (options.containsKey('--rollout') &&
        (flags.contains('--mandatory') || options.containsKey('--min-build'))) {
      throw const FormatException(
        '--rollout does not go with --mandatory or --min-build: a required '
        'update has to reach every device, so publish it without --rollout.',
      );
    }
  }
  return (command: command, flags: flags, options: options);
}

/// `dart run supabase_app_distribution`: publishes the app at [root], sets it
/// up with `init`, deletes old builds with `prune`, prints the install link
/// with `link`, raises, promotes or halts a staged rollout with `rollout`,
/// `promote` and `halt`, or moves latest.json back with `rollback`.
class Publisher {
  /// A publisher for the app at [root] (default: the current directory).
  ///
  /// The other parameters replace the real environment, output, build
  /// ([runCommand]), apksigner ([signingCert]), aapt2 ([apkBadging]) and
  /// package location ([packageRoot]) in tests, and [readLine] the
  /// terminal input that answers prune's question.
  Publisher({
    String? root,
    Map<String, String>? environment,
    StringSink? out,
    StringSink? err,
    CommandRunner? runCommand,
    Future<String> Function(File apk)? signingCert,
    Future<({String package, int versionCode, int? minSdk})> Function(File apk)?
    apkBadging,
    String? packageRoot,
    String? Function()? readLine,
  }) : root = root ?? Directory.current.path,
       environment = environment ?? Platform.environment,
       out = out ?? stdout,
       err = err ?? stderr,
       _run = runCommand ?? runCommandLine,
       _signingCert = signingCert,
       _apkBadging = apkBadging,
       _packageRoot = packageRoot,
       // No terminal (CI, a pipe): no answer rather than waiting or EOF.
       _readLine =
           readLine ?? (() => stdin.hasTerminal ? stdin.readLineSync() : null);

  /// The root of the Flutter app.
  final String root;

  /// The environment variables, which win over `.env`.
  final Map<String, String> environment;

  /// Where progress goes.
  final StringSink out;

  /// Where errors go.
  final StringSink err;

  final CommandRunner _run;
  final Future<String> Function(File apk)? _signingCert;
  final Future<({String package, int versionCode, int? minSdk})> Function(
    File apk,
  )?
  _apkBadging;
  final String? _packageRoot;
  final String? Function() _readLine;

  /// Runs the command line; returns the exit code.
  Future<int> run(List<String> args) async {
    final ({String? command, Set<String> flags, Map<String, String> options})
    parsed;
    try {
      parsed = parseArguments(args);
    } on FormatException catch (e) {
      err.writeln('${e.message}\nRun with --help for the usage.');
      return 64;
    }
    if (parsed.flags.contains('--help')) {
      out.write(usage);
      return 0;
    }
    try {
      if (parsed.command == 'init') {
        await _init(parsed.flags, parsed.options);
      } else if (parsed.command == 'prune') {
        await _pruneCommand(parsed.flags, parsed.options);
      } else if (parsed.command == 'link') {
        await _link(parsed.options);
      } else if (parsed.command == 'status') {
        await _status(parsed.options);
      } else if (parsed.command == 'rollback') {
        await _rollback(parsed.flags, parsed.options);
      } else if (parsed.options['--from'] != null) {
        await _promoteFrom(parsed.flags, parsed.options);
      } else if (parsed.command != null) {
        await _rollout(parsed.command!, parsed.flags, parsed.options);
      } else {
        await _publish(parsed.flags, parsed.options);
      }
      return 0;
    } on PublishException catch (e) {
      err.writeln('\nerror: ${e.message}');
      return 1;
    }
  }

  Future<void> _publish(Set<String> flags, Map<String, String> options) async {
    final dryRun = flags.contains('--dry-run');
    final building = !flags.contains('--no-build') && options['--apk'] == null;
    final app = _loadApp(options, refuseBundledSecrets: !dryRun);
    final split =
        flags.contains('--split-per-abi') ||
        app.config['split_per_abi'] == 'true';
    if (split && (options['--apk'] ?? app.config['apk_path']) != null) {
      throw const PublishException(
        '--apk and apk_path name one APK, and --split-per-abi (or '
        'split_per_abi in pubspec.yaml) reads one per ABI from\n'
        'build/app/outputs/flutter-apk/app-<abi>-release.apk: drop one of '
        'them.',
      );
    }
    final folder = app.config['folder'] ?? _applicationId();
    _checkName(folder, 'folder', allowSlash: true);
    final url = _url(app.settings, app.dotEnvKeys);
    // Credentials are checked before the build: finding them missing after
    // minutes of Gradle wastes the build. A dry run needs none, but uses them
    // when set: only a publisher can list the builds the number goes above.
    AuthMode? auth;
    try {
      auth = chooseAuth(app.settings, app.dotEnvKeys);
    } on PublishException {
      if (!dryRun) rethrow;
    }
    final local = readPubspecVersion(app.pubspec);
    final minBuild = _positiveInt(options['--min-build'], '--min-build');
    final rollout = _positiveInt(options['--rollout'], '--rollout');
    if (rollout != null && rollout > 99) {
      throw const PublishException(
        '--rollout takes 1 to 99: at 100 every device gets it, so publish '
        'without --rollout.',
      );
    }
    final channel = options['--channel'];
    if (channel != null) _checkChannel(channel);
    final privateChannels = app.config['private_channels'] == 'true';
    // A private channel's APK and pointer go to the private bucket, under
    // the channel's folder.
    final private = channel != null && privateChannels;
    final base = private
        ? StorageLayout.privateFolder(folder, channel)
        : folder;
    // Where this publish sends devices: everyone, a staged rollout, or the
    // testers of a channel.
    final pointer = private
        ? StorageLayout.latest(base)
        : channel != null
        ? StorageLayout.channel(folder, channel)
        : rollout == null
        ? StorageLayout.latest(folder)
        : StorageLayout.candidate(folder);
    final pointerName = pointer.substring(base.length + 1);
    final pruneKeep = _positiveInt(app.config['prune_keep'], 'prune_keep');
    if (pruneKeep == 1) {
      throw const PublishException(
        'prune_keep must be 2 or more: devices may read the previous '
        'latest.json from the CDN for up to 60 s after a publish, and its '
        'build must still be there.',
      );
    }

    final storage = Storage(url, app.bucket, out);
    // With private channels, also read for their build numbers.
    final privateStorage = privateChannels
        ? Storage(url, StorageLayout.privateBucket(app.bucket), out)
        : null;
    final target = private ? privateStorage! : storage;
    String link(String object) =>
        private ? target.authenticatedUrl(object) : target.publicUrl(object);
    try {
      if (auth != null) await _signIn(storage, auth, app.settings);
      privateStorage?.useCredentialsOf(storage);
      var published = await _published(storage, folder, signedIn: auth != null);
      final semver = local.semver;

      // Every build folder counts, not only the one latest.json names: after
      // a rollback, a deleted latest.json or a publish that stopped after
      // uploading, a higher one holds files devices may have installed. So
      // do every private channel's: all channels share one sequence. Each
      // with the bucket and folder its release.json is in.
      final builds = auth == null
          ? null
          : ([
              for (final b in await _builds(storage, folder))
                (path: b.path, build: b.build, at: storage, base: folder),
              if (privateStorage != null)
                for (final c in await privateStorage.list(''))
                  if (c.size == null)
                    for (final b in await _builds(
                      privateStorage,
                      StorageLayout.privateFolder(folder, c.name),
                    ))
                      (
                        path: b.path,
                        build: b.build,
                        at: privateStorage,
                        base: StorageLayout.privateFolder(folder, c.name),
                      ),
            ]..sort((a, b) => b.build.compareTo(a.build)));
      final newest = builds?.firstOrNull;
      // latest.json deleted: the newest release.json, a private channel's
      // too, still has the signing pin and the forced update, which must not
      // be dropped.
      for (final b in [if (published == null) ...?builds]) {
        final path = '${b.base}/${b.path}/release.json';
        // None in a publish that stopped before writing it.
        final text = await b.at.readPublic(path, signedIn: true);
        if (text == null) continue;
        try {
          published = ReleaseManifest.decode(text);
        } on FormatException catch (e) {
          throw PublishException(
            '$path is not a valid manifest (${e.message}). Fix or delete it '
            'in Supabase Studio, and run again.',
          );
        }
        out.writeln('Going by $path, the newest release.json.');
        break;
      }
      // A staged rollout this publish replaces (with --rollout) or ends: its
      // build is below this one. A channel's publish leaves it alone.
      final candidate = auth == null || channel != null
          ? null
          : await _manifest(storage, StorageLayout.candidate(folder));
      // The channel's own forced update, kept as latest.json's is; the app
      // adds production's.
      final previous = auth == null || channel == null
          ? null
          : await _manifest(target, pointer);
      if (candidate != null) {
        out.writeln(
          'This publish ${rollout == null ? 'ends' : 'replaces'} the staged '
          'rollout of ${candidate.version} (at ${candidate.rolloutPercent}%).',
        );
      }
      final floor = newest != null && newest.build > (published?.build ?? 0)
          ? (build: newest.build, version: newest.path.replaceFirst('/', '+'))
          : (build: published?.build, version: published?.version);

      // The version is settled before the build, so the APK carries it.
      final buildNumber = nextBuild(local: local.build, published: floor.build);
      if (buildNumber != local.build) {
        if (!building) {
          throw PublishException(
            explainStaleBuild(
              local: local.build,
              published: floor.build,
              publishedVersion: floor.version,
            )!,
          );
        }
        out.writeln(
          'Build number: $buildNumber (pubspec.yaml has '
          '${local.build ?? 'none'}, the published one is '
          '${floor.build ?? 'none'}).',
        );
      }
      // Also before the build: notes are what the update screen shows.
      // A blank --notes counts as none: an empty update screen explains nothing.
      final given = options['--notes']?.trim() ?? '';
      final notes = given.isNotEmpty ? given : _changelogNotes(semver);

      if (minBuild != null && minBuild > buildNumber) {
        throw PublishException(
          '--min-build $minBuild is above the build being published '
          '($buildNumber).',
        );
      }
      final requested = flags.contains('--mandatory') ? buildNumber : minBuild;
      final minSupported = carryMinSupportedBuild(
        requested: requested,
        published: (channel == null ? published : previous)?.minSupportedBuild,
      );
      if (minSupported != requested) {
        out.writeln(
          'minSupportedBuild stays at $minSupported as published: a later '
          'release never lowers a forced update.',
        );
      }

      // By ABI; the single APK has none.
      final Map<String?, String> apkPaths = split
          ? {
              // shortcut: Flutter's default names only, so a flavor's split
              // build (app-<abi>-<flavor>-release.apk) is not found; derive
              // them from apk_path once a flavor needs it.
              for (final abi in _abis)
                abi: defaultApkPath.replaceFirst(
                  'app-release.apk',
                  'app-$abi-release.apk',
                ),
            }
          : {
              null:
                  options['--apk'] ?? app.config['apk_path'] ?? defaultApkPath,
            };
      if (building) {
        final command = app.config['build_command'];
        // Without the -P flag Flutter adds 1000 x the ABI code to the
        // versionCode, and the app would compare 2042 with build 42.
        final shown =
            command ??
            (split
                ? 'flutter build apk --release --split-per-abi '
                      '-Pforce-version-code-ignoring-abi=true'
                : 'flutter build apk --release');
        if (dryRun) {
          if (buildNumber != local.build) {
            out.writeln(
              'Would set the pubspec.yaml version to $semver+$buildNumber.',
            );
          }
          out.writeln('Would run: $shown');
        } else {
          // Written only now, once every check before the build passed.
          if (buildNumber != local.build) {
            File('$root/pubspec.yaml').writeAsStringSync(
              writePubspecVersion(app.pubspec, '$semver+$buildNumber'),
            );
            out.writeln('pubspec.yaml: version set to $semver+$buildNumber.');
          }
          // Flutter never cleans its output folder: an ABI this build leaves
          // out would otherwise be published from an older build.
          if (split) {
            for (final path in apkPaths.values) {
              final old = File('$root/$path');
              if (old.existsSync()) old.deleteSync();
            }
          }
          out.writeln('\$ $shown');
          final code = await _run(shown);
          if (code != 0) {
            throw PublishException(
              'The build failed (exit $code); nothing was published.',
            );
          }
          // Again after the build: a long build can outlive the token.
          if (auth != null) await _signIn(storage, auth, app.settings);
          privateStorage?.useCredentialsOf(storage);
        }
      }
      String? package;
      // Without aapt2 the versionCode goes unchecked: a warning only for the
      // default build of a first release, which carries the build number.
      final needsAapt2 =
          published != null ||
          !building ||
          split ||
          app.config['build_command'] != null;
      final apks =
          <
            ({
              String? abi,
              String path,
              File file,
              String object,
              String? cert,
              int size,
              String sha256,
              int? minSdk,
            })
          >[];
      for (final MapEntry(key: abi, value: apkPath) in apkPaths.entries) {
        final apk = File(File(apkPath).isAbsolute ? apkPath : '$root/$apkPath');
        if (!apk.existsSync()) {
          // A build may leave out ABIs (--target-platform), but never the
          // top-level one.
          if (abi != null && abi != _abis.first) continue;
          if (dryRun && building) {
            out.writeln(
              'No APK at $apkPath yet: nothing more to check without '
              'building.\n--dry-run: nothing was built, edited or uploaded.',
            );
            return;
          }
          throw PublishException(_missingApk(apk, apkPath, built: building));
        }
        if (dryRun && building) {
          out.writeln(
            'Checking the APK already at $apkPath; a real run builds a new one.',
          );
        }

        final badging = await _checkApk(
          apk,
          // The APK on disk predates the build a real run would make.
          build: dryRun && building ? null : buildNumber,
          folder: folder,
          folderFromGradle: app.config['folder'] == null,
          needsAapt2: needsAapt2,
          // A channel-only history pins it too.
          publishedPackage: (published ?? previous)?.packageName,
        );
        // Recorded for the next publish; each ABI's APK has the same one.
        package = badging?.package;
        // An APK built before carries the .env of that day, not today's, and
        // may predate removing .env from the assets.
        if (!building) {
          final text = await readZipText(apk, 'assets/flutter_assets/.env');
          final secrets = text == null ? const <String>[] : _secretsIn(text);
          if (secrets.isNotEmpty) {
            final message =
                '$apkPath carries a .env that holds ${secrets.join(' and ')}, '
                'and anyone can\ndownload it from the public bucket. Build the '
                'APK again (without --no-build or\n--apk), with the line '
                'deleted from .env or .env out of the assets. If an APK\nwith '
                'it is already out, change the password or secret key too.';
            if (!dryRun) throw PublishException(message);
            err.writeln('warning: $message');
          }
        }
        apks.add((
          abi: abi,
          path: apkPath,
          file: apk,
          object: StorageLayout.apk(base, semver, buildNumber, abi: abi),
          // Before any upload: an APK signed with the wrong key has no remote
          // fix.
          cert: await _checkSigning(
            apk,
            app.config['signing_sha256'],
            published ?? previous,
            allowNewKey: flags.contains('--allow-new-signing-key'),
          ),
          size: apk.lengthSync(),
          sha256: '${await sha256.bind(apk.openRead()).first}',
          minSdk: badging?.minSdk,
        ));
      }
      // Each device installs its own APK over the same app: one key for all.
      if (apks.map((a) => a.cert).toSet().length > 1) {
        throw PublishException(
          'The APKs are signed with different keys:\n'
          '${apks.map((a) => '  ${a.abi}: ${a.cert}').join('\n')}\n'
          'Build them all with the release keystore.',
        );
      }
      // The manifest has one minSdk, which the app checks before offering it.
      if (apks.map((a) => a.minSdk).toSet().length > 1) {
        throw PublishException(
          'The APKs need different Android versions (minSdk):\n'
          '${apks.map((a) => '  ${a.abi}: ${a.minSdk}').join('\n')}\n'
          'Build them all at once, from the same source.',
        );
      }
      if (split && apks.every((a) => a.abi != 'armeabi-v7a')) {
        _warnNoArm32(minSupported);
      }

      final top = apks.first;
      final manifest = ReleaseManifest(
        semver: semver,
        build: buildNumber,
        url: link(top.object),
        sha256: top.sha256,
        sizeBytes: top.size,
        publishedAt: DateTime.now(),
        notes: notes,
        minSupportedBuild: minSupported,
        signingCertSha256: top.cert,
        packageName: package,
        apks: {
          for (final a in apks)
            ?a.abi: (url: link(a.object), sha256: a.sha256, sizeBytes: a.size),
        },
        minSdk: top.minSdk,
      );
      // A channel build's release.json carries production's floor, not the
      // channel's: a publish without latest.json goes by the newest one.
      final json =
          (channel == null
                  ? manifest
                  : ReleaseManifest.fromJson({
                      ...manifest.toJson(),
                      'minSupportedBuild': published?.minSupportedBuild,
                    }))
              .encode();
      final pointerJson = _atPercent(manifest, rollout).encode();
      out.writeln('version  ${manifest.version}');
      for (final a in apks) {
        out
          ..writeln('apk      ${a.path} (${_mb(a.size)} MB)')
          ..writeln('sha256   ${a.sha256}')
          ..writeln('target   ${target.bucket}/${a.object}');
      }
      out
        ..writeln(
          '${StorageLayout.release(base, semver, buildNumber)} and '
          '$pointer${rollout == null ? '' : ' (plus "rolloutPercent": $rollout)'}'
          '${channel == null ? '' : " (release.json with production's "
                    'minSupportedBuild, ${published?.minSupportedBuild})'}:',
        )
        ..writeln(
          (channel == null ? json : pointerJson)
              .trimRight()
              .split('\n')
              .map((l) => '  $l')
              .join('\n'),
        );
      if (dryRun) {
        if (pruneKeep != null) {
          out.writeln(
            'prune_keep: would then keep the newest $pruneKeep builds.',
          );
        }
        if (candidate != null && rollout == null) {
          out.writeln('Would then delete candidate.json.');
        }
        await _notify(storage, folder, flags);
        out.writeln('--dry-run: nothing was built, edited or uploaded.');
        return;
      }

      for (final a in apks) {
        await target.uploadApk(a.object, a.file);
        // Before both manifests: release.json without its APK is junk, and
        // latest.json without it sends every device to a missing file.
        await target.verifyApk(a.object, a.size, signedIn: private);
        out.writeln('APK confirmed at its ${private ? '' : 'public '}URL.');
      }
      await target.uploadText(
        StorageLayout.release(base, semver, buildNumber),
        json,
        'application/json',
      );
      // Another publish under another semver can take the same build number
      // without a 409, or a higher one while this one ran: moving the pointer
      // then would tie it or send it back.
      final ours = '$semver/$buildNumber';
      // shortcut: only where this build goes, so a publish to another bucket
      // at the same moment is not caught; a CI concurrency group prevents it.
      final builtSince = await _builds(target, base);
      final rival = builtSince
          .where((b) => b.path != ours && b.build >= buildNumber)
          .firstOrNull;
      if (rival != null) {
        throw PublishException(
          'Another publish uploaded ${rival.path} while this one ran, so '
          '$pointerName was NOT moved to\n$ours. Publish one at a time (in CI, '
          'a `concurrency:` group). To ship this code anyway,\nrun again '
          'without --no-build or --apk: the build number then goes above it.',
        );
      }
      // The pointer goes LAST: it is what sends the whole fleet after a file.
      await target.uploadText(
        pointer,
        pointerJson,
        'application/json',
        overwrite: true,
      );
      out
        ..writeln(
          'Published ${manifest.version}'
          '${rollout == null ? '' : ' to $rollout% of devices'}'
          '${channel == null ? '' : ' to channel $channel'}.',
        )
        ..writeln('  ${manifest.url}')
        ..writeln('  ${link(pointer)}   <- what the app polls');
      if (rollout != null) {
        out.writeln(
          'Raise it with `dart run supabase_app_distribution rollout <percent>`'
          ', give it to every\ndevice with `promote`, or stop it with `halt`.',
        );
      } else if (candidate != null) {
        // The release is out: a stale candidate is below it, so apps skip it.
        try {
          await storage.delete([StorageLayout.candidate(folder)]);
          out.writeln('Deleted candidate.json (${candidate.version}).');
        } on PublishException catch (e) {
          out.writeln(
            'warning: candidate.json was not deleted: ${e.message}\nApps '
            'skip it, as it is below latest.json; `halt` deletes it.',
          );
        }
      }
      await _notify(storage, folder, flags);
      if (pruneKeep != null) {
        // The release is out whatever happens here: a failed prune only warns.
        try {
          await _prune(
            storage,
            folder,
            pruneKeep,
            dryRun: false,
            ask: false,
            written: {pointer: pointerJson},
            previous: {
              'previous release': ?published,
              'previous candidate': ?candidate,
              'previous channel release': ?previous,
            },
          );
          // Anything: an exit code now would make CI publish build + 1.
        } catch (e) {
          out.writeln(
            'warning: prune_keep failed: $e\nRetry with `dart run '
            'supabase_app_distribution prune --keep $pruneKeep`.',
          );
        }
      }
    } finally {
      storage.close();
      privateStorage?.close();
    }
  }

  /// Tells the apps that listen for releases (`UpdateGate.listenForReleases`)
  /// to check now, unless `--no-notify`; `--dry-run` only prints it. The
  /// release is out whatever happens here: a failure only warns.
  Future<void> _notify(
    Storage storage,
    String folder,
    Set<String> flags,
  ) async {
    final topic = StorageLayout.releaseTopic(folder);
    if (flags.contains('--no-notify')) return;
    if (flags.contains('--dry-run')) {
      out.writeln(
        'Would broadcast "${StorageLayout.releaseEvent}" on the Realtime topic '
        '$topic.',
      );
      return;
    }
    try {
      await storage.broadcast(topic, StorageLayout.releaseEvent);
      out.writeln('Notified the apps listening on the Realtime topic $topic.');
      // Anything: an exit code now would make CI publish build + 1.
    } catch (e) {
      out.writeln(
        'warning: the Realtime notice on $topic failed: $e\nThe release is '
        'out: apps find it on their next check.',
      );
    }
  }

  /// The published manifest, or `null` before the first release.
  ///
  /// Read through the public URL, which fails on a bucket the devices cannot
  /// read; with [signedIn], the content then comes from the bucket itself.
  ///
  /// Unlike the scripts this replaces, an unreadable latest.json stops the
  /// publish instead of only warning: it now carries the build number to
  /// raise and the signing key to check.
  Future<ReleaseManifest?> _published(
    Storage storage,
    String folder, {
    bool signedIn = false,
  }) async {
    final path = StorageLayout.latest(folder);
    var text = await storage.readPublic(path);
    // A CDN may keep the previous one past cacheNonce, and with it the floor
    // and the signing key a publish a moment ago raised.
    if (signedIn) {
      final stored = await storage.readPublic(path, signedIn: true);
      if (text == null && stored != null) {
        throw PublishException(
          '${storage.publicUrl(path)} answers 404, but the bucket holds it: '
          'devices cannot read\nit. Make the bucket public (Supabase Studio, '
          'Storage, bucket settings); right after\nthe first publish, the CDN '
          'may still hold its 404 for a minute: run again.',
        );
      }
      // A policy that hides it from the publisher leaves the public copy.
      text = stored ?? text;
    }
    if (text == null) {
      out.writeln(
        'No release in ${storage.bucket}/$folder yet: first publish.',
      );
      return null;
    }
    try {
      final published = ReleaseManifest.decode(text);
      out.writeln('Published: ${published.version}');
      return published;
    } on FormatException catch (e) {
      throw PublishException(
        '${storage.publicUrl(path)} is not a valid manifest (${e.message})\n'
        'Installed apps cannot read it either. In Supabase Studio, replace it '
        'with the last good\n<semver>/<build>/release.json, and run again.',
      );
    }
  }

  /// Prints the public link of the published APK, for a device's first
  /// install. Reads only public objects: needs no credentials.
  Future<void> _link(Map<String, String> options) async {
    final app = _loadApp(options);
    final folder = app.config['folder'] ?? _applicationId();
    _checkName(folder, 'folder', allowSlash: true);
    final storage = Storage(
      _url(app.settings, app.dotEnvKeys),
      app.bucket,
      out,
    );
    try {
      final published = await _published(storage, folder);
      if (published == null) {
        throw const PublishException(
          'Nothing to link: publish a release first with '
          '`dart run supabase_app_distribution`.',
        );
      }
      final size = published.sizeBytes;
      out
        ..writeln('size     ${size > 0 ? '${_mb(size)} MB' : 'not stated'}')
        ..writeln('link     ${published.url}');
      // Split per ABI: the link above is arm64-v8a, which a 32-bit-only
      // device cannot install.
      for (final MapEntry(key: abi, value: apk) in published.apks.entries) {
        if (apk.url == published.url) continue;
        out.writeln('         $abi: ${apk.url} (${_mb(apk.sizeBytes)} MB)');
      }
      out.writeln(
        'The link is to this build, not to the latest one: once installed, '
        'the\napp updates itself.',
      );
    } finally {
      storage.close();
    }
  }

  Future<void> _signIn(
    Storage storage,
    AuthMode auth,
    Map<String, String> settings,
  ) async {
    if (auth == AuthMode.serviceRole) {
      storage.useServiceRole(settings['SUPABASE_SERVICE_ROLE_KEY']!);
      // A publishable key here passes the gateway, and RLS then hides the
      // bucket: the listing answers [] and only the upload, after the build,
      // fails.
      if (await storage.bucketIsPublic() == null) {
        throw PublishException(
          'SUPABASE_SERVICE_ROLE_KEY cannot see bucket "${storage.bucket}": '
          'it does not exist, or the key is\nthe publishable/anon key, not '
          'the secret key (sb_secret_…). To create the bucket, run\n'
          '`dart run supabase_app_distribution init`.',
        );
      }
      return;
    }
    final email = settings['SUPABASE_PUBLISHER_EMAIL']!;
    await storage.login(
      anonKey: settings['SUPABASE_ANON_KEY']!,
      email: email,
      password: settings['SUPABASE_PUBLISHER_PASSWORD']!,
    );
    switch (await storage.isPublisher()) {
      case true:
        out.writeln('Signed in as $email (publisher).');
      case false:
        throw PublishException(
          '$email is not a publisher. Ask an admin of the Supabase project to '
          'run:\n'
          '  insert into public.app_distribution_publishers (user_id)\n'
          "  select id from auth.users where email = lower('$email');",
        );
      case null:
        throw const PublishException(
          'The SQL setup is not applied to this project '
          '(rpc/app_distribution_is_publisher is missing).\n'
          'Run `dart run supabase_app_distribution init` and apply the '
          'migration it writes.',
        );
    }
  }

  /// Refuses an APK whose versionCode is not [build] (null: not checked),
  /// whose package is not [publishedPackage] or, with [folderFromGradle], not
  /// [folder]. Returns its badging, or `null` when aapt2 cannot run.
  Future<({String package, int versionCode, int? minSdk})?> _checkApk(
    File apk, {
    required int? build,
    required String folder,
    required bool folderFromGradle,
    required bool needsAapt2,
    required String? publishedPackage,
  }) async {
    final ({String package, int versionCode, int? minSdk}) badging;
    try {
      badging =
          await (_apkBadging?.call(apk) ??
              readApkBadging(apk, appRoot: root, environment: environment));
    } on BuildToolUnavailable catch (e) {
      // A wrong versionCode re-offers the update forever once devices run a
      // release, and on a first one (a prebuilt APK, per ABI without the -P
      // flag, a build_command's own number) makes the devices installed from
      // it skip every build up to it: stop.
      if (needsAapt2) {
        throw PublishException(
          '${e.message}\n\nThe versionCode of the APK cannot be checked '
          'without aapt2, so nothing was published.',
        );
      }
      out.writeln(
        'warning: ${e.message}\nThe versionCode of the APK was not checked.',
      );
      return null;
    }
    final problem = explainApkMismatch(
      badging: badging,
      build: build,
      folder: folder,
      folderFromGradle: folderFromGradle,
      publishedPackage: publishedPackage,
    );
    if (problem != null) throw PublishException('${apk.path}:\n$problem');
    out.writeln('APK ${badging.package}, versionCode ${badging.versionCode}.');
    return badging;
  }

  /// Warns that a per-ABI release without an `armeabi-v7a` APK is never
  /// offered to 32-bit devices, louder when builds below [minSupported] must
  /// update: those devices escape it.
  void _warnNoArm32(int? minSupported) {
    const who =
        'Devices that run only 32-bit ARM code (older and low-end phones, '
        'Android Go)';
    out.writeln(
      minSupported == null
          ? 'warning: no armeabi-v7a APK. $who are not offered\nthis '
                'release and stay on the build they have.'
          : '\nWARNING: builds below $minSupported must update, but there is '
                'no armeabi-v7a APK.\n$who cannot\ninstall this release, so '
                'they are not made to: they keep running the build they\n'
                'have, with no update screen. Build armeabi-v7a too to '
                'require it of every device.\n',
    );
  }

  /// The signing key to record in the manifest, after refusing one that
  /// differs from either pinned key.
  Future<String?> _checkSigning(
    File apk,
    String? configured,
    ReleaseManifest? published, {
    required bool allowNewKey,
  }) async {
    final fleet = published?.signingCertSha256;
    final pin = configured == null ? null : normalizeFingerprint(configured);
    // Source to key. Both hold: a pin in pubspec.yaml pasted from a refused
    // APK (or the debug key) must not override the key installed apps have,
    // which comes first, as the one Android compares.
    final pins = {
      'the published release, the key installed apps have': ?fleet,
      'signing_sha256 in pubspec.yaml': ?pin,
    };
    if (pin != null && pin.length != 64) {
      throw const PublishException(
        'signing_sha256 in pubspec.yaml is not a SHA-256 (64 hex digits, '
        'colons allowed).',
      );
    }
    final String cert;
    try {
      cert =
          await (_signingCert?.call(apk) ??
              readSigningCert(apk, appRoot: root, environment: environment));
    } on BuildToolUnavailable catch (e) {
      // With a pin, an unchecked key could break every installed app with no
      // remote fix: stop. Without one there is nothing to compare yet, so
      // warn and let the next publish that can run apksigner record the key.
      if (pins.isNotEmpty) {
        throw PublishException(
          '${e.message}\n\nThe signing key is pinned '
          '(${pins.keys.join('; ')}) and cannot be checked without '
          'apksigner, so nothing was published.',
        );
      }
      out.writeln(
        'warning: ${e.message}\nThe signing key is not recorded; the next '
        'publish that can run apksigner records it.',
      );
      return null;
    }
    if (pins.isEmpty) {
      out.writeln(
        'Signing key $cert recorded: later publishes refuse another.',
      );
      return cert;
    }
    final found = normalizeFingerprint(cert);
    // Only the pin is stale: the fleet keeps its key, nothing to allow.
    if (pin != null &&
        pin != found &&
        fleet != null &&
        normalizeFingerprint(fleet) == found) {
      throw PublishException(
        'signing_sha256 in pubspec.yaml is $pin, but the APK and the '
        'installed apps have\n$found: set it to that key, or remove it.',
      );
    }
    final mismatch = [
      for (final MapEntry(key: source, value: key) in pins.entries)
        ?explainSigningMismatch(pinned: key, found: cert, pinSource: source),
    ].firstOrNull;
    if (mismatch == null) {
      out.writeln('Signing key OK (${cert.substring(0, 16)}…).');
    } else if (!allowNewKey) {
      throw PublishException(mismatch);
    } else {
      out.writeln(
        'warning: --allow-new-signing-key: publishing key $cert; apps signed '
        'with the old key must be uninstalled and reinstalled by hand.'
        '${pin != null && pin != found ? '\nUpdate signing_sha256 in pubspec.yaml.' : ''}',
      );
    }
    return cert;
  }

  String _changelogNotes(String semver) {
    final changelog = File('$root/CHANGELOG.md');
    final notes = changelog.existsSync()
        ? notesFromChangelog(changelog.readAsStringSync(), semver)
        : null;
    if (notes != null) return notes;
    throw PublishException(
      'No release notes for $semver. Pass --notes "what changed", or add to '
      'CHANGELOG.md a\n`## $semver` section with one `- item` per line.\n'
      'The notes appear on the update screen: a release without them tells '
      'no one why to install it.',
    );
  }

  Future<void> _pruneCommand(
    Set<String> flags,
    Map<String, String> options,
  ) async {
    // 0 is refused too: the release devices are sent to always stays.
    final keep = _positiveInt(options['--keep'], '--keep');
    if (keep == null) {
      throw const PublishException(
        'prune needs --keep <n>: how many of the newest builds stay.',
      );
    }
    if (keep == 1) {
      throw const PublishException(
        '--keep must be 2 or more: devices may read the previous latest.json '
        'from the CDN for up to 60 s after a publish, and its build must '
        'still be there.',
      );
    }
    final app = _loadApp(options);
    final folder = app.config['folder'] ?? _applicationId();
    _checkName(folder, 'folder', allowSlash: true);
    final url = _url(app.settings, app.dotEnvKeys);
    // A dry run too: only publishers may list the bucket.
    final auth = chooseAuth(app.settings, app.dotEnvKeys);
    final storage = Storage(url, app.bucket, out);
    try {
      await _signIn(storage, auth, app.settings);
      await _prune(
        storage,
        folder,
        keep,
        dryRun: flags.contains('--dry-run'),
        ask: !flags.contains('--yes'),
      );
    } finally {
      storage.close();
    }
  }

  /// The `<semver>/<build>/` folders of [folder] in the bucket, the newest
  /// build first.
  Future<List<({String path, int build})>> _builds(
    Storage storage,
    String folder,
  ) async {
    final semverName = RegExp(r'^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$');
    final buildName = RegExp(r'^\d{1,10}$');
    final builds = <({String path, int build})>[];
    for (final semver in await storage.list('$folder/')) {
      if (semver.size != null || !semverName.hasMatch(semver.name)) continue;
      for (final build in await storage.list('$folder/${semver.name}/')) {
        if (build.size != null || !buildName.hasMatch(build.name)) continue;
        builds.add((
          path: '${semver.name}/${build.name}',
          build: int.parse(build.name),
        ));
      }
    }
    // The build number only grows, so it tells the newest; semvers do not.
    return builds..sort((a, b) => b.build.compareTo(a.build));
  }

  /// Deletes every `<semver>/<build>/` folder of [folder] but the newest
  /// [keep] and the ones a pointer, or a [previous] one, names, each folder's
  /// files in one request.
  Future<void> _prune(
    Storage storage,
    String folder,
    int keep, {
    required bool dryRun,
    required bool ask,
    Map<String, String> written = const {},
    Map<String, ReleaseManifest> previous = const {},
  }) async {
    // Where devices may be sent next.
    final pointers = [
      StorageLayout.latest(folder),
      StorageLayout.candidate(folder),
      for (final c in await storage.list('$folder/channels/'))
        if (c.size == null) StorageLayout.channel(folder, c.name),
    ];
    final pinned = <String, String>{};
    // The pointers before a publish: the CDN may serve them for 60 s more,
    // and after a rollback the previous latest.json was the live one, below
    // newer folders.
    final manifests = {...previous};
    for (final pointer in pointers) {
      // The pointer a publish just [written]; otherwise the bucket's: the CDN
      // may still serve the one before a rollback, and its build would go.
      final text =
          written[pointer] ?? await storage.readPublic(pointer, signedIn: true);
      // Missing is not "nothing to keep": the build devices are sent to
      // would go. No candidate.json is only no staged rollout.
      if (text == null) {
        if (pointer != pointers.first) continue;
        throw PublishException(
          '${storage.publicUrl(pointer)} not found: nothing is deleted '
          'without the pointer.',
        );
      }
      final ReleaseManifest manifest;
      try {
        manifest = ReleaseManifest.decode(text);
      } on FormatException catch (e) {
        throw PublishException(
          '${storage.publicUrl(pointer)} is not a valid manifest '
          '(${e.message}), so nothing was deleted.',
        );
      }
      manifests[pointer.substring(folder.length + 1)] = manifest;
    }
    for (final MapEntry(key: name, value: manifest) in manifests.entries) {
      pinned['${manifest.semver}/${manifest.build}'] = name;
      // And the folders its URLs name, per-ABI APKs included, should a hand
      // edit make them differ.
      final base = storage.publicUrl('$folder/');
      for (final url in [
        manifest.url,
        for (final apk in manifest.apks.values) apk.url,
      ]) {
        final parts = url.startsWith(base)
            ? url.substring(base.length).split('/')
            : const <String>[];
        if (parts.length > 2) pinned['${parts[0]}/${parts[1]}'] = name;
      }
    }

    final builds = await _builds(storage, folder);
    out.writeln(
      'Builds in ${storage.bucket}/$folder: ${builds.length}. Keeping the '
      'newest $keep and any a pointer names.',
    );
    final doomed = <String, List<String>>{};
    var freed = 0;
    for (final (index, b) in builds.indexed) {
      final pointer = pinned[b.path];
      if (index < keep || pointer != null) {
        out.writeln(
          '  keep    ${b.path}${pointer == null ? '' : '  ($pointer)'}',
        );
        continue;
      }
      // Every file, whatever its name: one build may hold several APKs.
      final files = [
        for (final f in await storage.list('$folder/${b.path}/'))
          if (f.size != null) f,
      ];
      final size = files.fold(0, (sum, f) => sum + f.size!);
      freed += size;
      doomed[b.path] = [for (final f in files) '$folder/${b.path}/${f.name}'];
      out.writeln(
        '  delete  ${b.path}  (${files.length} files, ${_mb(size)} MB)',
      );
    }
    if (doomed.isEmpty) {
      out.writeln('Nothing to delete.');
      return;
    }
    out.writeln('Deleting ${doomed.length} build(s) frees ${_mb(freed)} MB.');
    if (dryRun) {
      out.writeln('--dry-run: nothing was deleted.');
      return;
    }
    if (ask) {
      out.write('Delete them? (--yes skips this question) [y/N] ');
      final answer = _readLine()?.trim().toLowerCase();
      if (answer == null) {
        throw const PublishException(
          'No terminal to confirm the deletion: pass --yes.',
        );
      }
      if (answer != 'y' && answer != 'yes') {
        out.writeln('Nothing was deleted.');
        return;
      }
    }
    for (final MapEntry(key: path, value: files) in doomed.entries) {
      // One request per build: its APKs and release.json go together.
      if (files.isNotEmpty) await storage.delete(files);
      out.writeln('  deleted $path');
    }
    out.writeln('Freed ${_mb(freed)} MB.');
  }

  /// `rollout <percent>`, `promote` and `halt`: raises, promotes or deletes
  /// the staged rollout in candidate.json. Builds and uploads no APK.
  Future<void> _rollout(
    String command,
    Set<String> flags,
    Map<String, String> options,
  ) async {
    final dryRun = flags.contains('--dry-run');
    final percent = switch (command) {
      'promote' => 100,
      'halt' => null,
      _ => _positiveInt(options['--rollout'], 'rollout'),
    };
    if (command == 'rollout' && (percent == null || percent > 100)) {
      throw const PublishException(
        'rollout takes the new percentage, 1 to 100: `rollout 50`.',
      );
    }
    final app = _loadApp(options);
    final folder = app.config['folder'] ?? _applicationId();
    _checkName(folder, 'folder', allowSlash: true);
    final url = _url(app.settings, app.dotEnvKeys);
    // A dry run too, as for prune: the pointers are read past the CDN.
    final auth = chooseAuth(app.settings, app.dotEnvKeys);
    final storage = Storage(url, app.bucket, out);
    try {
      await _signIn(storage, auth, app.settings);
      final path = StorageLayout.candidate(folder);
      final missing = PublishException(
        'No staged rollout: ${storage.publicUrl(path)} does not exist.\n'
        'Start one with `dart run supabase_app_distribution --rollout '
        '<percent>`.',
      );
      if (percent == null) {
        // Not decoded: a candidate.json broken by hand must go too.
        if (await storage.readPublic(path, signedIn: true) == null) {
          throw missing;
        }
        if (dryRun) {
          out.writeln('--dry-run: would delete candidate.json.');
          return;
        }
        await storage.delete([path]);
        out.writeln(
          'Halted. Within a minute (the CDN keeps a pointer up to 60 s), '
          'devices that have\nnot installed it no longer get it; those that '
          'did keep it, as Android refuses a\nlower build. To undo it there, '
          'publish a fix: its build goes above.',
        );
        return;
      }
      final candidate = await _manifest(storage, path);
      if (candidate == null) throw missing;
      final current = candidate.rolloutPercent ?? 0;
      out.writeln('Staged rollout: ${candidate.version} at $current%.');
      final latest = await _manifest(storage, StorageLayout.latest(folder));
      // Read again right before writing: a publish or another rollout may
      // have moved a pointer since, and writing what was read would undo it.
      // shortcut: a short window stays, as Storage has no conditional write.
      Future<void> unchanged() async {
        final now = [
          await _manifest(storage, path),
          await _manifest(storage, StorageLayout.latest(folder)),
        ];
        if (now[0]?.encode() != candidate.encode() ||
            now[1]?.encode() != latest?.encode()) {
          throw const PublishException(
            'candidate.json or latest.json changed while this ran (another '
            'publish or rollout?),\nso nothing was written. Run again.',
          );
        }
      }

      if (latest != null && candidate.build <= latest.build) {
        throw PublishException(
          '${candidate.version} is not above latest.json '
          '(${latest.version}): a later publish\nsuperseded it. Delete it '
          'with `dart run supabase_app_distribution halt`.',
        );
      }
      if (percent < current) {
        throw PublishException(
          'A rollout only goes up: ${candidate.version} is at $current%. To '
          'stop it, run\n`dart run supabase_app_distribution halt`.',
        );
      }
      if (percent == current) {
        out.writeln('Already at $percent%: nothing to change.');
        return;
      }
      if (percent < 100) {
        if (dryRun) {
          out.writeln('--dry-run: would raise it to $percent%.');
          await _notify(storage, folder, flags);
          return;
        }
        await unchanged();
        await storage.uploadText(
          path,
          _atPercent(candidate, percent).encode(),
          'application/json',
          overwrite: true,
        );
        out.writeln('${candidate.version} now goes to $percent% of devices.');
        await _notify(storage, folder, flags);
        return;
      }
      // As a publish: a later release never lowers a forced update.
      final promoted = ReleaseManifest.fromJson({
        ...candidate.toJson(),
        'rolloutPercent': null,
        'minSupportedBuild': carryMinSupportedBuild(
          requested: candidate.minSupportedBuild,
          published: latest?.minSupportedBuild,
        ),
      });
      if (dryRun) {
        out.writeln(
          '--dry-run: would point latest.json at ${candidate.version} and '
          'delete candidate.json.',
        );
        await _notify(storage, folder, flags);
        return;
      }
      await unchanged();
      // latest.json first: should the delete fail, apps skip a candidate
      // that is not above it.
      await storage.uploadText(
        StorageLayout.latest(folder),
        promoted.encode(),
        'application/json',
        overwrite: true,
      );
      try {
        await storage.delete([path]);
      } on PublishException catch (e) {
        out.writeln(
          'warning: candidate.json was not deleted: ${e.message}\nApps '
          'skip it, as it is not above latest.json; `halt` deletes it.',
        );
      }
      out.writeln('Promoted ${candidate.version}: every device gets it now.');
      await _notify(storage, folder, flags);
    } finally {
      storage.close();
    }
  }

  /// `promote --from <channel>`: points latest.json at the channel's
  /// release, so every device gets the APK its testers ran, with the same
  /// SHA-256. Builds and uploads no APK: a private channel's are copied to
  /// the public bucket by Storage itself.
  Future<void> _promoteFrom(
    Set<String> flags,
    Map<String, String> options,
  ) async {
    final channel = options['--from']!;
    _checkChannel(channel);
    final app = _loadApp(options);
    final folder = app.config['folder'] ?? _applicationId();
    _checkName(folder, 'folder', allowSlash: true);
    final url = _url(app.settings, app.dotEnvKeys);
    // A dry run too, as for rollout: the pointers are read past the CDN.
    final auth = chooseAuth(app.settings, app.dotEnvKeys);
    final storage = Storage(url, app.bucket, out);
    final private = app.config['private_channels'] == 'true';
    final source = private
        ? Storage(url, StorageLayout.privateBucket(app.bucket), out)
        : storage;
    try {
      await _signIn(storage, auth, app.settings);
      source.useCredentialsOf(storage);
      final path = private
          ? StorageLayout.latest(StorageLayout.privateFolder(folder, channel))
          : StorageLayout.channel(folder, channel);
      final latestPath = StorageLayout.latest(folder);
      final release = await _manifest(source, path);
      if (release == null) {
        throw PublishException(
          'Nothing to promote: ${source.bucket}/$path does not exist.\n'
          'Publish to the channel first with `dart run '
          'supabase_app_distribution --channel $channel`.',
        );
      }
      final latest = await _manifest(storage, latestPath);
      out.writeln(
        'Channel $channel: ${release.version}; latest.json: '
        '${latest?.version ?? 'none'}.',
      );
      if (latest != null && release.build <= latest.build) {
        throw PublishException(
          '${release.version} is not above latest.json (${latest.version}): '
          'every device already gets\na build as high.',
        );
      }
      // A new key reaches devices through a publish with
      // --allow-new-signing-key, never by a promote.
      final pinned = latest?.signingCertSha256;
      final found = release.signingCertSha256;
      final mismatch = pinned == null || found == null
          ? null
          : explainSigningMismatch(
              pinned: pinned,
              found: found,
              pinSource: 'the published latest.json',
            );
      if (mismatch != null) {
        throw PublishException(
          '${release.version} of channel $channel is not promoted. $mismatch\n'
          'promote --from never changes the key: publish with it instead.',
        );
      }
      // A staged rollout this promote passes, deleted once latest.json moves.
      final candidate = await _manifest(
        storage,
        StorageLayout.candidate(folder),
      );
      // A private channel's APKs, by URL, and where a publish to production
      // would put them; only into the release's own build folder.
      final from = source.authenticatedUrl('$channel/');
      final copies = <String, int>{
        if (private)
          for (final (url, size) in [
            (release.url, release.sizeBytes),
            for (final a in release.apks.values) (a.url, a.sizeBytes),
          ])
            url: size,
      };
      final dir = '$from$folder/${release.semver}/${release.build}/';
      for (final url in copies.keys) {
        if (!url.startsWith(dir)) {
          throw PublishException(
            '$url is not in the build folder of ${release.version} in '
            '${source.bucket}/$channel/, so it is not copied.',
          );
        }
      }
      // Production keeps its own forced update: --mandatory on the channel
      // was for its testers.
      final promoted = ReleaseManifest.fromJson({
        ...ReleaseManifest.decode(
          release.encode().replaceAll(from, storage.publicUrl('')),
        ).toJson(),
        'minSupportedBuild': latest?.minSupportedBuild,
      });
      if (flags.contains('--dry-run')) {
        out.writeln(
          '--dry-run: would ${private ? 'copy ${copies.length} APK(s) to '
                    '${storage.bucket} and ' : ''}point latest.json at '
          '${release.version} (sha256 ${release.sha256}).',
        );
        await _notify(storage, folder, flags);
        return;
      }
      final releasePath = StorageLayout.release(
        folder,
        release.semver,
        release.build,
      );
      // An earlier promote of this release that stopped after writing it: the
      // APKs are public already, and copying over them needs an overwrite the
      // policies refuse.
      final done = private ? await _manifest(storage, releasePath) : null;
      if (done != null && done.sha256 != release.sha256) {
        throw PublishException(
          '$releasePath already exists, for another APK (sha256 '
          '${done.sha256}),\nso ${release.version} of channel $channel is not '
          'promoted.',
        );
      }
      if (private && done == null) {
        for (final MapEntry(key: url, value: size) in copies.entries) {
          final object = url.substring(from.length);
          try {
            await source.copy('$channel/$object', storage.bucket, object);
          } on PublishException catch (e) {
            throw PublishException(
              '${e.message}\nIf an earlier promote stopped after this copy, '
              'delete ${storage.bucket}/$object in\nSupabase Studio and run '
              'again.',
            );
          }
          await storage.verifyApk(object, size);
          out.writeln('Copied $object to ${storage.bucket}.');
        }
        await storage.uploadText(
          releasePath,
          promoted.encode(),
          'application/json',
        );
      }
      // Read again right before writing, as rollout does.
      if ((await _manifest(source, path))?.encode() != release.encode() ||
          (await _manifest(storage, latestPath))?.encode() !=
              latest?.encode()) {
        throw const PublishException(
          'The channel or latest.json changed while this ran (another publish '
          'or promote?),\nso latest.json was not moved. Run again.',
        );
      }
      await storage.uploadText(
        latestPath,
        promoted.encode(),
        'application/json',
        overwrite: true,
      );
      out.writeln(
        'Promoted ${release.version} from channel $channel: every device '
        'gets the same APK now\n(sha256 ${release.sha256}).',
      );
      if (candidate != null && candidate.build <= release.build) {
        try {
          await storage.delete([StorageLayout.candidate(folder)]);
          out.writeln('Deleted candidate.json (${candidate.version}).');
        } on PublishException catch (e) {
          out.writeln(
            'warning: candidate.json was not deleted: ${e.message}\nApps '
            'skip it, as it is not above latest.json; `halt` deletes it.',
          );
        }
      }
      await _notify(storage, folder, flags);
    } finally {
      storage.close();
      source.close();
    }
  }

  /// `rollback --to <build>`: points latest.json back at the release.json of
  /// an earlier build, with the short cache of a publish. Builds and uploads
  /// no APK.
  ///
  /// --to is required: nothing records which builds production had, and the
  /// one right below may have gone only to a channel or a halted rollout.
  /// shortcut: production's latest.json only; add channels if one ever needs
  /// a rollback.
  Future<void> _rollback(Set<String> flags, Map<String, String> options) async {
    final to = _positiveInt(options['--to'], '--to');
    final app = _loadApp(options);
    final folder = app.config['folder'] ?? _applicationId();
    _checkName(folder, 'folder', allowSlash: true);
    final url = _url(app.settings, app.dotEnvKeys);
    // A dry run too, as for rollout: the pointers are read past the CDN.
    final auth = chooseAuth(app.settings, app.dotEnvKeys);
    final storage = Storage(url, app.bucket, out);
    try {
      await _signIn(storage, auth, app.settings);
      final latestPath = StorageLayout.latest(folder);
      final latest = await _manifest(storage, latestPath);
      if (latest == null) {
        throw PublishException(
          'Nothing to roll back: ${storage.publicUrl(latestPath)} does not '
          'exist.',
        );
      }
      final below = [
        for (final b in await _builds(storage, folder))
          if (b.build < latest.build) b,
      ];
      if (to == null && below.isEmpty) {
        throw PublishException(
          'No build is below latest.json (${latest.version}): nothing to roll '
          'back to.',
        );
      }
      if (to == null) {
        // shortcut: the 10 newest, one read each; page it if anyone keeps
        // more and needs an older one listed.
        final listed = [
          for (final b in below.take(10))
            await _describe(storage, folder, b.path),
        ];
        throw PublishException(
          'rollback needs --to <build>: nothing records which builds went to '
          'every device, and\nthe one right below may have gone only to a '
          'channel or a halted rollout. Builds below\nlatest.json '
          '(${latest.version}), newest first:\n${listed.join('\n')}\n'
          'Check one with `rollback --to <build> --dry-run`.',
        );
      }
      ReleaseManifest? target;
      for (final b in below) {
        if (b.build != to) continue;
        // None in a publish that stopped before writing it.
        target = await _manifest(storage, '$folder/${b.path}/release.json');
        if (target != null) break;
      }
      if (target == null) {
        throw PublishException(
          'No build $to below latest.json (${latest.version}) has a '
          'release.json in ${storage.bucket}/$folder.',
        );
      }
      out.writeln('latest.json: ${latest.version}; back to ${target.version}.');
      // As promote --from: a new key reaches devices only through a publish.
      final pinned = latest.signingCertSha256;
      final found = target.signingCertSha256;
      final mismatch = pinned == null || found == null
          ? null
          : explainSigningMismatch(
              pinned: pinned,
              found: found,
              pinSource: 'the published latest.json',
            );
      if (mismatch != null) {
        throw PublishException(
          '${target.version} is not rolled back to. $mismatch\nrollback never '
          'changes the key.',
        );
      }
      // A forced update stays, as after any publish, lowered only to the
      // build devices are sent to: dropping it would free the builds below.
      final floor = latest.minSupportedBuild;
      final kept = floor != null && floor > target.build ? target.build : floor;
      if (floor != kept) {
        out.writeln(
          'minSupportedBuild $floor of latest.json is above ${target.build}, '
          'so it becomes ${target.build}.',
        );
      }
      final rolled = ReleaseManifest.fromJson({
        ...target.toJson(),
        'minSupportedBuild': carryMinSupportedBuild(
          requested: target.minSupportedBuild,
          published: kept,
        ),
        // A release.json without them (no apksigner or aapt2, or 0.1.x) must
        // not drop the pins: the next publish would take any key or package.
        'signingCertSha256':
            target.signingCertSha256 ?? latest.signingCertSha256,
        'packageName': target.packageName ?? latest.packageName,
      });
      // As a publish, before the pointer moves: a pruned or half-kept APK
      // would fail the download on every device.
      final base = storage.publicUrl('');
      for (final (apk, size) in [
        (target.url, target.sizeBytes),
        for (final a in target.apks.values) (a.url, a.sizeBytes),
      ]) {
        if (!apk.startsWith(base)) {
          throw PublishException(
            '$apk is not in ${storage.bucket}, so latest.json was not moved.',
          );
        }
        await storage.verifyApk(apk.substring(base.length), size);
      }
      out.writeln(
        '$latestPath:\n'
        '${rolled.encode().trimRight().split('\n').map((l) => '  $l').join('\n')}',
      );
      if (flags.contains('--dry-run')) {
        out.writeln('--dry-run: would point latest.json at ${target.version}.');
        await _notify(storage, folder, flags);
        return;
      }
      // Read again right before writing, as rollout does.
      if ((await _manifest(storage, latestPath))?.encode() != latest.encode()) {
        throw const PublishException(
          'latest.json changed while this ran (another publish or rollback?), '
          'so it was not\nmoved. Run again.',
        );
      }
      await storage.uploadText(
        latestPath,
        rolled.encode(),
        'application/json',
        overwrite: true,
      );
      out.writeln(
        'Rolled back to ${target.version}. Within a minute (the CDN keeps a '
        'pointer up to 60 s),\ndevices below it get it; those that installed '
        '${latest.version} keep it, as Android\nrefuses a lower build. To undo '
        'it there, publish a fix: its build goes above.',
      );
      await _notify(storage, folder, flags);
    } finally {
      storage.close();
    }
  }

  /// One line of rollback's list: the build folder [path] of [folder], as
  /// `<semver>+<build>`, with the day its release.json says it was published.
  Future<String> _describe(Storage storage, String folder, String path) async {
    final shown = '  ${path.replaceFirst('/', '+')}';
    try {
      final release = await _manifest(storage, '$folder/$path/release.json');
      if (release == null) return '$shown  (no release.json)';
      // The day as written, YYYY-MM-DD in the publisher's time zone.
      return '$shown  ${release.toJson()['publishedAt'] ?? 'no date'}';
    } on PublishException {
      return '$shown  (release.json unreadable)';
    }
  }

  /// The manifest at [path] in the bucket, read past the CDN with the
  /// publisher's credentials, or `null` when there is none.
  Future<ReleaseManifest?> _manifest(Storage storage, String path) async {
    final text = await storage.readPublic(path, signedIn: true);
    if (text == null) return null;
    try {
      return ReleaseManifest.decode(text);
    } on FormatException catch (e) {
      throw PublishException(
        '$path is not a valid manifest (${e.message}). Fix or delete it in '
        'Supabase Studio, and run again.',
      );
    }
  }

  /// `status`: which build the devices run and which updates failed, from
  /// the check-ins of apps built with `reportCheckIns`, next to the release
  /// and the staged rollout they are sent to. Reads only, and needs the
  /// publisher's credentials: only publishers may read the check-ins.
  Future<void> _status(Map<String, String> options) async {
    final app = _loadApp(options);
    final folder = app.config['folder'] ?? _applicationId();
    _checkName(folder, 'folder', allowSlash: true);
    final url = _url(app.settings, app.dotEnvKeys);
    final auth = chooseAuth(app.settings, app.dotEnvKeys);
    final storage = Storage(url, app.bucket, out);
    try {
      await _signIn(storage, auth, app.settings);
      final rows = await storage.fleet(folder);
      if (rows == null) {
        throw const PublishException(
          'This project has no fleet view yet (app_distribution_fleet is '
          'missing). Run\n`dart run supabase_app_distribution init` and apply '
          'the migration it writes.',
        );
      }
      final latest = await _manifest(storage, StorageLayout.latest(folder));
      final candidate = await _manifest(
        storage,
        StorageLayout.candidate(folder),
      );
      out.writeln('Released: ${latest?.version ?? 'nothing yet'}');
      // Apps skip a candidate that is not above latest.json.
      if (candidate != null && candidate.build > (latest?.build ?? 0)) {
        out.writeln(
          'Staged rollout: ${candidate.version} at '
          '${candidate.rolloutPercent ?? 0}% of devices.',
        );
      }
      if (rows.isEmpty) {
        out.writeln(
          'No check-in from $folder in the last 30 days: apps check in only '
          'with\nSupabaseAppDistribution(client, reportCheckIns: true).',
        );
        return;
      }
      // Devices that stopped checking in (uninstalled, broken) are counted
      // apart, so they do not skew the shares.
      final seen = <int, int>{};
      final unseen = <int, int>{};
      final versions = <int, String>{};
      final failures = <String, int>{};
      for (final row in rows) {
        final counts = row.recent ? seen : unseen;
        counts[row.build] = (counts[row.build] ?? 0) + row.devices;
        if (row.semver != null) versions[row.build] ??= row.semver!;
        if (row.failure != null) {
          final key =
              '${row.failure!.padRight(18)} to build ${row.failureBuild}';
          failures[key] = (failures[key] ?? 0) + row.devices;
        }
      }
      void table(Map<int, int> counts, {required bool shares}) {
        final total = counts.values.fold(0, (a, b) => a + b);
        for (final build in counts.keys.toList()..sort((a, b) => b - a)) {
          final n = counts[build]!;
          final share = '${(n * 100 / total).toStringAsFixed(1)}%';
          out.writeln(
            '  ${'$build'.padLeft(6)}  ${(versions[build] ?? '').padRight(14)}'
            '${'$n'.padLeft(7)}${shares ? share.padLeft(9) : ''}',
          );
        }
      }

      out.writeln(
        'Devices of $folder seen within 7 days: '
        '${seen.values.fold(0, (a, b) => a + b)}',
      );
      if (seen.isNotEmpty) {
        out.writeln('   build  version       devices    share');
        table(seen, shares: true);
      }
      if (unseen.isNotEmpty) {
        out.writeln(
          'Not seen for 7 days or more: '
          '${unseen.values.fold(0, (a, b) => a + b)}',
        );
        table(unseen, shares: false);
      }
      out.writeln(
        failures.isEmpty
            ? 'No failed update.'
            : 'Failed updates, by kind (the last one of each device):',
      );
      for (final MapEntry(:key, :value)
          in failures.entries.toList()..sort((a, b) => b.value - a.value)) {
        out.writeln('  $key: $value');
      }
    } finally {
      storage.close();
    }
  }

  Future<void> _init(Set<String> flags, Map<String, String> options) async {
    final app = _loadApp(options, refuseBundledSecrets: true);
    final packageRoot = _packageRoot ?? await _resolvePackageRoot();
    final source = File('$packageRoot/supabase/app_distribution.sql');
    if (!source.existsSync()) {
      throw PublishException(
        '${source.path} is missing: this copy of supabase_app_distribution '
        'does not ship its SQL setup. Upgrade the package.',
      );
    }
    // The setting too: an upgrade or a renamed bucket must carry the private
    // SQL along, or its policies stop covering the private bucket.
    final privateChannels =
        flags.contains('--private-channels') ||
        app.config['private_channels'] == 'true';
    final extra = File(
      '$packageRoot/supabase/app_distribution_private_channels.sql',
    );
    if (privateChannels && !extra.existsSync()) {
      throw PublishException(
        '${extra.path} is missing: this copy of supabase_app_distribution '
        'has no private channels. Upgrade the package.',
      );
    }
    final sql = [
      sqlForBucket(
        source.readAsStringSync(),
        app.bucket,
        StorageLayout.defaultBucket,
      ),
      // It names no bucket: it derives the private one from the public one.
      if (privateChannels) extra.readAsStringSync(),
    ].join('\n');
    final migrations = Directory('$root/supabase/migrations');
    // The newest by name, which starts with its timestamp.
    final latest = migrations.existsSync()
        ? (migrations
                  .listSync()
                  .whereType<File>()
                  .where((f) => f.path.endsWith('_app_distribution.sql'))
                  .toList()
                ..sort((a, b) => a.path.compareTo(b.path)))
              .lastOrNull
        : null;
    final String migration;
    // Line endings aside: a CRLF checkout must not look like another SQL.
    String lf(String text) => text.replaceAll('\r\n', '\n');
    if (latest != null && lf(latest.readAsStringSync()) == lf(sql)) {
      migration = latest.path;
      out.writeln('Already in place: $migration');
    } else {
      final t = DateTime.now().toUtc();
      String two(int n) => '$n'.padLeft(2, '0');
      migration =
          'supabase/migrations/${t.year}${two(t.month)}${two(t.day)}'
          '${two(t.hour)}${two(t.minute)}${two(t.second)}_app_distribution.sql';
      File('$root/$migration')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(sql);
      // A changed bucket or a newer SQL needs a migration of its own: an
      // applied one is never run again.
      if (latest != null) {
        out.writeln(
          '${latest.path} differs (another bucket or an older SQL setup).',
        );
      }
      out.writeln(
        'Wrote $migration (bucket ${app.bucket}'
        '${privateChannels ? ', and ${StorageLayout.privateBucket(app.bucket)} '
                  'for private channels' : ''}).',
      );
    }

    final serviceRole = app.settings['SUPABASE_SERVICE_ROLE_KEY'] ?? '';
    if ((app.settings['SUPABASE_URL'] ?? '').isEmpty || serviceRole.isEmpty) {
      out.writeln(
        'Without SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY the bucket was not '
        'checked: the\nmigration creates it, public, when applied.',
      );
    } else {
      final storage = Storage(
        _url(app.settings, app.dotEnvKeys),
        app.bucket,
        out,
      )..useServiceRole(serviceRole);
      try {
        switch (await storage.bucketIsPublic()) {
          case null:
            await storage.createBucket();
            out.writeln('Created the public bucket ${app.bucket}.');
          case true:
            out.writeln('Bucket ${app.bucket} exists and is public.');
          case false:
            out.writeln(
              'warning: bucket ${app.bucket} exists but is NOT public, and '
              'apps download the APK by its\npublic URL. Make it public in '
              'Supabase Studio (Storage, bucket settings).',
            );
        }
      } finally {
        storage.close();
      }
    }
    out.writeln('''
Next:
  1. Apply $migration
     (`supabase db push`, or paste it into the SQL Editor).
  2. Let a publisher (a user who signed up to the project) upload:
       insert into public.app_distribution_publishers (user_id)
       select id from auth.users where email = lower('you@example.com');
     and set SUPABASE_ANON_KEY, SUPABASE_PUBLISHER_EMAIL and
     SUPABASE_PUBLISHER_PASSWORD in .env (keep .env out of git and out of the
     app's assets).
  3. dart run supabase_app_distribution --dry-run''');
    if (privateChannels) {
      out.writeln(
        '''
  Private channels: set `private_channels: true` under
  `supabase_app_distribution:` in pubspec.yaml, and add each tester:
       insert into public.app_distribution_testers (user_id, channel)
       select id, 'beta' from auth.users where email = lower('tester@example.com');''',
      );
    }
  }

  ({
    String pubspec,
    Map<String, String> config,
    String bucket,
    Map<String, String> settings,
    String dotEnvKeys,
  })
  _loadApp(Map<String, String> options, {bool refuseBundledSecrets = false}) {
    final file = File('$root/pubspec.yaml');
    if (!file.existsSync()) {
      throw PublishException(
        'No pubspec.yaml in $root: run from the root of the Flutter app.',
      );
    }
    final pubspec = file.readAsStringSync();
    final config = readPubspecOptions(pubspec);
    final bucket =
        options['--bucket'] ?? config['bucket'] ?? StorageLayout.defaultBucket;
    _checkName(bucket, 'bucket', allowSlash: false);
    final dotEnv = File('$root/.env');
    final fromFile = dotEnv.existsSync()
        ? parseDotEnv(dotEnv.readAsStringSync())
        : const <String, String>{};
    // Publish and init refuse. Link, prune and a dry run upload no APK, so
    // they only warn: prune must stay free to delete builds that carry a key.
    final secrets = dotEnv.existsSync()
        ? _secretsIn(dotEnv.readAsStringSync())
        : const <String>[];
    // Valid YAML: readPubspecOptions has refused anything else.
    final doc = secrets.isEmpty ? null : loadYaml(pubspec);
    final flutter = doc is Map<Object?, Object?> ? doc['flutter'] : null;
    final assets = flutter is Map<Object?, Object?> ? flutter['assets'] : null;
    // `- .env`, `- path: .env` (flavors, platforms and transformers aside),
    // or the app's root folder, which ships all its files, hidden ones too.
    bool shipsDotEnv(Object? entry) {
      final path = entry is Map<Object?, Object?> ? entry['path'] : entry;
      final uri = path is String ? Uri.tryParse(path) : null;
      return uri != null &&
          const {'/', '/.env'}.contains(Uri.parse('/').resolveUri(uri).path);
    }

    if (assets is List<Object?> && assets.any(shipsDotEnv)) {
      final message =
          '.env holds ${secrets.join(' and ')}, and pubspec.yaml lists .env '
          'under `flutter: assets:`,\nso every build carries .env inside the '
          'APK, which anyone can download from the\npublic bucket. Delete the '
          'line (a commented one ships too) and set it in the\nenvironment '
          '(or in your CI secrets). Then build the APK again: one built\n'
          'before still carries it. If an APK with it is already out, change '
          'the password\nor secret key too.';
      if (refuseBundledSecrets) throw PublishException(message);
      err.writeln('warning: $message');
    }
    return (
      pubspec: pubspec,
      config: config,
      bucket: bucket,
      settings: mergeSettings(fromFile, environment),
      // Names only, never values: tells "not set" from "set under another
      // name".
      dotEnvKeys: fromFile.isNotEmpty
          ? fromFile.keys.join(', ')
          : dotEnv.existsSync()
          ? '(no KEY=value line)'
          : '(no .env file)',
    );
  }

  String _url(Map<String, String> settings, String dotEnvKeys) {
    final url = (settings['SUPABASE_URL'] ?? '').replaceAll(RegExp(r'/+$'), '');
    if (url.isEmpty) {
      throw PublishException(
        'SUPABASE_URL is missing (looked in the environment and .env).\n'
        'In .env: $dotEnvKeys',
      );
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !(uri.isScheme('https') || uri.isScheme('http')) ||
        uri.host.isEmpty) {
      throw PublishException('SUPABASE_URL "$url" is not an http(s) URL.');
    }
    // A warning, not a refusal: self-hosted test setups run on plain http.
    if (uri.isScheme('http') &&
        uri.host != 'localhost' &&
        !(InternetAddress.tryParse(uri.host)?.isLoopback ?? false)) {
      err.writeln(
        'warning: SUPABASE_URL is http, not https: the password or secret key '
        'travels\nunencrypted, and anyone on the way can swap the APK a device '
        'installs first.',
      );
    }
    return url;
  }

  String _applicationId() {
    for (final name in ['build.gradle.kts', 'build.gradle']) {
      final file = File('$root/android/app/$name');
      if (!file.existsSync()) continue;
      final id = applicationIdFrom(file.readAsStringSync());
      if (id != null) return id;
      throw PublishException(
        'Cannot tell the Android applicationId from android/app/$name: it is '
        'missing, computed,\nor changed per flavor (several applicationId '
        'values or an applicationIdSuffix).\nSet the Storage folder to the '
        'applicationId of the build you publish (the app\nlooks up its own '
        'package name) in pubspec.yaml:\n'
        '  supabase_app_distribution:\n'
        '    folder: com.example.app',
      );
    }
    throw PublishException(
      'No android/app/build.gradle(.kts) in $root: run from the root of the '
      'Flutter app,\nor set `folder:` under `supabase_app_distribution:` in '
      'pubspec.yaml.',
    );
  }
}

/// Runs [commandLine] through the shell (on Windows `flutter` is a .bat, and
/// `build_command` is a shell line), inheriting the terminal so the build
/// shows live; returns its exit code.
///
/// Not `runInShell`: on Linux and macOS it quotes the whole line as one
/// command name, so `fvm flutter build apk` would be "not found".
Future<int> runCommandLine(String commandLine) async {
  try {
    final process = await Process.start(
      Platform.isWindows ? 'cmd' : '/bin/sh',
      [Platform.isWindows ? '/c' : '-c', commandLine],
      mode: ProcessStartMode.inheritStdio,
    );
    return await process.exitCode;
  } on ProcessException catch (e) {
    throw PublishException('Could not run $commandLine: ${e.message}');
  }
}

Future<String> _resolvePackageRoot() async {
  final lib = await Isolate.resolvePackageUri(
    Uri.parse(
      'package:supabase_app_distribution/supabase_app_distribution.dart',
    ),
  );
  if (lib == null) {
    throw const PublishException(
      'Cannot locate the supabase_app_distribution package: run init with '
      '`dart run` from an app that depends on it.',
    );
  }
  return File.fromUri(lib).parent.parent.path;
}

// Both end up in URLs and the bucket also in SQL: plain names only.
void _checkName(String value, String what, {required bool allowSlash}) {
  final part = r'[A-Za-z0-9_-][A-Za-z0-9._-]*';
  final pattern = allowSlash ? '^$part(/$part)*\$' : '^$part\$';
  if (!RegExp(pattern).hasMatch(value)) {
    throw PublishException(
      'The $what "$value" may only have letters, digits, ".", "_" and "-"'
      '${allowSlash ? ' (and "/" between parts)' : ''}.',
    );
  }
}

// The secrets in the text of a .env, commented lines included: the APK
// carries the whole file.
List<String> _secretsIn(String dotEnv) {
  final shipped = parseDotEnv(
    dotEnv.replaceAll(RegExp(r'^[ \t]*#+', multiLine: true), ''),
  );
  return [
    for (final key in const [
      'SUPABASE_PUBLISHER_PASSWORD',
      'SUPABASE_SERVICE_ROLE_KEY',
    ])
      if ((shipped[key] ?? '').isNotEmpty) key,
  ];
}

// A channel names a folder, also in the policies of private channels.
void _checkChannel(String name) {
  if (!RegExp(r'^[a-z0-9][a-z0-9-]{0,31}$').hasMatch(name)) {
    throw PublishException(
      'The channel "$name" may only have lowercase letters, digits and "-" '
      '(not first), up to 32.',
    );
  }
}

int? _positiveInt(String? text, String option) {
  if (text == null) return null;
  final value = int.tryParse(text);
  if (value == null || value < 1) {
    throw PublishException('$option needs a positive integer, not "$text".');
  }
  return value;
}

String _missingApk(File apk, String shown, {required bool built}) {
  final dir = apk.parent;
  final found = dir.existsSync()
      ? [
          for (final f in dir.listSync().whereType<File>())
            if (f.path.endsWith('.apk')) f.uri.pathSegments.last,
        ]
      : const <String>[];
  return [
    'No APK at $shown.',
    if (!built) 'Build it first, or drop --no-build.',
    if (found.isNotEmpty)
      'APKs in ${dir.path}: ${found.join(', ')}'
    else
      'There is no APK in ${dir.path}.',
    if (built)
      'If your build writes elsewhere (flavors write app-<flavor>-release.apk), '
          'set it in pubspec.yaml:\n'
          '  supabase_app_distribution:\n'
          '    apk_path: build/app/outputs/flutter-apk/app-<flavor>-release.apk',
  ].join('\n');
}

// [m] as a staged rollout to [percent] % of devices; with `null`, as a
// release for every device.
ReleaseManifest _atPercent(ReleaseManifest m, int? percent) =>
    ReleaseManifest.fromJson({...m.toJson(), 'rolloutPercent': percent});

String _mb(int bytes) => (bytes / 1024 / 1024).toStringAsFixed(1);
