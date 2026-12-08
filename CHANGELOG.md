# Changelog

## 0.1.0 - Unreleased

- Initial scaffold: the release manifest (`latest.json`) shared by the publisher and the app.
- `supabase/app_distribution.sql`: the public `downloads_app` bucket (the name is configurable) and the `app_distribution_publishers` table; only the users listed there can write to the bucket, and revoking one is a single `delete`. See `docs/supabase-setup.md`.
- Publisher: `dart run supabase_app_distribution` builds the release APK, raises the build number above the published one, refuses an APK signed with another key or whose versionCode is not that build, and uploads it (resumable above 6 MB) with `release.json` to a folder of its own (`<folder>/<semver>/<build>/`, never overwritten), then `latest.json`, checking the public URL before moving the pointer. See `docs/publishing.md`.
- Publisher options: `--dry-run`, `--no-build`, `--apk`, `--notes` (default: the version's CHANGELOG.md section), `--mandatory`, `--min-build` (a published `minSupportedBuild` is never lowered), `--bucket`, `--allow-new-signing-key`; and `bucket`, `folder`, `signing_sha256`, `build_command`, `apk_path` under `supabase_app_distribution:` in the app's pubspec.yaml.
- Publisher: a `# comment` after a value in `.env` is a comment, as in Docker Compose.
- `dart run supabase_app_distribution init` copies the SQL setup into the app's `supabase/migrations/` for the configured bucket and creates the public bucket when the service role key is set.
- `SupabaseAppDistribution`: `checkForUpdate()`, `download()` with size and SHA-256 checks, and `install()` through Android's `PackageInstaller`; bucket and folder are configurable.
- `UpdateGate`: a drop-in widget with a dismissible banner for optional updates and a blocking screen for required ones; texts can be replaced.
- Android plugin: silent self-updates on Android 12+ when allowed; after the update the plugin posts a "tap to open" notification, and reopens the app when it holds "Display over other apps".
- Example app.
