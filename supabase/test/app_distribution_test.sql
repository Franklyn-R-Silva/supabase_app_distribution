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
-- As Supabase defines it, on the claims PostgREST and Storage set from the JWT.
create function auth.jwt() returns jsonb language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claim', true), ''),
                  nullif(current_setting('request.jwt.claims', true), ''))::jsonb
$$;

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

-- Acts as p_role (signed in with p_email, if given) until the transaction ends.
create function test.act_as(p_role text, p_email text default null)
returns void language plpgsql as $$
begin
  perform set_config('role', p_role, true);
  perform set_config('request.jwt.claims',
                     jsonb_strip_nulls(jsonb_build_object('role', p_role, 'email', p_email))::text, true);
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
            from pg_policies where schemaname = 'storage' and tablename = 'objects')
         = 'app_distribution: publishers delete:DELETE:authenticated '
           'app_distribution: publishers list:SELECT:authenticated '
           'app_distribution: publishers overwrite:UPDATE:authenticated '
           'app_distribution: publishers upload:INSERT:authenticated',
         'four policies on storage.objects, for authenticated, no duplicates';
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
         and not has_function_privilege('anon', 'public.app_distribution_bucket()', 'execute'),
         'anon may call neither';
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
-- The list of publishers is closed
-- =============================================================================

insert into public.app_distribution_publishers (email) values ('alice@example.com');

\echo '== anon and authenticated cannot read or change the publishers'
do $$
declare
  v_role text;
begin
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role, case when v_role = 'authenticated' then 'alice@example.com' end);
    perform test.expect_error('select * from public.app_distribution_publishers', '42501');
    perform test.expect_error($q$insert into public.app_distribution_publishers (email) values ('mallory@example.com')$q$, '42501');
    perform test.expect_error($q$update public.app_distribution_publishers set email = 'mallory@example.com'$q$, '42501');
    perform test.expect_error('delete from public.app_distribution_publishers', '42501');
    perform test.act_as('postgres');
  end loop;
  assert (select array_agg(email) from public.app_distribution_publishers) = array['alice@example.com'],
         'the list is untouched';
end
$$;

\echo '== e-mails are stored in lower case'
do $$
begin
  perform test.expect_error($q$insert into public.app_distribution_publishers (email) values ('Bob@example.com')$q$, '23514');
  perform test.expect_error($q$insert into public.app_distribution_publishers (email) values (' bob@example.com')$q$, '23514');
end
$$;

-- =============================================================================
-- Writes to the bucket
-- =============================================================================

\echo '== a publisher uploads, lists, upserts, moves and deletes in the bucket'
do $$
begin
  -- Case-insensitive: the JWT's e-mail matches whatever its case.
  perform test.act_as('authenticated', 'Alice@Example.com');
  assert public.app_distribution_is_publisher(), 'alice is a publisher';
  insert into storage.objects (bucket_id, name) values (test.bucket(), 'com.example.app/1.0.0/app-release.apk');
  perform test.upsert(test.bucket(), 'com.example.app/latest.json');
  perform test.upsert(test.bucket(), 'com.example.app/latest.json');
  assert (select owner_id from storage.objects where name = 'com.example.app/latest.json') = 'replaced',
         'the second upsert replaces latest.json';
  assert (select count(*) from storage.objects) = 2, 'she lists what she wrote';
  assert test.rows(format($q$update storage.objects set name = 'com.example.app/1.0.0/app.apk'
                              where bucket_id = %L and name like '%%.apk'$q$, test.bucket())) = 1,
         'she renames inside the bucket';
  assert test.rows(format('delete from storage.objects where bucket_id = %L', test.bucket())) = 2,
         'she deletes';
  perform test.act_as('postgres');
end
$$;

\echo '== a publisher cannot touch another bucket'
do $$
begin
  insert into storage.objects (bucket_id, name) values ('avatars', 'someone.png'), (test.bucket(), 'com.example.app/latest.json');
  perform test.act_as('authenticated', 'alice@example.com');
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
  for v_as in select * from (values ('authenticated', 'bob@example.com'),
                                    ('authenticated', null),
                                    ('anon', null)) v(role, email) loop
    perform test.act_as(v_as.role, v_as.email);
    perform test.expect_error(
      format($q$insert into storage.objects (bucket_id, name) values (%L, 'com.example.app/9.9.9/app-release.apk')$q$, test.bucket()),
      '42501');
    perform test.expect_error(format($q$select test.upsert(%L, 'com.example.app/latest.json')$q$, test.bucket()), '42501');
    assert (select count(*) from storage.objects) = 0, format('%s (%s) lists nothing', v_as.role, v_as.email);
    assert test.rows(format($q$update storage.objects set owner_id = 'evil' where bucket_id = %L$q$, test.bucket())) = 0,
           format('%s (%s) overwrites nothing', v_as.role, v_as.email);
    assert test.rows(format('delete from storage.objects where bucket_id = %L', test.bucket())) = 0,
           format('%s (%s) deletes nothing', v_as.role, v_as.email);
    perform test.act_as('postgres');
  end loop;
  assert (select owner_id is null from storage.objects where name = 'com.example.app/latest.json'),
         'latest.json is untouched';
end
$$;

\echo '== revoking is one delete, and takes effect on the next write'
do $$
begin
  delete from public.app_distribution_publishers where email = 'alice@example.com';
  perform test.act_as('authenticated', 'alice@example.com');
  assert not public.app_distribution_is_publisher(), 'alice is no longer a publisher';
  perform test.expect_error(
    format($q$insert into storage.objects (bucket_id, name) values (%L, 'com.example.app/2.0.0/app-release.apk')$q$, test.bucket()),
    '42501');
  assert test.rows(format('delete from storage.objects where bucket_id = %L', test.bucket())) = 0, 'she deletes nothing';
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Running it again
-- =============================================================================

\echo '== running the script again keeps the publishers and the bucket settings someone changed'
insert into public.app_distribution_publishers (email) values ('alice@example.com');
update storage.buckets set public = false, file_size_limit = 1000, allowed_mime_types = null where id = test.bucket();
\i :script
do $$
begin
  assert (select array_agg(email) from public.app_distribution_publishers) = array['alice@example.com'],
         'the publishers are kept';
  assert (select public and file_size_limit = 1000 and allowed_mime_types is null
            from storage.buckets where id = test.bucket()),
         'the bucket is public again and keeps its limits';
  perform test.act_as('authenticated', 'alice@example.com');
  perform test.upsert(test.bucket(), 'com.example.app/latest.json');
  perform test.act_as('postgres');
end
$$;

\echo 'All SQL tests passed.'
