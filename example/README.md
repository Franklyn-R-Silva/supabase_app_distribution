# supabase_app_distribution example

An app that updates itself from Supabase Storage with `UpdateGate`.

```sh
flutter run --dart-define=SUPABASE_URL=https://<project>.supabase.co \
  --dart-define=SUPABASE_KEY=<publishable or anon key>
```

Publish a build with a higher `version: x.y.z+N` in `pubspec.yaml`, and the
running app shows the update. Add `--dart-define=CUSTOM_UI=true` to see the
update UI drawn by the app (`MyUpdateUi`) instead of the built-in one, or
`--dart-define=STYLED=true` to see the built-in one styled with an
`UpdateGateTheme`; the home screen switches the banner's layout. See [docs/in-app-updates.md](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/in-app-updates.md).
