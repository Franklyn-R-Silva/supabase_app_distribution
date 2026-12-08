# Migrating from a hand-written script

Your app already updates itself outside the Play Store. A script of your own
uploads the APK and a manifest, and an update checker inside the app reads
that manifest. This page moves both to `supabase_app_distribution` without
leaving any installed device behind.

## The catch

Installed devices only know the old checker. It reads the old manifest, at
the old address, in the old format. If you switch the publisher first,
nothing it publishes reaches them: they never hear of another update, and the
only way out is to reinstall by hand.

So the new updater has to reach the devices through the old channel, once.

## The plan

1. Build a **bridging release**: the app with this package's updater instead
   of the old one.
2. Publish it with the **old** script. Devices install it as they always did.
3. Publish the same APK with the **new** publisher.
4. From then on, publish only with `dart run supabase_app_distribution`. Leave
   the old manifest pointing at the bridge.

A device that installs the bridge runs the new updater from its next start.

## Before you start

- **Set up Supabase.** Run the SQL and add a publisher, as in the
  [README](../README.md#five-minute-setup) and
  [Supabase setup](supabase-setup.md).
- **Find the signing key of the old releases.** Run apksigner from the
  Android SDK's `build-tools` on an APK you published:

  ```sh
  apksigner verify --print-certs app-release.apk
  ```

  Copy the `certificate SHA-256 digest` into the app's `pubspec.yaml`, so the
  very first publish is already checked against it:

  ```yaml
  supabase_app_distribution:
    signing_sha256: "7d37b1..."
  ```

  With or without colons, any case: it is the same fingerprint.
- **Find the highest build number the old script published.** The new
  publisher goes above `latest.json` and every `<semver>/<build>/` folder of
  its own folder, but not above builds the old script kept elsewhere or under
  other names, so `+N` in `pubspec.yaml` must already be above that number.
  Android refuses an update whose build is not higher.

## Choose the bucket and folder

The new releases go to:

```text
<bucket>/<folder>/latest.json
<bucket>/<folder>/<semver>/<build>/release.json
<bucket>/<folder>/<semver>/<build>/app-release.apk
```

The one rule: **never overwrite a file the old checker reads with one it
cannot read.** If its manifest has another format, the two must not share a
`latest.json`: whichever writes it last breaks the other's devices.

- **A new bucket** is the simple choice. Keep the default, `downloads_app`,
  and the default folder, the application id. Nothing can collide.
- **The old bucket** works too. Set `bucket:` in `pubspec.yaml`, and run the
  SQL with that name (`dart run supabase_app_distribution init` writes it
  in). Then choose a `folder:` the old script does not use, or reuse its
  folder under the rule above (see below). Two warnings:
  - The SQL makes the bucket public. If it holds anything private today,
    use a new bucket.
  - The SQL shuts this bucket to writes by anyone who is not a publisher,
    whatever your other policies allow, so anything else that uploads,
    overwrites or deletes here must be added to the publishers. Reads still
    follow your policies: an old checker that downloads as a signed-in user
    keeps working.
    [Supabase setup](supabase-setup.md#other-policies-on-storageobjects)
    shows how to list them.

### Reusing a folder an older publisher wrote

When the old manifest already has `semver`, `build`, `url` and `sha256`, this
package reads it, and the folder can look ready to reuse. (When it does not,
the publisher stops with "not a valid manifest": use another folder.) Check the
forced-update floor first. This package reads it only from
`minSupportedBuild`. A floor the old publisher kept under another key, or as
a flag on its latest release, is invisible to it, even when every other field
matches. The first publish here would then drop the floor, and devices below
it would get an update they can postpone. Pass the floor on that first
publish:

```sh
dart run supabase_app_distribution --min-build 37
```

From then on the publisher carries it over by itself.

Whatever you choose, the app must read the same place. Pass any value that
is not a default:

```dart
final updates = SupabaseAppDistribution(
  Supabase.instance.client,
  bucket: 'releases',
  folder: 'com.example.app',
);
```

## 1. Build the bridging release

- Add the package and wire `UpdateGate` (or your own UI on
  `checkForUpdate`, `download` and `install`). See
  [In-app updates](in-app-updates.md).
- Remove the old checker and its native installer: the method channel, and
  any `FileProvider` only it declared in `AndroidManifest.xml`. The package
  needs no `FileProvider`: it installs through a `PackageInstaller` session,
  and its own manifest adds the permissions it uses. Two checkers would both
  offer every update.
- Raise the version as usual. The build number must be above every release
  the old script published.
- Sign with the same key as always.

Before you publish, check that Android takes the bridge as an update. On a
test phone, install the APK your users run today, then the bridge over it:

```sh
adb install -r bridge.apk
```

A signature or version error here would be the same error on every device.

## 2. Publish it with the old script

Exactly as before. Devices see the bridge through the old checker and
install it.

If the old format can force an update, consider forcing this one. The sooner
the fleet is on the bridge, the sooner the old channel stops mattering.

## 3. Publish the same APK with the new publisher

With `pubspec.yaml` still at the bridge's version:

```sh
dart run supabase_app_distribution --apk path/to/bridge.apk --notes "..."
```

Use the very file from step 2; do not build it again. The version comes from
`pubspec.yaml`, and the notes from `--notes` or `CHANGELOG.md`, as in any
publish. The publisher refuses the APK if its versionCode is not the `+N` of
`pubspec.yaml`, and stops if `aapt2`, which reads it, is not found. If the
old script set the build number another way (such as `--build-number`), set
`+N` to the bridge's versionCode first. This writes the first
`latest.json` in the new place and records the signing key for every later
publish. Devices on the bridge now find their own build there, so they are
up to date.

Skipping this step strands no one: `checkForUpdate()` returns `null` while
nothing is published. But the first real release would then be the one that
records the key.

## 4. Switch the publisher

From the next release on, publish only with:

```sh
dart run supabase_app_distribution
```

Delete the old script, and its keys from `.env` files and CI secrets. If it
used the `service_role` key, the publisher login replaces it.

**Leave the old manifest and the bridge APK where they are.** A device that
has not opened the app for months still runs the old checker. When it does,
it gets the bridge, and the new updater takes it to the latest release on the
next check. Delete them only when no device can still be on an old build. If
you are not sure, keep them: they cost one APK of storage.

## From the old manifest to this one

| Your script or checker | This package |
|---|---|
| Version name and version code | `semver` and `build`, from `version:` in `pubspec.yaml` |
| A "mandatory" or "force update" flag | `--mandatory`: builds below this one must update |
| A minimum supported version | `--min-build <n>` |
| Release notes | `--notes "..."`, or the version's section of `CHANGELOG.md` |
| A checksum | `sha256`, written by the publisher and checked on the device |
| The download URL | `url`, the APK's public URL |
| The `service_role` key in the script | A publisher login: `SUPABASE_PUBLISHER_EMAIL` and `SUPABASE_PUBLISHER_PASSWORD` |

One difference to know: a flag on the latest release lasts only until the
next publish. Here the forced floor carries over. A later optional release
never lowers `minSupportedBuild`, so a forced update stays forced.

## Checklist

- [ ] SQL run, publisher added, keys in `.env` or the environment
- [ ] Bucket and folder chosen; no file the old checker reads is overwritten
      with one it cannot read
- [ ] Reusing a folder: the old forced-update floor passed with
      `--min-build` on the first publish
- [ ] The app passes the same bucket and folder, when not the defaults
- [ ] `signing_sha256` set to the old releases' key
- [ ] The build number above the highest one published
- [ ] The bridge installed over the current release on a test phone
- [ ] The bridge published with the old script
- [ ] The same APK published with `--apk`
- [ ] The old script deleted; the old manifest left pointing at the bridge
