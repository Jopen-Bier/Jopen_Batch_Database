-- Lab: the spec bible as readable as the Excel version (Jaap, 30-12).
--
-- 1. "Recorded in" per rule: the Link column of the Excel sheets (where a
--    value is kept: Control charts, Batch report, ...).
-- 2. A band ends BEFORE its upper value: "haze < 30" instead of "≤ 29.99".
--    Every band_to was exactly 0.01 below the next band's start (checked
--    below), so each band_to moves up by 0.01 and lab_spec_limits() compares
--    with < instead of <=. Which rule applies to a recipe does not change.
-- 3. The alcohol-free rules apply: alcohol-free = alcohol target in the
--    recipe below 1.2 % (the band the Excel uses for residual extract,
--    "alcohol: 0,0% - 1,19%"). A banded rule wins over the "all other beers"
--    rule without a band, so nothing else changes. The three pasteurisation
--    rules that need a pasteurisation category on the recipe follow later.
-- 4. lab_spec_versions: the document history of each sheet (version, what
--    changed, date, initials), as at the bottom of each Excel sheet.
-- The changes to lab_spec_rules are logged in lab_spec_rules_history by its
-- trigger. Results already judged keep the limits they were judged against.

begin;

-- 1. Recorded in ------------------------------------------------------------
alter table public.lab_spec_rules add column recorded_in text;
comment on column public.lab_spec_rules.recorded_in is
  'Where the value is recorded (the Link column of the Excel spec bible), e.g. Control charts, Batch report.';

-- 2. Bands end before band_to -----------------------------------------------
do $$
declare v_gap int;
begin
  select count(*) into v_gap
  from public.lab_spec_rules r
  where r.band_to is not null
    and not exists (
      select 1 from public.lab_spec_rules n
      where n.parameter_id = r.parameter_id and n.stage = r.stage
        and n.band_parameter_id = r.band_parameter_id
        and n.band_from = r.band_to + 0.01);
  if v_gap > 0 then
    raise exception 'A band_to is not 0.01 below the next band: % rule(s), nothing changed', v_gap;
  end if;
end $$;

update public.lab_spec_rules set band_to = band_to + 0.01 where band_to is not null;

comment on column public.lab_spec_rules.band_to is
  'The band ends before this target value (target < band_to); band_from is included.';

create or replace function public.lab_spec_limits(p_parameter_id bigint, p_stage text, p_recipe_id bigint, p_package_type text default null::text, p_beer_group smallint default null::smallint)
 returns table(rule_id bigint, target numeric, tl_low numeric, cl_low numeric, cl_high numeric, tl_high numeric)
 language sql
 stable
 set search_path to 'public', 'pg_temp'
as $function$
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
               and (r.band_to is null or bt.value < r.band_to)))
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
$function$;

revoke execute on function public.lab_spec_limits(bigint, text, bigint, text, smallint) from public, anon;
grant execute on function public.lab_spec_limits(bigint, text, bigint, text, smallint) to authenticated, claude_reader;

-- 2b. Comments no longer repeat the band: the "When" column shows it (and the
-- old texts such as "haze 0 - 9.99" now disagree with "< 10"). Only a comment
-- that still has its original text is changed.
update public.lab_spec_rules r
set comment = x.new_comment
from (values
  (1, 'alcohol 0.0 - 1.19 %', null), (2, 'alcohol 1.2 - 5.59 %', null), (3, 'alcohol ≥ 5.6 %', null),
  (4, 'alcohol 0.0 - 1.19 %', null), (5, 'alcohol 1.2 - 5.59 %', null), (6, 'alcohol ≥ 5.6 %', null),
  (7, 'alcohol 0.0 - 1.19 %', null), (8, 'alcohol 1.2 - 5.59 %', null), (9, 'alcohol ≥ 5.6 %', null),
  (11, 'alcohol 0.1 - 1.19 %', null), (12, 'alcohol 1.2 - 5.59 %', null), (13, 'alcohol ≥ 5.6 %', null),
  (15, 'alcohol 0.05 - 1.19 %', null), (16, 'alcohol 1.2 - 5.59 %', null), (17, 'alcohol ≥ 5.6 %', null),
  (19, 'alcohol 0.05 - 1.19 %', null), (20, 'alcohol 1.2 - 5.59 %', null), (21, 'alcohol ≥ 5.6 %', null),
  (22, 'Clear beers < 30 EBC haze', 'Clear beers'), (23, 'Hazy beers > 30 EBC haze', 'Hazy beers'),
  (24, 'At 20 °C, haze 0 - 9.99', 'At 20 °C'), (25, 'At 20 °C, haze 10 - 69.99', 'At 20 °C'),
  (26, 'At 20 °C, haze 70 - 119.99', 'At 20 °C'), (27, 'At 20 °C, haze ≥ 120', 'At 20 °C'),
  (28, '0 - 59.99 EBC', null), (29, '60 - 99.99 EBC', null), (30, '≥ 100 EBC', null),
  (31, '< 35 EBU. Measured for contract beers only', 'Measured for contract beers only'),
  (32, '≥ 35 EBU. Measured for contract beers only', 'Measured for contract beers only')
) as x(id, old_comment, new_comment)
where r.id = x.id and r.comment = x.old_comment;

-- 3. Alcohol-free rules apply -------------------------------------------------
-- pH target 4.1 (cellar, HBT, end product) and brewer's yeast 0 (HBT, end product).
do $$
declare v_n int;
begin
  update public.lab_spec_rules r
  set band_parameter_id = (select id from public.lab_parameters where code = 'alcohol'),
      band_from = null, band_to = 1.2, is_active = true,
      comment = case when p.code = 'ph' then 'Alcohol-free beers' else 'Brewer''s yeast 0 for alcohol-free beers' end
  from public.lab_parameters p
  where p.id = r.parameter_id
    and not r.is_active
    and r.band_parameter_id is null
    and r.comment like '%waiting for the definition of alcohol-free%'
    and p.code in ('ph', 'nbb_a_yeast', 'wln_yeast');
  get diagnostics v_n = row_count;
  if v_n <> 7 then
    raise exception 'Expected 7 alcohol-free pH / yeast rules, found %: nothing changed', v_n;
  end if;
end $$;

-- 4. Recorded in, from the Excel Link column --------------------------------
update public.lab_spec_rules r
set recorded_in = x.recorded_in
from public.lab_parameters p,
     (values
       ('cellar', 'original_extract', 'Control charts'), ('cellar', 'final_extract', 'Control charts'),
       ('cellar', 'alcohol', 'Control charts'), ('cellar', 'ph', 'Control charts'),
       ('cellar', 'dissolved_o2', 'Batch report'), ('cellar', 'wln_bacteria', 'Control charts'),
       ('processing', 'pasteurization', 'Batch report, Brewmaxx, Jopen Database'),
       ('processing', 'dissolved_o2', 'Batch report'), ('processing', 'co2', 'Batch report, Jopen Database'),
       ('processing', 'taste', 'Batch report'),
       ('hbt', 'original_extract', 'Control charts'), ('hbt', 'final_extract', 'Control charts'),
       ('hbt', 'alcohol', 'Control charts'), ('hbt', 'bitterness', 'Control charts'),
       ('hbt', 'color', 'Control charts'), ('hbt', 'ph', 'Control charts'),
       ('hbt', 'turbidity_lab', 'Control charts'), ('hbt', 'co2', 'Batch report'),
       ('hbt', 'dissolved_o2', 'Batch report'), ('hbt', 'wln_bacteria', 'Control charts'),
       ('hbt', 'taste', 'Batch report, Control charts'),
       ('end_product', 'original_extract', 'Control charts'), ('end_product', 'final_extract', 'Control charts'),
       ('end_product', 'alcohol', 'Control charts'), ('end_product', 'ph', 'Control charts'),
       ('end_product', 'foam', 'Control charts'), ('end_product', 'co2', 'Control charts, Batch report'),
       ('end_product', 'tpo', 'Control charts, Batch report'), ('end_product', 'headspace_o2', 'Control charts, Batch report'),
       ('end_product', 'dissolved_o2', 'Control charts, Batch report'), ('end_product', 'wln_bacteria', 'Control charts'),
       ('end_product', 'taste', 'Draught Lab, Product sheet')
     ) as x(stage, code, recorded_in)
where p.id = r.parameter_id and p.code = x.code and r.stage = x.stage;

-- 5. Document history per sheet ---------------------------------------------
create table public.lab_spec_versions (
  id bigint generated always as identity primary key,
  stage text not null check (stage in ('cellar', 'processing', 'hbt', 'end_product')),
  version text not null check (btrim(version) <> ''),
  issued_on date not null,
  change text not null check (btrim(change) <> ''),
  initials text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id),
  unique (stage, version)
);
comment on table public.lab_spec_versions is
  'Document history of the spec bible per stage (sheet): version, what changed, date and initials, as at the bottom of each Excel sheet.';

alter table public.lab_spec_versions enable row level security;
create policy lab_spec_versions_select on public.lab_spec_versions for select to authenticated using (true);
create policy lab_spec_versions_insert on public.lab_spec_versions for insert to authenticated
  with check ((select public.can_edit('settings_qa')));
create policy lab_spec_versions_update on public.lab_spec_versions for update to authenticated
  using ((select public.can_edit('settings_qa'))) with check ((select public.can_edit('settings_qa')));
create policy lab_spec_versions_delete on public.lab_spec_versions for delete to authenticated
  using ((select public.can_edit('settings_qa')));
revoke all on public.lab_spec_versions from anon;
grant select, insert, update, delete on public.lab_spec_versions to authenticated;
-- Initials are people data: not for the company-Claude connector.
revoke all on public.lab_spec_versions from claude_reader;

create trigger trg_lab_spec_versions_stamp before insert or update on public.lab_spec_versions
  for each row execute function public.lab_stamp();

insert into public.lab_spec_versions (stage, version, issued_on, change, initials) values
  ('cellar', 'v1', '2026-05-05', 'Eerste editie', 'LT'),
  ('cellar', 'v2', '2026-06-26', 'NBB-B was added', 'LT'),
  ('cellar', 'v3', '2026-07-23', 'Sensorische omschrijving en fysische-chemische parameters geupdated', 'LT/DS/MvdK'),
  ('processing', 'v1', '2026-05-01', 'Eerste editie', 'LT'),
  ('processing', 'v2', '2026-10-09', 'PU specs update', 'LT'),
  ('hbt', 'v1', '2026-05-01', 'Eerste editie', 'LT'),
  ('hbt', 'v2', '2026-07-30', 'All reviewed except RE and alcohol TL for 0,0%', 'LT/MvdK/DS'),
  ('hbt', 'v3', '2026-10-09', 'Alcohol and RE spec for 0,0% beers was reviewed', 'LT'),
  ('end_product', 'v1', '2026-05-01', 'Eerste editie', 'LT'),
  ('end_product', 'v2', '2026-07-30', 'All reviewed except RE and alcohol TL for 0,0%', 'LT/MvdK/DS'),
  ('end_product', 'v3', '2026-10-09', 'Alcohol and RE spec for 0,0% beers was reviewed', 'LT');

commit;
