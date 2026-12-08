-- Tests for supabase/app_distribution.sql on a plain Postgres. Run it with
-- tool/test_sql.sh, which runs it twice, each time in a new database: with
-- the default grants of older Supabase projects and the bucket as shipped,
-- then without the grants and with the bucket literal replaced, as `init`
-- does. psql variables: default_grants (on/off), bucket (the name the script
-- under test uses), script (its path) and private_script (the path of the
-- private channels script). The first part stands in for what a
-- Supabase project already has; it is not part of what users install.

set client_min_messages = warning;
\echo '== default grants:' :default_grants ' bucket:' :bucket

-- =============================================================================
-- Supabase stand-ins
-- =============================================================================

-- Roles belong to the cluster: the second pass finds them already there.
select not exists (select from pg_roles where rolname = 'anon') as create_roles \gset
\if :create_roles
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
\endif

create schema auth;
grant usage on schema auth to anon, authenticated, service_role;
-- As Supabase defines them, on the claims PostgREST and Storage set from the
-- JWT.
create function auth.jwt() returns jsonb language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claim', true), ''),
                  nullif(current_setting('request.jwt.claims', true), ''))::jsonb
$$;
create function auth.uid() returns uuid language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claim.sub', true), ''),
                  (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'))::uuid
$$;
create table auth.users (id uuid primary key, email text unique);
insert into auth.users (id, email) values
  (md5('alice')::uuid, 'alice@example.com'),
  (md5('bob')::uuid, 'bob@example.com'),
  (md5('carol')::uuid, 'carol@example.com');

-- Only the columns the script and the policies touch. As on Supabase, the
-- API roles hold every privilege on the tables and RLS decides.
create schema storage;
grant usage on schema storage to anon, authenticated, service_role;
create table storage.buckets (
  id                 text primary key,
  name               text not null,
  public             boolean default false,
  file_size_limit    bigint,
  allowed_mime_types text[]
);
create table storage.objects (
  id        uuid primary key default gen_random_uuid(),
  bucket_id text references storage.buckets (id),
  name      text not null,
  owner_id  text,
  unique (bucket_id, name)
);
-- As Supabase defines them: the last part of the path, and the folders.
create function storage.filename(name text) returns text language plpgsql as $$
declare
  _parts text[];
begin
  select string_to_array(name, '/') into _parts;
  return _parts[array_length(_parts, 1)];
end
$$;
create function storage.foldername(name text) returns text[] language plpgsql as $$
declare
  _parts text[];
begin
  select string_to_array(name, '/') into _parts;
  return _parts[1:array_length(_parts, 1) - 1];
end
$$;
alter table storage.buckets enable row level security;
alter table storage.objects enable row level security;
grant all on storage.buckets, storage.objects to anon, authenticated, service_role;

-- What an older Supabase project grants on new objects in public, so the
-- script's revokes are really exercised. New projects grant nothing.
\if :default_grants
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
\endif

-- =============================================================================
-- Helpers
-- =============================================================================

create schema test;
grant usage on schema test to public;

-- The bucket this pass expects, independent of what the script says.
set test.bucket = :'bucket';
create function test.bucket() returns text language sql stable as $$
  select current_setting('test.bucket')
$$;

-- The e-mail Auth puts in p_user's JWT. security definer: the roles the tests
-- act as cannot read auth.users, as on Supabase.
create function test.email_of(p_user uuid) returns text language sql stable security definer as $$
  select email from auth.users where id = p_user
$$;

-- Acts as p_role (signed in as p_user, if given) until the transaction ends.
create function test.act_as(p_role text, p_user uuid default null)
returns void language plpgsql as $$
begin
  perform set_config('role', p_role, true);
  perform set_config('request.jwt.claims',
                     jsonb_strip_nulls(jsonb_build_object('role', p_role, 'sub', p_user,
                                                          'email', test.email_of(p_user)))::text,
                     true);
end
$$;

create function test.expect_error(p_sql text, p_state text) returns void language plpgsql as $$
declare
  v_state text;
begin
  begin
    execute p_sql;
  exception when others then
    v_state := sqlstate;
  end;
  if v_state is distinct from p_state then
    raise exception 'expected % but got % from: %', p_state, coalesce(v_state, 'no error'), p_sql;
  end if;
end
$$;

-- How many rows the statement changes, as the current role.
create function test.rows(p_sql text) returns bigint language plpgsql as $$
declare
  v_rows bigint;
begin
  execute p_sql;
  get diagnostics v_rows = row_count;
  return v_rows;
end
$$;

-- What the publisher does for latest.json: Storage's upsert.
create function test.upsert(p_bucket text, p_name text) returns void language sql as $$
  insert into storage.objects (bucket_id, name, owner_id) values (p_bucket, p_name, 'first')
  on conflict (bucket_id, name) do update set owner_id = 'replaced'
$$;

-- Whether the current role can upload a new object to the bucket.
create function test.can_upload() returns boolean language plpgsql as $$
begin
  insert into storage.objects (bucket_id, name) values (test.bucket(), 'probe/' || gen_random_uuid());
  return true;
exception when insufficient_privilege then
  return false;
end
$$;

-- Another bucket in the same project, which the script must leave alone.
insert into storage.buckets (id, name) values ('avatars', 'avatars');

-- =============================================================================
-- The script, twice
-- =============================================================================

\echo '== install the script, then install it again'
\i :script
\i :script

do $$
declare
  v_all text := 'select, insert, update, delete, truncate, references, trigger';
begin
  assert public.app_distribution_bucket() = test.bucket(), 'the script names the bucket this pass expects';
  assert (select public and file_size_limit is null
                 and allowed_mime_types = array['application/vnd.android.package-archive', 'application/json']
            from storage.buckets where id = test.bucket() and name = test.bucket()),
         'a public bucket for APKs and JSON, under the global size limit';
  assert (select count(*) from storage.buckets) = 2, 'one bucket created, none touched';
  assert (select relrowsecurity from pg_class where oid = 'public.app_distribution_publishers'::regclass),
         'RLS on publishers';
  assert (select count(*) from pg_policies where tablename = 'app_distribution_publishers') = 0,
         'no policy on publishers';
  assert (select string_agg(policyname || ':' || cmd || ':' || array_to_string(roles, ','), ' ' order by policyname)
            from pg_policies where schemaname = 'storage' and tablename = 'objects' and permissive = 'PERMISSIVE')
         = 'app_distribution: publishers delete:DELETE:authenticated '
           'app_distribution: publishers list:SELECT:authenticated '
           'app_distribution: publishers overwrite:UPDATE:authenticated '
           'app_distribution: publishers upload:INSERT:authenticated',
         'four permissive policies on storage.objects, for authenticated, no duplicates';
  assert (select string_agg(policyname || ':' || cmd || ':' || array_to_string(roles, ','), ' ' order by policyname)
            from pg_policies where schemaname = 'storage' and tablename = 'objects' and permissive = 'RESTRICTIVE')
         = 'app_distribution: no anon delete:DELETE:anon '
           'app_distribution: no anon overwrite:UPDATE:anon '
           'app_distribution: no anon upload:INSERT:anon '
           'app_distribution: only publishers delete:DELETE:authenticated '
           'app_distribution: only publishers overwrite:UPDATE:authenticated '
           'app_distribution: only publishers upload:INSERT:authenticated',
         'six restrictive ones, on writes only, no duplicates';
  assert (select prosecdef and 'search_path=""' = any (proconfig) from pg_proc
           where oid = 'public.app_distribution_is_publisher()'::regprocedure),
         'app_distribution_is_publisher is security definer with an empty search_path';
  assert (select not prosecdef and 'search_path=""' = any (proconfig) from pg_proc
           where oid = 'public.app_distribution_bucket()'::regprocedure),
         'app_distribution_bucket runs as its caller, with an empty search_path';
  assert has_function_privilege('authenticated', 'public.app_distribution_is_publisher()', 'execute')
         and has_function_privilege('authenticated', 'public.app_distribution_bucket()', 'execute'),
         'authenticated may call both, as the policies do';
  assert not has_function_privilege('anon', 'public.app_distribution_is_publisher()', 'execute')
         and has_function_privilege('anon', 'public.app_distribution_bucket()', 'execute'),
         'anon may call only app_distribution_bucket, as its policies do';
  assert not has_table_privilege('anon', 'public.app_distribution_publishers', v_all)
         and not has_table_privilege('authenticated', 'public.app_distribution_publishers', v_all),
         'anon and authenticated have no privilege on publishers';
  -- The same in both passes.
  assert (select string_agg(a.privilege_type, ' ' order by a.privilege_type)
            from pg_class c, aclexplode(c.relacl) a
           where c.oid = 'public.app_distribution_publishers'::regclass and a.grantee = 'service_role'::regrole)
         = 'DELETE INSERT SELECT UPDATE',
         'service_role manages publishers';
end
$$;

-- =============================================================================
-- The list of publishers
-- =============================================================================

\echo '== a publisher is added by e-mail, and only once the account exists'
do $$
declare
  v_rows bigint;
begin
  insert into public.app_distribution_publishers (user_id)
  -- Typed with capitals, as in an e-mail signature: Auth stores it in lower case.
  select id from auth.users where email = lower('Alice@Example.com');
  get diagnostics v_rows = row_count;
  assert v_rows = 1, 'alice is added';
  insert into public.app_distribution_publishers (user_id)
  select id from auth.users where email = 'dave@example.com';
  get diagnostics v_rows = row_count;
  assert v_rows = 0, 'an address without an account adds nothing, so it cannot be claimed later';
end
$$;

\echo '== anon and authenticated cannot read or change the publishers'
do $$
declare
  v_role text;
begin
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role, case when v_role = 'authenticated' then md5('bob')::uuid end);
    perform test.expect_error('select * from public.app_distribution_publishers', '42501');
    perform test.expect_error(
      format('insert into public.app_distribution_publishers (user_id) values (%L)', md5('bob')::uuid), '42501');
    perform test.expect_error(
      format('update public.app_distribution_publishers set user_id = %L', md5('bob')::uuid), '42501');
    perform test.expect_error('delete from public.app_distribution_publishers', '42501');
    perform test.act_as('postgres');
  end loop;
  assert (select array_agg(user_id) from public.app_distribution_publishers) = array[md5('alice')::uuid],
         'the list is untouched';
end
$$;

-- =============================================================================
-- Writes to the bucket
-- =============================================================================

\echo '== a publisher uploads, lists, upserts latest.json and candidate.json and deletes in the bucket, but changes no published build'
do $$
begin
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert public.app_distribution_is_publisher(), 'alice is a publisher';
  insert into storage.objects (bucket_id, name) values (test.bucket(), 'com.example.app/1.0.0/app-release.apk');
  perform test.upsert(test.bucket(), 'com.example.app/latest.json');
  perform test.upsert(test.bucket(), 'com.example.app/latest.json');
  assert (select owner_id from storage.objects where name = 'com.example.app/latest.json') = 'replaced',
         'the second upsert replaces latest.json';
  -- `rollout 50` raises a staged rollout in place.
  perform test.upsert(test.bucket(), 'com.example.app/candidate.json');
  perform test.upsert(test.bucket(), 'com.example.app/candidate.json');
  assert (select owner_id from storage.objects where name = 'com.example.app/candidate.json') = 'replaced',
         'the second upsert replaces candidate.json';
  -- A 0.1.0 publisher upserts every file: a new path is a plain insert.
  perform test.upsert(test.bucket(), 'com.example.app/1.0.1/app-release.apk');
  perform test.expect_error(format($q$select test.upsert(%L, 'com.example.app/1.0.0/app-release.apk')$q$, test.bucket()),
                            '42501');
  assert (select count(*) from storage.objects) = 4, 'she lists what she wrote';
  assert test.rows(format($q$update storage.objects set name = 'com.example.app/1.0.0/app.apk'
                              where bucket_id = %L and name like '%%.apk'$q$, test.bucket())) = 0,
         'she renames no APK';
  assert test.rows(format('delete from storage.objects where bucket_id = %L', test.bucket())) = 4,
         'she deletes';
  perform test.act_as('postgres');
end
$$;

\echo '== a publisher upserts a channel''s latest.json, at any depth; no one else can'
do $$
declare
  v_as record;
begin
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform test.upsert(test.bucket(), 'com.example.app/channels/beta/latest.json');
  perform test.upsert(test.bucket(), 'com.example.app/channels/beta/latest.json');
  assert (select owner_id from storage.objects where name = 'com.example.app/channels/beta/latest.json') = 'replaced',
         'the second upsert replaces the channel''s latest.json';
  perform test.act_as('postgres');
  for v_as in select * from (values ('authenticated', md5('bob')::uuid), ('anon', null)) v(role, user_id) loop
    perform test.act_as(v_as.role, v_as.user_id);
    perform test.expect_error(
      format($q$select test.upsert(%L, 'com.example.app/channels/beta/latest.json')$q$, test.bucket()), '42501');
    perform test.expect_error(
      format($q$select test.upsert(%L, 'com.example.app/channels/alpha/latest.json')$q$, test.bucket()), '42501');
    perform test.act_as('postgres');
  end loop;
  assert (select owner_id from storage.objects where name = 'com.example.app/channels/beta/latest.json') = 'replaced',
         'untouched by the others';
  delete from storage.objects;
end
$$;

\echo '== a publisher cannot touch another bucket'
do $$
begin
  insert into storage.objects (bucket_id, name)
  values ('avatars', 'someone.png'), (test.bucket(), 'com.example.app/latest.json'),
         (test.bucket(), 'com.example.app/candidate.json');
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform test.expect_error($q$insert into storage.objects (bucket_id, name) values ('avatars', 'x.png')$q$, '42501');
  perform test.expect_error($q$select test.upsert('avatars', 'someone.png')$q$, '42501');
  -- Moving out of the bucket is an insert into the other one.
  perform test.expect_error($q$update storage.objects set bucket_id = 'avatars'$q$, '42501');
  assert (select count(*) from storage.objects where bucket_id = 'avatars') = 0, 'she does not see it';
  assert test.rows($q$update storage.objects set name = 'mine.png' where bucket_id = 'avatars'$q$) = 0, 'or rename it';
  assert test.rows($q$delete from storage.objects where bucket_id = 'avatars'$q$) = 0, 'or delete it';
  perform test.act_as('postgres');
  assert (select count(*) from storage.objects where bucket_id = 'avatars' and name = 'someone.png') = 1,
         'the other bucket is untouched';
end
$$;

\echo '== other users, anonymous sign-ins and anon cannot write or list the bucket'
do $$
declare
  v_as record;
begin
  -- An anonymous sign-in is authenticated with a user id of its own.
  for v_as in select * from (values ('authenticated', md5('bob')::uuid),
                                    ('authenticated', md5('anonymous')::uuid),
                                    ('anon', null)) v(role, user_id) loop
    perform test.act_as(v_as.role, v_as.user_id);
    perform test.expect_error(
      format($q$insert into storage.objects (bucket_id, name) values (%L, 'com.example.app/9.9.9/app-release.apk')$q$, test.bucket()),
      '42501');
    perform test.expect_error(format($q$select test.upsert(%L, 'com.example.app/latest.json')$q$, test.bucket()), '42501');
    perform test.expect_error(format($q$select test.upsert(%L, 'com.example.app/candidate.json')$q$, test.bucket()), '42501');
    assert (select count(*) from storage.objects) = 0, format('%s (%s) lists nothing', v_as.role, v_as.user_id);
    assert test.rows(format($q$update storage.objects set owner_id = 'evil' where bucket_id = %L$q$, test.bucket())) = 0,
           format('%s (%s) overwrites nothing', v_as.role, v_as.user_id);
    assert test.rows(format('delete from storage.objects where bucket_id = %L', test.bucket())) = 0,
           format('%s (%s) deletes nothing', v_as.role, v_as.user_id);
    perform test.act_as('postgres');
  end loop;
  assert (select bool_and(owner_id is null) from storage.objects
           where name in ('com.example.app/latest.json', 'com.example.app/candidate.json')),
         'latest.json and candidate.json are untouched';
end
$$;

-- The restrictive policies would hide a broken permissive one, so these are
-- tested on their own too, then all of it is rolled back. UPDATE, DELETE and
-- upsert apply the select policies as well: while only publishers see the
-- bucket, a broken update or delete policy goes unnoticed, hence everything
-- readable for the second part.
\echo '== without the restrictive policies, other users still cannot list, write, overwrite or delete'
begin;
drop policy "app_distribution: only publishers upload" on storage.objects;
drop policy "app_distribution: only publishers overwrite" on storage.objects;
drop policy "app_distribution: only publishers delete" on storage.objects;
do $$
begin
  perform test.act_as('authenticated', md5('bob')::uuid);
  assert not exists (select from storage.objects where bucket_id = test.bucket()), 'bob lists nothing';
  perform test.expect_error(
    format($q$insert into storage.objects (bucket_id, name) values (%L, 'com.example.app/9.9.9/app-release.apk')$q$, test.bucket()),
    '42501');
  perform test.act_as('postgres');
end
$$;
create policy "test: signed-in users read" on storage.objects for select to authenticated using (true);
do $$
begin
  perform test.act_as('authenticated', md5('bob')::uuid);
  assert exists (select from storage.objects where bucket_id = test.bucket()), 'bob sees the bucket';
  perform test.expect_error(format($q$select test.upsert(%L, 'com.example.app/latest.json')$q$, test.bucket()), '42501');
  assert test.rows(format($q$update storage.objects set owner_id = 'evil' where bucket_id = %L$q$, test.bucket())) = 0,
         'bob overwrites nothing';
  assert test.rows(format('delete from storage.objects where bucket_id = %L', test.bucket())) = 0,
         'bob deletes nothing';
  perform test.act_as('postgres');
end
$$;
rollback;

\echo '== a broad policy the project already has does not open the bucket to writes'
begin;
create policy "test: anyone does anything" on storage.objects for all to public using (true) with check (true);
do $$
declare
  v_as record;
begin
  for v_as in select * from (values ('authenticated', md5('bob')::uuid), ('anon', null)) v(role, user_id) loop
    perform test.act_as(v_as.role, v_as.user_id);
    perform test.expect_error(
      format($q$insert into storage.objects (bucket_id, name) values (%L, 'com.example.app/9.9.9/app-release.apk')$q$, test.bucket()),
      '42501');
    perform test.expect_error(format($q$select test.upsert(%L, 'com.example.app/latest.json')$q$, test.bucket()), '42501');
    -- Reads follow the project's policies: an older checker may read this way.
    assert exists (select from storage.objects where bucket_id = test.bucket()), format('%s reads the bucket', v_as.role);
    assert test.rows(format($q$update storage.objects set owner_id = 'evil' where bucket_id = %L$q$, test.bucket())) = 0,
           format('%s overwrites nothing', v_as.role);
    assert test.rows(format('delete from storage.objects where bucket_id = %L', test.bucket())) = 0,
           format('%s deletes nothing', v_as.role);
    -- Other buckets keep what the broad policy allows.
    insert into storage.objects (bucket_id, name) values ('avatars', v_as.role || '.png');
    perform test.act_as('postgres');
  end loop;
end
$$;
rollback;

\echo '== taking over a publisher e-mail address gives nothing; the account is what counts'
do $$
begin
  update auth.users set email = 'alice@new.example.com' where id = md5('alice')::uuid;
  update auth.users set email = 'alice@example.com' where id = md5('bob')::uuid;
  perform test.act_as('authenticated', md5('bob')::uuid);
  assert auth.jwt() ->> 'email' = 'alice@example.com', 'bob signs in with alice''s old address';
  assert not test.can_upload(), 'bob still cannot upload';
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert test.can_upload(), 'alice still can, under her new address';
  perform test.act_as('postgres');
  update auth.users set email = 'bob@example.com' where id = md5('bob')::uuid;
  update auth.users set email = 'alice@example.com' where id = md5('alice')::uuid;
end
$$;

\echo '== deleting the user removes the publisher'
do $$
begin
  insert into public.app_distribution_publishers (user_id) values (md5('carol')::uuid);
  delete from auth.users where id = md5('carol')::uuid;
  assert not exists (select from public.app_distribution_publishers where user_id = md5('carol')::uuid),
         'carol is gone from the list';
end
$$;

\echo '== revoking is one delete, and takes effect on the next write'
do $$
begin
  delete from public.app_distribution_publishers
   where user_id = (select id from auth.users where email = lower('Alice@Example.com'));
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert not public.app_distribution_is_publisher(), 'alice is no longer a publisher';
  assert not test.can_upload(), 'she cannot upload';
  assert test.rows(format('delete from storage.objects where bucket_id = %L', test.bucket())) = 0, 'or delete';
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Running it again
-- =============================================================================

\echo '== running the script again keeps the publishers and the bucket settings someone changed'
insert into public.app_distribution_publishers (user_id) values (md5('alice')::uuid);
update storage.buckets set public = false, file_size_limit = 1000, allowed_mime_types = null where id = test.bucket();
\i :script
do $$
begin
  assert (select array_agg(user_id) from public.app_distribution_publishers) = array[md5('alice')::uuid],
         'the publishers are kept';
  assert (select public and file_size_limit = 1000 and allowed_mime_types is null
            from storage.buckets where id = test.bucket()),
         'the bucket is public again and keeps its limits';
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform test.upsert(test.bucket(), 'com.example.app/latest.json');
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Fleet view
-- =============================================================================

\echo '== fleet view: the table, its policy, the view and the check-in function'
do $$
declare
  v_fn text := 'public.app_distribution_check_in(text, text, int, text, int, text, int)';
begin
  assert (select relrowsecurity from pg_class where oid = 'public.app_distribution_devices'::regclass),
         'RLS on devices';
  assert (select string_agg(policyname || ':' || cmd || ':' || array_to_string(roles, ',') || ':' || permissive, ' ')
            from pg_policies where tablename = 'app_distribution_devices')
         = 'app_distribution: publishers read devices:SELECT:authenticated:PERMISSIVE',
         'one policy on devices: publishers read';
  assert (select prosecdef and 'search_path=""' = any (proconfig) from pg_proc where oid = v_fn::regprocedure),
         'app_distribution_check_in is security definer with an empty search_path';
  assert has_function_privilege('anon', v_fn, 'execute') and has_function_privilege('authenticated', v_fn, 'execute'),
         'apps call it, signed in or not';
  assert not has_table_privilege('anon', 'public.app_distribution_devices',
                                 'select, insert, update, delete, truncate, references, trigger')
         and not has_table_privilege('anon', 'public.app_distribution_fleet',
                                     'select, insert, update, delete, truncate, references, trigger'),
         'anon has no privilege on the table or the view';
  assert has_table_privilege('authenticated', 'public.app_distribution_devices', 'select')
         and not has_table_privilege('authenticated', 'public.app_distribution_devices',
                                     'insert, update, delete, truncate, references, trigger'),
         'authenticated may only select, and the policy decides which rows';
  assert (select 'security_invoker=true' = any (reloptions) from pg_class
           where oid = 'public.app_distribution_fleet'::regclass),
         'the view applies the RLS of whoever reads it';
end
$$;

\echo '== fleet view: apps check in, signed in or not, but cannot read or write the table'
do $$
begin
  perform test.act_as('anon');
  perform public.app_distribution_check_in(md5('device-1'), 'com.example.app', 42, '1.4.0', 34);
  perform public.app_distribution_check_in(md5('device-1'), 'com.example.app', 42, '1.4.0', 34, 'signatureMismatch', 43);
  perform public.app_distribution_check_in(md5('device-2'), 'com.example.app', 41);
  perform test.expect_error('select * from public.app_distribution_devices', '42501');
  perform test.expect_error('select * from public.app_distribution_fleet', '42501');
  perform test.expect_error(
    format($q$insert into public.app_distribution_devices (install_id, folder, build) values (%L, 'x', 1)$q$,
           md5('device-3')::uuid),
    '42501');
  perform test.expect_error('update public.app_distribution_devices set build = 1', '42501');
  perform test.expect_error('delete from public.app_distribution_devices', '42501');
  -- An app whose user is signed in sends the user's token.
  perform test.act_as('authenticated', md5('bob')::uuid);
  perform public.app_distribution_check_in(md5('device-3'), 'com.example.other', 7, '2.0.0-beta.1+7', 26);
  perform test.act_as('postgres');
  assert (select string_agg(concat_ws(' ', install_id, folder, build, semver, android_sdk, last_failure,
                                      last_failure_build), ', ' order by build)
            from public.app_distribution_devices)
         = format('%s com.example.other 7 2.0.0-beta.1+7 26, %s com.example.app 41, '
                  '%s com.example.app 42 1.4.0 34 signatureMismatch 43',
                  md5('device-3')::uuid, md5('device-2')::uuid, md5('device-1')::uuid),
         'one row per install id, as last reported';
end
$$;

\echo '== fleet view: a check-in changes only its own row, and one without a failure clears it'
do $$
declare
  v_before text;
begin
  update public.app_distribution_devices set checked_at = now() - interval '40 days'
   where install_id = md5('device-2')::uuid;
  select concat_ws(' ', d.*) into v_before from public.app_distribution_devices d
   where install_id = md5('device-2')::uuid;
  perform test.act_as('anon');
  perform public.app_distribution_check_in(md5('device-1'), 'com.example.app', 43, '1.5.0', 34);
  perform test.act_as('postgres');
  assert (select concat_ws(' ', build, semver, last_failure, last_failure_build, checked_at > now() - interval '1 minute')
            from public.app_distribution_devices where install_id = md5('device-1')::uuid)
         = '43 1.5.0 t',
         'device-1 is on 43, its failure gone, checked in now';
  assert (select concat_ws(' ', d.*) from public.app_distribution_devices d where install_id = md5('device-2')::uuid)
         = v_before,
         'device-2 is untouched';
end
$$;

\echo '== fleet view: bad input is refused'
do $$
declare
  v_id text := '0123456789abcdef0123456789abcdef';
  v_args text;
begin
  perform test.act_as('anon');
  foreach v_args in array array[
    -- The install id: 32 lowercase hex digits.
    $q$null, 'com.example.app', 1$q$,
    $q$'0123456789abcdef0123456789abcde', 'com.example.app', 1$q$,
    $q$'0123456789abcdef0123456789abcdef0', 'com.example.app', 1$q$,
    $q$'0123456789ABCDEF0123456789ABCDEF', 'com.example.app', 1$q$,
    $q$'01234567-89ab-cdef-0123-456789abcdef', 'com.example.app', 1$q$,
    -- The folder, as the publisher accepts it.
    format($q$%L, null, 1$q$, v_id),
    format($q$%L, '', 1$q$, v_id),
    format($q$%L, '../app', 1$q$, v_id),
    format($q$%L, 'com.example.app/', 1$q$, v_id),
    format($q$%L, 'my app', 1$q$, v_id),
    format($q$%L, E'app\x1b[2J', 1$q$, v_id),
    format($q$%L, repeat('a', 201), 1$q$, v_id),
    -- The build.
    format($q$%L, 'com.example.app', null$q$, v_id),
    format($q$%L, 'com.example.app', 0$q$, v_id),
    format($q$%L, 'com.example.app', -1$q$, v_id),
    -- The version and the SDK level.
    format($q$%L, 'com.example.app', 1, ''$q$, v_id),
    format($q$%L, 'com.example.app', 1, '1.0 beta'$q$, v_id),
    format($q$%L, 'com.example.app', 1, E'1.0\x1b[31m'$q$, v_id),
    format($q$%L, 'com.example.app', 1, repeat('1', 65)$q$, v_id),
    format($q$%L, 'com.example.app', 1, null, 0$q$, v_id),
    format($q$%L, 'com.example.app', 1, null, 1001$q$, v_id),
    -- The failure: an UpdateFailure name, with the build it hit.
    format($q$%L, 'com.example.app', 1, null, null, 'oops', 2$q$, v_id),
    format($q$%L, 'com.example.app', 1, null, null, 'Network', 2$q$, v_id),
    format($q$%L, 'com.example.app', 1, null, null, 'network', null$q$, v_id),
    format($q$%L, 'com.example.app', 1, null, null, null, 2$q$, v_id),
    format($q$%L, 'com.example.app', 1, null, null, 'network', 0$q$, v_id)
  ] loop
    perform test.expect_error(format('select public.app_distribution_check_in(%s)', v_args), '22023');
  end loop;
  -- Every name of UpdateFailure is accepted.
  perform public.app_distribution_check_in(v_id, 'com.example.app', 1, null, null, f, 2)
     from unnest(array['network', 'invalidManifest', 'apkUnavailable', 'corrupted', 'signatureMismatch',
                       'installFailed']) f;
  perform test.act_as('postgres');
  assert (select last_failure from public.app_distribution_devices where install_id = v_id::uuid) = 'installFailed',
         'the last name is kept';
  delete from public.app_distribution_devices where install_id = v_id::uuid;
end
$$;

\echo '== fleet view: publishers read the check-ins and the counts per build; other users see nothing'
do $$
declare
  v_as record;
begin
  -- Two more, silent for 10 days since an update to 43 failed.
  insert into public.app_distribution_devices
         (install_id, folder, build, semver, last_failure, last_failure_build, checked_at)
  select md5(d)::uuid, 'com.example.app', 42, '1.4.0', 'corrupted', 43, now() - interval '10 days'
    from unnest(array['device-4', 'device-5']) d;
  for v_as in select * from (values ('authenticated', md5('bob')::uuid),
                                    ('authenticated', md5('anonymous')::uuid)) v(role, user_id) loop
    perform test.act_as(v_as.role, v_as.user_id);
    assert (select count(*) from public.app_distribution_devices) = 0, format('%s sees no check-in', v_as.user_id);
    assert (select count(*) from public.app_distribution_fleet) = 0, format('%s sees no count', v_as.user_id);
    perform test.expect_error('update public.app_distribution_devices set build = 1', '42501');
    perform test.expect_error('delete from public.app_distribution_devices', '42501');
    perform test.act_as('postgres');
  end loop;
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert public.app_distribution_is_publisher(), 'alice is a publisher';
  assert (select count(*) from public.app_distribution_devices) = 5, 'alice reads every check-in';
  -- device-2 checked in 40 days ago: out of the view.
  assert (select string_agg(concat_ws(' ', folder, build, semver, seen_in_7_days, last_failure, last_failure_build,
                                      devices), ', ' order by folder, build)
            from public.app_distribution_fleet)
         = 'com.example.app 42 1.4.0 f corrupted 43 2, com.example.app 43 1.5.0 t 1, '
           'com.example.other 7 2.0.0-beta.1+7 t 1',
         'the view counts the devices of the last 30 days per build, week and failure';
  perform test.act_as('postgres');
  delete from public.app_distribution_devices where install_id in (md5('device-4')::uuid, md5('device-5')::uuid);
end
$$;

\echo '== fleet view: past 100000 installs, a new id is refused and a known one still checks in'
begin;
insert into public.app_distribution_devices (install_id, folder, build)
select md5('filler-' || i)::uuid, 'com.example.app', 1
  from generate_series(1, 100000 - (select count(*) from public.app_distribution_devices)) i;
do $$
begin
  perform test.act_as('anon');
  perform test.expect_error(
    format($q$select public.app_distribution_check_in(%L, 'com.example.app', 1)$q$, md5('newcomer')), '54000');
  perform public.app_distribution_check_in(md5('device-1'), 'com.example.app', 44);
  perform test.act_as('postgres');
  assert (select build from public.app_distribution_devices where install_id = md5('device-1')::uuid) = 44,
         'device-1 still checks in';
end
$$;
rollback;

\echo '== fleet view: running the script again keeps the check-ins'
\i :script
do $$
begin
  assert (select count(*) from public.app_distribution_devices) = 3, 'the check-ins are kept';
  assert (select count(*) from pg_policies where tablename = 'app_distribution_devices') = 1, 'no duplicate policy';
  perform test.act_as('anon');
  perform public.app_distribution_check_in(md5('device-2'), 'com.example.app', 43);
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert (select devices from public.app_distribution_fleet where folder = 'com.example.app' and build = 43) = 2,
         'device-2 is counted again';
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Private channels
-- =============================================================================

\echo '== install the private channels script, then install it again'
\i :private_script
\i :private_script

create function test.private() returns text language sql stable as $$
  select test.bucket() || '_private'
$$;

-- The objects of the private bucket the current role reads. Dynamic, as a
-- SQL function would keep the plan, and so the policies, of the first role
-- that called it.
create function test.private_names() returns text[] language plpgsql as $$
declare
  v_names text[];
begin
  execute format($q$select coalesce(array_agg(name order by name), '{}') from storage.objects where bucket_id = %L$q$,
                 test.private())
     into v_names;
  return v_names;
end
$$;

-- Whether the current role overwrites, deletes or uploads anything in the
-- private bucket.
create function test.private_writable() returns boolean language plpgsql as $$
begin
  if test.rows(format($q$update storage.objects set owner_id = 'evil' where bucket_id = %L$q$, test.private())) > 0
     or test.rows(format('delete from storage.objects where bucket_id = %L', test.private())) > 0 then
    return true;
  end if;
  insert into storage.objects (bucket_id, name) values (test.private(), 'beta/probe/' || gen_random_uuid());
  return true;
exception when insufficient_privilege then
  return false;
end
$$;

do $$
declare
  v_all text := 'select, insert, update, delete, truncate, references, trigger';
begin
  assert public.app_distribution_private_bucket() = test.private(), 'the private bucket is named after the public one';
  assert (select not public and file_size_limit is null
                 and allowed_mime_types = array['application/vnd.android.package-archive', 'application/json']
            from storage.buckets where id = test.private() and name = test.private()),
         'a private bucket for APKs and JSON';
  assert (select count(*) from storage.buckets) = 3, 'one more bucket';
  assert (select relrowsecurity from pg_class where oid = 'public.app_distribution_testers'::regclass), 'RLS on testers';
  assert (select string_agg(policyname || ':' || cmd || ':' || array_to_string(roles, ','), ' ')
            from pg_policies where tablename = 'app_distribution_testers')
         = 'app_distribution: testers read their own rows:SELECT:authenticated',
         'one policy on testers: reading';
  assert (select string_agg(policyname || ':' || permissive || ':' || cmd || ':' || array_to_string(roles, ','), ' ' order by policyname)
            from pg_policies
           where schemaname = 'storage' and tablename = 'objects' and policyname ~ 'private|testers')
         = 'app_distribution: no anon in private channels:RESTRICTIVE:ALL:anon '
           'app_distribution: only publishers delete private channels:RESTRICTIVE:DELETE:authenticated '
           'app_distribution: only publishers overwrite private pointers:RESTRICTIVE:UPDATE:authenticated '
           'app_distribution: only publishers upload private channels:RESTRICTIVE:INSERT:authenticated '
           'app_distribution: only testers and publishers read private:RESTRICTIVE:SELECT:authenticated '
           'app_distribution: publishers manage private channels:PERMISSIVE:ALL:authenticated '
           'app_distribution: testers read their channels:PERMISSIVE:SELECT:authenticated',
         'the private bucket''s policies, no duplicates';
  assert (select count(*) from pg_policies where schemaname = 'storage' and tablename = 'objects') = 17,
         'seven more policies on storage.objects';
  assert not has_table_privilege('anon', 'public.app_distribution_testers', v_all), 'anon has no privilege on testers';
  assert has_table_privilege('authenticated', 'public.app_distribution_testers', 'select')
         and not has_table_privilege('authenticated', 'public.app_distribution_testers',
                                     'insert, update, delete, truncate, references, trigger'),
         'authenticated only reads testers';
  assert (select string_agg(a.privilege_type, ' ' order by a.privilege_type)
            from pg_class c, aclexplode(c.relacl) a
           where c.oid = 'public.app_distribution_testers'::regclass and a.grantee = 'service_role'::regrole)
         = 'DELETE INSERT SELECT UPDATE',
         'service_role manages testers';
  assert (select not prosecdef and 'search_path=""' = any (proconfig) from pg_proc
           where oid = 'public.app_distribution_private_bucket()'::regprocedure),
         'app_distribution_private_bucket runs as its caller, with an empty search_path';
  assert has_function_privilege('anon', 'public.app_distribution_private_bucket()', 'execute')
         and has_function_privilege('authenticated', 'public.app_distribution_private_bucket()', 'execute'),
         'anon and authenticated may call app_distribution_private_bucket, as the policies do';
end
$$;

\echo '== a tester is added by e-mail, to a channel with a plain name'
insert into auth.users (id, email) values (md5('dave')::uuid, 'dave@example.com');
do $$
declare
  v_name text;
begin
  insert into public.app_distribution_testers (user_id, channel)
  select id, 'beta' from auth.users where email = lower('Bob@Example.com');
  insert into public.app_distribution_testers (user_id, channel) values (md5('dave')::uuid, 'alpha');
  foreach v_name in array array['Beta', '../beta', 'beta/x', '', '-beta', repeat('a', 33)] loop
    perform test.expect_error(
      format('insert into public.app_distribution_testers (user_id, channel) values (%L, %L)', md5('dave')::uuid, v_name),
      '23514');
  end loop;
  insert into storage.objects (bucket_id, name)
  select test.private(), n
    from unnest(array['beta/com.example.app/latest.json', 'beta/com.example.app/1.0.0/5/app-release.apk',
                      'alpha/com.example.app/latest.json', 'loose.json']) n;
  insert into storage.objects (bucket_id, name) values (test.bucket(), 'beta/x');
end
$$;

\echo '== a tester reads their own rows and their channel''s objects, and writes nothing'
do $$
begin
  perform test.act_as('authenticated', md5('bob')::uuid);
  assert (select array_agg(channel) from public.app_distribution_testers) = array['beta'], 'bob reads his own row only';
  assert test.private_names() = array['beta/com.example.app/1.0.0/5/app-release.apk', 'beta/com.example.app/latest.json'],
         'bob reads beta, not alpha or the bucket''s root';
  assert test.rows(format($q$select from storage.objects where bucket_id = %L and name = 'beta/x'$q$, test.bucket())) = 0,
         'nor a beta/ folder of another bucket';
  perform test.expect_error(format($q$select test.upsert(%L, 'beta/com.example.app/latest.json')$q$, test.private()), '42501');
  assert not test.private_writable(), 'bob writes nothing in the private bucket';
  perform test.expect_error(format($q$select test.upsert(%L, 'com.example.app/latest.json')$q$, test.bucket()), '42501');
  perform test.expect_error(
    format('insert into public.app_distribution_testers (user_id, channel) values (%L, %L)', md5('bob')::uuid, 'alpha'),
    '42501');
  perform test.expect_error('delete from public.app_distribution_testers', '42501');
  perform test.act_as('postgres');
end
$$;

\echo '== other users, anonymous sign-ins and anon read and write nothing in the private bucket'
do $$
declare
  v_as record;
begin
  for v_as in select * from (values ('authenticated', md5('anonymous')::uuid), ('anon', null)) v(role, user_id) loop
    perform test.act_as(v_as.role, v_as.user_id);
    assert test.private_names() = '{}', format('%s reads nothing', v_as.role);
    assert not test.private_writable(), format('%s writes nothing', v_as.role);
    perform test.act_as('postgres');
  end loop;
  perform test.act_as('authenticated', md5('anonymous')::uuid);
  assert not exists (select from public.app_distribution_testers), 'a non-tester reads no one''s rows';
  perform test.act_as('anon');
  perform test.expect_error('select * from public.app_distribution_testers', '42501');
  perform test.act_as('postgres');
end
$$;

\echo '== a publisher lists, uploads, upserts a channel''s latest.json and deletes there, but replaces no APK'
do $$
begin
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert cardinality(test.private_names()) = 4, 'alice lists every channel';
  assert not exists (select from public.app_distribution_testers), 'a publisher is no tester: she reads no one''s rows';
  insert into storage.objects (bucket_id, name) values (test.private(), 'beta/com.example.app/1.0.0/6/app-release.apk');
  perform test.upsert(test.private(), 'beta/com.example.app/latest.json');
  assert (select owner_id from storage.objects
           where bucket_id = test.private() and name = 'beta/com.example.app/latest.json') = 'replaced',
         'the upsert replaces the channel''s latest.json';
  perform test.expect_error(format($q$select test.upsert(%L, 'beta/com.example.app/1.0.0/5/app-release.apk')$q$,
                                   test.private()), '42501');
  assert test.rows(format($q$delete from storage.objects where bucket_id = %L and name like '%%/6/%%'$q$,
                          test.private())) = 1,
         'she deletes';
  -- The public bucket works as before.
  perform test.upsert(test.bucket(), 'com.example.app/latest.json');
  perform test.act_as('postgres');
end
$$;

\echo '== a broad policy the project already has does not open the private bucket'
begin;
create policy "test: anyone does anything" on storage.objects for all to public using (true) with check (true);
do $$
declare
  v_as record;
begin
  for v_as in select * from (values ('authenticated', md5('bob')::uuid), ('authenticated', md5('anonymous')::uuid),
                                    ('anon', null)) v(role, user_id) loop
    perform test.act_as(v_as.role, v_as.user_id);
    assert test.private_names() = case when v_as.user_id is not distinct from md5('bob')::uuid
                                       then array['beta/com.example.app/1.0.0/5/app-release.apk',
                                                  'beta/com.example.app/latest.json']
                                       else '{}' end,
           format('%s (%s) reads only the channel it tests', v_as.role, v_as.user_id);
    assert not test.private_writable(), format('%s (%s) writes nothing there', v_as.role, v_as.user_id);
    -- The public bucket's reads follow the project's policies, as before.
    assert exists (select from storage.objects where bucket_id = test.bucket()), format('%s reads the public bucket', v_as.role);
    perform test.act_as('postgres');
  end loop;
end
$$;
rollback;

-- As for the public bucket: the restrictive policies would hide a broken
-- permissive one.
\echo '== without the restrictive policies, still only testers read a channel and only publishers write'
begin;
drop policy "app_distribution: only testers and publishers read private" on storage.objects;
drop policy "app_distribution: only publishers upload private channels" on storage.objects;
drop policy "app_distribution: only publishers overwrite private pointers" on storage.objects;
drop policy "app_distribution: only publishers delete private channels" on storage.objects;
drop policy "app_distribution: no anon in private channels" on storage.objects;
do $$
declare
  v_as record;
begin
  for v_as in select * from (values ('authenticated', md5('bob')::uuid), ('authenticated', md5('dave')::uuid),
                                    ('authenticated', md5('anonymous')::uuid), ('anon', null)) v(role, user_id) loop
    perform test.act_as(v_as.role, v_as.user_id);
    assert test.private_names() = case v_as.user_id
                                    when md5('bob')::uuid then array['beta/com.example.app/1.0.0/5/app-release.apk',
                                                                     'beta/com.example.app/latest.json']
                                    when md5('dave')::uuid then array['alpha/com.example.app/latest.json']
                                    else '{}' end,
           format('%s (%s) reads only the channel it tests', v_as.role, v_as.user_id);
    assert not test.private_writable(), format('%s (%s) writes nothing there', v_as.role, v_as.user_id);
    perform test.act_as('postgres');
  end loop;
end
$$;
rollback;

\echo '== a tester removed, or whose account is deleted, reads nothing on the next request'
do $$
begin
  delete from public.app_distribution_testers where user_id = md5('bob')::uuid and channel = 'beta';
  perform test.act_as('authenticated', md5('bob')::uuid);
  assert test.private_names() = '{}', 'bob reads nothing once removed';
  perform test.act_as('postgres');
  delete from auth.users where id = md5('dave')::uuid;
  assert not exists (select from public.app_distribution_testers where user_id = md5('dave')::uuid),
         'dave''s rows go with his account';
end
$$;

\echo '== running the private channels script again keeps the testers, and the bucket private'
insert into public.app_distribution_testers (user_id, channel) values (md5('bob')::uuid, 'beta');
update storage.buckets set public = true, file_size_limit = 1000 where id = test.private();
\i :private_script
do $$
begin
  assert (select array_agg(channel) from public.app_distribution_testers) = array['beta'], 'the testers are kept';
  assert (select not public and file_size_limit = 1000 from storage.buckets where id = test.private()),
         'the bucket is private again and keeps its limits';
  perform test.act_as('authenticated', md5('bob')::uuid);
  assert cardinality(test.private_names()) = 2, 'bob reads beta again';
  perform test.act_as('postgres');
end
$$;

\echo 'All SQL tests passed.'
