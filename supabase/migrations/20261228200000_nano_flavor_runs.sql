-- Nano Flavor de-alcoholisation calculator (Jaap, 28-12-2026), after the
-- Excel "Nano calculations" sheet.
--
-- Which batches: those with a plan step whose tag has the function
-- nano_flavor (the "Nano started" tag, added by Jaap to the recipes that are
-- de-alcoholised). The Fermentation log then shows a Nano Flavor button;
-- adding that tag opens the calculator.
--
-- One run per batch (batch_nano_runs) with the pre-concentration inputs and
-- the dialysis settings, and its Anton Paar readings (batch_nano_readings):
-- OGW (deaerated water) added at the reading and the alcohol %. The
-- calculations themselves are in fermentation-log.js (nanoVolumeRemoved,
-- nanoDialysis). Target rest extract and target alcohol default to the
-- recipe specification (final extract, alcohol) and are stored as used.
-- RLS as batch_ingredient_dosings; audit via log_batch_change().

alter table public.cellar_action_tags drop constraint if exists cellar_action_tags_special_function_check;
alter table public.cellar_action_tags add constraint cellar_action_tags_special_function_check
  check (special_function in ('addition', 'transfer', 'transport', 'processing_glt', 'to_barrels', 'cooling', 'nano_flavor'));

update public.cellar_action_tags
set special_function = 'nano_flavor'
where code = 'nano_started' and special_function is null
  and not exists (select 1 from public.cellar_action_tags where special_function = 'nano_flavor');

create table if not exists public.batch_nano_runs (
  id bigint generated always as identity primary key,
  batch_id bigint not null unique references public.batches(id) on delete cascade,
  initial_extract numeric,          -- rest extract at the start, Anton Paar (°P)
  initial_volume_hl numeric check (initial_volume_hl > 0),
  target_extract numeric check (target_extract > 0),   -- target rest extract (°P), spec final extract
  target_alcohol numeric check (target_alcohol > 0),   -- target alcohol (%), spec alcohol
  ogw_added_hl numeric check (ogw_added_hl >= 0),      -- OGW added so far, from the Nano Flavor screen
  permeate_flow_hl_h numeric check (permeate_flow_hl_h > 0),
  created_at timestamptz not null default now(),
  created_by uuid references public.users(id),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id)
);

create table if not exists public.batch_nano_readings (
  id bigint generated always as identity primary key,
  batch_id bigint not null references public.batches(id) on delete cascade,
  measured_at timestamptz not null,
  ogw_added_hl numeric not null check (ogw_added_hl >= 0),
  alcohol_pct numeric not null check (alcohol_pct > 0),
  created_at timestamptz not null default now(),
  created_by uuid references public.users(id),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id)
);
create index if not exists idx_batch_nano_readings_batch on public.batch_nano_readings (batch_id, measured_at);

do $$
declare
  t text;
begin
  foreach t in array array['batch_nano_runs', 'batch_nano_readings'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using ((select can_view(''batches'')))', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check ((select can_edit(''batches'')))', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated using ((select can_edit(''batches''))) with check ((select can_edit(''batches'')))', t || '_update', t);
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for delete to authenticated using ((select can_edit(''batches'')))', t || '_delete', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('drop trigger if exists %I on public.%I', 'trg_' || t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.log_batch_change()', 'trg_' || t || '_audit', t);
    execute format('drop trigger if exists %I on public.%I', 'trg_' || t || '_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', 'trg_' || t || '_updated_at', t);
  end loop;
end;
$$;

comment on table public.batch_nano_runs is 'Nano Flavor de-alcoholisation run of a batch (one per batch): pre-concentration inputs and dialysis settings. Calculations in fermentation-log.js.';
comment on table public.batch_nano_readings is 'Anton Paar readings during Nano Flavor dialysis: OGW added (hl) and alcohol (%) at a moment.';
