-- Atomic minor revision of an ingredient, like create_ingredient_major_version
-- (20261202081047). The ingredient page updated the row and then inserted the
-- revision entry in a separate request: if the second failed, the version went
-- up without a revision entry. Now one transaction.
--
-- p_expected_minor: the minor version the page loaded. If the row changed in
-- the meantime (another user saved), the save is refused instead of silently
-- overwriting that change. Runs with the caller's rights (security invoker),
-- so the normal RLS on ingredients applies. Returns the new minor version.

create or replace function public.create_ingredient_minor_version(
  p_ingredient_id bigint,
  p_changes jsonb,
  p_change_description text,
  p_changed_by_name text,
  p_expected_minor integer)
returns integer
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_old public.ingredients;
  v_data jsonb;
  v_cols text;
  v_new_minor integer;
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
  if p_expected_minor is not null and coalesce(v_old.version_minor, 0) <> p_expected_minor then
    raise exception 'Ingredient % was changed by someone else (now v%.%); reload the page',
      p_ingredient_id, v_old.version_major, v_old.version_minor;
  end if;

  v_new_minor := coalesce(v_old.version_minor, 0) + 1;

  v_data := (coalesce(p_changes, '{}'::jsonb)
             - array['id', 'version_major', 'version_minor', 'version_status', 'ingredient_group_id',
                     'created_at', 'updated_at', 'created_by', 'updated_by'])
            || jsonb_build_object(
                 'version_minor', v_new_minor,
                 'updated_by', auth.uid());

  -- All columns except identity/generated ones; fields not in p_changes keep
  -- their current value (jsonb_populate_record starts from the current row).
  select string_agg(quote_ident(attname), ', ' order by attnum) into v_cols
  from pg_attribute
  where attrelid = 'public.ingredients'::regclass
    and attnum > 0 and not attisdropped and attidentity = '' and attgenerated = '';

  execute format('update public.ingredients set (%1$s) = (select %1$s from jsonb_populate_record($1, $2)) where id = $3', v_cols)
    using v_old, v_data, p_ingredient_id;

  insert into public.ingredient_revisions
    (ingredient_id, version_major, version_minor, date, changed_by_name, change_description, user_id)
  values
    (p_ingredient_id, v_old.version_major, v_new_minor, current_date, p_changed_by_name,
     coalesce(p_change_description, ''), auth.uid());

  return v_new_minor;
end;
$$;

revoke execute on function public.create_ingredient_minor_version(bigint, jsonb, text, text, integer) from public, anon;
grant execute on function public.create_ingredient_minor_version(bigint, jsonb, text, text, integer) to authenticated;
