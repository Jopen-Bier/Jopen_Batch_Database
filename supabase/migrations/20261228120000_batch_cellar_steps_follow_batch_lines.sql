-- The cellar plan of a batch follows the batch's own cellar additions.
--
-- Until now a batch got a one-time copy of its recipe's cellar plan, linked
-- to recipe lines only. A cellar addition added on the batch got no step,
-- and a removed one kept its step (batch 26412: Phosphoric Acid added,
-- Lactic Acid removed; batch 26404: Super F). Now:
--   * batch_cellar_steps.batch_ingredient_ids links a step to batch lines
--     that are not in the recipe (added on the batch);
--   * adding a cellar addition on the batch (or putting a removed one back)
--     adds an "Addition · <name>" step, placed like the recipe generator
--     does (timing value from Settings › Cellar plan);
--   * removing it deletes its step, unless that step is already ticked off
--     in the log (the record of what was done stays);
--   * the first copy of the recipe plan is reconciled with the batch lines
--     straight away (lines added or removed before the plan was copied).
-- Steps are still added and removed by hand on the batch page (RLS as
-- before: insert/update = edit batches, delete = delete batches).

alter table public.batch_cellar_steps
  add column if not exists batch_ingredient_ids bigint[] not null default '{}';

comment on column public.batch_cellar_steps.batch_ingredient_ids is
  'Batch lines (batch_ingredients.id) of this step that are not in the recipe, e.g. a cellar addition added on the batch. Recipe lines stay in recipe_ingredient_ids.';

-- True when the step links lines and every one of them is removed from the
-- batch (a recipe line without a batch line counts as still there).
create or replace function public.batch_cellar_step_lines_gone(p_step public.batch_cellar_steps)
returns boolean
language sql
stable
set search_path = public, pg_temp
as $$
  select (cardinality(p_step.recipe_ingredient_ids) + cardinality(p_step.batch_ingredient_ids)) > 0
     and not exists (
       select 1 from unnest(p_step.recipe_ingredient_ids) rid
       where not exists (select 1 from public.batch_ingredients bi
                         where bi.batch_id = p_step.batch_id and bi.recipe_ingredient_id = rid and bi.is_removed)
     )
     and not exists (
       select 1 from public.batch_ingredients bi
       where bi.id = any(p_step.batch_ingredient_ids) and bi.batch_id = p_step.batch_id and not bi.is_removed
     );
$$;

revoke execute on function public.batch_cellar_step_lines_gone(public.batch_cellar_steps) from public, anon;
grant execute on function public.batch_cellar_step_lines_gone(public.batch_cellar_steps) to authenticated;

-- One batch line: make sure a live cellar addition has a step, and that a
-- removed one has none (unless ticked off). Internal: called by the trigger
-- and the reconcile below, which check the rights.
create or replace function public.sync_batch_cellar_step_for_line(p_line_id bigint)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_line public.batch_ingredients;
  v_part public.cellar_plan_parts;
  v_day numeric;
  v_name text;
  v_tag bigint;
  v_after integer;
begin
  select * into v_line from public.batch_ingredients where id = p_line_id;
  if not found then return; end if;
  -- Only batches whose plan exists (the copy from the recipe comes first).
  if not exists (select 1 from public.batch_cellar_steps where batch_id = v_line.batch_id) then return; end if;

  -- Removed (or no longer a cellar addition): its steps go, unless ticked off.
  delete from public.batch_cellar_steps s
  where s.batch_id = v_line.batch_id
    and (v_line.recipe_ingredient_id = any(s.recipe_ingredient_ids) or v_line.id = any(s.batch_ingredient_ids))
    and public.batch_cellar_step_lines_gone(s)
    and not exists (select 1 from public.fermentation_log_entry_tags t where t.batch_cellar_step_id = s.id);

  if v_line.is_removed or v_line.addition_type <> 'cellar_addition' then return; end if;
  if exists (select 1 from public.batch_cellar_steps s
             where s.batch_id = v_line.batch_id
               and (v_line.recipe_ingredient_id = any(s.recipe_ingredient_ids) or v_line.id = any(s.batch_ingredient_ids))) then
    return;
  end if;

  -- Same rules as generate_recipe_cellar_steps: a processing timing is not
  -- in the cellar plan; an unknown timing goes to the end "to check".
  select * into v_part from public.cellar_plan_parts
  where kind = 'addition_timing' and code = lower(btrim(v_line.timing));
  if found and v_part.shows_on <> 'cellar_plan' then return; end if;

  select ps.cellar_addition_day into v_day
  from public.batches b join public.recipe_process_steps ps on ps.recipe_id = b.recipe_id
  where b.id = v_line.batch_id;
  select coalesce(i.name, nullif(btrim(v_line.note), ''), 'cellar addition') into v_name
  from (select 1) x left join public.ingredients i on i.id = v_line.ingredient_id;
  select id into v_tag from public.cellar_action_tags
  where id = coalesce(v_part.tag_id, (select id from public.cellar_action_tags where code = 'addition'));
  if v_tag is null then return; end if;

  -- Right after the last addition step of the plan, else at the end.
  select max(s.sort_order) into v_after from public.batch_cellar_steps s
  join public.cellar_action_tags t on t.id = s.tag_id
  where s.batch_id = v_line.batch_id and t.code = 'addition';
  if v_after is null then
    select max(sort_order) into v_after from public.batch_cellar_steps where batch_id = v_line.batch_id;
  end if;
  update public.batch_cellar_steps set sort_order = sort_order + 10
  where batch_id = v_line.batch_id and sort_order > v_after;

  insert into public.batch_cellar_steps (batch_id, sort_order, tag_id, title, description, trigger_type,
    planned_day, recipe_ingredient_ids, batch_ingredient_ids, created_by)
  values (v_line.batch_id, coalesce(v_after, 0) + 10, v_tag, 'Addition · ' || v_name,
    nullif(concat_ws(' · ',
      case when v_part.code is null then 'timing to check'
           when not v_part.on_addition_day then lower(left(v_part.label, 1)) || substr(v_part.label, 2) end,
      'added on the batch', nullif(btrim(v_line.note), '')), ''),
    case when (v_part.code is null or v_part.on_addition_day) and v_day is not null then 'day' else 'after_previous' end,
    case when v_part.code is null or v_part.on_addition_day then v_day end,
    case when v_line.recipe_ingredient_id is not null then array[v_line.recipe_ingredient_id] else '{}' end,
    case when v_line.recipe_ingredient_id is null then array[v_line.id] else '{}' end,
    auth.uid());
end;
$$;

revoke execute on function public.sync_batch_cellar_step_for_line(bigint) from public, anon, authenticated;

-- Whole batch at once (after the recipe plan is copied, and for existing
-- batches): lines added on the batch get a step, removed lines lose theirs.
-- Recipe lines that are still there are left alone, so a step removed by
-- hand does not come back.
create or replace function public.reconcile_batch_cellar_steps(p_batch_id bigint)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_line record;
  v_before integer;
  v_after integer;
begin
  if auth.uid() is not null and not can_edit('batches') then
    raise exception 'no edit rights on batches' using errcode = '42501';
  end if;
  select count(*) into v_before from public.batch_cellar_steps where batch_id = p_batch_id;
  for v_line in
    select bi.id from public.batch_ingredients bi
    where bi.batch_id = p_batch_id and bi.addition_type = 'cellar_addition'
      and (bi.is_removed or bi.recipe_ingredient_id is null)
    order by bi.sort_order, bi.id
  loop
    perform public.sync_batch_cellar_step_for_line(v_line.id);
  end loop;
  select count(*) into v_after from public.batch_cellar_steps where batch_id = p_batch_id;
  return v_after - v_before;
end;
$$;

revoke execute on function public.reconcile_batch_cellar_steps(bigint) from public, anon;
grant execute on function public.reconcile_batch_cellar_steps(bigint) to authenticated;

-- Trigger: a cellar addition added, removed, put back or changed on a batch.
create or replace function public.batch_ingredients_sync_cellar_steps()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'DELETE' then
    -- the line is gone: its steps (when not ticked off) go with it
    delete from public.batch_cellar_steps s
    where s.batch_id = old.batch_id and old.id = any(s.batch_ingredient_ids)
      and cardinality(s.recipe_ingredient_ids) = 0
      and not exists (select 1 from public.batch_ingredients bi
                      where bi.id = any(s.batch_ingredient_ids) and bi.id <> old.id and not bi.is_removed)
      and not exists (select 1 from public.fermentation_log_entry_tags t where t.batch_cellar_step_id = s.id);
    return null;
  end if;
  if tg_op = 'UPDATE' and new.is_removed is not distinct from old.is_removed
     and new.addition_type is not distinct from old.addition_type
     and new.ingredient_id is not distinct from old.ingredient_id then
    return null;
  end if;
  if new.addition_type = 'cellar_addition' or (tg_op = 'UPDATE' and old.addition_type = 'cellar_addition') then
    -- an added line that changes ingredient: its step takes the new name
    if tg_op = 'UPDATE' and new.ingredient_id is distinct from old.ingredient_id and new.recipe_ingredient_id is null then
      update public.batch_cellar_steps s
      set title = 'Addition · ' || coalesce(i.name, nullif(btrim(new.note), ''), 'cellar addition')
      from (select 1) x left join public.ingredients i on i.id = new.ingredient_id
      where s.batch_id = new.batch_id and s.batch_ingredient_ids = array[new.id] and s.title like 'Addition · %';
    end if;
    -- only lines added on the batch, or a recipe line removed / put back
    if new.recipe_ingredient_id is null or tg_op = 'UPDATE' then
      perform public.sync_batch_cellar_step_for_line(new.id);
    end if;
  end if;
  return null;
end;
$$;

revoke execute on function public.batch_ingredients_sync_cellar_steps() from public, anon, authenticated;

drop trigger if exists trg_batch_ingredients_sync_cellar_steps on public.batch_ingredients;
create trigger trg_batch_ingredients_sync_cellar_steps
  after insert or update of is_removed, addition_type, ingredient_id or delete on public.batch_ingredients
  for each row execute function public.batch_ingredients_sync_cellar_steps();

-- The first copy of the recipe plan is reconciled with the batch lines.
create or replace function public.snapshot_batch_cellar_steps(p_batch_id bigint)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count integer;
  v_line record;
begin
  if auth.uid() is not null and not can_view('batches') then
    raise exception 'no access to batches' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtext('snapshot_batch_cellar_steps'), p_batch_id::integer);

  if exists (select 1 from batch_cellar_steps where batch_id = p_batch_id) then
    return 0;
  end if;

  insert into batch_cellar_steps (batch_id, recipe_cellar_step_id, sort_order, tag_id, title, description,
    trigger_type, trigger_value, trigger_tol, planned_day, recipe_ingredient_ids, starts_lagering)
  select b.id, s.id, s.sort_order, s.tag_id, s.title, s.description,
         s.trigger_type, s.trigger_value, s.trigger_tol, s.planned_day, s.recipe_ingredient_ids, s.starts_lagering
  from batches b
  join recipe_cellar_steps s on s.recipe_id = b.recipe_id
  where b.id = p_batch_id
  order by s.sort_order, s.id;

  get diagnostics v_count = row_count;

  if v_count > 0 then
    for v_line in
      select bi.id from batch_ingredients bi
      where bi.batch_id = p_batch_id and bi.addition_type = 'cellar_addition'
        and (bi.is_removed or bi.recipe_ingredient_id is null)
      order by bi.sort_order, bi.id
    loop
      perform sync_batch_cellar_step_for_line(v_line.id);
    end loop;
  end if;
  return v_count;
end;
$$;

-- Lots with a tag: the step's lines are its recipe lines and its own batch lines.
create or replace function public.tag_log_entry_with_lots(p_entry_id bigint, p_tag_id bigint, p_step_id bigint, p_lots jsonb)
returns public.fermentation_log_entry_tags
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_batch_id bigint;
  v_lines bigint[];
  v_tag public.fermentation_log_entry_tags;
begin
  if not public.can_edit('batches') then raise exception 'No edit rights on batches.'; end if;
  select batch_id into v_batch_id from public.fermentation_log_entries where id = p_entry_id;
  if v_batch_id is null then raise exception 'This log entry no longer exists.'; end if;
  select array_agg(bi.id) into v_lines
    from public.batch_cellar_steps s
    join public.batch_ingredients bi on bi.batch_id = s.batch_id
     and (bi.recipe_ingredient_id = any(s.recipe_ingredient_ids) or bi.id = any(s.batch_ingredient_ids))
   where s.id = p_step_id and s.batch_id = v_batch_id;
  perform public.require_addition_lots(v_batch_id, coalesce(v_lines, '{}'), p_lots);
  if exists (select 1 from jsonb_array_elements(coalesce(p_lots, '[]'::jsonb)) x
              where not ((x->>'batch_ingredient_id')::bigint = any(coalesce(v_lines, '{}')))) then
    raise exception 'A lot is for a line that is not part of this step.';
  end if;
  insert into public.fermentation_log_entry_tags (entry_id, tag_id, batch_id, batch_cellar_step_id, created_by)
  values (p_entry_id, p_tag_id, v_batch_id, p_step_id, auth.uid())
  returning * into v_tag;
  perform public.book_addition_lots_internal(v_batch_id, p_lots, null, v_tag.id);
  return v_tag;
end;
$$;
