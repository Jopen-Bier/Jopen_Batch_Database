-- Run on a NEW, EMPTY project before our schemas are restored (RESTORE.md,
-- step 4; also used by herstel.sh in the throwaway container).

-- 1. The roles of the Claude Reader connector: the dump gives them rights, so
--    they must exist. The login gets its password later.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'claude_reader') then
    create role claude_reader nologin bypassrls;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'claude_reader_login') then
    create role claude_reader_login login noinherit nocreatedb nocreaterole nobypassrls connection limit 10;
  end if;
end $$;
grant claude_reader to claude_reader_login with inherit false, set true;

-- 2. A new Supabase project gives anon (= not logged in) and authenticated
--    all rights on every new table and function in public. Switch that off
--    first, otherwise our tables get those rights on top of the ones in the
--    dump. The dump itself puts back the defaults we use.
alter default privileges for role postgres in schema public revoke all on tables from anon, authenticated, service_role;
alter default privileges for role postgres in schema public revoke all on sequences from anon, authenticated, service_role;
alter default privileges for role postgres in schema public revoke all on functions from anon, authenticated, service_role;
