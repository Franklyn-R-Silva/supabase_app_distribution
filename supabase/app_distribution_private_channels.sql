-- supabase_app_distribution: private channels. Optional, and only on top of
-- app_distribution.sql, whose functions it uses: run it after that file, or
-- let `dart run supabase_app_distribution init --private-channels` append it
-- to the migration. Re-runnable, like that file.
--
-- A private channel lives in a second, private bucket, named after the
-- public one with `_private`, one top folder per channel:
--
--   <channel>/<folder>/latest.json
--   <channel>/<folder>/<semver>/<build>/app-release.apk
--
-- Nothing in it has a public URL. A signed-in user reads a channel's folder
-- only while listed as one of its testers, and the app downloads the APK
-- through a short-lived signed URL that Storage issues to that user after
-- checking the same policies. Publishers write here as in the public
-- bucket. Testers are user accounts, like publishers, and a different list:
-- a tester can download, never publish. Add one:
--
--   insert into public.app_distribution_testers (user_id, channel)
--   select id, 'beta' from auth.users where email = lower('tester@example.com');

-- =============================================================================
-- The private bucket
-- =============================================================================

-- Derived from app_distribution_bucket(), so `init` renames both at once.
create or replace function public.app_distribution_private_bucket()
returns text
language sql
immutable
set search_path = ''
as $$
  select public.app_distribution_bucket() || '_private'
$$;

-- Private: Storage serves an object only to whom the policies below allow.
-- An existing bucket is made private and keeps its limits.
insert into storage.buckets (id, name, public, allowed_mime_types)
select b, b, false, array['application/vnd.android.package-archive', 'application/json']
  from public.app_distribution_private_bucket() b
on conflict (id) do update set public = false;

-- =============================================================================
-- Who may test
-- =============================================================================

-- Keyed by the account, as the publishers are. The channel is a folder name:
-- the publisher accepts the same names.
create table if not exists public.app_distribution_testers (
  user_id    uuid references auth.users (id) on delete cascade,
  channel    text check (channel ~ '^[a-z0-9][a-z0-9-]{0,31}$'),
  created_at timestamptz not null default now(),
  primary key (user_id, channel)
);

comment on table public.app_distribution_testers is
  'Users who may download the private channels of the app distribution bucket. Each tester reads only their own rows.';

alter table public.app_distribution_testers enable row level security;

-- As for publishers, revoked from each role by name too. Signed-in users
-- read their own rows, so the app can tell which channels its user tests,
-- and the Storage policies below read them as the caller; no one but
-- service_role (and the SQL editor) changes the list.
revoke all on table public.app_distribution_testers from public, anon, authenticated, service_role;
grant select on table public.app_distribution_testers to authenticated;
grant select, insert, update, delete on table public.app_distribution_testers to service_role;

drop policy if exists "app_distribution: testers read their own rows" on public.app_distribution_testers;
create policy "app_distribution: testers read their own rows"
  on public.app_distribution_testers for select to authenticated
  using (user_id = (select auth.uid()));

-- =============================================================================
-- The private bucket's objects
-- =============================================================================

-- A tester reads, and so gets signed URLs for, the objects of the channels
-- they test: the first folder of the object's name.
drop policy if exists "app_distribution: testers read their channels" on storage.objects;
create policy "app_distribution: testers read their channels"
  on storage.objects for select to authenticated
  using (bucket_id = (select public.app_distribution_private_bucket())
         and (storage.foldername(name))[1] in
             (select t.channel from public.app_distribution_testers t where t.user_id = (select auth.uid())));

-- Publishers list, upload, overwrite and delete, as in the public bucket.
drop policy if exists "app_distribution: publishers manage private channels" on storage.objects;
create policy "app_distribution: publishers manage private channels"
  on storage.objects for all to authenticated
  using (bucket_id = (select public.app_distribution_private_bucket()) and (select public.app_distribution_is_publisher()))
  with check (bucket_id = (select public.app_distribution_private_bucket()) and (select public.app_distribution_is_publisher()));

-- Restrictive, as in the public bucket, and on reads too: a broader policy
-- the project already has, such as "signed-in users read everything", must
-- not open a private channel. In the private bucket these pass only for its
-- testers' reads and for publishers; in any other bucket, always.
drop policy if exists "app_distribution: only testers and publishers read private" on storage.objects;
create policy "app_distribution: only testers and publishers read private"
  on storage.objects as restrictive for select to authenticated
  using (bucket_id <> (select public.app_distribution_private_bucket())
         or (select public.app_distribution_is_publisher())
         or (storage.foldername(name))[1] in
            (select t.channel from public.app_distribution_testers t where t.user_id = (select auth.uid())));

drop policy if exists "app_distribution: only publishers upload private channels" on storage.objects;
create policy "app_distribution: only publishers upload private channels"
  on storage.objects as restrictive for insert to authenticated
  with check (bucket_id <> (select public.app_distribution_private_bucket()) or (select public.app_distribution_is_publisher()));

-- And the pointers only: a published APK or release.json is never replaced.
drop policy if exists "app_distribution: only publishers overwrite private pointers" on storage.objects;
create policy "app_distribution: only publishers overwrite private pointers"
  on storage.objects as restrictive for update to authenticated
  using (bucket_id <> (select public.app_distribution_private_bucket())
         or ((select public.app_distribution_is_publisher())
             and storage.filename(name) in ('latest.json', 'candidate.json')))
  with check (bucket_id <> (select public.app_distribution_private_bucket())
              or ((select public.app_distribution_is_publisher())
                  and storage.filename(name) in ('latest.json', 'candidate.json')));

drop policy if exists "app_distribution: only publishers delete private channels" on storage.objects;
create policy "app_distribution: only publishers delete private channels"
  on storage.objects as restrictive for delete to authenticated
  using (bucket_id <> (select public.app_distribution_private_bucket()) or (select public.app_distribution_is_publisher()));

-- anon, the key every APK ships with, gets nothing at all in this bucket.
drop policy if exists "app_distribution: no anon in private channels" on storage.objects;
create policy "app_distribution: no anon in private channels"
  on storage.objects as restrictive for all to anon
  using (bucket_id <> (select public.app_distribution_private_bucket()))
  with check (bucket_id <> (select public.app_distribution_private_bucket()));

-- The policies run it as the caller, anon's included.
revoke all on function public.app_distribution_private_bucket() from public, anon, authenticated, service_role;
grant execute on function public.app_distribution_private_bucket() to anon, authenticated;
