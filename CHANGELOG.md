# Changelog

## 0.1.0 - Unreleased

- Initial scaffold: the release manifest (`latest.json`) shared by the publisher and the app.
- `supabase/app_distribution.sql`: the public `downloads_app` bucket (the name is configurable) and the `app_distribution_publishers` table; only the users listed there can write to the bucket, and revoking one is a single `delete`. See `docs/supabase-setup.md`.
- `SupabaseAppDistribution`: `checkForUpdate()`, `download()` with size and SHA-256 checks, and `install()` through Android's `PackageInstaller`; bucket and folder are configurable.
- `UpdateGate`: a drop-in widget with a dismissible banner for optional updates and a blocking screen for required ones; texts can be replaced.
- Android plugin: silent self-updates on Android 12+ when allowed, and the app reopens after its update.
- Example app.
