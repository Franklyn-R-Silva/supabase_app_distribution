# Publishing a release

From the root of the Flutter app:

```sh
dart run supabase_app_distribution
```

That builds the release APK, settles its version, checks its signing key and
uploads it to Supabase Storage, where installed apps find it. No script and no
configuration file are required.

## First time

1. Add the package to the app: `flutter pub add supabase_app_distribution`.
2. Put the settings in `.env` at the app root (or in environment variables,
   which win over `.env`):

   ```sh
   SUPABASE_URL=https://<project>.supabase.co
   # Preferred: a publisher login, which RLS limits to the bucket.
   SUPABASE_ANON_KEY=sb_publishable_...
   SUPABASE_PUBLISHER_EMAIL=release@example.com
   SUPABASE_PUBLISHER_PASSWORD=...
   # Or the secret key, which bypasses RLS on the whole database.
   # SUPABASE_SERVICE_ROLE_KEY=sb_secret_...
   ```

   The keys are under Project Settings > API Keys: `SUPABASE_ANON_KEY` takes
   the publishable key and `SUPABASE_SERVICE_ROLE_KEY` the secret key. The
   legacy `anon` and `service_role` keys still work where legacy keys are
   enabled.

   Keep `.env` out of git, and never list it as a Flutter asset: an asset ships
   inside the APK, and anyone who downloads the app could then publish to your
   users.
3. Run `dart run supabase_app_distribution init`. It copies the SQL setup into
   `supabase/migrations/<timestamp>_app_distribution.sql` and, when
   `SUPABASE_SERVICE_ROLE_KEY` is set, creates the public bucket.
4. Apply that migration (`supabase db push`, or paste it into the SQL Editor).
   Then the publisher signs up to the project as an ordinary user, and you let
   that account upload:

   ```sql
   insert into public.app_distribution_publishers (user_id)
   select id from auth.users where email = lower('release@example.com');
   ```

   Revoking a publisher is one `delete` on the same table. The details are in
   [Supabase setup](supabase-setup.md).
5. Try it: `dart run supabase_app_distribution --dry-run`.

<p align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_app_distribution/main/screenshots/publish.gif" alt="dart run supabase_app_distribution --dry-run in a terminal: it reads the published 1.3.2+11, raises the build number to 12, checks the APK and its signing key, prints the latest.json it would upload, and ends with: nothing was built, edited or uploaded" width="860">
</p>

## What a publish does

In this order, and each step stops the publish when it fails:

1. Signs in and checks the publisher rights (with the secret key, that it
   sees the bucket: a publishable key there would not), so a missing grant
   or a wrong key fails before the build, not halfway through the upload.
2. Reads `latest.json` of the app's folder through its public URL, the same
   address the app polls, so a bucket the devices cannot read stops here
   (none yet means this is the first release). Then it reads it again from
   the bucket, signed in: the CDN may serve the previous copy for up to 60 s,
   and the build number, the forced-update floor and the signing key must
   come from the current one. A `latest.json` the bucket holds but the
   public URL does not serve stops the publish: devices could not read it.
   A `--dry-run` without credentials reads only the public URL, with a
   `cacheNonce` query that gets past the CDN; that query is documented for
   the Smart CDN only.
3. Lists the app's build folders, settles the version (see below) and finds
   the release notes.
4. Writes the new build number to `pubspec.yaml` if it changed, and builds:
   `flutter build apk --release`, or your `build_command`.
5. Checks the APK with `aapt2`: its versionCode must be the build being
   published, and its package must be the one the published release
   recorded and, when the folder is the default, the `applicationId`. Then
   checks its signing key (see below).
6. Uploads `<folder>/<semver>/<build>/app-release.apk` (in 6 MB resumable
   chunks above 6 MB), or one `app-<abi>-release.apk` per ABI with
   `--split-per-abi`, and reads it back through its public URL to confirm the
   size. Each build gets its own folder, and only the pointers, `latest.json`
   and a staged rollout's `candidate.json`, are uploaded with overwrite: if a
   build's file is already there, Storage refuses it and the publish stops,
   so a published APK is never replaced.
7. Uploads `<folder>/<semver>/<build>/release.json`, then
   `<folder>/latest.json` (`candidate.json` with `--rollout`, see
   [Staged rollouts](#staged-rollouts)): the same manifest, the pointer last,
   so devices never see a release whose APK is not there. Before moving the
   pointer it lists the build folders again, and stops if another publish
   took a build as high meanwhile.
8. Sends a "check now" notice over Supabase Realtime Broadcast, through
   `POST /realtime/v1/api/broadcast` with the same credentials, on the topic
   `app_distribution:<folder>`, for the apps with
   [`listenForReleases`](in-app-updates.md#what-the-user-sees). It carries no
   release data. Unlike the steps above, a failure only warns: one attempt,
   given 10 s, and the apps find the release on their next check anyway.
   `--no-notify` skips it, and `--dry-run` prints it.

## First install

Once a release is out, a device that does not have the app yet installs it
from the APK's public link:

```sh
dart run supabase_app_distribution link
```

It reads `latest.json` and prints the version, the size and the link of the
published APK. It needs only `SUPABASE_URL`, and fails when nothing is
published yet. The link is to that build, not to "the latest": once
installed, the app updates itself. Of a release published with
`--split-per-abi`, it links the `arm64-v8a` APK, which most phones run, and
lists the other ABIs' links below it: a 32-bit-only device needs
`armeabi-v7a`.

Send the link to the device (chat, e-mail), or show it as a QR code with any
QR tool, such as `qrencode -t ANSIUTF8 '<link>'`. On the device:

1. Open the link in the browser and download the APK.
2. Open the download. Android refuses to install it until you allow **Install
   unknown apps** for the app that opened it: tap **Settings** on the prompt
   and turn on **Allow from this source** (or Settings > Apps > Special app
   access > Install unknown apps > the browser). On Android 7 it is the
   global **Unknown sources** switch under Settings > Security.
3. Go back and tap **Install**. Google Play Protect may warn about an app it
   does not know; choose to install anyway.

From 2027, certified Android devices only install and update apps registered
by a verified developer (in Brazil, Indonesia, Singapore and Thailand, apps
from a few app stores already). Register the app in the Android Developer
Console (the free limited distribution account, for students and hobbyists,
covers up to 50 devices), or install with `adb` or the advanced flow. See
[Developer verification](#developer-verification).

Later updates come through the app. To make them silent, allow **Install
unknown apps** for the app itself too (see
[silent updates](in-app-updates.md#silent-updates)).

## Options

| Flag | Effect |
| --- | --- |
| `--dry-run` | Run every check and print the manifest; build, edit and upload nothing. Needs only `SUPABASE_URL`. |
| `--no-build` | Publish the APK already built. Refuses instead of raising the build number. |
| `--apk <path>` | Publish this APK; implies `--no-build`. |
| `--notes <text>` | Release notes. Default: the version's section of `CHANGELOG.md`. |
| `--mandatory` | Every older build must update: `minSupportedBuild` becomes this build. |
| `--min-build <n>` | Builds below `n` must update. |
| `--rollout <percent>` | Only this share of devices (1 to 99) gets the release, until it is promoted (see [Staged rollouts](#staged-rollouts)). |
| `--channel <name>` | Publish to a release channel, such as `beta`, instead of `latest.json` (see [Channels](#channels)). |
| `--bucket <name>` | Storage bucket. Wins over `pubspec.yaml`. |
| `--allow-new-signing-key` | Publish an APK signed with a different key (see below). |
| `--split-per-abi` | Build and publish one APK per ABI (see below). |
| `--no-notify` | Send no Realtime notice to the apps that listen for releases. |
| `-h`, `--help` | Usage. |

`dart run supabase_app_distribution init [--bucket <name>]` sets up the bucket
and the SQL, as described above; with `--private-channels`, also the private
bucket and the testers of [private channels](supabase-setup.md#private-channels). `dart run supabase_app_distribution link
[--bucket <name>]` prints the install link (see [First install](#first-install)).
`rollout <percent>`, `promote` and `halt` raise, finish and stop a staged
rollout (see [Staged rollouts](#staged-rollouts)); `promote --from <channel>`
gives a channel's release to every device (see [Channels](#channels));
`rollback --to <build>` points `latest.json` back at an earlier build (see
[Rolling back](#rolling-back)).

## Options in pubspec.yaml

All optional, under one section:

```yaml
supabase_app_distribution:
  bucket: downloads_app            # default: downloads_app
  folder: com.example.app          # default: the Android applicationId
  signing_sha256: "AB:CD:EF:…"     # the published release's key is checked too
  build_command: fvm flutter build apk --release --flavor prod
  apk_path: build/app/outputs/flutter-apk/app-prod-release.apk
  prune_keep: 3                    # default: off
  private_channels: true           # default: false
```

- **`folder`**: where the app's releases live in the bucket. The default is
  the `applicationId` of `android/app/build.gradle(.kts)`, which is also what
  the app uses to find its releases, so both agree with no configuration. When
  flavors change the id (`applicationIdSuffix`, or one `applicationId` per
  flavor) the publisher cannot know which one you publish and asks you to set
  it: use the `applicationId` the published APK has.
- **`build_command`**: replaces `flutter build apk --release`, run through the
  shell. Use it for flavors, `--obfuscate`, `--dart-define-from-file`, `fvm`,
  a Makefile, or whatever builds your release.
- **`apk_path`**: where that build leaves the APK. Flavors write
  `app-<flavor>-release.apk`; if the APK is missing after the build, the error
  lists the APKs it found next to the expected path.
- **`signing_sha256`**: pins the signing certificate (SHA-256, with or without
  colons). Not a secret: every APK carries it.
- **`prune_keep`**: prunes old builds after every publish (see
  [Freeing space](#freeing-space)).
- **`private_channels`**: `--channel` publishes to the private bucket, for
  testers only, and every publish counts its builds (see
  [Private channels](supabase-setup.md#private-channels)).

## One APK per ABI

A release APK carries the native code of three ABIs (`arm64-v8a`,
`armeabi-v7a`, `x86_64`), and a device runs only one of them.
`--split-per-abi`, or `split_per_abi: true` in `pubspec.yaml`, builds with

```sh
flutter build apk --release --split-per-abi -Pforce-version-code-ignoring-abi=true
```

and publishes each `app-<abi>-release.apk` into the build's folder. Each device
then downloads only its own, much smaller APK. It is also the way past the
Supabase Free plan's limit of **50 MB per file**, which cannot be raised on
Free: a universal APK passes it quickly once the app has a few native
libraries, and from then on the upload fails.

Every APK gets the checks a single APK gets (versionCode, package, signing
key), and all must be signed with the same key. The manifest lists them under
`apks`; its top-level `url`, `sha256` and `sizeBytes` are the `arm64-v8a`
APK's, so apps on 0.1.x keep updating. A build may leave out ABIs
(`--target-platform`), but not `arm64-v8a`.

**Devices left out.** A device with none of the release's ABIs, such as a
32-bit phone (`armeabi-v7a` only) when `armeabi-v7a` was left out, is not
offered the release at all: it stays on the build it has, with no update
screen, even when the release is required (`--mandatory`). The publisher
warns when `armeabi-v7a` is missing, louder when older builds must update,
since those devices then escape the forced update.

**The versionCode flag.** Without `-Pforce-version-code-ignoring-abi=true`,
Flutter adds 1000 × the ABI code (`armeabi-v7a` 1, `arm64-v8a` 2, `x86_64` 4)
to each versionCode so that Google Play accepts the variants: build 42 becomes
2042 for `arm64-v8a`. The app compares its versionCode with `build`, so the
publisher refuses such APKs. A `build_command` has to pass the flag itself:

```yaml
supabase_app_distribution:
  split_per_abi: true
  build_command: fvm flutter build apk --release --split-per-abi -Pforce-version-code-ignoring-abi=true
```

The APKs are read where Flutter writes them,
`build/app/outputs/flutter-apk/app-<abi>-release.apk`, after deleting the ones
an earlier build left there. `apk_path` and `--apk` name a single APK and are
refused with it, and a flavor's split build (`app-<abi>-<flavor>-release.apk`)
is not found yet.

**Before you turn it on**, update the fleet to a version of this package with
per-ABI support. Apps on 0.1.x ignore `apks` and download the `arm64-v8a` APK,
which most phones run but a 32-bit-only (`armeabi-v7a`) device cannot install.
With `--mandatory`, such a device stays on the blocking screen until a release
is published without `--split-per-abi`.

## Versions

The app compares `build` (the `+N` of `version:`, Android's `versionCode`),
never the semver: as text, `1.9.0` comes after `1.10.0`.

- If the local build number is not above the published one, the publisher sets
  it to the published build + 1 in `pubspec.yaml` (only that line changes) and
  says so. Commit the change.
- "The published one" is the highest `<semver>/<build>/` folder in the bucket,
  or the build of `latest.json` if that is higher: not only the one
  `latest.json` points at. So the next build goes above a rolled-back build,
  above the builds of a deleted `latest.json`, and above a publish that
  stopped after uploading. Without `latest.json`, the signing key and
  `minSupportedBuild` come from the newest `release.json`. Listing the bucket
  needs the publisher's credentials: a `--dry-run` with only `SUPABASE_URL`
  goes by `latest.json` alone, and may show a lower number than the real run
  takes.
- The semver is yours to edit. A new build of the same semver gets a folder of
  its own; nothing already published is replaced.
- With `--no-build` or `--apk` the APK already carries its version, so a stale
  build number is refused instead: Android would not install it over the
  current one, and the app would not offer it.
- The APK's own versionCode must equal the build being published. An older APK
  (`--apk`, `--no-build`) or a `build_command` that passes its own
  `--build-number` is refused: devices would install it, still report the old
  build, and be offered the same update forever. This reads the APK with
  `aapt2` from the Android SDK build-tools, next to `apksigner`. Without
  `aapt2` the publish stops once a release is out, and also on the first one
  when the APK may not carry the build number: `--apk`, `--no-build`,
  `--split-per-abi` or a `build_command`. Only the default build of a first
  release goes on, with a warning.

## Signing key

Android refuses to update an app with an APK signed by another key
(`INSTALL_FAILED_UPDATE_INCOMPATIBLE`), and there is no remote fix: every user
has to uninstall and reinstall. The usual cause is a release build that falls
back to the debug key because the release keystore was missing.

So the publisher reads the APK's certificate with `apksigner` (from the Android
SDK build-tools, found through `ANDROID_HOME`, `ANDROID_SDK_ROOT` or
`android/local.properties`) and compares it with both pins: `signingCertSha256`
of the published release, the key the installed apps have, and
`signing_sha256` in `pubspec.yaml` when set. The first release records its
key. An APK that differs from either is refused unless you pass
`--allow-new-signing-key`, which you should only do when every device is being
moved to a new key on purpose: a `signing_sha256` copied from the refused APK
does not let it through.

If `apksigner` cannot run (no SDK, no Java) and a key is pinned, the publish
stops: an unchecked key could break every installed app. Before any key is
pinned it only warns, and the next publish that can run `apksigner` records it.

## Developer verification

Google now requires Android apps to be registered by a
[verified developer](https://developer.android.com/developer-verification).
On a certified device (one that ships with Google Play), Android refuses to
install or update an app that is not registered. Updates of an app installed
long ago are refused too.

When it applies:

- **Since 30 September 2026**, in Brazil, Indonesia, Singapore and Thailand,
  but only for installs from a few app stores: Google Play, Galaxy Store, and
  the stores of Honor, OPPO, Transsion, vivo and Xiaomi. An app that updates
  itself through this package is not one of them, so it is not checked yet.
- **In 2027**, worldwide, for every app on certified devices. From
  then on, an app that is not registered stops updating.
- **Never** on devices that are not certified (AOSP builds, devices without
  Google Play), and never for `adb` installs.

Register before 2027:

1. Create an account in the
   [Android Developer Console](https://developer.android.com/developer-verification/guides/android-developer-console),
   or use your Play Console account. A full account needs an ID check and a
   $25 fee; an organization also needs a D-U-N-S number. The free
   [limited distribution account](https://developer.android.com/developer-verification/guides/limited-distribution)
   needs no ID and covers up to 50 devices. Each device accepts the app
   through a QR code or a link. Google offers it to students and hobbyists.
2. Register the package name (the `applicationId`) with the SHA-256
   fingerprint of the signing key. Use the key the publisher pins:
   `signing_sha256` in `pubspec.yaml`, or `signingCertSha256` in the published
   `latest.json`. Registration links the package to that key.
3. Prove you hold the key: the console gives you a small file to put in the
   APK's assets. Sign that APK with the release key and upload it.

Without registration, two ways still work:

- **`adb install -r app-release.apk`** installs and updates with no check.
- **The advanced flow**, set up once on each device: turn on developer
  options, confirm nobody is coaching you, restart, wait one day, then confirm
  with a fingerprint, face or PIN. It stays on for 7 days or for good. Each
  install shows a warning with "Install anyway". Turned off, updates fail
  again.

Managed devices: Google exempts apps an organization deploys through its own
store to devices enrolled in Android Enterprise (fully managed, or a work
profile). It does not say whether an app that updates itself on such a device
is exempt too, and it advises registering these apps anyway.

Google does not document yet what Android 8 to 16 QPR1 tell the app when they
block an update, or what happens to an APK signed with a key that is not
registered. What the app sees on newer Android is in
[In-app updates](in-app-updates.md#without-the-widget).

## Release notes

`--notes "..."`, or the items of the version's section in `CHANGELOG.md`
(`## 1.2.0` or `## [1.2.0]`, one `- item` or `* item` per line; wrapped lines
are joined and release-please commit links are dropped). Without either the
publish stops: the notes are what the update screen shows, and a release
without them tells no one why to install it.

## Forced updates

`--mandatory` sets `minSupportedBuild` to the build being published;
`--min-build <n>` sets it to `n`. Apps below it must update before they can be
used. The published value is never lowered by a later publish, so a forced
update survives the optional releases that follow it. To lower it on purpose,
edit `latest.json` in Supabase Studio, minding its cache (see
[Freeing space](#freeing-space)).

A device that cannot install the release is not forced, and not offered it at
all: it keeps the build it has, with no blocking screen, until a release it
can install. That is a device on an Android older than the APK's
`minSdkVersion`, which the publisher reads from the APK into `minSdk`, or one
whose processor the release has no APK for (see
[One APK per ABI](#one-apk-per-abi)). Apps on 0.1.x check neither, and block
on a forced update they cannot install.

## In CI

The settings come from environment variables, so a job needs no `.env`:

```yaml
jobs:
  publish:
    runs-on: ubuntu-latest
    # One publish at a time: two at once can pick the same build number.
    # Under one semver the second stops with HTTP 409; under two (1.4.1+8
    # and 1.5.0+8) both upload, and the check before latest.json stops them.
    concurrency:
      group: supabase-app-distribution
      cancel-in-progress: false
    steps:
      - uses: actions/checkout@v7
      - uses: subosito/flutter-action@v2
        with:
          channel: stable
      - run: flutter pub get
      - run: dart run supabase_app_distribution --notes "$NOTES"
        env:
          # Through the environment, never `${{ }}` inside `run:`: a generated
          # release body carries other people's PR titles, which the shell
          # would run.
          NOTES: ${{ github.event.release.body }}
          SUPABASE_URL: ${{ secrets.SUPABASE_URL }}
          SUPABASE_ANON_KEY: ${{ secrets.SUPABASE_ANON_KEY }}
          SUPABASE_PUBLISHER_EMAIL: ${{ secrets.SUPABASE_PUBLISHER_EMAIL }}
          SUPABASE_PUBLISHER_PASSWORD: ${{ secrets.SUPABASE_PUBLISHER_PASSWORD }}
```

The job must sign with your release keystore (restore it from a secret in the
way your Gradle config expects), or the signing check refuses the APK. GitHub's
Ubuntu runners have the Android SDK, so `apksigner` is found. A raised build
number is written to the job's checkout only; the next run starts from the
published build anyway.

## Freeing space

Every publish adds a folder of its own, and nothing deletes the old ones. At
30–60 MB an APK, the Supabase Free plan's 1 GB of file storage holds about
twenty releases; after that, uploads fail. `prune` deletes the old builds:

```sh
dart run supabase_app_distribution prune --keep 3 --dry-run  # what would go, and the space freed
dart run supabase_app_distribution prune --keep 3            # asks, then deletes
dart run supabase_app_distribution prune --keep 3 --yes      # no question, for scripts and CI
```

- It keeps the newest `n` builds by build number, and always the builds
  `latest.json`, `candidate.json` and each channel's `latest.json` point at,
  even when a rollback left them older than those.
  It reads `latest.json` from the bucket with the publisher's credentials,
  not through the public URL, whose CDN may serve the one before a rollback
  for up to 60 s. Without a readable `latest.json` (deleted or invalid) it
  deletes nothing.
- Every other `<semver>/<build>/` folder goes whole: its APKs and its
  `release.json` in one request. Folders with other names, `latest.json` and
  the folders of other apps are never touched.
- `--keep 0` and `--keep 1` are refused: a device that read `latest.json`
  just before a publish must still find the build it was told about. For the
  same reason, the prune `prune_keep` runs after a publish always keeps the
  builds `latest.json` and `candidate.json` named before it, even below a
  partial or rolled-back build. A manual `prune` does not know them: run it
  at least 60 s after a publish, once the CDN serves the new pointers.
- A `latest.json` edited by hand in Supabase Studio (a rollback, a lowered
  floor) gets Studio's cache of one hour, not the publisher's 60 s, so the
  CDN may send devices to the build it named before for that long. Wait an
  hour before pruning, or upload the edited file with a short cache:

  ```sh
  curl -X POST "$SUPABASE_URL/storage/v1/object/downloads_app/com.example.app/latest.json" \
    -H "apikey: $SUPABASE_SERVICE_ROLE_KEY" \
    -H "x-upsert: true" -H "cache-control: max-age=60" \
    -H "content-type: application/json" --data-binary @latest.json
  ```

  With a legacy `service_role` key, also pass
  `-H "authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY"`.
- It needs the credentials of a publish, even with `--dry-run`: only
  publishers may list the bucket. Without a terminal to ask (CI) it needs
  `--yes`.
- Storage's listing compares names without case, so the folders of two apps
  in one bucket must differ by more than case (`com.acme.Shop` and
  `com.acme.shop` would mix their newest builds).

To prune on every publish, set `prune_keep: <n>` in `pubspec.yaml`; it is off
by default, and `n` must be 2 or more, since devices may read the previous
`latest.json` from the CDN for up to 60 s. It runs right after `latest.json`
moves. If it fails, the release is out anyway, so the publish only warns.

## Staged rollouts

A staged rollout gives a release to a share of the devices first, so a crash
on start or a screen broken on one Android version reaches a few of them
instead of the whole fleet:

```sh
dart run supabase_app_distribution --rollout 10   # build and publish to 10% of the devices
dart run supabase_app_distribution rollout 50     # raise it to 50%
dart run supabase_app_distribution promote        # every device (as rollout 100)
dart run supabase_app_distribution halt           # stop it
```

- `--rollout <percent>`, 1 to 99, publishes as usual: the APK, then its
  `release.json`. Instead of moving `latest.json`, it then writes the same
  manifest with `"rolloutPercent": 10` to `<folder>/candidate.json`. The other
  devices stay on the release in `latest.json`.
- `rollout <percent>` raises the percentage in `candidate.json`. It builds and
  uploads no APK, and only goes up: to go back, `halt`.
- `promote`, or `rollout 100`, points `latest.json` at the candidate and
  deletes `candidate.json`. Every device then gets the same APK, with the same
  SHA-256, that the first ones ran.
- `rollout <percent>` and `promote` send the Realtime notice too, as a
  publish does (`--no-notify` skips it); `halt` sends none.
- `halt` deletes `candidate.json`, even one broken by a hand edit. Devices
  that have not installed the release no longer get it. Those that did keep
  it, since Android refuses a lower build; publish the fix to reach them (see
  [Rolling back](#rolling-back)).
- Like a publish, each change reaches devices within about a minute: the CDN
  may keep serving a pointer for up to 60 s (`max-age=60`), so a device can
  still start the download of a halted release in that minute.
- All of them take `--dry-run`. `rollout`, `promote` and `halt` need the
  publisher's credentials even then: they read the manifests from the bucket,
  not through the CDN. `rollout` and `promote` read both pointers again right
  before writing, and stop with "changed while this ran" when a publish or
  another rollout moved one meanwhile: run them again.

Each install of the app keeps a random id, created on the first check that
finds a candidate above `latest.json` (or on its first check-in, see
[Fleet view](#fleet-view)), in the app's private files that
Android leaves out of backups. A device is in the
rollout when the SHA-256 of `<id>:<build>`, read as a number, modulo 100, is
below the percentage. So a device keeps its answer for a release, raising the
percentage only adds devices, and each release starts with another group.
Clearing the app's data gives it a new id, which may move it in or out.

- **Required updates** are refused with `--rollout`: `--mandatory` and
  `--min-build` have to reach every device, so publish them without it.
  Offline, a forced update still comes from the last `latest.json` read, never
  from `candidate.json`.
- **A new publish** replaces a live rollout with `--rollout`, since its build
  is higher, and ends it without: once `latest.json` moves above the
  candidate, `candidate.json` is deleted. The publisher says which.
- **A candidate not above `latest.json`** is never raised or promoted;
  `halt` deletes it.
- **Apps on 0.1.x** read only `latest.json`, so they get the release at
  `promote`, with everyone, and never before.
- **`prune`** keeps the build `candidate.json` points at.
- **After upgrading the package**, run `dart run supabase_app_distribution
  init` again and apply the new migration (or run the new SQL by hand): it
  lets publishers overwrite `candidate.json`, which raising a rollout, or
  replacing a live one, needs.

## Fleet view

Whether a release reached the devices, or a staged rollout can go higher:

```sh
dart run supabase_app_distribution status
```

```
Released: 1.4.0+42
Staged rollout: 1.5.0+43 at 25% of devices.
Devices of com.example.app seen within 7 days: 120
   build  version       devices    share
      43  1.5.0              28    23.3%
      42  1.4.0              90    75.0%
      41  1.3.2               2     1.7%
Not seen for 7 days or more: 6
      41  1.3.2               6
Failed updates, by kind (the last one of each device):
  signatureMismatch  to build 43: 2
```

It reads the check-ins of the last 30 days that apps built with
`SupabaseAppDistribution(client, reportCheckIns: true)` send: see
[Fleet view](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/in-app-updates.md#fleet-view)
in the app docs, which says what is stored. So it counts only the installs of
a build with that option on, and only those that checked in.

- **Shares** count the devices seen within 7 days. Those silent longer
  (uninstalled, off, broken) are listed apart instead of skewing them.
- **Failed updates** are the last failure of each device that has not yet
  installed the build it failed on, by kind (`UpdateFailure`) and the build
  it was to. `signatureMismatch` means the device needs the app uninstalled
  and installed again by hand; `installFailed` is often full storage.
- It needs the publisher's credentials: only publishers may read the
  check-ins. It changes nothing.
- The numbers are a diagnostic, not an audit: anyone with the publishable key
  can send made-up check-ins.

The SQL of this version adds the table, the view `app_distribution_fleet`
that `status` reads in one request (devices per build, week and failure,
also handy in the SQL editor) and the function apps call: run
`dart run supabase_app_distribution init` again and apply the new migration.

## Channels

A channel gives a build to a group of testers first, then the same APK, with
the same SHA-256, to every device, without building it again:

```sh
dart run supabase_app_distribution --channel beta        # build and publish to the beta channel
dart run supabase_app_distribution promote --from beta   # give that release to every device
```

- `--channel <name>` publishes as usual: the APK, then its `release.json`, in
  a new `<semver>/<build>/` folder. Instead of `latest.json`, it then moves
  `<folder>/channels/<name>/latest.json`, which only the apps set to that
  channel read (see [Channels](in-app-updates.md#channels)). A name is
  lowercase letters, digits and `-`, up to 32 characters.
- All channels share one sequence of build numbers: a publish goes above
  every build folder, whatever its channel. With `beta` at 43 and production
  at 42, a tester stays on 43 until production passes it.
- `promote --from <name>` points `latest.json` at the channel's release. It
  builds and uploads no APK: it copies the manifest, so devices download the
  file the testers installed, and check it against the same SHA-256. It
  refuses a release that is not above `latest.json`, or signed with another
  key than `latest.json`'s (a new key goes out through a publish with
  `--allow-new-signing-key`), and reads both pointers again right before
  writing, as `promote` does. A `candidate.json` it passes is deleted, as a
  publish does. `--dry-run` only says what it would do.
- `--mandatory` and `--min-build` on a channel are for its testers only,
  and stay on the channel's next releases. The app adds production's own, so
  a tester never skips a required update. `promote --from` keeps the
  `minSupportedBuild` of `latest.json`: the channel's was for its testers.
  For the same reason, a channel build's `release.json` carries production's
  `minSupportedBuild`, which a publish without `latest.json` goes by.
- `--rollout` does not go with `--channel`: a channel has no staged rollout
  of its own, not yet. A publish to a channel leaves `latest.json` and
  `candidate.json` alone.
- `prune` keeps the build each channel points at.
- A channel only hides the release from apps that do not follow it: like
  everything in the public bucket, anyone who knows its name can download it.
  With `private_channels: true` in `pubspec.yaml`, `--channel` publishes to a
  private bucket instead, which only the channel's signed-in testers can read
  (see [Private channels](supabase-setup.md#private-channels)). There,
  `promote --from` has Storage copy the APKs to the public bucket, the same
  bytes, before it moves `latest.json`. `prune` covers the public bucket
  only.

## Rolling back

Android refuses to install a lower `versionCode` over a higher one, so a
release cannot be taken back from the devices that installed it. Publish it
with `--rollout` to limit who gets it first, and `halt` it if it goes wrong:
the devices that have not updated stay on the release in `latest.json`. To
undo a bad release on the devices that installed it, publish the fix (or the
old code) as a new, higher build.

That publish goes above the bad build, whatever `pubspec.yaml` says: with the
bad 13 halted or rolled back and still in the bucket, it publishes 14, so the
devices that installed 13 get the fix too. The bad build's folder is never
overwritten; `prune` deletes it once it is old enough.

To stop a release already out to every device, `rollback` points
`latest.json` back at an earlier build:

```sh
dart run supabase_app_distribution rollback                     # list the builds below latest.json
dart run supabase_app_distribution rollback --to 12 --dry-run   # what it would do
dart run supabase_app_distribution rollback --to 12             # point latest.json at build 12
```

- **Which build.** `--to` is required. Nothing records which builds went to
  every device, so the one right below `latest.json` may have gone only to a
  [channel](#channels) or a halted rollout, as bad as the one being rolled
  back. Without `--to`, it moves nothing and lists the builds below
  `latest.json`, newest first, with the day each was published (the 10
  newest; "no release.json" for a publish that stopped halfway, which cannot
  be a target).
- **What it writes.** That build's whole `release.json`, per-ABI APKs
  included, over `latest.json`, with the same 60-second cache as a publish:
  devices stop getting the bad build within about a minute. A copy uploaded
  by hand in Supabase Studio is cached for an hour, so the fleet keeps
  downloading the bad build for up to that long.
- **The checks of a publish.** Before moving anything, it reads every APK of
  that build back through its public URL with its size (a pruned build is
  refused), refuses one signed with another key than `latest.json`'s, and
  reads `latest.json` again right before writing, stopping with "changed
  while this ran" when a publish moved it meanwhile. A `release.json` without
  a signing key or package (published without apksigner or aapt2, or by
  0.1.x) keeps those of `latest.json`, so the next publish still refuses
  another key.
- **Forced updates.** A `minSupportedBuild` of `latest.json` at or below the
  build it goes back to stays, as after any publish. One above it is lowered
  to that build, and the publisher says so: devices below it must still
  update, now to the build rolled back to.
- It sends the Realtime notice, as a publish does (`--no-notify` skips it),
  and needs the publisher's credentials, even with `--dry-run`. It moves
  production's `latest.json` only: not `candidate.json` (`halt` stops a
  staged rollout) or a channel.

## When something fails

- **HTTP 413**: the file hit a size limit: the bucket's file size limit, the
  storage API's `FILE_SIZE_LIMIT`, or `client_max_body_size` of a proxy in
  front of it. The error shows who answered (HTML is the proxy, JSON is the
  storage API). APKs above 6 MB are uploaded in chunks, which gets them past
  a proxy's limit per request, but the bucket's limit and the project's
  (50 MB on the Free plan) still apply to their total size. On the Free plan,
  see [One APK per ABI](#one-apk-per-abi).
- **HTTP 401/403**: the publisher is not in `app_distribution_publishers`, the
  migration is not applied, or the secret key belongs to another project.
- **Login refused because of the API key** ("Legacy API keys are disabled",
  "Invalid API key"): set `SUPABASE_ANON_KEY` to the project's publishable key
  (`sb_publishable_...`).
- **TLS errors** on a self-hosted instance: install its CA in the system. The
  publisher never turns verification off, since the credentials travel on that
  connection.
- **"not a valid manifest"**: `latest.json` was edited by hand into something
  the apps cannot read either. In Supabase Studio, replace it with the last
  good `<semver>/<build>/release.json` (`rollback` cannot read the broken one
  to find it). Deleting it instead leaves devices
  without a release until the next publish, which then takes the
  `minSupportedBuild` and signing key from the newest `release.json`.
- **HTTP 409, "the file already exists"**: another publish of the same build
  is running, and a build's files are never overwritten. Nothing moved
  `latest.json`; run again once the other publish ends. The 409 needs the
  same semver: two publishes of `1.4.1+8` and `1.5.0+8` upload to different
  folders, and stop instead with "Another publish uploaded …" before moving
  `latest.json`, as does a publish that a higher build overtook. In CI, the
  `concurrency:` group of [In CI](#in-ci) prevents both.
- **A publish that stopped halfway** (network, a cancelled job) after
  uploading the APK but before moving `latest.json`: devices stay on the
  previous release. Run it again: its build folder counts, so the new run
  takes the next build number instead of overwriting it. `prune` deletes the
  partial folder later.
- **Run again** works by building again with a higher number. With
  `--no-build` or `--apk` the APK already carries the old one and is refused,
  so drop them, or set the next `+N` in `pubspec.yaml` and rebuild.
- **"No answer from … within N s"**: one request got no answer in time,
  such as over a stalled connection. The limit is 2 minutes, plus 1 ms per
  16 bytes the request sends, so a 6 MB chunk still goes through at about
  128 kbit/s. Reads are tried three times first. Run again.

Secrets are never printed: errors name the `.env` keys they found, not their
values.
