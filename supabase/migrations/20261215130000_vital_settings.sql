-- VITAL calculation settings (Jaap / Michelle, 15-12-2026; replaces the values
-- typed into QR1146 "VITAL berekening grondstoffen met mogelijke kruisbesmetting").
--   Action limit (mg/kg beer) = reference dose (mg protein) / consumption size (kg).
--   Sulphites are not VITAL: a fixed legal limit (EU 1169/2011: 10 mg/kg or mg/l as SO2).
-- Edited in Settings > Quality Assurance > VITAL calculation, by roles with
-- edit rights on the new permission module "settings_qa" (role matrix).
-- Every change is logged in vital_settings_history (append-only).

-- 1. Permission module (role matrix); admin always has it, other roles start without.
insert into public.permission_modules (module_key, name, sort_order)
values ('settings_qa', 'Settings - Quality Assurance', 16)
on conflict (module_key) do nothing;

insert into public.role_permissions (role_id, module_key, can_view, can_edit, can_delete)
select r.id, 'settings_qa', false, false, false from public.roles r
where not exists (select 1 from public.role_permissions rp where rp.role_id = r.id and rp.module_key = 'settings_qa');

-- 2. One consumption size for all allergens (one row, id = 1).
create table public.vital_settings (
  id smallint primary key default 1 check (id = 1),
  consumption_size_kg numeric not null default 0.33 check (consumption_size_kg > 0),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id)
);
comment on table public.vital_settings is 'VITAL: consumption size (kg beer per eating occasion), one value for all allergens.';

-- 3. Reference dose per EU allergen (mg total protein, ED05), or a fixed limit (sulphites).
create table public.vital_reference_doses (
  allergen text primary key check (allergen in ('gluten','crustaceans','eggs','fish','peanuts','soybeans','milk',
                                                'nuts','celery','mustard','sesame','sulphites','lupin','molluscs')),
  reference_dose_mg numeric check (reference_dose_mg > 0),
  fixed_limit_mg_per_kg numeric check (fixed_limit_mg_per_kg > 0),
  source text,
  note text,
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id),
  check (reference_dose_mg is null or fixed_limit_mg_per_kg is null)
);
comment on table public.vital_reference_doses is
  'VITAL reference dose per allergen (mg total protein, ED05) or a fixed limit in mg/kg (sulphites). null = not set yet.';

-- 4. History (append-only: written by the trigger only).
create table public.vital_settings_history (
  id bigint generated always as identity primary key,
  changed_at timestamptz not null default now(),
  changed_by uuid references public.users(id),
  table_name text not null,
  allergen text,
  old_values jsonb,
  new_values jsonb
);

create or replace function public.vital_settings_stamp()
returns trigger language plpgsql set search_path = public, pg_temp as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end;
$$;

create or replace function public.vital_settings_log()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.vital_settings_history (changed_by, table_name, allergen, old_values, new_values)
  values (auth.uid(), tg_table_name,
          to_jsonb(new) ->> 'allergen',  -- null for vital_settings
          case when tg_op = 'UPDATE' then to_jsonb(old) - 'updated_at' - 'updated_by' end,
          to_jsonb(new) - 'updated_at' - 'updated_by');
  return new;
end;
$$;

revoke execute on function public.vital_settings_stamp() from public, anon;
revoke execute on function public.vital_settings_log() from public, anon;
grant execute on function public.vital_settings_stamp() to authenticated;
grant execute on function public.vital_settings_log() to authenticated;

create trigger trg_vital_settings_stamp before update on public.vital_settings
  for each row execute function public.vital_settings_stamp();
create trigger trg_vital_settings_log after update on public.vital_settings
  for each row execute function public.vital_settings_log();
create trigger trg_vital_reference_doses_stamp before update on public.vital_reference_doses
  for each row execute function public.vital_settings_stamp();
create trigger trg_vital_reference_doses_log after update on public.vital_reference_doses
  for each row execute function public.vital_settings_log();

-- 5. RLS: everyone logged in reads (recipes and QA lists need the values);
--    only settings_qa editors change them. The 14 rows are fixed: no insert or
--    delete for app roles (a value is cleared by setting it to null).
alter table public.vital_settings enable row level security;
alter table public.vital_reference_doses enable row level security;
alter table public.vital_settings_history enable row level security;

create policy vital_settings_select on public.vital_settings for select to authenticated using (true);
create policy vital_settings_update on public.vital_settings for update to authenticated
  using ((select public.can_edit('settings_qa'))) with check ((select public.can_edit('settings_qa')));
create policy vital_reference_doses_select on public.vital_reference_doses for select to authenticated using (true);
create policy vital_reference_doses_update on public.vital_reference_doses for update to authenticated
  using ((select public.can_edit('settings_qa'))) with check ((select public.can_edit('settings_qa')));
create policy vital_settings_history_select on public.vital_settings_history for select to authenticated using (true);

revoke all on public.vital_settings, public.vital_reference_doses, public.vital_settings_history from anon;
revoke insert, delete, truncate on public.vital_settings, public.vital_reference_doses from authenticated;
revoke insert, update, delete, truncate on public.vital_settings_history from authenticated;

-- 6. Starting values. Consumption 0.33 kg and soy 10 mg from QR1146. Peanut, egg,
--    milk, sesame 2 mg; tree nuts 1 mg (walnut, pecan, cashew, pistachio, almond;
--    hazelnut is 3 mg); wheat and fish 5 mg: FAO/WHO 2022 ED05 reference doses,
--    adopted by VITAL 4.0. The rest is left empty for QA to fill from the VITAL 4.0 table.
insert into public.vital_settings (id, consumption_size_kg) values (1, 0.33);

insert into public.vital_reference_doses (allergen, reference_dose_mg, fixed_limit_mg_per_kg, source, note) values
  ('gluten', 5, null, 'FAO/WHO 2022 ED05 (VITAL 4.0)', 'Wheat'),
  ('crustaceans', null, null, null, 'To fill from the VITAL 4.0 table'),
  ('eggs', 2, null, 'FAO/WHO 2022 ED05 (VITAL 4.0)', null),
  ('fish', 5, null, 'FAO/WHO 2022 ED05 (VITAL 4.0)', null),
  ('peanuts', 2, null, 'FAO/WHO 2022 ED05 (VITAL 4.0)', null),
  ('soybeans', 10, null, 'QR1146 (ED05)', 'To check against the VITAL 4.0 table'),
  ('milk', 2, null, 'FAO/WHO 2022 ED05 (VITAL 4.0)', null),
  ('nuts', 1, null, 'FAO/WHO 2022 ED05 (VITAL 4.0)', 'Lowest tree nut: walnut, pecan, cashew, pistachio, almond 1 mg; hazelnut 3 mg'),
  ('celery', null, null, null, 'To fill from the VITAL 4.0 table'),
  ('mustard', null, null, null, 'To fill from the VITAL 4.0 table'),
  ('sesame', 2, null, 'FAO/WHO 2022 ED05 (VITAL 4.0)', null),
  ('sulphites', null, 10, 'EU 1169/2011', 'Legal limit: label above 10 mg/kg or 10 mg/l as SO2; not a VITAL reference dose'),
  ('lupin', null, null, null, 'To fill from the VITAL 4.0 table'),
  ('molluscs', null, null, null, 'To fill from the VITAL 4.0 table');
