-- App smoke test on a RESTORED copy of the database (security phase 6).
-- Run by the nightly trial restore and the weekly Restore test, after
-- herstel.sh, in the throwaway container only. Never run against production.
-- The rights are the ones from the backup itself.
--
-- Row counts (tel_rijen.sql) prove the data came back; this proves the app
-- would work on it: rights helpers, RLS, two-factor rule (when the backup
-- has it) and views.
-- Any failed check raises an error, so psql -v ON_ERROR_STOP=1 fails the step.

do $smoke$
declare
  v_admin uuid;
  v_mfa boolean := to_regprocedure('public.mfa_satisfied()') is not null;
  v_n bigint;
  v_all bigint;
  v_rec record;
  v_taster uuid;
  v_own text[] := array(select nspname::text from pg_namespace
    where nspname not like 'pg\_%' and nspname not in ('information_schema', 'auth', 'storage', 'extensions', 'supabase_migrations'));
begin
  -- 1. Every table of ours (public, sensory, ...) has RLS on
  select count(*) into v_n
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = any (v_own) and c.relkind = 'r' and not c.relrowsecurity;
  if v_n > 0 then
    raise exception 'smoke test: % table(s) without row level security', v_n;
  end if;

  -- 2. The rights helpers the policies depend on exist. mfa_satisfied()
  --    only in backups made after security phase 5 (24-11-2026); an older
  --    backup is checked for what it should contain, not for today's code.
  perform 'public.is_admin()'::regprocedure, 'public.can_view(text)'::regprocedure,
          'public.current_role_id()'::regprocedure;

  -- 3. Every view can be queried
  for v_rec in select n.nspname, c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
               where n.nspname = any (v_own) and c.relkind = 'v' loop
    execute format('select count(*) from %I.%I', v_rec.nspname, v_rec.relname) into v_n;
  end loop;

  -- 4. An active admin from the restored accounts sees the batches after the
  --    two-factor code (aal2) and nothing before it (aal1, role requires MFA)
  select u.id into v_admin
  from public.users u join public.roles r on r.id = u.role_id
  where r.name = 'admin' and u.is_active limit 1;
  if v_admin is null then
    raise exception 'smoke test: no active admin account in the restored data';
  end if;
  select count(*) into v_all from public.batches;

  perform set_config('request.jwt.claims',
    json_build_object('sub', v_admin, 'role', 'authenticated', 'aal', 'aal2')::text, true);
  perform set_config('request.jwt.claim.sub', v_admin::text, true);   -- auth.uid() in the restore stub
  set local role authenticated;
  if not public.is_admin() then
    reset role;
    raise exception 'smoke test: admin with code entered is not admin';
  end if;
  select count(*) into v_n from public.batches;
  reset role;
  if v_n <> v_all then
    raise exception 'smoke test: admin sees % of % batches', v_n, v_all;
  end if;

  perform set_config('request.jwt.claims',
    json_build_object('sub', v_admin, 'role', 'authenticated', 'aal', 'aal1')::text, true);
  perform set_config('request.jwt.claim.sub', v_admin::text, true);   -- auth.uid() in the restore stub
  set local role authenticated;
  select count(*) into v_n from public.batches;
  reset role;
  if v_mfa and v_n <> 0 and v_all > 0 then
    raise exception 'smoke test: admin without two-factor code sees % batches (expected 0)', v_n;
  end if;

  -- 5. Somebody who is not logged in has no rights on any table of ours
  if v_mfa then
    select count(*) into v_n
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = any (v_own) and c.relkind in ('r', 'v')
      and has_table_privilege('anon', c.oid, 'select, insert, update, delete');
    if v_n > 0 then
      raise exception 'smoke test: anon has rights on % table(s) or view(s)', v_n;
    end if;
  end if;

  -- 6. Sensory (backups from 29-12-2026 on): an admin sees every rating, a
  --    taster only their own, nobody anything without the two-factor code
  if to_regclass('sensory.ratings') is not null then
    select count(*) into v_all from sensory.ratings;
    perform set_config('request.jwt.claims',
      json_build_object('sub', v_admin, 'role', 'authenticated', 'aal', 'aal1')::text, true);
    set local role authenticated;
    select count(*) into v_n from sensory.ratings;
    reset role;
    if v_n <> 0 then
      raise exception 'smoke test: admin without two-factor code sees % sensory ratings (expected 0)', v_n;
    end if;

    perform set_config('request.jwt.claims',
      json_build_object('sub', v_admin, 'role', 'authenticated', 'aal', 'aal2')::text, true);
    set local role authenticated;
    select count(*) into v_n from sensory.ratings;
    reset role;
    if v_n <> v_all then
      raise exception 'smoke test: admin sees % of % sensory ratings', v_n, v_all;
    end if;

    select u.id into v_taster
    from public.users u join public.roles r on r.id = u.role_id
    join public.role_permissions p on p.role_id = r.id and p.module_key = 'tasting'
    where r.name <> 'admin' and u.is_active and p.can_view and not p.can_edit limit 1;
    if v_taster is not null then
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_taster, 'role', 'authenticated', 'aal', 'aal2')::text, true);
      perform set_config('request.jwt.claim.sub', v_taster::text, true);
      set local role authenticated;
      select count(*) into v_n from sensory.ratings where user_id is distinct from v_taster;
      reset role;
      if v_n <> 0 then
        raise exception 'smoke test: a taster sees % sensory ratings of others', v_n;
      end if;
    end if;
    raise notice 'smoke test sensory passed: admin sees %/% ratings, taster %', v_all, v_all,
      case when v_taster is null then 'not checked (no such user)' else 'only their own' end;
  end if;

  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  select count(*) into v_all from public.batches;
  raise notice 'smoke test passed: RLS on all tables, helpers present, views queryable, admin sees %/% batches%',
    v_all, v_all, case when v_mfa then ' with code and 0 without' else ' (backup from before two-factor authentication)' end;
end
$smoke$;
