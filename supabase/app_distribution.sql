-- supabase_app_distribution: the Storage side.
--
-- Run this whole file in the SQL editor or as a migration. It is re-runnable:
-- running it again changes nothing that is already right.
--
-- It creates the public bucket the publisher uploads releases to and the apps
-- download them from, and decides who may write to it. Read is public: an app
-- fetches latest.json and the APK by URL, signed in or not. Write is for an
-- explicit list of publishers: user accounts, not e-mail addresses, so an
-- address nobody has signed up with yet cannot be claimed by whoever signs up
-- first. The person signs up, then:
--
--   insert into public.app_distribution_publishers (user_id)
--   select id from auth.users where email = lower('you@example.com');
--
-- The publisher signs in as that user, so its uploads carry the user's own
-- token and go through the policies below. Revoking is one delete:
--
--   delete from public.app_distribution_publishers
--    where user_id = (select id from auth.users where email = lower('you@example.com'));
--
-- Why not the service_role key: it bypasses RLS on the whole database, so a
-- copy leaked from someone's .env reads and writes every table and bucket, not
-- only this one; and it is shared, so taking it from one person means rotating
-- it for every server that uses it. A list in the database names each
-- publisher and drops one with a delete.
--
-- Why not "any signed-in user": every user of the app could then publish an
-- APK to every device that installs from this bucket. A swapped APK is
-- arbitrary code on those devices, which is the worst failure this package
-- can have.

-- =============================================================================
-- The bucket
-- =============================================================================

-- The bucket's name. This literal is the only place this file names it:
-- `dart run supabase_app_distribution init` replaces it with the name set in
-- the app's pubspec.yaml (bucket:) or with --bucket. To use another name by
-- hand, edit it here before running the file.
create or replace function public.app_distribution_bucket()
returns text
language sql
immutable
set search_path = ''
as $$
  select 'downloads_app'::text
$$;

-- Public, so apps download by URL without a policy or a token. Only the files
-- the publisher writes are allowed. No size limit of its own: the project's
-- global limit applies (50 MB on the Free plan; raise it in Storage settings,
-- and on self-hosted in the storage server and the proxy in front of it), and
-- an APK has no size a bucket limit could rightly cap.
-- An existing bucket is made public and keeps its limits.
insert into storage.buckets (id, name, public, allowed_mime_types)
select b, b, true, array['application/vnd.android.package-archive', 'application/json']
  from public.app_distribution_bucket() b
on conflict (id) do update set public = true;

-- =============================================================================
-- Who may publish
-- =============================================================================

-- Keyed by the account: changing an e-mail address neither gives nor takes
-- the right to publish, and deleting the user removes them from the list.
create table if not exists public.app_distribution_publishers (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);

comment on table public.app_distribution_publishers is
  'Users who may write to the app distribution bucket. An explicit list: publishing an APK is a release task, not something a role should grant.';

-- RLS on and no policy: apps can neither read nor change the list. The
-- function below reads it as its owner.
alter table public.app_distribution_publishers enable row level security;

-- Older Supabase projects grant everything on new tables in public to anon,
-- authenticated and service_role by default, so revoking from public alone is
-- not enough. service_role gets back what server code needs to manage the list.
revoke all on table public.app_distribution_publishers from public, anon, authenticated, service_role;
grant select, insert, update, delete on table public.app_distribution_publishers to service_role;

-- Whether the signed-in user is a publisher. security definer so the policies
-- can read the list, which the caller cannot; an empty search_path so nothing
-- the caller creates can stand in for the names it uses.
-- The Security Advisor flags it (lint 0029): expected, leave it. Revoking
-- EXECUTE, the suggested fix, makes every signed-in Storage request, in every
-- bucket, fail with "permission denied for function", as the policies call
-- it; moving it out of public breaks the publisher's check.
create or replace function public.app_distribution_is_publisher()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.app_distribution_publishers p where p.user_id = auth.uid())
$$;

-- =============================================================================
-- Writes to the bucket
-- =============================================================================

-- Publishers only. The bucket being public covers reads by URL; listing,
-- overwriting and deleting go through storage.objects, and an upsert (how
-- latest.json and candidate.json are replaced) needs select, insert and
-- update.
-- Each check is wrapped in a select so Postgres runs it once per statement,
-- not once per row.
drop policy if exists "app_distribution: publishers list" on storage.objects;
create policy "app_distribution: publishers list"
  on storage.objects for select to authenticated
  using (bucket_id = (select public.app_distribution_bucket()) and (select public.app_distribution_is_publisher()));

drop policy if exists "app_distribution: publishers upload" on storage.objects;
create policy "app_distribution: publishers upload"
  on storage.objects for insert to authenticated
  with check (bucket_id = (select public.app_distribution_bucket()) and (select public.app_distribution_is_publisher()));

-- with check too, so an update cannot move an object out of the bucket.
drop policy if exists "app_distribution: publishers overwrite" on storage.objects;
create policy "app_distribution: publishers overwrite"
  on storage.objects for update to authenticated
  using (bucket_id = (select public.app_distribution_bucket()) and (select public.app_distribution_is_publisher()))
  with check (bucket_id = (select public.app_distribution_bucket()) and (select public.app_distribution_is_publisher()));

drop policy if exists "app_distribution: publishers delete" on storage.objects;
create policy "app_distribution: publishers delete"
  on storage.objects for delete to authenticated
  using (bucket_id = (select public.app_distribution_bucket()) and (select public.app_distribution_is_publisher()));

-- Policies add up, so a broader one the project already has, such as "anyone
-- may upload", would open the bucket too. A restrictive policy must pass as
-- well as one of the others: in this bucket the ones below pass for
-- publishers only, in any other bucket always. Writes only: reads through the
-- API keep following the project's policies, as an older checker may download
-- from this bucket as a signed-in user.
drop policy if exists "app_distribution: only publishers upload" on storage.objects;
create policy "app_distribution: only publishers upload"
  on storage.objects as restrictive for insert to authenticated
  with check (bucket_id <> (select public.app_distribution_bucket()) or (select public.app_distribution_is_publisher()));

-- And the pointers only, latest.json and a staged rollout's candidate.json: a
-- published APK or release.json is never replaced, even by a publisher that
-- upserts every file.
drop policy if exists "app_distribution: only publishers overwrite" on storage.objects;
create policy "app_distribution: only publishers overwrite"
  on storage.objects as restrictive for update to authenticated
  using (bucket_id <> (select public.app_distribution_bucket())
         or ((select public.app_distribution_is_publisher())
             and storage.filename(name) in ('latest.json', 'candidate.json')))
  with check (bucket_id <> (select public.app_distribution_bucket())
              or ((select public.app_distribution_is_publisher())
                  and storage.filename(name) in ('latest.json', 'candidate.json')));

drop policy if exists "app_distribution: only publishers delete" on storage.objects;
create policy "app_distribution: only publishers delete"
  on storage.objects as restrictive for delete to authenticated
  using (bucket_id <> (select public.app_distribution_bucket()) or (select public.app_distribution_is_publisher()));

-- anon, the key every APK ships with, is never a publisher.
drop policy if exists "app_distribution: no anon upload" on storage.objects;
create policy "app_distribution: no anon upload"
  on storage.objects as restrictive for insert to anon
  with check (bucket_id <> (select public.app_distribution_bucket()));

drop policy if exists "app_distribution: no anon overwrite" on storage.objects;
create policy "app_distribution: no anon overwrite"
  on storage.objects as restrictive for update to anon
  using (bucket_id <> (select public.app_distribution_bucket()))
  with check (bucket_id <> (select public.app_distribution_bucket()));

drop policy if exists "app_distribution: no anon delete" on storage.objects;
create policy "app_distribution: no anon delete"
  on storage.objects as restrictive for delete to anon
  using (bucket_id <> (select public.app_distribution_bucket()));

-- =============================================================================
-- Who may call what
-- =============================================================================

-- The policies run these as the caller: authenticated needs both, anon only
-- the bucket's name (it is never a publisher, and a security definer function
-- anon can call is one more advisor warning). Revoked from the roles by name
-- too, as older projects grant execute on new functions to each by default.
revoke all on function public.app_distribution_bucket(), public.app_distribution_is_publisher()
  from public, anon, authenticated, service_role;
grant execute on function public.app_distribution_bucket(), public.app_distribution_is_publisher()
  to authenticated;
grant execute on function public.app_distribution_bucket() to anon;

-- =============================================================================
-- Fleet view (opt-in): which build each device runs, and which updates failed
-- =============================================================================

-- One row per install of an app built with
-- SupabaseAppDistribution(client, reportCheckIns: true), read by
-- `dart run supabase_app_distribution status`. No personal data: a random id
-- the app keeps, its folder, build and version, the Android SDK level, and
-- the kind of its last failed update and the build that update was to. A
-- diagnostic, not an audit: anyone with the publishable key can add rows.
create table if not exists public.app_distribution_devices (
  install_id         uuid primary key,
  folder             text not null,
  build              int not null,
  semver             text,
  android_sdk        int,
  last_failure       text,
  last_failure_build int,
  checked_at         timestamptz not null default now()
);

comment on table public.app_distribution_devices is
  'The last check-in of each app install that reports them, for the fleet view. Written only through app_distribution_check_in().';

-- RLS on, and apps get no privilege at all: they write through the function
-- below. Publishers read it, as `status` does; anyone else signed in sees no
-- row.
alter table public.app_distribution_devices enable row level security;
revoke all on table public.app_distribution_devices from public, anon, authenticated, service_role;
grant select on table public.app_distribution_devices to authenticated;
grant select, insert, update, delete on table public.app_distribution_devices to service_role;

drop policy if exists "app_distribution: publishers read devices" on public.app_distribution_devices;
create policy "app_distribution: publishers read devices"
  on public.app_distribution_devices for select to authenticated
  using ((select public.app_distribution_is_publisher()));

-- What `status` reads, in one request: the devices of the last 30 days per
-- build, whether they checked in within 7 days, and their last failure.
-- security_invoker, so the policy above applies to whoever reads it:
-- publishers only.
create or replace view public.app_distribution_fleet
with (security_invoker = true) as
select folder, build, max(semver) as semver,
       checked_at > now() - interval '7 days' as seen_in_7_days,
       last_failure, last_failure_build, count(*) as devices
  from public.app_distribution_devices
 where checked_at > now() - interval '30 days'
 group by folder, build, seen_in_7_days, last_failure, last_failure_build;

revoke all on table public.app_distribution_fleet from public, anon, authenticated, service_role;
grant select on table public.app_distribution_fleet to authenticated, service_role;

-- What an app calls: it writes the row of its own install id, and nothing
-- else. security definer, as apps cannot write the table; an empty
-- search_path, as for app_distribution_is_publisher, and pg_catalog.uuid in
-- the body, as pg_temp comes first for type names. Every argument is
-- checked, as anyone with the publishable key can call it: the names are
-- those of UpdateFailure in the Dart package (a Dart test holds them to it),
-- and nothing that reaches the publisher's terminal can carry a control
-- character.
-- The Security Advisor flags it (lints 0028 and 0029): expected, leave it.
-- Apps check in with the publishable key, signed in or not, so revoking
-- EXECUTE from anon or authenticated would silently drop their check-ins.
create or replace function public.app_distribution_check_in(
  p_install_id    text,
  p_folder        text,
  p_build         int,
  p_semver        text default null,
  p_android_sdk   int default null,
  p_failure       text default null,
  p_failure_build int default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id pg_catalog.uuid;
begin
  -- The 128 random bits the app keeps, as 32 lowercase hex digits.
  if p_install_id is null or p_install_id !~ '^[0-9a-f]{32}$' then
    raise exception 'install id: 32 lowercase hex digits' using errcode = '22023';
  end if;
  -- As the publisher accepts it.
  if p_folder is null or length(p_folder) > 200
     or p_folder !~ '^[A-Za-z0-9_-][A-Za-z0-9._-]*(/[A-Za-z0-9_-][A-Za-z0-9._-]*)*$' then
    raise exception 'folder: letters, digits, ".", "_", "-" and "/" between parts' using errcode = '22023';
  end if;
  if p_build is null or p_build < 1 then
    raise exception 'build: a positive versionCode' using errcode = '22023';
  end if;
  if p_semver is not null and p_semver !~ '^[0-9A-Za-z.+_-]{1,64}$' then
    raise exception 'semver: up to 64 letters, digits, ".", "+", "_" or "-"' using errcode = '22023';
  end if;
  if p_android_sdk is not null and p_android_sdk not between 1 and 1000 then
    raise exception 'android_sdk: an API level' using errcode = '22023';
  end if;
  if (p_failure is null) <> (p_failure_build is null)
     or p_failure not in ('network', 'invalidManifest', 'apkUnavailable', 'corrupted',
                          'signatureMismatch', 'installFailed')
     or p_failure_build < 1 then
    raise exception 'failure: an UpdateFailure name, with the build it hit' using errcode = '22023';
  end if;
  v_id := p_install_id::pg_catalog.uuid;
  -- A cap on what fake ids can fill: past it, only installs already counted
  -- check in. Raise it here for a larger fleet: 100000 rows take about 20 MB.
  if not exists (select from public.app_distribution_devices where install_id = v_id)
     and (select count(*) from public.app_distribution_devices) >= 100000 then
    raise exception 'app_distribution_devices is full (100000 installs)' using errcode = '54000';
  end if;
  insert into public.app_distribution_devices
    (install_id, folder, build, semver, android_sdk, last_failure, last_failure_build, checked_at)
  values (v_id, p_folder, p_build, p_semver, p_android_sdk, p_failure, p_failure_build, now())
  on conflict (install_id) do update
    set folder = excluded.folder, build = excluded.build, semver = excluded.semver,
        android_sdk = excluded.android_sdk, last_failure = excluded.last_failure,
        last_failure_build = excluded.last_failure_build, checked_at = excluded.checked_at;
end
$$;

revoke all on function public.app_distribution_check_in(text, text, int, text, int, text, int)
  from public, anon, authenticated, service_role;
grant execute on function public.app_distribution_check_in(text, text, int, text, int, text, int)
  to anon, authenticated;
