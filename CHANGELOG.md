# Changelog

## 0.1.0 - Unreleased

- Initial scaffold: the release manifest (`latest.json`) shared by the publisher and the app.
- `supabase/app_distribution.sql`: the public `downloads_app` bucket (the name is configurable) and the `app_distribution_publishers` table; only the users listed there can write to the bucket, and revoking one is a single `delete`. See `docs/supabase-setup.md`.
