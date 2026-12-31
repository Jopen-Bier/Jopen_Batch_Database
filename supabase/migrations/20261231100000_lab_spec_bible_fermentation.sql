-- Lab: the Fermentation sheet of the spec bible, and the organoleptic
-- specs of every sheet (Jaap, 31-12). Both were in the Excel spec bible but
-- not in the app.
--
-- 1. Stage "fermentation" for spec rules and the document history only. Lab
--    samples keep their four stages: these rules are shown in Settings ›
--    Spec bible, results are not judged against them (spec bible only).
-- 2. Parameter categories "process" and "yeast" (sections Process and
--    Yeast quality of the sheet) and seven new parameters (instrument group
--    "Brewers"), inactive: they are measured by the brewers, not in the lab.
-- 3. lab_spec_rules.condition_text: a condition in words that the app does
--    not apply itself ("Lag phase", "Lager yeast type", "20 hl brew").
--    lab_spec_rules.spec_text: a spec in words (the organoleptic
--    requirements). A rule needs a limit or a spec_text; lab_spec_limits()
--    skips rules without limits, so taste results stay "no spec".
-- 4. The Fermenting beer rules and document history (v1, v2), and a taste
--    rule with the Excel text on every sheet.

begin;

-- 1 + 3. stages, text columns -------------------------------------------------
alter table public.lab_spec_rules drop constraint lab_spec_rules_stage_check;
alter table public.lab_spec_rules add constraint lab_spec_rules_stage_check
  check (stage = any (array['fermentation', 'cellar', 'processing', 'hbt', 'end_product']));
alter table public.lab_spec_versions drop constraint lab_spec_versions_stage_check;
alter table public.lab_spec_versions add constraint lab_spec_versions_stage_check
  check (stage = any (array['fermentation', 'cellar', 'processing', 'hbt', 'end_product']));

alter table public.lab_spec_rules add column condition_text text check (btrim(condition_text) <> '');
alter table public.lab_spec_rules add column spec_text text check (btrim(spec_text) <> '');
comment on column public.lab_spec_rules.condition_text is
  'A condition in words that the app does not apply itself (e.g. "Lag phase", "Lager yeast type"); shown in the When column of the spec bible.';
comment on column public.lab_spec_rules.spec_text is
  'A spec in words (e.g. the organoleptic requirements). A rule with only a spec_text is shown in the spec bible but not used for judging.';
alter table public.lab_spec_rules drop constraint lab_spec_rules_check3;
alter table public.lab_spec_rules add constraint lab_spec_rules_check3
  check (coalesce(tl_low, cl_low, cl_high, tl_high) is not null or spec_text is not null);

-- 2. categories and parameters --------------------------------------------------
alter table public.lab_parameters drop constraint lab_parameters_category_check;
alter table public.lab_parameters add constraint lab_parameters_category_check
  check (category = any (array['process', 'physical', 'yeast', 'micro', 'sensory']));

insert into public.lab_parameters (code, name, unit, category, value_type, decimals, sort_order, is_active, instrument) values
  ('brew_volume_ex_brewhouse', 'Volume ex-brewhouse', 'hl/brew', 'process', 'number', 1, 1, false, 'Brewers'),
  ('fermentation_speed', 'Fermentation speed', 'days', 'process', 'number', 0, 2, false, 'Brewers'),
  ('fermentation_temperature', 'Fermentation temperature', '°C', 'physical', 'number', 1, 55, false, 'Brewers'),
  ('yeast_viability', 'Yeast viability', '%', 'yeast', 'number', 0, 250, false, 'Brewers'),
  ('yeast_ph', 'Yeast pH', null, 'yeast', 'number', 2, 251, false, 'Brewers'),
  ('yeast_temperature', 'Yeast temperature', '°C', 'yeast', 'number', 1, 252, false, 'Brewers'),
  ('yeast_count', 'Yeast count', '10⁶ cells/mL', 'yeast', 'number', 0, 253, false, 'Brewers');

-- lab_spec_limits(): unchanged except that it skips rules without limits.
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
      -- a rule with only a text spec (e.g. taste) is shown, not used for judging
      and coalesce(r.tl_low, r.cl_low, r.cl_high, r.tl_high) is not null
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

-- 4. rules ------------------------------------------------------------------------
do $$
declare n int;
begin
  insert into public.lab_spec_rules (parameter_id, stage, limit_mode, target_value, tl_low, cl_low, cl_high, tl_high,
                                     condition_text, comment, frequency, recorded_in, bible_version)
  select p.id, 'fermentation', v.mode, v.target, v.tl_low, v.cl_low, v.cl_high, v.tl_high,
         v.condition_text, v.comment, v.frequency, v.recorded_in, 'Fermenting beer v2 (23-07-2026)'
  from (values
  (1, 'brew_volume_ex_brewhouse', 'absolute', 20, 18.6, 19, 21, 21.4, '20 hl brew', 'Registered by the brewers', 'Every brew', 'Batch report, Indexx'),
  (2, 'brew_volume_ex_brewhouse', 'absolute', 30, 27.9, 28.5, 31.5, 32.1, '30 hl brew', 'Registered by the brewers', 'Every brew', 'Batch report, Indexx'),
  (3, 'brew_volume_ex_brewhouse', 'absolute', 40, 37.2, 38, 42, 42.8, '40 hl brew', 'Registered by the brewers', 'Every brew', 'Batch report, Indexx'),
  (4, 'brew_volume_ex_brewhouse', 'absolute', 60, 55.8, 57, 63, 64.2, '60 hl brew', 'Registered by the brewers', 'Every brew', 'Batch report, Indexx'),
  (5, 'fermentation_speed', 'absolute', 7, 5, null, null, 9, 'Every yeast type', null, 'Every batch', 'Batch report, Indexx'),
  (6, 'fermentation_speed', 'absolute', 6, 5, null, null, 7, 'Wit beers', null, 'Every batch', 'Batch report, Indexx'),
  (7, 'fermentation_speed', 'absolute', 14, 12, null, null, 16, 'Lager yeast type', null, 'Every batch', 'Batch report, Indexx'),
  (8, 'fermentation_speed', 'absolute', 14, 12, null, null, 16, '> 20 °P beers', null, 'Every batch', 'Batch report, Indexx'),
  (9, 'ph', 'absolute', null, 4.8, null, null, 5.3, 'Lag phase', null, 'Every GLT every day until fermentation is complete', 'Batch report'),
  (10, 'ph', 'absolute', null, 3.3, null, null, 4.4, 'Stationary phase', null, 'Every GLT every day until fermentation is complete', 'Batch report'),
  (11, 'fermentation_temperature', 'deviation', null, 2, null, null, 2, null, 'The fermentation temperature depends on the recipe and beer style (ales 18–24 °C, lagers 10–13 °C) and must stay within ±2 °C of the set point. Checked and registered by the brewers.', 'Every GLT every day until fermentation is complete', 'Batch report, Brewmaxx, Indexx'),
  (12, 'yeast_viability', 'absolute', null, 95, null, null, null, null, 'Measured by the brewers', 'Measured in the GLT', 'Batch report, Yeast Harvest file'),
  (13, 'yeast_ph', 'absolute', 4.5, 4.1, 4.3, 4.65, 4.8, null, 'Measured by the brewers', 'Measured in the GLT', 'Batch report, Yeast Harvest file'),
  (14, 'yeast_temperature', 'absolute', 4, 2, null, null, 4, null, 'Measured by the brewers', 'Measured in the GLT', 'Batch report, Yeast Harvest file'),
  (15, 'yeast_count', 'absolute', null, 600, null, null, null, null, 'Measured by the brewers', 'Measured in the GLT', 'Batch report, Yeast Harvest file'),
  (16, 'wln_bacteria', 'absolute', null, null, null, null, 25, null, null, 'Two days max before harvesting', 'Control charts'),
  (17, 'nbb_a_bacteria', 'absolute', null, null, null, null, 0, null, null, 'Two days max before harvesting', 'Control charts'),
  (18, 'rr_bacteria', 'absolute', null, null, null, null, 0, null, null, 'Two days max before harvesting', 'Control charts'),
  (19, 'nbb_a_yeast', 'absolute', null, null, null, null, 100, null, null, 'Two days max before harvesting', 'Control charts'),
  (20, 'nbb_b', 'absolute', null, null, null, null, 0, null, null, 'Two days max before harvesting', 'Control charts')
  ) as v(ord, code, mode, target, tl_low, cl_low, cl_high, tl_high, condition_text, comment, frequency, recorded_in)
  join public.lab_parameters p on p.code = v.code
  order by v.ord;   -- ids in the Excel order, so bands are listed as there
  get diagnostics n = row_count;
  if n <> 20 then raise exception 'expected 20 fermentation rules, inserted %', n; end if;

  insert into public.lab_spec_rules (parameter_id, stage, limit_mode, spec_text, comment, frequency, recorded_in, bible_version)
  select p.id, v.stage, 'absolute', v.spec_text, v.comment, v.frequency, v.recorded_in,
         coalesce((select r.bible_version from public.lab_spec_rules r where r.stage = v.stage order by r.id limit 1), 'Fermenting beer v2 (23-07-2026)')
  from (values
  ('fermentation', 'Organoleptic requirements after primary fermentation:
Diacetyl: negative.
Acetaldehyde: negative.
Sulfury notes are permitted within the limits of the specific beer style.
No discernible off-flavors or off-aromas.
No atypical acidity.
A yeasty aroma is permitted. Aromas associated with autolysis (yeast breakdown), putrefaction, or sewage are not permitted.
The beer''s aroma and flavor profile must align with the intended beer style.
For more information on the beer profile, refer to Draught Lab and the Product Sheet.', null, null, null),
  ('cellar', 'Organoleptic requirements after primary fermentation:
Diacetyl: negative.
Acetaldehyde: negative.
Sulfury notes are permitted within the limits of the specific beer style.
No discernible off-flavors or off-aromas.
No atypical acidity.
A yeasty aroma is permitted. Aromas associated with autolysis (yeast breakdown), putrefaction, or sewage are not permitted.
The beer''s aroma and flavor profile must align with the intended beer style.
For more information on the beer profile, refer to Draught Lab and the Product Sheet.', null, null, null),
  ('processing', 'Diacetyl: negative.
Acetaldehyde: negative.
Sulfury notes are permissible within the limits of the specific beer style.
No discernible off-flavors or off-aromas.
No atypical acidity.
A yeasty aroma is permissible. Aromas of autolysis (yeast breakdown), putrefaction, or sewage are not permitted.
The beer''s aroma and flavour profile must align with the intended beer style.
For more information on the beer profile, please refer to Draught Lab and the Product Sheet.', 'Batch report to be filled by operators', 'Every HBT', 'Batch report'),
  ('hbt', 'Diacetyl: negative.
Acetaldehyde: negative.
Sulfury notes are permissible within the limits of the specific beer style.
No discernible off-flavors or off-aromas.
No atypical acidity.
A yeasty aroma is permissible. Aromas of autolysis (yeast breakdown), putrefaction, or sewage are not permitted.
The beer''s aroma and flavour profile must align with the intended beer style.
For more information on the beer profile, please refer to Draught Lab and the Product Sheet.', 'Batch report and Control Charts to fill in (OK/NOK and/or tasted by).', 'Every HBT', 'Batch report, Control charts'),
  ('end_product', 'Diacetyl: negative.
Acetaldehyde: negative.
Sulfury notes are permissible within the limits of the specific beer style.
No discernible off-flavors or off-aromas.
No atypical acidity.
A yeasty aroma is permissible. Aromas of autolysis (yeast breakdown), putrefaction, or sewage are not permitted.
The beer''s aroma and flavour profile must align with the intended beer style.
For more information on the beer profile, please refer to Draught Lab and the Product Sheet.', 'Draught Lab Core beer tasting (Hedonic, Description, True to target tests)', 'Every batch middle samples or more often if necessary', 'Draught Lab, Product sheet')
  ) as v(stage, spec_text, comment, frequency, recorded_in)
  join public.lab_parameters p on p.code = 'taste';
  get diagnostics n = row_count;
  if n <> 5 then raise exception 'expected 5 taste rules, inserted %', n; end if;
end $$;

insert into public.lab_spec_versions (stage, version, issued_on, change, initials) values
  ('fermentation', 'v1', '2026-07-01', 'Eerste editie', 'LT'),
  ('fermentation', 'v2', '2026-07-23', 'Ex-BH parameters zijn toegevoed, sensoriche en gist kwaliteit parameters geupdated', 'LT/DS/MvdK');

commit;
