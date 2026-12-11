# Contributing to supabase_app_distribution

Thanks for stopping by. supabase_app_distribution has one maintainer, so every
bug report, question and pull request helps, and none of them has to be
perfect: a two-line issue is enough to start.

- **Something broke, or you want a feature?**
  [Open an issue](https://github.com/Franklyn-R-Silva/supabase_app_distribution/issues/new/choose).
  Only "what happened" and one checkbox are required.
- **A question, or not sure it is a bug?** Ask in
  [Discussions](https://github.com/Franklyn-R-Silva/supabase_app_distribution/discussions/categories/q-a).
- **Want to write code or docs?** Pick an issue labelled
  [`good first issue`](https://github.com/Franklyn-R-Silva/supabase_app_distribution/labels/good%20first%20issue)
  or [`help wanted`](https://github.com/Franklyn-R-Silva/supabase_app_distribution/labels/help%20wanted),
  and leave a comment saying you are on it so nobody duplicates the work. An
  idea of your own is welcome too.
- **A small fix you'll make yourself?** No issue needed: open the pull request
  directly and describe the problem in it.
- **A new feature or a change to the public API?** Open an issue first, so we
  can agree on the approach before you spend the time.

Please be kind ([Code of Conduct](CODE_OF_CONDUCT.md)), and report security
problems [privately](SECURITY.md), not in an issue.

## Your first contribution in 5 minutes

You need Git and **Flutter 3.44 or newer**, the oldest version `pubspec.yaml`
supports; any current stable works. The SQL tests also need **Docker**.

```sh
# Fork the repository on GitHub, then:
git clone https://github.com/<your-user>/supabase_app_distribution.git
cd supabase_app_distribution
flutter pub get

# The Dart suite: no Supabase project, device or emulator
flutter test -j 4

# The SQL suite: a throwaway Postgres 17 container, always removed afterwards
tool/test_sql.sh

git checkout -b fix/short-description
```

Make the change, add a test next to similar ones (see [Tests](#tests)), push
the branch and open a pull request. That's it: CI runs every other check.

### Before you push

These catch nearly everything CI does (the full list is in
[What CI checks](#what-ci-checks)):

```sh
dart format .                  # auto-format
flutter analyze --fatal-infos  # static analysis; infos fail the build
flutter test -j 4              # the Dart suite
tool/test_sql.sh               # the SQL suite, if you touched supabase/
```

`-j 4` caps the test runner at four files at a time, which keeps a laptop
responsive; leave it out on a machine with memory to spare.

### After you open the pull request

- **First PR here?** GitHub holds the CI run until the maintainer approves it.
  That is GitHub's default for forks, not a judgement on your change.
- **CI goes red and you don't know why?** Say so in the PR. Help is part of the
  review.
- **No version bump, no changelog entry needed.** Both are written when a
  release is cut, and you are credited there.
- With *Allow edits by maintainers* checked, small fixups (a doc line, a test
  name) can be pushed onto your branch instead of going back and forth.
- Draft PRs are welcome when you want feedback early.

## Changing the code

### Where things live

```
bin/          # The entry point of `dart run supabase_app_distribution`
lib/          # The public library: the release manifest shared by both sides,
              # the publisher and the in-app updater
android/      # The Kotlin plugin that opens the system installer
supabase/
  app_distribution.sql   # What apps run on their database: the bucket, the
                         # publishers table and the Storage policies
  test/                  # The SQL suite
tool/
  test_sql.sh            # Runs the SQL suite on Postgres 17 in Docker
  android_e2e.sh         # Updates the example on an emulator (CI runs it)
  capture_media_test.dart  # Renders the README frames (run by hand)
  build_media.py         # Turns those frames into the README GIFs and PNG
  banner.html            # The README banner and social preview
screenshots/  # The README images; pub.dev shows those under `screenshots:`
example/      # An app that checks for updates and installs them
docs/         # The guides the README links to
```

### Tests

A bug fix gets a test that fails without the fix.

- **Dart**: plain `flutter_test`, with no Supabase project or device. Add
  yours next to the tests of the same class.
- **SQL**: `supabase/test/` stubs what Supabase provides (the roles,
  `auth.jwt()`, Storage's tables) and installs `supabase/app_distribution.sql`
  twice, then runs sections of `assert`s. Add yours to the matching section.

### Updating the README media

Every image in the README is rendered from the package's code, so it matches
it: `UpdateGate` itself, and the publisher's real `--dry-run` output. After a
visual change, from the repository root:

```sh
flutter test tool/capture_media_test.dart  # renders the frames (needs DejaVu Sans Mono)
python3 tool/build_media.py                # builds the GIFs and the PNG (needs Pillow)
```

The banner is `tool/banner.html`; the command that renders it is in its first
lines.

### Guidelines

- **The manifest is a contract with apps already installed.** `latest.json`
  is read by every installed version, and CI scripts call the publisher. A
  change that breaks either, or the Dart API, is a breaking change; say so in
  the PR. `build` (the Android `versionCode`) decides which release is newer,
  never the semver, and a forced update is `minSupportedBuild` alone.
- **Nothing gets installed unverified.** The app checks the SHA-256 of every
  download before it opens the installer, and the publisher refuses an APK
  signed with a key other than the published one. A change keeps both.
- **Publishing does not need the service-role key.** A publisher login,
  limited by the RLS policies in `supabase/app_distribution.sql`, can do
  everything a publish needs. A new feature keeps working with it.
- `supabase/app_distribution.sql` must stay **re-runnable** (`if not exists`,
  `create or replace`): running it again changes nothing that is already
  right, and the SQL suite installs it twice to prove it.
- A new runtime dependency needs a good reason: every app that installs the
  package pulls it in.
- All **public** members need `///` documentation comments, in **English**
  (pub.dev scores dartdoc coverage).
- Match the existing style; `analysis_options.yaml` is the source of truth.

### Commit messages

This project uses **Conventional Commits**, lowercase after the prefix
(`feat: verify the APK before installing it`): they keep the history readable
and make the next version bump obvious at a glance. Don't let it block you; a
title can be fixed before merge.

| Prefix | When to use | Version effect |
|---|---|---|
| `feat: ...` | New feature | minor bump |
| `fix: ...` | Bug fix | patch bump |
| `feat!: ...` | Breaking change | major bump |
| `docs: ...` | Documentation only | no bump |
| `test: ...` | Adding/fixing tests | no bump |
| `refactor: ...` | Refactor without behavior change | no bump |
| `chore: ...` / `ci: ...` | Maintenance, CI, tooling | no bump |

### What CI checks

Every PR runs these, and a PR is merged only when they are green:

| Check | What it runs |
|---|---|
| `check` | format, `flutter analyze --fatal-infos`, `flutter pub publish --dry-run` |
| `test (stable)`, `test (beta)` | the Dart suite on both channels |
| `min Flutter (3.44.0)` | analyze and the Dart suite on the oldest Flutter the pubspec allows |
| `pana` | pub.dev's score; any lost point fails |
| `sql` | `tool/test_sql.sh` on Postgres 17 |
| `dependency review` | blocks a PR that brings in a dependency with a known vulnerability |

A PR that touches `android/`, `lib/src/supabase_app_distribution.dart` or
`example/` also runs `e2e (API 34, update)` and `e2e (API 30, confirmation)`
(`.github/workflows/android-e2e.yaml`, also weekly): on an emulator, build 1
of the example updates itself to build 2 served by a fake Storage. On API 34
the update must be silent and post the "tap to open" notification; on API 30
the system's confirmation must open.

Actions in `.github/workflows/` are pinned to a full commit SHA with the version
as a trailing comment (`uses: owner/action@<sha> # vX.Y.Z`); Dependabot keeps
both up to date. A tag can be moved to point at other code; a SHA cannot.

## For maintainers

### Releasing

1. In one commit, set `version:` in `pubspec.yaml` and make the top heading of
   `CHANGELOG.md` `## X.Y.Z`, crediting outside contributors.
2. Merge it, then tag the merged commit on `main`:

   ```sh
   git switch main && git pull
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```

   The `Release` workflow (`.github/workflows/release.yaml`) refuses a tag
   on a commit that is not on `main`, a tag that does not match
   `pubspec.yaml`, and a version that is not the top heading of
   `CHANGELOG.md`, and then publishes nothing. It re-runs analyze, the Dart
   suite and the SQL suite, publishes to pub.dev (automated publishing
   through the `pub.dev` environment, no secret involved), and then creates
   the GitHub Release from the changelog section plus GitHub's generated
   notes, grouped by PR label (`.github/release.yml`). A version with a `-`
   (`0.2.0-dev`) is marked as a prerelease. Label PRs as they merge and the
   notes sort themselves.

   The `publish` job waits for a maintainer to approve it (the run's *Review
   deployments*): the `pub.dev` environment has a required reviewer, so a tag
   pushed by mistake, or from a branch whose `release.yaml` skips the "on
   `main`" check, publishes nothing on its own. The required checks of `main`
   are in a ruleset with no bypass; only the review rule can be bypassed.
3. Do not run `flutter pub publish` by hand: the tag does it, and a version
   already on pub.dev makes the workflow fail. The one exception is the very
   first version, because pub.dev only enables automated publishing for a
   package that already exists. That publish, and the pub.dev and GitHub
   settings automated publishing needs, are listed in
   [#1](https://github.com/Franklyn-R-Silva/supabase_app_distribution/issues/1).

### Releases that change the Kotlin code

The emulator job covers stock Android only. Before tagging a release that
changes `android/`, update from the previous release to the new one by hand on
real devices:

- [ ] Android 8
- [ ] Android 10
- [ ] Android 13
- [ ] Android 14 or newer
- [ ] One vendor build, such as MIUI or HyperOS

On each: with "Install unknown apps" allowed (silent on Android 12+, the
system's confirmation below), the update installs, the "tap to open"
notification appears (Android 13+: with notifications allowed), and tapping it
opens the new version.

On an Android 12+ and a 14+ device, also with the app closed: with a
background job that calls `installInBackground`
([Installing with the app closed](docs/in-app-updates.md#installing-with-the-app-closed)),
Wi-Fi on and a new release published, the app updates without being opened,
nothing pops up, and the next start runs the new version.

### Dependency updates

Dependabot opens PRs monthly for the GitHub Actions and for the pub
dependencies, each ecosystem grouped. Updates wait seven days after a release,
so a hijacked one is usually pulled before it reaches a PR; security fixes come
right away. They go through the same checks as anything else.

## License

By contributing, you agree that your contributions will be licensed under the
project's [MIT License](LICENSE).
