# supabase_app_distribution

Ship Android APKs from Supabase Storage, Firebase App Distribution style.

- **Publish:** `dart run supabase_app_distribution` builds the release APK, bumps the build number when needed, refuses an APK signed with another key, and uploads it with its manifest to the `downloads_app` bucket.
- **Update:** the app reads `latest.json`, downloads the APK, checks its SHA-256 and opens the Android installer.

> Work in progress: see the plan in issue #1.

## License

MIT, see [LICENSE](LICENSE).
