-- What a new Supabase project needs besides our own schemas. Run against
-- production every night (psql -tA); the OUTPUT is a SQL file,
-- dumps/jopen_project_<date>.sql in the backup repo:
--   1. the Storage buckets with their limits
--   2. the policies on storage.objects (who may open or upload a file)
--   3. the list of migrations that already ran, so the GitHub integration does
--      not run them all again on the new project
-- The storage and supabase_migrations schemas themselves belong to Supabase
-- and are not in the dump. No secrets in here.
set search_path = '';   -- so function names in the policies come out with their schema

select 'create schema if not exists supabase_migrations;
create table if not exists supabase_migrations.schema_migrations (version text not null primary key);
alter table supabase_migrations.schema_migrations add column if not exists statements text[];
alter table supabase_migrations.schema_migrations add column if not exists name text;';

select format('insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values (%L, %L, %L, %L, %L) on conflict (id) do update set public = excluded.public, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;',
              id, name, public, file_size_limit, allowed_mime_types)
from storage.buckets order by id;

select format('drop policy if exists %1$I on storage.objects;
create policy %1$I on storage.objects as %2$s for %3$s to %4$s%5$s%6$s;',
              policyname, permissive, cmd,
              (select string_agg(case r when 'public' then 'public' else quote_ident(r) end, ', ') from unnest(roles) r),
              ' using (' || qual || ')', ' with check (' || with_check || ')')
from pg_catalog.pg_policies
where schemaname = 'storage' and tablename = 'objects' order by policyname;

select format('insert into supabase_migrations.schema_migrations (version, name) values (%L, %L) on conflict (version) do nothing;', version, name)
from supabase_migrations.schema_migrations order by version;
