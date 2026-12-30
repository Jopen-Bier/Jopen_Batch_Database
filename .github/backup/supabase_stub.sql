-- Minimale nabootsing van een leeg Supabase-project, ALLEEN voor de
-- restore-controle in GitHub Actions (een kale Postgres 17-container).
--
-- Een echt Supabase-project heeft dit allemaal al; daar is dit bestand niet
-- nodig (en ook niet bedoeld). Het zorgt ervoor dat de public-dump terug te
-- zetten is: RLS-policies verwijzen naar de rollen anon/authenticated en naar
-- auth.uid()/auth.jwt(), en foreign keys verwijzen naar auth.users.
--
-- De tabellen auth.users en auth.identities zelf komen NIET hier vandaan,
-- maar uit de auth-dump (jopen_auth_<datum>.dump), die vóór de public-dump
-- wordt teruggezet.

do $$
begin
  create role anon nologin;
exception when duplicate_object then null;
end $$;
do $$
begin
  create role authenticated nologin;
exception when duplicate_object then null;
end $$;
do $$
begin
  create role service_role nologin;
exception when duplicate_object then null;
end $$;
create schema if not exists auth;
create schema if not exists extensions;
create schema if not exists storage;

-- What Supabase gives by default on new objects in public. Here on purpose, so
-- the test shows that prepare_project.sql takes it away again.
alter default privileges for role postgres in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges for role postgres in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges for role postgres in schema public grant all on functions to anon, authenticated, service_role;

-- Storage as far as jopen_project_<date>.sql uses it
create table if not exists storage.buckets (
  id text primary key, name text not null, public boolean, file_size_limit bigint, allowed_mime_types text[]
);
create table if not exists storage.objects (
  id uuid primary key default gen_random_uuid(), bucket_id text references storage.buckets (id), name text
);
alter table storage.objects enable row level security;

create or replace function auth.uid() returns uuid language sql stable as
$f$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $f$;

create or replace function auth.role() returns text language sql stable as
$f$ select current_setting('request.jwt.claim.role', true) $f$;

create or replace function auth.email() returns text language sql stable as
$f$ select current_setting('request.jwt.claim.email', true) $f$;

create or replace function auth.jwt() returns jsonb language sql stable as
$f$ select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $f$;

-- Two-factor authenticators (security phase 5): mfa_satisfied() reads this.
-- Not in the backup on purpose (it holds the authenticator secrets); after a
-- real restore everyone sets up their authenticator again.
create table if not exists auth.mfa_factors (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  factor_type text,
  status text
);

-- Extensies die Supabase standaard aan heeft. De huidige dump heeft ze niet
-- nodig (gen_random_uuid() zit in Postgres zelf), maar mocht een functie of
-- default er later naar verwijzen, dan staan ze klaar. Ontbreekt een
-- extensie in de container, dan is dat geen reden om af te breken.
do $$
begin
  create extension if not exists pgcrypto schema extensions;
exception when others then
  raise notice 'Extensie pgcrypto niet beschikbaar: %', sqlerrm;
end $$;
do $$
begin
  create extension if not exists "uuid-ossp" schema extensions;
exception when others then
  raise notice 'Extensie uuid-ossp niet beschikbaar: %', sqlerrm;
end $$;
