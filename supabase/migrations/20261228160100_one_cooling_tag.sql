-- One Cooling tag with a temperature (Jaap, 28-12-2026).
--
-- Cooling 0C, Cooling 12C and Cooling 16C become one tag, "Cooling" (the
-- tag with the Cooling function). Adding it on the Fermentation log asks the
-- temperature; the tag keeps it (temperature_c) and ticks off the open
-- cooling step of that temperature (the temperature is in the step title,
-- e.g. "Cooling to 16 °C").
--
-- Existing data keeps its meaning:
--   1. every cooling tag that ticks off a plan step by order (no step named)
--      is first pinned to that step, so the progress of running batches does
--      not shift when the tags merge;
--   2. its temperature comes from that step's title, else from the old
--      tag's label (0, 12, 16);
--   3. log tags, batch and recipe plan steps and Settings › Cellar plan move
--      to the Cooling tag; the old tags are switched off (not deleted).
-- Lagering still starts at the first Cooling tag (batch_stages, by function).

alter table public.fermentation_log_entry_tags
  add column if not exists temperature_c numeric;

comment on column public.fermentation_log_entry_tags.temperature_c is
  'Cooling tag: the temperature cooled to (°C), asked when the tag is added.';

do $$
declare
  v_cooling bigint;
  v_old bigint[];
begin
  select id into v_cooling from public.cellar_action_tags where special_function = 'cooling';
  if v_cooling is null then raise exception 'no tag with the Cooling function'; end if;
  select array_agg(id) into v_old from public.cellar_action_tags where code in ('cooling_12c', 'cooling_16c') and id <> v_cooling;
  v_old := coalesce(v_old, '{}');

  -- 1. pin by-order ticks of the cooling tags to their step (planProgress:
  --    the n-th tag with tag T that names no step ticks off the n-th step
  --    with tag T that no tag names, both in order).
  with tags as (
    select unnest(array_append(v_old, v_cooling)) as tag_id
  ), named as (
    select distinct et.batch_cellar_step_id as step_id
    from public.fermentation_log_entry_tags et
    join public.batch_cellar_steps s on s.id = et.batch_cellar_step_id
  ), free_tags as (
    select et.id, et.batch_id, et.tag_id,
           row_number() over (partition by et.batch_id, et.tag_id order by e.measured_at, et.entry_id, et.id) as rn
    from public.fermentation_log_entry_tags et
    join public.fermentation_log_entries e on e.id = et.entry_id
    where et.tag_id in (select tag_id from tags) and et.batch_cellar_step_id is null
  ), open_steps as (
    select s.id, s.batch_id, s.tag_id,
           row_number() over (partition by s.batch_id, s.tag_id order by s.sort_order, s.id) as rn
    from public.batch_cellar_steps s
    where s.tag_id in (select tag_id from tags) and s.id not in (select step_id from named)
  )
  update public.fermentation_log_entry_tags et
  set batch_cellar_step_id = st.id
  from free_tags f
  join open_steps st on st.batch_id = f.batch_id and st.tag_id = f.tag_id and st.rn = f.rn
  where et.id = f.id;

  -- 2. the temperature of every cooling tag
  update public.fermentation_log_entry_tags et
  set temperature_c = coalesce(
        (select replace((regexp_match(s.title, '(-?[0-9]+(?:[.,][0-9]+)?)\s*°?\s*C\M'))[1], ',', '.')::numeric
           from public.batch_cellar_steps s where s.id = et.batch_cellar_step_id),
        (select replace((regexp_match(t.label, '(-?[0-9]+(?:[.,][0-9]+)?)\s*°?\s*C\M'))[1], ',', '.')::numeric
           from public.cellar_action_tags t where t.id = et.tag_id))
  where et.tag_id in (select unnest(array_append(v_old, v_cooling))) and et.temperature_c is null;

  -- 3. one tag
  update public.fermentation_log_entry_tags set tag_id = v_cooling where tag_id = any(v_old);
  update public.batch_cellar_steps set tag_id = v_cooling where tag_id = any(v_old);
  update public.recipe_cellar_steps set tag_id = v_cooling where tag_id = any(v_old);
  update public.cellar_plan_parts set tag_id = v_cooling where tag_id = any(v_old);
  update public.cellar_action_tags set is_active = false where id = any(v_old);
  update public.cellar_action_tags set label = 'Cooling' where id = v_cooling;
end;
$$;
