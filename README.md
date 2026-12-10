<h1 align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_app_distribution/main/screenshots/banner.png" alt="supabase_app_distribution: Firebase App Distribution for Android, in your own Supabase" width="860">
</h1>

<p align="center">
  <a href="https://pub.dev/packages/supabase_app_distribution"><img src="https://img.shields.io/pub/v/supabase_app_distribution" alt="pub version"></a>
  <a href="https://pub.dev/packages/supabase_app_distribution/score"><img src="https://img.shields.io/pub/points/supabase_app_distribution?label=pub%20points&color=brightgreen" alt="pub points"></a>
  <a href="https://pub.dev/packages/supabase_app_distribution/score"><img src="https://img.shields.io/pub/likes/supabase_app_distribution" alt="likes"></a>
  <a href="https://flutter.dev"><img src="https://img.shields.io/badge/Flutter-%3E%3D3.44.0-blue" alt="Flutter SDK"></a>
  <a href="https://github.com/Franklyn-R-Silva/supabase_app_distribution/actions/workflows/ci.yaml"><img src="https://github.com/Franklyn-R-Silva/supabase_app_distribution/actions/workflows/ci.yaml/badge.svg" alt="CI"></a>
  <a href="https://scorecard.dev/viewer/?uri=github.com/Franklyn-R-Silva/supabase_app_distribution"><img src="https://api.scorecard.dev/projects/github.com/Franklyn-R-Silva/supabase_app_distribution/badge" alt="OpenSSF Scorecard"></a>
  <a href="https://www.bestpractices.dev/projects/17700"><img src="https://www.bestpractices.dev/projects/17700/badge" alt="OpenSSF Best Practices"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-yellow.svg" alt="License: MIT"></a>
</p>

**Firebase App Distribution for Supabase: one command builds your Android APK
and publishes it to Supabase Storage, and the installed app updates itself
from there.**

No Play Store and no Firebase project: the APK, its manifest and the list of
who may publish live in the Supabase project you already run.

<p align="center">
  <a href="#how-it-looks">How it looks</a> ·
  <a href="#five-minute-setup">Setup</a> ·
  <a href="#bucket-folder-and-build">Bucket, folder and build</a> ·
  <a href="#forcing-an-update">Forcing an update</a> ·
  <a href="#the-manifest">The manifest</a> ·
  <a href="#limits">Limits</a> ·
  <a href="https://github.com/Franklyn-R-Silva/supabase_app_distribution/tree/main/docs">Documentation</a> ·
  <a href="https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/CHANGELOG.md">Changelog</a>
</p>

## How it looks

An optional update is a banner below the app: it shows the size and the
release notes, then the download, then hands the APK to Android's installer.
A required one replaces the app until it is installed. Both follow the app's
Material theme, and an `UpdateGateTheme` restyles them: colors, fonts, the
progress bar, motion, and a compact one-line or floating-pill layout.

<p align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_app_distribution/main/screenshots/update-flow.gif" alt="A notes app on a phone: a teal banner appears at the bottom reading Version 1.4.0 is available (31.1 MB) with two release notes and the buttons Not now and Update; Update is tapped, the banner counts the download up to 100% with a progress bar, then shows Installing the update" width="300">
</p>

<p align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_app_distribution/main/screenshots/states.png" alt="The same notes app in four states: the optional-update banner with Not now and Update; the banner downloading at 62%; a failed download in red reading The downloaded file is incomplete, with Not now and Try again; and the full-screen Update required page with the notes and an Update button" width="860">
</p>

## Five-minute setup

### 1. Add the package

```sh
flutter pub add supabase_app_distribution
```

### 2. Run the SQL

Run
[`supabase/app_distribution.sql`](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/supabase/app_distribution.sql)
once per Supabase project, in the SQL editor. Or let
`dart run supabase_app_distribution init` copy it into the app's
`supabase/migrations/` and apply it like any other migration. It is
re-runnable. It creates the public `downloads_app` bucket and the list of
publishers, and only those publishers may write to the bucket.
→ [Supabase setup](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/supabase-setup.md)

### 3. Add a publisher

The publisher signs in as an ordinary user of the project, so the person signs
up first (or you create the user in Authentication > Users). Then add the
account:

```sql
insert into public.app_distribution_publishers (user_id)
select id from auth.users where email = lower('someone@example.com');
```

`INSERT 0 0` means no account has that e-mail yet. Revoking is one `delete`
from the same table.

### 4. Put the keys in `.env`

In the app's root, next to `pubspec.yaml`:

```sh
SUPABASE_URL=https://<project-ref>.supabase.co
SUPABASE_ANON_KEY=sb_publishable_...
SUPABASE_PUBLISHER_EMAIL=someone@example.com
SUPABASE_PUBLISHER_PASSWORD=...
```

Keep `.env` out of git. Environment variables win over the file, so CI can
pass them without one. If the app bundles `.env` as an asset (as
`flutter_dotenv` does), keep the password and the secret key out of it: they
would ship inside the public APK. Pass them as environment variables instead;
publishing and `init` refuse to run while `.env` holds either and
`pubspec.yaml` lists it under `flutter: assets:`. With `--no-build` or
`--apk`, the publisher also reads the `.env` inside the APK, which may predate
today's.

`SUPABASE_ANON_KEY` takes the project's publishable key (`sb_publishable_...`,
under Project Settings > API Keys); the legacy `anon` key still works where
legacy keys are enabled.

`SUPABASE_SERVICE_ROLE_KEY` also works, instead of the login: the secret key
(`sb_secret_...`), or the legacy `service_role` key where enabled. It bypasses
RLS on the whole database, so the login wins when both are set.

### 5. Publish

```sh
dart run supabase_app_distribution
```

It reads `version:` from `pubspec.yaml` and raises the build number when it
is not above the published one. Then it runs `flutter build apk --release`,
checks that the APK's versionCode is that build number, refuses an APK
signed with another key than the published one, uploads the APK and checks
that its public URL serves it, then uploads its `release.json` and, last, the
`latest.json` the apps read. Commit the `pubspec.yaml` change.

The release notes come from `--notes "..."` or from the version's section of
`CHANGELOG.md`; without either, the publish stops. The semver is yours to
edit; only the build number moves by itself. To see what would be published
first, add `--dry-run`:

<p align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_app_distribution/main/screenshots/publish.gif" alt="dart run supabase_app_distribution --dry-run in a terminal: it reads the published 1.3.2+11, raises the build number to 12, checks the APK and its signing key, prints the latest.json it would upload, and ends with: nothing was built, edited or uploaded" width="860">
</p>

→ [Publishing](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/publishing.md)

### 6. Add the widget

```dart
final updates = SupabaseAppDistribution(Supabase.instance.client);

runApp(MaterialApp(
  builder: (context, child) => UpdateGate(distribution: updates, child: child!),
  home: const HomePage(),
));
```

`UpdateGate` checks when the app starts and each time it comes back to the
foreground, and every `checkEvery` if set, for an app that stays open all day;
with `listenForReleases`, also soon after a publish, over Supabase Realtime.
An optional update shows a banner with "Update" and "Not now". A
required one replaces the app with a screen that cannot be dismissed. For a
fleet of company phones, `autoUpdate: AutoUpdate.unmetered` starts the update
without a tap on Wi-Fi, and a required one on any network; it installs by
itself only when Android will not ask to confirm, and otherwise waits for
"Install". `allowLaterWhileDownloading` lets "Not now" hide a download that
goes on, and `onCheckError` hands each failed check to the app's own
telemetry. A
[background job](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/in-app-updates.md#downloading-in-the-background)
can download it ahead of time and, with `installInBackground`,
[install it while the app is closed](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/in-app-updates.md#installing-with-the-app-closed),
again only when Android will not ask. To
restyle them, add an `UpdateGateTheme`; to draw your own UI, pass
`bannerBuilder` and `requiredBuilder`.
→ [In-app updates](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/in-app-updates.md)

## Bucket, folder and build

Every key is optional, in a `supabase_app_distribution:` section of the app's
`pubspec.yaml`:

```yaml
supabase_app_distribution:
  bucket: releases
  folder: com.example.app
  build_command: fvm flutter build apk --release --flavor prod -t lib/main_prod.dart
  apk_path: build/app/outputs/flutter-apk/app-prod-release.apk
```

| Key | Default | What it does |
|---|---|---|
| `bucket` | `downloads_app` | The Storage bucket. `--bucket` overrides it for one run. `init` writes it into the SQL it copies. |
| `folder` | The `applicationId` in `android/app/build.gradle(.kts)` | The app's folder in the bucket. Set it when the publisher cannot read the id: computed, or changed per flavor (`applicationIdSuffix`). |
| `build_command` | `flutter build apk --release` | Replaces the whole build: flavors, `fvm`, `make apk`, dart-defines. |
| `apk_path` | `build/app/outputs/flutter-apk/app-release.apk` | Where `build_command` leaves the APK. |
| `signing_sha256` | Off | Pins the signing certificate from the first publish on. The key of the published release is always checked too. |
| `split_per_abi` | `false` | Builds and publishes one APK per ABI, as `--split-per-abi`; see [One APK per ABI](docs/publishing.md#one-apk-per-abi). |
| `prune_keep` | Off | After every publish, deletes all but the newest `n` builds; see [Freeing space](docs/publishing.md#freeing-space). |

The app must read the same place. Without arguments it uses `downloads_app`
and its own application id; otherwise pass what the publisher uses:

```dart
SupabaseAppDistribution(
  Supabase.instance.client,
  bucket: 'releases',
  folder: 'com.example.app',
);
```

`--no-build` publishes the APK already at `apk_path`, and `--apk <path>` the
file you name. Neither raises the build number, so an APK whose build is not
above the published one is refused. The APK's own versionCode must also be
the build being published, so a `build_command` that passes its own
`--build-number` is refused too. `--dry-run` runs every check and prints
the manifest, and builds, edits and uploads nothing.

## Forcing an update

```sh
dart run supabase_app_distribution --mandatory    # everyone below this build must update
dart run supabase_app_distribution --min-build 40 # only builds below 40 must update
```

Both set `minSupportedBuild` in the manifest. A device below it gets the
blocking screen; a device at or above it gets the optional banner.

A later release never lowers it: the publisher writes the higher of the
requested floor and the published one. So a critical fix stays forced when
you publish an optional release the next day, for every device that has not
installed it yet. To lower it on purpose, edit `latest.json` in Supabase
Studio, and upload it with `cache-control: max-age=60` or wait an hour before
pruning: see [Freeing space](docs/publishing.md#freeing-space).

## The manifest

```text
<bucket>/<folder>/latest.json                       <- the pointer apps read
<bucket>/<folder>/candidate.json                    <- a staged rollout, if any
<bucket>/<folder>/<semver>/<build>/release.json     <- history, same content
<bucket>/<folder>/<semver>/<build>/app-release.apk
<bucket>/<folder>/<semver>/<build>/app-<abi>-release.apk   <- with --split-per-abi
```

```json
{
  "version": "1.4.0+12",
  "semver": "1.4.0",
  "build": 12,
  "url": "https://<project-ref>.supabase.co/storage/v1/object/public/downloads_app/com.example.app/1.4.0/12/app-release.apk",
  "sizeBytes": 31457280,
  "sha256": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
  "publishedAt": "2026-12-07",
  "notes": "- Fixes the login on slow networks.",
  "minSupportedBuild": 10,
  "signingCertSha256": "7d37b1...",
  "packageName": "com.example.app",
  "minSdk": 24
}
```

- `build` decides: it is the Android `versionCode`. The app updates when it is
  above the installed one. Semvers are not compared.
- `sha256` and `sizeBytes` are checked on the device before the installer
  opens.
- `minSupportedBuild` is the forced-update floor; absent means every update is
  optional.
- `signingCertSha256` lets the next publish refuse an APK signed with another
  key.
- `packageName` (optional) lets the next publish refuse another app's APK,
  such as another flavor's, in the same folder.
- `minSdk` (optional) is the APK's `minSdkVersion`. A device on an older
  Android is not offered the release, so a required one cannot block it.
- `apks` (optional, written by `--split-per-abi`) has the `url`, `sha256` and
  `sizeBytes` of each ABI's APK, and apps that know it prefer it over the
  top-level fields, which are the `arm64-v8a` APK's. A hand edit changes or
  removes it together with them.

Each build has its own folder and a build number above every folder in the
bucket, and only the pointers, `latest.json` and `candidate.json`, are
uploaded with overwrite: a build's APK or `release.json` is never replaced, not even by a new build of the same semver
or after a rollback. Only `semver`, `build`, `url` and `sha256` are required.
A hand edit in Supabase Studio is read leniently: `"12"` is accepted as build
12.

## Limits

- **Android only.** On other platforms `checkForUpdate()` returns `null` and
  `UpdateGate` shows the app as it is.
- **Android refuses downgrades.** The build number only grows. `rollback
  --to <build>` points `latest.json` back at an earlier build, so devices that have not
  updated stop getting the bad one; those that installed it keep it until
  you publish the fix with a higher build number. A
  [staged rollout](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/publishing.md#staged-rollouts)
  (`--rollout 10`) gives a release to a share of the devices first, to raise,
  promote or halt.
- **The same signing key, always.** Android does not replace an app signed
  with another key. The publisher refuses such an APK unless you pass
  `--allow-new-signing-key`; after that, every user has to uninstall and
  install again by hand, losing the app's data.
- **A registered app, from 2027.** Certified Android devices will only update
  apps registered by a verified developer. Register the app and its signing
  key before then: see
  [Developer verification](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/publishing.md#developer-verification).
- **The bucket is public.** Anyone with the URL can download the APK. Put
  nothing in it you would not hand out. A
  [private channel](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/supabase-setup.md#private-channels)
  is the exception: only its signed-in testers (and whoever they share it
  with) can download it.
- **Not for apps from Google Play.** Play's policy forbids an app it
  distributes from updating itself any other way.
- **File size.** The project's upload limit applies: 50 MB on the Free plan,
  more on paid plans. `--split-per-abi` publishes one smaller APK per ABI.

## Documentation

| | |
|---|---|
| [Publishing](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/publishing.md) | The command, credentials, the build number, the build, the signing lock, release notes, every flag, CI, rolling back, errors |
| [In-app updates](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/in-app-updates.md) | `SupabaseAppDistribution`, `UpdateGate` and its texts, styling, your own UI, a custom bucket and folder, Android permissions, silent updates |
| [Supabase setup](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/supabase-setup.md) | The SQL, the bucket name, adding and revoking publishers, file size, why not `service_role` |
| [Migrating from a hand-written script](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/migrating.md) | Moving an app and its installed devices from your own publish script and update checker |

Found a security issue? See [SECURITY.md](SECURITY.md); please do not open a
public issue.

## License

[MIT](LICENSE) © Franklyn R. Silva
