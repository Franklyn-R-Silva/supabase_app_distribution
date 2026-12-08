-- Tests for supabase/app_distribution.sql on a plain Postgres. Run it with
-- tool/test_sql.sh, which runs it twice, each time in a new database: with
-- the default grants of older Supabase projects and the bucket as shipped,
-- then without the grants and with the bucket literal replaced, as `init`
-- does. psql variables: default_grants (on/off), bucket (the name the script
-- under test uses) and script (its path). The first part stands in for what a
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
-- As Supabase defines it: the last part of the path.
create function storage.filename(name text) returns text language plpgsql as $$
declare
  _parts text[];
begin
  select string_to_array(name, '/') into _parts;
  return _parts[array_length(_parts, 1)];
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

\echo 'All SQL tests passed.'
