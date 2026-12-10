# supabase_app_distribution documentation

The [README](../README.md) is the tour. These pages are the reference: every
option and flag, and the reasoning behind the defaults.

| Page | What it covers |
|---|---|
| [Publishing](publishing.md) | `dart run supabase_app_distribution`: credentials, the build number, `build_command` and `apk_path`, the signing lock, release notes, `--mandatory` and `--min-build`, `init`, the first install with `link`, CI, freeing space with `prune`, staged rollouts, channels and `promote --from`, rolling back, errors |
| [In-app updates](in-app-updates.md) | `SupabaseAppDistribution`, `UpdateGate` and its texts, updating by itself (`autoUpdate`), `checkForUpdate`, `download` and `install` for your own UI, a custom bucket and folder, channels, Android permissions, silent updates, reopening after the update, Google Play |
| [Supabase setup](supabase-setup.md) | `supabase/app_distribution.sql`, the bucket name, adding and revoking publishers, private channels and their testers, file size, why not `service_role` |
| [Migrating from a hand-written script](migrating.md) | Moving an app from its own publish script and update checker without stranding installed devices: the bridging release, the bucket and folder, the signing key |

Something missing or wrong? [Open an issue](https://github.com/Franklyn-R-Silva/supabase_app_distribution/issues)
— a page that says the wrong thing is a bug like any other.
