-- Robustness for "recipes, stock and contracts follow the current ingredient
-- version" (20261202070556, 20261202070956).
--
-- 1. Contract lines: a contract may hold one line per ingredient id. When a
--    contract already has another line in the same ingredient group, the line
--    is left on its version instead of colliding (contract matching works per
--    ingredient_group_id, so nothing is lost). The trigger can no longer fail
--    on this.
-- 2. Recipe lines: a line written into an active or draft recipe that points
--    at an archived ingredient version is switched to the current version
--    (copies, imports); a recipe that becomes active or draft again moves its
--    lines to the current versions.
-- 3. create_ingredient_major_version(): archives the current row, creates the
--    new version and its revision entry in ONE transaction. The ingredient page
--    used two separate requests, so a failure after the first left an
--    ingredient without a current version. Runs with the caller's rights
--    (security invoker), so the normal RLS on ingredients applies.

-- 1. Trigger on ingredients: contract lines skip collisions -----------------
create or replace function public.recipe_lines_follow_current_ingredient()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if new.version_status = 'current' and new.ingredient_group_id is not null then
    update public.recipe_ingredients ri
    set ingredient_id = new.id
    from public.ingredients prev, public.recipes r
    where ri.ingredient_id = prev.id
      and prev.ingredient_group_id = new.ingredient_group_id
      and prev.id <> new.id
      and r.id = ri.recipe_id
      and r.status in ('active', 'draft');

    update public.lots l
    set ingredient_id = new.id
    from public.ingredients prev
    where l.ingredient_id = prev.id
      and prev.ingredient_group_id = new.ingredient_group_id
      and prev.id <> new.id;

    -- Skip a line when its contract has another line in the same ingredient
    -- group: moving both would break contract_lines_key (contract_id, ingredient_id).
    update public.contract_lines cl
    set ingredient_id = new.id
    from public.ingredients prev
    where cl.ingredient_id = prev.id
      and prev.ingredient_group_id = new.ingredient_group_id
      and prev.id <> new.id
      and not exists (
        select 1
        from public.contract_lines other
        join public.ingredients oi on oi.id = other.ingredient_id
        where other.contract_id = cl.contract_id
          and other.id <> cl.id
          and oi.ingredient_group_id = new.ingredient_group_id);
  end if;
  return null;
end;
$$;

revoke execute on function public.recipe_lines_follow_current_ingredient() from public, anon;
grant execute on function public.recipe_lines_follow_current_ingredient() to authenticated;

-- 2a. Recipe lines written with an archived version -> current version ------
create or replace function public.recipe_line_use_current_ingredient()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_current bigint;
begin
  if new.ingredient_id is not null
     and exists (select 1 from public.recipes r
                 where r.id = new.recipe_id and r.status in ('active', 'draft')) then
    select cur.id into v_current
    from public.ingredients i
    join public.ingredients cur
      on cur.ingredient_group_id = i.ingredient_group_id and cur.version_status = 'current'
    where i.id = new.ingredient_id and i.version_status = 'archived'
    limit 1;
    if v_current is not null then
      new.ingredient_id := v_current;
    end if;
  end if;
  return new;
end;
$$;

revoke execute on function public.recipe_line_use_current_ingredient() from public, anon;
grant execute on function public.recipe_line_use_current_ingredient() to authenticated;

drop trigger if exists trg_recipe_line_use_current_ingredient on public.recipe_ingredients;
create trigger trg_recipe_line_use_current_ingredient
before insert or update of ingredient_id on public.recipe_ingredients
for each row
execute function public.recipe_line_use_current_ingredient();

-- 2b. Recipe becomes active or draft again -> lines to current versions -----
create or replace function public.recipe_reactivated_use_current_ingredients()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  update public.recipe_ingredients ri
  set ingredient_id = cur.id
  from public.ingredients old_version, public.ingredients cur
  where ri.recipe_id = new.id
    and ri.ingredient_id = old_version.id
    and old_version.version_status = 'archived'
    and cur.ingredient_group_id = old_version.ingredient_group_id
    and cur.version_status = 'current';
  return null;
end;
$$;

revoke execute on function public.recipe_reactivated_use_current_ingredients() from public, anon;
grant execute on function public.recipe_reactivated_use_current_ingredients() to authenticated;

drop trigger if exists trg_recipe_reactivated_use_current_ingredients on public.recipes;
create trigger trg_recipe_reactivated_use_current_ingredients
after update of status on public.recipes
for each row
when (new.status in ('active', 'draft') and old.status is distinct from new.status)
execute function public.recipe_reactivated_use_current_ingredients();

-- 3. Atomic major revision of an ingredient ---------------------------------
-- p_changes: the edited fields with English column names (toDb('ingredients', ...)).
-- Fields not in p_changes are copied from the current version. Returns the new id.
create or replace function public.create_ingredient_major_version(
  p_ingredient_id bigint,
  p_changes jsonb,
  p_change_description text,
  p_changed_by_name text)
returns bigint
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_old public.ingredients;
  v_data jsonb;
  v_cols text;
  v_new_id bigint;
begin
  select * into v_old from public.ingredients where id = p_ingredient_id for update;
  if not found then
    -- FOR UPDATE only sees rows the caller may edit (RLS), so tell the two apart.
    if exists (select 1 from public.ingredients where id = p_ingredient_id) then
      raise exception 'You do not have permission to edit ingredients';
    end if;
    raise exception 'Ingredient % not found', p_ingredient_id;
  end if;
  if v_old.version_status <> 'current' then
    raise exception 'Ingredient % is no longer the current version; reload the page', p_ingredient_id;
  end if;

  update public.ingredients
  set version_status = 'archived', updated_by = auth.uid()
  where id = p_ingredient_id;

  v_data := (coalesce(p_changes, '{}'::jsonb)
             - array['id', 'version_major', 'version_minor', 'version_status', 'ingredient_group_id',
                     'created_at', 'updated_at', 'created_by', 'updated_by'])
            || jsonb_build_object(
                 'version_major', v_old.version_major + 1,
                 'version_minor', 0,
                 'version_status', 'current',
                 'ingredient_group_id', v_old.ingredient_group_id,
                 'created_by', auth.uid(),
                 'updated_by', auth.uid(),
                 'created_at', now(),
                 'updated_at', now());

  -- All columns except identity/generated ones, so new columns are copied too.
  select string_agg(quote_ident(attname), ', ' order by attnum) into v_cols
  from pg_attribute
  where attrelid = 'public.ingredients'::regclass
    and attnum > 0 and not attisdropped and attidentity = '' and attgenerated = '';

  execute format('insert into public.ingredients (%1$s) select %1$s from jsonb_populate_record($1, $2) returning id', v_cols)
    using v_old, v_data into v_new_id;

  insert into public.ingredient_revisions
    (ingredient_id, version_major, version_minor, date, changed_by_name, change_description, user_id)
  values
    (v_new_id, v_old.version_major + 1, 0, current_date, p_changed_by_name,
     format('Major revision from v%s.%s: %s', v_old.version_major, v_old.version_minor, coalesce(p_change_description, '')),
     auth.uid());

  return v_new_id;
end;
$$;

revoke execute on function public.create_ingredient_major_version(bigint, jsonb, text, text) from public, anon;
grant execute on function public.create_ingredient_major_version(bigint, jsonb, text, text) to authenticated;

-- 4. Check for the status page: rows still on an archived ingredient version.
--    Security invoker, so it only counts what the caller may see.
create or replace view public.ingredient_version_drift
with (security_invoker = true) as
select 'recipe line'::text as kind, ri.id as row_id, r.name as context, i.id as ingredient_id, i.name as ingredient,
       i.version_major || '.' || i.version_minor as version
from public.recipe_ingredients ri
join public.recipes r on r.id = ri.recipe_id
join public.ingredients i on i.id = ri.ingredient_id
where r.status in ('active', 'draft') and i.version_status = 'archived'
union all
select 'lot', l.id, l.lot_code, i.id, i.name, i.version_major || '.' || i.version_minor
from public.lots l
join public.ingredients i on i.id = l.ingredient_id
where i.version_status = 'archived'
union all
select 'contract line', cl.id, c.contract_number, i.id, i.name, i.version_major || '.' || i.version_minor
from public.contract_lines cl
join public.contracts c on c.id = cl.contract_id
join public.ingredients i on i.id = cl.ingredient_id
where i.version_status = 'archived'
union all
select 'ingredient without current version', null, null, min(i.id), min(i.name), null
from public.ingredients i
group by i.ingredient_group_id
having count(*) filter (where i.version_status = 'current') = 0;

revoke all on public.ingredient_version_drift from public, anon;
grant select on public.ingredient_version_drift to authenticated;
