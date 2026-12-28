-- Lab module, step 1: parameters and spec bible rules (Jaap / Quality, 28-12-2026).
-- Replaces the spec bible workbook (V_Spec_bible_Bier.xlsx) as the source of
-- the allowed deviation per stage. Design: "Quality sheets in JERP: analysis".
--
-- Who sets what:
--   * The TARGET of a beer stays in its recipe (recipe_specs) and is changed
--     only there. lab_parameters.recipe_target names the recipe_specs column
--     a parameter takes its target from.
--   * The ALLOWED DEVIATION (TL-, CL-, CL+, TL+), the bands and the frequency
--     come from the spec bible: lab_spec_rules, edited by roles with edit
--     rights on "settings_qa" (Settings - Quality Assurance).
--   * CL is a warning only; pass or fail is judged on TL.
-- Every change to a rule is logged in lab_spec_rules_history (append-only).
-- Results (a later step) keep a copy of the limits they were judged against,
-- so a rule change never rewrites history.

-- 1. Parameters: what Lab measures.
create table public.lab_parameters (
  id bigint generated always as identity primary key,
  code text not null unique check (code ~ '^[a-z0-9_]+$'),
  name text not null check (btrim(name) <> ''),
  unit text,
  category text not null check (category in ('physical', 'micro', 'sensory')),
  value_type text not null default 'number'
    check (value_type in ('number', 'presence', 'pass_fail', 'text')),
  decimals smallint check (decimals between 0 and 4),
  -- Micro: the agar, and what is counted on it (NBB-A and WLN carry both
  -- bacteria and yeast). WLD is only in the history before 2026.
  agar text check (agar in ('nbb_a', 'nbb_b', 'wln', 'rr', 'macconkey', 'wld')),
  organism text check (organism in ('bacteria', 'yeast')),
  -- The recipe_specs column that holds the beer's target. 'co2_by_package'
  -- takes co2_bottle, co2_can or co2_keg from the sample's package.
  recipe_target text check (recipe_target in (
    'original_extract', 'final_extract', 'alcohol', 'bitterness', 'color', 'ph',
    'adf_pct', 'turbidity_lab', 'headspace_o2', 'dissolved_o2', 'co2_by_package')),
  -- Instrument or method the value is measured with: the tabs of Result
  -- entry (e.g. 'Anton Paar', 'Haze', 'Plate count'). A new method brings
  -- its own tab.
  instrument text not null check (btrim(instrument) <> ''),
  sort_order integer not null default 0,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id),
  check (category = 'micro' or (agar is null and organism is null))
);
comment on table public.lab_parameters is
  'Lab parameters (alcohol, RE, pH, WLN, ...). The target comes from recipe_specs (recipe_target) or from the spec rule.';
comment on column public.lab_parameters.recipe_target is
  'recipe_specs column with the beer''s target; null = the target is fixed in the spec rule.';

-- 2. Spec bible rules: allowed deviation per parameter and stage.
create table public.lab_spec_rules (
  id bigint generated always as identity primary key,
  parameter_id bigint not null references public.lab_parameters(id),
  stage text not null check (stage in ('fermentation', 'lagering', 'processing', 'hbt', 'end_product')),
  -- Optional band on the beer's recipe target of another parameter, e.g. the
  -- RE tolerance by alcohol class (alcohol 1.2 - 5.59). Bounds are inclusive;
  -- null = open.
  band_parameter_id bigint references public.lab_parameters(id),
  band_from numeric,
  band_to numeric,
  -- Oxygen group from the bible: 1 = dry-hopped, IPA and non-alcoholic beers, 2 = other styles.
  beer_group smallint check (beer_group in (1, 2)),
  package_type text check (package_type in ('bottle', 'can', 'keg')),
  -- 'deviation': the limits are distances from the target (recipe or fixed).
  -- 'absolute': the limits are values (e.g. WLN TL+ 25 cfu/100 ml, TPO TL+ 150 ppb).
  limit_mode text not null check (limit_mode in ('deviation', 'absolute')),
  target_value numeric,
  -- Added to the target, e.g. CO2 at processing = recipe target + 0.2.
  target_offset numeric not null default 0,
  tl_low numeric,
  cl_low numeric,
  cl_high numeric,
  tl_high numeric,
  frequency text,
  comment text,
  bible_version text not null check (btrim(bible_version) <> ''),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id),
  check (band_parameter_id is not null or (band_from is null and band_to is null)),
  check (band_from is null or band_to is null or band_from <= band_to),
  check (limit_mode = 'absolute'
         or (coalesce(tl_low, 0) >= 0 and coalesce(cl_low, 0) >= 0
             and coalesce(cl_high, 0) >= 0 and coalesce(tl_high, 0) >= 0)),
  check (coalesce(tl_low, cl_low, cl_high, tl_high) is not null)
);
create index lab_spec_rules_parameter_idx on public.lab_spec_rules (parameter_id, stage);
comment on table public.lab_spec_rules is
  'Spec bible: allowed deviation (TL-, CL-, CL+, TL+) per parameter and stage, optionally per band, beer group or package.';

-- 3. History (append-only: written by the trigger only).
create table public.lab_spec_rules_history (
  id bigint generated always as identity primary key,
  rule_id bigint not null,
  changed_at timestamptz not null default now(),
  changed_by uuid references public.users(id),
  action text not null check (action in ('insert', 'update', 'delete')),
  old_values jsonb,
  new_values jsonb
);
create index lab_spec_rules_history_rule_idx on public.lab_spec_rules_history (rule_id);

create or replace function public.lab_stamp()
returns trigger language plpgsql set search_path = public, pg_temp as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end;
$$;

create or replace function public.lab_spec_rules_log()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.lab_spec_rules_history (rule_id, changed_by, action, old_values, new_values)
  values (coalesce(new.id, old.id), auth.uid(), lower(tg_op),
          case when tg_op <> 'INSERT' then to_jsonb(old) - 'updated_at' - 'updated_by' end,
          case when tg_op <> 'DELETE' then to_jsonb(new) - 'updated_at' - 'updated_by' end);
  return null;
end;
$$;

revoke execute on function public.lab_stamp() from public, anon;
revoke execute on function public.lab_spec_rules_log() from public, anon;
grant execute on function public.lab_stamp() to authenticated;
grant execute on function public.lab_spec_rules_log() to authenticated;

create trigger trg_lab_parameters_stamp before insert or update on public.lab_parameters
  for each row execute function public.lab_stamp();
create trigger trg_lab_spec_rules_stamp before insert or update on public.lab_spec_rules
  for each row execute function public.lab_stamp();
create trigger trg_lab_spec_rules_log after insert or update or delete on public.lab_spec_rules
  for each row execute function public.lab_spec_rules_log();

-- 4. Limits for one parameter, stage, recipe and package, as absolute values.
--    The most specific active rule wins (package, then beer group, then band).
--    Returns no row when no rule applies or a deviation rule has no target.
create or replace function public.lab_spec_limits(
  p_parameter_id bigint, p_stage text, p_recipe_id bigint,
  p_package_type text default null, p_beer_group smallint default null)
returns table (rule_id bigint, target numeric, tl_low numeric, cl_low numeric, cl_high numeric, tl_high numeric)
language sql stable set search_path = public, pg_temp as $$
  with p as (
    select * from public.lab_parameters where id = p_parameter_id
  ), spec as (
    select * from public.recipe_specs where recipe_id = p_recipe_id
  ), recipe_target as (
    -- Target of any parameter from the recipe (also used for the bands).
    select lp.id as parameter_id,
           case lp.recipe_target
             when 'original_extract' then s.original_extract
             when 'final_extract'    then s.final_extract
             when 'alcohol'          then s.alcohol
             when 'bitterness'       then s.bitterness
             when 'color'            then s.color
             when 'ph'               then s.ph
             when 'adf_pct'          then s.adf_pct
             when 'turbidity_lab'    then s.turbidity_lab
             when 'headspace_o2'     then s.headspace_o2
             when 'dissolved_o2'     then s.dissolved_o2
             when 'co2_by_package'   then case p_package_type when 'bottle' then s.co2_bottle
                                                              when 'can'    then s.co2_can
                                                              when 'keg'    then s.co2_keg end
           end as value
    from public.lab_parameters lp left join spec s on true
  ), rule as (
    select r.*
    from public.lab_spec_rules r
    left join recipe_target bt on bt.parameter_id = r.band_parameter_id
    where r.parameter_id = p_parameter_id and r.stage = p_stage and r.is_active
      and (r.package_type is null or r.package_type = p_package_type)
      and (r.beer_group is null or r.beer_group = p_beer_group)
      and (r.band_parameter_id is null
           or (bt.value is not null
               and (r.band_from is null or bt.value >= r.band_from)
               and (r.band_to is null or bt.value <= r.band_to)))
    order by (r.package_type is not null) desc, (r.beer_group is not null) desc,
             (r.band_parameter_id is not null) desc, r.id
    limit 1
  )
  select r.id,
         t.target,
         case when r.limit_mode = 'deviation' then t.target - r.tl_low  else r.tl_low  end,
         case when r.limit_mode = 'deviation' then t.target - r.cl_low  else r.cl_low  end,
         case when r.limit_mode = 'deviation' then t.target + r.cl_high else r.cl_high end,
         case when r.limit_mode = 'deviation' then t.target + r.tl_high else r.tl_high end
  from rule r
  cross join lateral (
    select coalesce(r.target_value, (select value from recipe_target where parameter_id = p_parameter_id))
           + r.target_offset as target
  ) t
  where r.limit_mode = 'absolute' or t.target is not null;
$$;
revoke execute on function public.lab_spec_limits(bigint, text, bigint, text, smallint) from public, anon;
grant execute on function public.lab_spec_limits(bigint, text, bigint, text, smallint) to authenticated, claude_reader;

-- 5. RLS: everyone logged in reads (result entry, batch report, charts);
--    only settings_qa editors change parameters and rules. DELETE follows EDIT.
alter table public.lab_parameters enable row level security;
alter table public.lab_spec_rules enable row level security;
alter table public.lab_spec_rules_history enable row level security;

create policy lab_parameters_select on public.lab_parameters for select to authenticated using (true);
create policy lab_parameters_insert on public.lab_parameters for insert to authenticated
  with check ((select public.can_edit('settings_qa')));
create policy lab_parameters_update on public.lab_parameters for update to authenticated
  using ((select public.can_edit('settings_qa'))) with check ((select public.can_edit('settings_qa')));
create policy lab_parameters_delete on public.lab_parameters for delete to authenticated
  using ((select public.can_edit('settings_qa')));

create policy lab_spec_rules_select on public.lab_spec_rules for select to authenticated using (true);
create policy lab_spec_rules_insert on public.lab_spec_rules for insert to authenticated
  with check ((select public.can_edit('settings_qa')));
create policy lab_spec_rules_update on public.lab_spec_rules for update to authenticated
  using ((select public.can_edit('settings_qa'))) with check ((select public.can_edit('settings_qa')));
create policy lab_spec_rules_delete on public.lab_spec_rules for delete to authenticated
  using ((select public.can_edit('settings_qa')));

create policy lab_spec_rules_history_select on public.lab_spec_rules_history for select to authenticated using (true);

revoke all on public.lab_parameters, public.lab_spec_rules, public.lab_spec_rules_history from anon;
revoke truncate on public.lab_parameters, public.lab_spec_rules from authenticated;
revoke insert, update, delete, truncate on public.lab_spec_rules_history from authenticated;

-- 6. The parameters from the spec bible and the control charts.
insert into public.lab_parameters (code, name, unit, category, value_type, decimals, agar, organism, recipe_target, instrument, sort_order, is_active) values
  ('alcohol',            'Alcohol',                           '% v/v',      'physical', 'number',    2, null, null, 'alcohol', 'Anton Paar',          10, true),
  ('original_extract',   'Original extract',                  '°P',         'physical', 'number',    2, null, null, 'original_extract', 'Anton Paar', 20, true),
  ('final_extract',      'Residual extract',                  '°P',         'physical', 'number',    2, null, null, 'final_extract', 'Anton Paar',    30, true),
  ('adf',                'ADF',                               '%',          'physical', 'number',    1, null, null, 'adf_pct', 'Anton Paar',          40, true),
  ('ph',                 'pH',                                null,         'physical', 'number',    2, null, null, 'ph', 'Anton Paar',               50, true),
  ('turbidity_lab',      'Haze (lab)',                        'EBC',        'physical', 'number',    1, null, null, 'turbidity_lab', 'Haze',    60, true),
  ('color',              'Colour',                            'EBC',        'physical', 'number',    1, null, null, 'color', 'Colour & bitterness',            70, true),
  ('bitterness',         'Bitterness',                        'EBU',        'physical', 'number',    1, null, null, 'bitterness', 'Colour & bitterness',       80, true),
  ('foam',               'Foam',                              's',          'physical', 'number',    0, null, null, null, 'Foam',               90, true),
  ('co2',                'CO2 at 20 °C',                      'g/L',        'physical', 'number',    2, null, null, 'co2_by_package', 'CO₂ / O₂',  100, true),
  ('headspace_o2',       'HSO',                               'ppb',        'physical', 'number',    0, null, null, 'headspace_o2', 'CO₂ / O₂',    110, true),
  ('dissolved_o2',       'DO',                                'ppb',        'physical', 'number',    0, null, null, 'dissolved_o2', 'CO₂ / O₂',    120, true),
  ('tpo',                'TPO',                               'ppb',        'physical', 'number',    0, null, null, null, 'CO₂ / O₂',              130, true),
  ('pasteurization',     'Pasteurisation',                    'PU',         'physical', 'number',    1, null, null, null, 'Other',              140, true),
  ('sulphite',           'Sulphite (SO3)',                    'mg/L',       'physical', 'number',    1, null, null, null, 'Other',              150, true),
  ('nagardo',            'Nagardo',                           'ppm',        'physical', 'number',    1, null, null, null, 'Other',              160, true),
  ('gluten',             'Gluten',                            'ppm',        'physical', 'number',    0, null, null, null, 'Other',              170, true),
  ('taste',              'Taste',                             null,         'sensory',  'pass_fail', null, null, null, null, 'Tasting',           200, true),
  ('nbb_a_bacteria',     'NBB-A · anaerobic bacteria',        'cfu/100 ml', 'micro',    'number',    0, 'nbb_a', 'bacteria', null, 'Plate count',     300, true),
  ('nbb_a_yeast',        'NBB-A · yeast',                     'cfu/100 ml', 'micro',    'number',    0, 'nbb_a', 'yeast',    null, 'Plate count',     305, true),
  ('wln_bacteria',       'WLN · aerobic bacteria',            'cfu/100 ml', 'micro',    'number',    0, 'wln',   'bacteria', null, 'Plate count',     310, true),
  ('wln_yeast',          'WLN · yeast',                       'cfu/100 ml', 'micro',    'number',    0, 'wln',   'yeast',    null, 'Plate count',     315, true),
  ('rr_bacteria',        'RR · lactic acid bacteria',         'cfu/100 ml', 'micro',    'number',    0, 'rr',    'bacteria', null, 'Plate count',     320, true),
  ('macconkey_bacteria', 'MacConkey · Gram-negative bacteria','cfu/100 ml', 'micro',    'number',    0, 'macconkey', 'bacteria', null, 'Plate count', 330, true),
  ('nbb_b',              'NBB-B · beer spoilers',             null,         'micro',    'presence',  null, 'nbb_b', 'bacteria', null, 'Plate count',  340, true),
  ('wld_bacteria',       'WLD · bacteria (history only)',     'cfu/100 ml', 'micro',    'number',    0, 'wld',   'bacteria', null, 'Plate count',     390, false);
