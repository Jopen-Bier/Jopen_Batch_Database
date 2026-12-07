-- Allow a correction on an archived recipe version (Jaap, 07-12-2026).
--
-- Until now save_recipe() refused every save on an archived version, so a
-- typo in an old version (which batches still point to) could not be fixed.
-- Now an archived version takes a correction: same version, no revision
-- entry, the status stays archived and the current version of the group is
-- not touched. Minor and major saves on an archived version are still
-- refused. The page must say it is correcting an archived version
-- (p_data.archived_correction = true); otherwise the old "changed by someone
-- else" check applies, so a page that opened the version while it was still
-- current cannot correct it after it was archived.
--
-- Ingredient lines of an archived version keep their ingredient versions:
-- trg_recipe_line_use_current_ingredient only acts on active/draft recipes.
-- Unchanged otherwise: same signature, same grants (create or replace).

create or replace function public.save_recipe(
  p_recipe_id bigint,
  p_mode text,
  p_data jsonb,
  p_change_description text,
  p_changed_by_name text,
  p_expected_major integer,
  p_expected_minor integer)
returns jsonb
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_old public.recipes;
  v_id bigint;
  v_major integer;
  v_minor integer;
  v_recipe jsonb;
  v_cols text;
  v_set text;
  v_child record;
  v_data jsonb;
  v_protected text[] := array['id', 'version_major', 'version_minor', 'recipe_group_id',
                              'created_at', 'created_by', 'updated_at', 'updated_by'];
begin
  if p_mode not in ('new', 'correction', 'minor', 'major') then
    raise exception 'Unknown save mode %', p_mode using errcode = '22023';
  end if;
  if auth.uid() is not null and not can_edit('recipes') then
    raise exception 'You do not have permission to edit recipes' using errcode = '42501';
  end if;
  if p_mode <> 'correction' and p_mode <> 'new' and coalesce(btrim(p_change_description), '') = '' then
    raise exception 'Please describe what you changed' using errcode = '22023';
  end if;

  v_recipe := coalesce(p_data -> 'recipe', '{}'::jsonb) - v_protected;
  if coalesce(btrim(v_recipe ->> 'name'), '') = '' then
    raise exception 'Name is required' using errcode = '22023';
  end if;

  if p_mode <> 'new' then
    select * into v_old from public.recipes where id = p_recipe_id for update;
    if not found then
      raise exception 'Recipe % not found', p_recipe_id;
    end if;
    -- An archived version only takes a correction, and only when the page
    -- knew it was correcting an archived version (p_data.archived_correction):
    -- an editor that opened the version while it was still current must not
    -- silently correct it after someone else published a new version.
    if (v_old.status = 'archived') is distinct from coalesce((p_data ->> 'archived_correction')::boolean, false)
       or (p_expected_major is not null and v_old.version_major is distinct from p_expected_major)
       or (p_expected_minor is not null and coalesce(v_old.version_minor, 0) <> p_expected_minor) then
      raise exception '%', format('This recipe was changed by someone else (now v%s.%s%s); reload the page',
        v_old.version_major, coalesce(v_old.version_minor, 0),
        case when v_old.status = 'archived' then ', archived' else '' end);
    end if;
    if v_old.status = 'archived' then
      if p_mode <> 'correction' then
        raise exception 'An archived version can only be corrected, not given a new version' using errcode = '22023';
      end if;
      -- it stays archived: the current version of the group is not touched
      v_recipe := v_recipe - 'status';
    end if;
  end if;

  -- 1. the recipe row ---------------------------------------------------------
  if p_mode in ('new', 'major') then
    if p_mode = 'major' then
      update public.recipes set status = 'archived', updated_by = auth.uid() where id = p_recipe_id;
      v_major := v_old.version_major + 1;
      v_recipe := v_recipe || jsonb_build_object('recipe_group_id', v_old.recipe_group_id);
    else
      v_major := 1;
    end if;
    v_minor := 0;
    v_recipe := v_recipe || jsonb_build_object('version_major', v_major, 'version_minor', 0,
                                               'created_by', auth.uid(), 'updated_by', auth.uid());
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum) into v_cols
    from pg_attribute a
    where a.attrelid = 'public.recipes'::regclass and a.attnum > 0 and not a.attisdropped
      and a.attidentity = '' and a.attgenerated = '' and v_recipe ? a.attname;
    execute format('insert into public.recipes (%1$s) select %1$s from jsonb_populate_record(null::public.recipes, $1) returning id', v_cols)
      using v_recipe into v_id;
  else
    v_id := p_recipe_id;
    v_major := v_old.version_major;
    v_minor := coalesce(v_old.version_minor, 0) + case when p_mode = 'minor' then 1 else 0 end;
    if p_mode = 'minor' then
      v_recipe := v_recipe || jsonb_build_object('version_minor', v_minor, 'updated_by', auth.uid());
    end if;
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum) into v_cols
    from pg_attribute a
    where a.attrelid = 'public.recipes'::regclass and a.attnum > 0 and not a.attisdropped
      and a.attidentity = '' and a.attgenerated = '' and v_recipe ? a.attname;
    if v_cols is not null then
      execute format('update public.recipes set (%1$s) = (select %1$s from jsonb_populate_record(null::public.recipes, $1)) where id = $2', v_cols)
        using v_recipe, v_id;
    end if;
  end if;

  -- 2. the eight one-row-per-recipe tables (upsert of the keys present) -------
  for v_child in
    select * from (values
      ('specs', 'recipe_specs'), ('fermentation', 'recipe_fermentation'),
      ('brewing_specs', 'recipe_brewing_specs'), ('water', 'recipe_water'),
      ('packaging', 'recipe_packaging'), ('process_steps', 'recipe_process_steps'),
      ('costs', 'recipe_costs'), ('comments', 'recipe_comments')) as t(key, tbl)
  loop
    if not (p_data ? v_child.key) then continue; end if;
    v_data := case when v_child.key = 'comments'
                   then jsonb_build_object('comments', coalesce(p_data -> 'comments', '[]'::jsonb))
                   else coalesce(p_data -> v_child.key, '{}'::jsonb) end;
    v_data := (v_data - 'recipe_id') || jsonb_build_object('recipe_id', v_id);
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum),
           string_agg(format('%1$I = excluded.%1$I', a.attname), ', ' order by a.attnum) filter (where a.attname <> 'recipe_id')
    into v_cols, v_set
    from pg_attribute a
    where a.attrelid = format('public.%I', v_child.tbl)::regclass and a.attnum > 0 and not a.attisdropped
      and a.attidentity = '' and a.attgenerated = '' and v_data ? a.attname;
    execute format('insert into public.%1$I (%2$s) select %2$s from jsonb_populate_record(null::public.%1$I, $1) on conflict (recipe_id) do %3$s',
                   v_child.tbl, v_cols, case when v_set is null then 'nothing' else 'update set ' || v_set end)
      using v_data;
  end loop;

  -- 3. ingredient lines and cellar plan (existing functions, same transaction)
  if p_data ? 'ingredient_lines' then
    perform public.save_recipe_ingredients(v_id, coalesce(p_data -> 'ingredient_lines', '[]'::jsonb));
  end if;
  if jsonb_typeof(p_data -> 'cellar_steps') = 'array' then
    perform public.save_recipe_cellar_steps(v_id, p_data -> 'cellar_steps');
  else
    perform public.generate_recipe_cellar_steps(v_id);
  end if;

  -- 4. revision entry -----------------------------------------------------------
  if p_mode <> 'correction' then
    insert into public.recipe_revisions (recipe_id, version_major, version_minor, date, changed_by_name, change_description, user_id)
    values (v_id, v_major, v_minor, current_date, p_changed_by_name,
            case p_mode
              when 'new' then 'Initial version'
              when 'major' then format('Major revision from v%s.%s: %s', v_old.version_major, coalesce(v_old.version_minor, 0), p_change_description)
              else p_change_description end,
            auth.uid());
  end if;

  return jsonb_build_object('id', v_id, 'version_major', v_major, 'version_minor', v_minor);
end;
$$;

revoke execute on function public.save_recipe(bigint, text, jsonb, text, text, integer, integer) from public, anon;
grant execute on function public.save_recipe(bigint, text, jsonb, text, text, integer, integer) to authenticated;
