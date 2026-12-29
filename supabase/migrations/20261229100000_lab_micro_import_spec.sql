-- Lab: imported micro values are judged against the spec bible.
--
-- The micro workbook (Control Chart Micro) has no limits per value, so a
-- micro value imported without limits now takes them from the spec bible,
-- like a colony count entered in JERP. Physical imports keep the limits
-- they had in Excel. Only lab_results_prepare() changes (same signature,
-- same trigger); rows already in are not touched.

create or replace function public.lab_results_prepare()
returns trigger language plpgsql set search_path = public, pg_temp as $$
declare
  v_sample public.lab_samples;
  v_recipe_id bigint;
  v_type text;
  v_category text;
  l record;
begin
  select value_type, category into v_type, v_category from public.lab_parameters where id = new.parameter_id;
  select * into v_sample from public.lab_samples where id = new.sample_id;
  if tg_op = 'INSERT' and not exists (
    select 1 from public.lab_sample_type_parameters
    where sample_type = v_sample.sample_type and parameter_id = new.parameter_id) then
    raise exception 'This analysis is not set up for sample type %', v_sample.sample_type;
  end if;
  -- Only beer (a sample with a stage) is judged against the spec bible.
  -- Physical imports bring the limits they were judged against (or none).
  if tg_op = 'INSERT'
     and v_sample.stage is not null
     -- an import brings its own limits, except micro: the micro workbook has
     -- none, so imported micro values are judged like counts entered in JERP
     and (v_sample.source <> 'import' or v_category = 'micro')
     and new.spec_rule_id is null
     and coalesce(new.target, new.tl_low, new.cl_low, new.cl_high, new.tl_high) is null then
    select recipe_id into v_recipe_id from public.batches where id = v_sample.batch_id;
    select * into l
    from public.lab_spec_limits(new.parameter_id, v_sample.stage, v_recipe_id, v_sample.package_type);
    if found then
      new.spec_rule_id := l.rule_id;
      new.target := l.target;
      new.tl_low := l.tl_low;
      new.cl_low := l.cl_low;
      new.cl_high := l.cl_high;
      new.tl_high := l.tl_high;
    end if;
  end if;
  new.verdict := public.lab_judge(v_type, new.value_number, new.value_bool,
                                  new.tl_low, new.cl_low, new.cl_high, new.tl_high);
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end;
$$;
revoke execute on function public.lab_results_prepare() from public, anon;
grant execute on function public.lab_results_prepare() to authenticated;

