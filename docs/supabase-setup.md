# Supabase setup

The Supabase side is one SQL file,
[`supabase/app_distribution.sql`](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/supabase/app_distribution.sql),
which also ships in the package. Run it once per Supabase project. It is
re-runnable: running it again creates what is missing, replaces the functions
and policies, and keeps your publishers.

It sets up:

- the public bucket `downloads_app`, where releases live and apps download
  them from by URL;
- the table `app_distribution_publishers`: the user accounts that may
  publish. Apps can neither read nor change it;
- policies on `storage.objects` that let those users, and only them, list,
  upload and delete objects in that bucket, and overwrite `latest.json` and
  a staged rollout's `candidate.json`, even where another policy of yours
  would let others write there. A published APK or `release.json` is never
  overwritten, not even by a publisher;
- the fleet view: the table `app_distribution_devices`, where apps that turn
  on `reportCheckIns` report their build and their last failed update through
  the function `app_distribution_check_in`, and the view
  `app_distribution_fleet` that `status` reads: the devices of the last 30
  days per build, whether they checked in within 7 days, and their last
  failure. Only publishers can read them (see
  [Fleet view](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/in-app-updates.md#fleet-view)).

## Run the SQL

**With the package.** In the app's directory,
`dart run supabase_app_distribution init` copies the file into the app's
Supabase migrations, with the bucket name you configured (see below). Apply it
like any other migration (`supabase db push`, or `supabase migration up`
locally).

**By hand.** Open the SQL editor in Supabase Studio, paste the whole file and
run it. Or save it as a migration with `supabase migration new
app_distribution` and paste it into the new file. Take the file from the
release you installed: in the link above, replace `main` with its tag, such
as `v0.1.0`. With `psql`, pass `--single-transaction` (`-1`): the file drops
and recreates its policies, and in one transaction there is no moment without
them.

**After upgrading the package,** run `dart run supabase_app_distribution init`
again and apply the new migration it writes: an applied migration never runs
again. By hand, run the new file again.

Check it worked:

```sql
select id, public, file_size_limit, allowed_mime_types
  from storage.buckets where id = public.app_distribution_bucket();
```

## Choose the bucket name

`downloads_app` is only the default. Set another one with `bucket:` in the
`supabase_app_distribution:` section of the app's `pubspec.yaml`, or with
`--bucket` on the command line, and `dart run supabase_app_distribution init`
writes it into the SQL it copies. The file names the bucket in one place, the
literal `'downloads_app'` in `app_distribution_bucket()`, so running the SQL
by hand with another name means editing that one literal.

The SQL serves **one bucket per Supabase project**, with one list of
publishers. Apps that share a project share that bucket, one folder each, so
give them all the same `bucket:`. Every listed publisher can publish, or
overwrite, every app in it: add only people you trust with all of them.

Running the SQL again with a new name moves the policies to the new bucket,
for every app in the project. The old bucket is left as it was, readable by
URL and writable by no one but `service_role`, unless a broader policy of
yours allows it, so an app still publishing to it gets a permission error.

## Add a publisher

The publisher signs in as an ordinary user of the project, so the person signs
up first (or you create the user in Authentication > Users). Then add the
account:

```sql
insert into public.app_distribution_publishers (user_id)
select id from auth.users where email = lower('someone@example.com');
```

Auth stores e-mails in lower case, hence `lower()`. `INSERT 0 0` means there
is no account with that e-mail yet: nothing is added. The list holds
accounts, not addresses, so an address nobody has signed up with cannot be
claimed by whoever registers it first, and a user who later changes their
e-mail to a publisher's old one gains nothing. Deleting the user removes them
from the list.

## Revoke a publisher

```sql
delete from public.app_distribution_publishers
 where user_id = (select id from auth.users where email = lower('someone@example.com'));
```

`DELETE 0` means nothing was revoked: check the address against the list
below. It takes effect on the next upload: the policies read the table, not a
claim in the token, so a session that is already open loses access too. If
the password may have leaked, change it as well.

To see who can publish:

```sql
select u.email, p.created_at
  from public.app_distribution_publishers p join auth.users u on u.id = p.user_id
 order by p.created_at;
```

## Other policies on storage.objects

Policies add up: a broader policy on `storage.objects` that you already have,
such as "anyone may upload", would also let others write to this bucket. So
the SQL adds restrictive policies: in this bucket, no one but a publisher can
upload, overwrite or delete, whether signed in (anonymous sign-ins included)
or with the anon key, whatever the other policies allow. Other buckets are
left alone.

Reads are not restricted. Listing and downloading through the API, rather
than by public URL, follow your policies, so a broad read policy still lets
others list this bucket. They could download its files by URL anyway. List
your policies with:

```sql
select policyname, cmd, roles, qual, with_check
  from pg_policies where schemaname = 'storage' and tablename = 'objects';
```

## The Security Advisor warnings

The Security Advisor flags `app_distribution_is_publisher` (lint 0029, a
`SECURITY DEFINER` function signed-in users can call). This is expected:
leave it. The function takes no argument and only tells the caller whether
they are a publisher. Do not follow the advisor's suggestions:

- Revoking `EXECUTE` from `authenticated`: the policies call the function on
  every Storage request of a signed-in user, in every bucket, so all of them
  would fail with "permission denied for function", and so would the
  publisher's own check.
- Moving it to another schema: the publisher calls it through the API, and
  would then stop with "SQL setup is not applied".
- Switching it to `SECURITY INVOKER`: it would need `authenticated` to read
  the publishers table, which the advisor flags in turn (lint 0027, when
  `pg_graphql` is on), and revoking that breaks Storage the same way.

It also flags `app_distribution_check_in` twice (lint 0028, callable with the
anon key, and lint 0029, by signed-in users). This is expected too: it is the
fleet view's way in, and apps call it with the publishable key, signed in or
not. It writes only the row of the install id it is given, after checking
every argument, and reads nothing back. Do not follow the advisor's
suggestions:

- Revoking `EXECUTE` from `anon` or `authenticated`: the check-ins of those
  apps fail, quietly, and `status` shows nothing.
- Switching it to `SECURITY INVOKER`: apps would need to write the table
  themselves, and could then write any row, not only their own.

When `pg_graphql` is on, lint 0027 also lists `app_distribution_devices` and
`app_distribution_fleet`, which signed-in users may select so that publishers
can: that shows their names and columns, which this file publishes anyway,
to the GraphQL schema of signed-in users. RLS lets publishers alone read a
row. Leave it.

## File size

The bucket sets no size limit of its own, so the project's global upload limit
applies: 50 MB on the Free plan, more on paid plans (Storage settings). On a
self-hosted project, the storage server's file size limit and the request body
limit of the proxy in front of it count too. An APK larger than the limit
fails to upload with a clear error.

The bucket accepts only APKs (`application/vnd.android.package-archive`) and
JSON (`application/json`), the two kinds of file the publisher writes. An
existing bucket of the same name keeps the limits it has; the SQL only makes
it public.

## Private channels

A [channel](publishing.md#channels) in the public bucket only hides a release
from the apps that do not follow it. A private channel lets only its testers
download it at all. Testers are user accounts of the project, like
publishers, and a separate list: a tester can download, never publish.

`dart run supabase_app_distribution init --private-channels` appends
[`supabase/app_distribution_private_channels.sql`](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/supabase/app_distribution_private_channels.sql)
to the migration; by hand, run it after `app_distribution.sql`, whose
functions it uses. Then set `private_channels: true` under
`supabase_app_distribution:` in the app's `pubspec.yaml`: `--channel` then
publishes to the private bucket. It sets up:

- the private bucket `<bucket>_private` (`downloads_app_private` by default,
  named by `app_distribution_private_bucket()`), with a folder per channel:
  `<channel>/<folder>/latest.json` and
  `<channel>/<folder>/<semver>/<build>/app-release.apk`;
- the table `app_distribution_testers (user_id, channel)`. Each signed-in
  user reads only their own rows, so the app can ask which channels its user
  tests. Only `service_role` and the SQL editor change it;
- policies on `storage.objects`: in that bucket, a signed-in user reads the
  objects under the channels they test, publishers list, upload and delete
  and overwrite only `latest.json`, and the anon key gets nothing. They are
  restrictive too, so a broader policy of yours, even "signed-in users read
  everything", does not open it.

Add a tester:

```sql
insert into public.app_distribution_testers (user_id, channel)
select id, 'beta' from auth.users where email = lower('tester@example.com');
```

A tester of `beta` tests `beta` in every app of the bucket. Remove one by
deleting their row; deleting the user removes their rows. It takes effect on
the next request: the app's next check cannot read the channel and falls back
to production. Android keeps a build already installed, as it refuses a lower
one, until production passes it.

The app reads the channel's `latest.json` with the user's session, and
downloads the APK through a URL that Storage signs for that user after
checking the same policies, valid for 60 seconds: long enough to start the
download, too short to pass around. This keeps the channel out of public
reach, not out of its testers' hands: a tester can still share the APK, or a
longer-lived link they sign themselves through the API.

After upgrading, or renaming the bucket, `init` adds this file again as long
as `private_channels: true` is set. After a rename, delete or empty the old
`<old>_private` bucket: the policies now cover the new one only.

The Security Advisor may list `app_distribution_testers` as readable by
signed-in users (lint 0027, when `pg_graphql` is on). This is expected: each
user reads only their own rows.

## Why not the service_role key

The publisher could upload with the `service_role` key and skip all of this,
but that key:

- bypasses RLS on the whole database: a copy leaked from someone's `.env` or
  CI secrets reads and writes every table and every bucket, not only this one;
- is shared: removing one person means rotating it for every server and job
  that uses it;
- leaves no trace of who published: with a publisher account, each object's
  `owner_id` is the user who uploaded it.

With the table, each publisher has their own account, limited to this bucket
(and so to every app in it), and losing access is one `delete`.
