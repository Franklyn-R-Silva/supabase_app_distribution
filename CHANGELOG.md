# Changelog

## Unreleased

- Docs: the README shows the OpenSSF Scorecard badge (#99).
- A required update holds offline in more cases: the last manifest read is kept outside the app's cache, so clearing the cache or a cleaner app no longer forgets it (an app updated while offline keeps the one 0.1.0 cached), and a badly encoded answer, such as a captive portal's page, no longer skips it (#82).
- The publisher gives up on a request that gets no answer within 2 minutes (plus time for the body it sends, enough for about 128 kbit/s) instead of hanging until CI kills the job, retrying reads; a 200 answer that is not Supabase's JSON (an HTML page from a proxy) stops it with a readable error instead of a crash; and a `SUPABASE_SERVICE_ROLE_KEY` that cannot see the bucket, such as the publishable key, fails before the build instead of at the upload (#78).
- The publisher reads `latest.json` past the CDN (`cacheNonce`), so a publish right after a `--mandatory` one keeps its `minSupportedBuild` and signing key; without `latest.json` it takes them from the newest `release.json` (#78).
- Before moving `latest.json` the publisher lists the build folders again and stops if another publish took a build as high, which the 409 does not catch under another semver (`1.4.1+8` and `1.5.0+8`) and which would otherwise move the pointer back (#78).
- The "file already exists" error covers only the uploads of a build, also when the resumable upload answers "400 Asset Already Exists", and says to drop `--no-build`/`--apk` when running again (#78).
- Docs: the README gives the real order of the publish (APK, its check, `release.json`, `latest.json`), and docs/publishing.md says the project-wide file size limit (50 MB on Free) also applies to chunked uploads (#78).
- The publisher never overwrites a published build: only `latest.json` is uploaded with upsert, so an APK or `release.json` that already exists (two publishes at once) stops the publish with a clear error before `latest.json` moves (#76).
- The next build number goes above every `<semver>/<build>/` folder in the bucket, not only the one `latest.json` names, so a publish after a rollback, after `latest.json` was deleted, or after a publish that stopped halfway takes a new number instead of reusing one; a `--dry-run` uses the listing when the credentials are set (#76).
- `prune` reads `latest.json` from the bucket with the publisher's credentials instead of through the CDN, which could serve the pointer from before a rollback and get the build devices are sent back to deleted (#76).
- `UpdateGateTheme`, a `ThemeExtension` (or `UpdateGate.theme` for one gate), styles the built-in banner and blocking screen: colors, text styles, the progress bar, shape, elevation, padding, buttons and the blocking screen's icon; it brings the banner in with a slide, fade or size transition, cross-fades the steps and glides the progress, with nothing moving when the system removes animations; and `UpdateBannerLayout.compact` (one line) and `minimal` (a floating pill with a progress ring) take less room, with 48 dp tap targets and no overflow at 200% text; `UpdateTexts.shortVersion` and `UpdateTexts.percent` translate their short texts (#66).
- `UpdateGate.bannerBuilder` and `UpdateGate.requiredBuilder` let the app draw the update UI while the gate keeps the checks, the required update and the layout; `UpdateState` and `UpdateStep` describe the update to them (#55).
- `dart run supabase_app_distribution prune --keep <n>` deletes all but the newest `n` builds from the bucket, always keeping the one `latest.json` points at; `--dry-run` shows what would go and the space freed, it asks before deleting unless `--yes`, and `prune_keep: <n>` in pubspec.yaml runs it after every publish (#57).
- `dart run supabase_app_distribution link` prints the version, size and public link of the published APK, for a device's first install; docs/publishing.md has a "First install" section, "Install unknown apps" included (#63).
- The publisher reports a missing, misspelled or private bucket as such instead of as "nothing published yet", so a publish to the wrong bucket stops before the build (#63).
- `download()` resumes a download cut short where it stopped (HTTP `Range`), never continuing the part of another release, and two calls at the same time, such as the UI and a background isolate, share one download instead of overwriting each other (#58).
- `--split-per-abi`, or `split_per_abi: true` in pubspec.yaml, builds and publishes one APK per ABI, each checked like a single APK; `download()` takes the device's own through `Build.SUPPORTED_ABIS`, and the top-level APK stays the `arm64-v8a` one for older apps. Smaller downloads, and APKs under the Supabase Free plan's 50 MB file limit (#56).
- `install()` says when Android's developer verification blocked a silent update (Android 16 QPR2+, apps that target API 37+), still as `UpdateFailure.installFailed`; after a confirmation the app is not told (#73).
- Docs: "Developer verification" in docs/publishing.md: when it applies, registering the app with its signing key, the free limited distribution account, and the `adb` and advanced-flow fallbacks (#73).
- `install()` abandons the sessions of earlier tries before creating its own: a confirmation left unanswered or an app killed mid-copy no longer leaves a full copy of the APK in the device's storage, which could make the next try fail with `INSUFFICIENT_STORAGE`. Their late `ABORTED` status no longer cancels the reopening of the app after the current update (#81).
- Publishing and `init` refuse to run while `.env` holds `SUPABASE_PUBLISHER_PASSWORD` or `SUPABASE_SERVICE_ROLE_KEY`, even on a commented line, and `pubspec.yaml` lists `.env` as a Flutter asset (by name, by `path:` or through the app's root folder), since every APK would carry the key to anyone who downloads it; a dry run, `link` and `prune` warn instead. The publisher also warns when `SUPABASE_URL` is plain `http` to a host other than this machine (#77).
- `UpdateGate(askToReopen: true)` asks once per device for "Display over other apps", only when it helps (silent updates on Android 12+), so the app opens again by itself after a silent update; `shouldAskToReopen()`, `canReopenAfterUpdate()` and `openReopenSettings()` let an app draw its own prompt, and `UpdateTexts` has the prompt's texts (#54).
- A broader Storage policy the project already has, such as "anyone may upload", no longer lets anyone but a publisher upload, overwrite or delete in the bucket, signed in or with the anon key; reads still follow your policies. Publishers can overwrite only `latest.json`, so a published APK or release.json is never replaced, even by a 0.1.0 publisher that upserts every file. On an existing install, run `dart run supabase_app_distribution init` again and apply the new migration (or paste the SQL again). docs/supabase-setup.md explains why the Security Advisor warning on `app_distribution_is_publisher` is expected, and that revoking its EXECUTE breaks Storage (#83).
- Updates can be downloaded ahead of time from a background job: docs/in-app-updates.md has a workmanager recipe ("Downloading in the background"), `isDownloaded()` tells without hashing whether `download()` already saved a release's APK, and `UpdateGate` then says it is ready to install in every layout and on the required screen (`UpdateTexts.ready`, `UpdateTexts.install`, `UpdateState.downloaded`) and installs it at once. Hand-written fakes that `implements SupabaseAppDistribution` without `noSuchMethod` must add `isDownloaded` (#53).
- `UpdateGate` checks for updates when the app comes back from the background, no longer each time it regains focus (the notification shade, a system dialog, split screen), which cost a request every time; and Update tapped while a check runs waits for the check and updates to the release it found, instead of doing nothing (#80).

## 0.1.0

The first release: Firebase App Distribution for Android Flutter apps, on your own Supabase. One command publishes the APK; the app checks, downloads and installs it.

### Security

- Only the accounts listed in `app_distribution_publishers` can write to the bucket, checked by `user_id` (`auth.uid()`) in RLS policies, so an e-mail address cannot be claimed by signing up first (#4, #9).
- The publisher refuses an APK signed with another key than the published release, or whose versionCode or package is not the one being published (#16).
- The app installs nothing whose size and SHA-256 differ from the manifest, and the installer's status reaches only a non-exported receiver, so other apps cannot spoof it (#14, #30).

### New features

- `supabase/app_distribution.sql`: the public bucket (`downloads_app` by default, configurable), the publishers table and the Storage policies; re-runnable, one bucket per Supabase project, revoking a publisher is one `delete` (#4, #20, #21).
- Publisher: `dart run supabase_app_distribution` raises the build number above the published one, builds the release APK (or runs `build_command:`), and uploads it (resumable above 6 MB) with `release.json` to its own folder `<folder>/<semver>/<build>/`, never overwritten, then moves the `latest.json` pointer after checking the APK at its public URL (#2, #15, #39).
- Publisher options: `--dry-run`, `--no-build`, `--apk`, `--notes` (default: the version's CHANGELOG section; blank is refused), `--mandatory`, `--min-build` (a published `minSupportedBuild` is never lowered), `--bucket`, `--allow-new-signing-key`; and `bucket`, `folder`, `signing_sha256`, `build_command`, `apk_path` under `supabase_app_distribution:` in the app's pubspec.yaml (#2, #7, #29).
- Publisher credentials from `.env` or the environment: a publisher login with the project's publishable key (`sb_publishable_...`), or the secret key (`sb_secret_...`); legacy keys still work; `# comments` after values are ignored (#35, #36, #42).
- `dart run supabase_app_distribution init` creates the bucket with the secret key and copies the SQL into the app's `supabase/migrations/` for the configured bucket, writing a new migration when it changed (#27, #28).
- `SupabaseAppDistribution(Supabase.instance.client)`: `checkForUpdate()`, `download()` with size and SHA-256 checks, and `install()` through Android's `PackageInstaller`; bucket and folder are configurable; a forced update stays enforced offline (#3, #17, #25).
- `UpdateGate`: a drop-in widget with a dismissible banner for optional updates and a blocking screen for required ones; texts can be replaced (#3).
- Android plugin (Flutter 3.44+): silent self-updates on Android 12+ when allowed; after an update it posts a "tap to open" notification, and reopens the app when it holds "Display over other apps" (#3, #23, #24, #43).
- An example app in `example/`.

### Documentation

- README with a banner, screenshots and GIFs, and guides in `docs/`: Supabase setup, publishing, in-app updates and migrating from a hand-written script (#6, #34, #37).
