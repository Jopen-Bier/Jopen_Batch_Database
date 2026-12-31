--
-- PostgreSQL database dump
--



SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: claude_connector; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA claude_connector;


--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA public;


--
-- Name: sensory; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA sensory;


--
-- Name: SCHEMA sensory; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA sensory IS 'Tasting app: test programs, tests, samples, ratings, taste profiles, aroma list. Holds people data (who rated what).';


--
-- Name: brew_plan_group; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.brew_plan_group AS ENUM (
    'jk',
    'wp_60hl',
    'wp_120hl',
    'wp_320hl'
);


--
-- Name: issue_token(text, interval); Type: FUNCTION; Schema: claude_connector; Owner: -
--

CREATE FUNCTION claude_connector.issue_token(p_label text, p_valid_for interval DEFAULT '1 year'::interval) RETURNS text
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_token text := encode(extensions.gen_random_bytes(32), 'hex');
begin
  if coalesce(trim(p_label), '') = '' then
    raise exception 'issue_token: a label is required';
  end if;
  insert into claude_connector.access_tokens (label, token_sha256, expires_at)
  values (p_label, encode(extensions.digest(v_token, 'sha256'), 'hex'), now() + p_valid_for);
  return v_token;  -- shown once; store it only in the connector URL
end;
$$;


--
-- Name: acquire_edit_lock(text, uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.acquire_edit_lock(p_type text, p_key uuid, p_take_over boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_me uuid := auth.uid();
  v_lock public.edit_locks;
  v_holder text;
begin
  if v_me is null then
    raise exception 'Not logged in' using errcode = '42501';
  end if;
  if edit_lock_module(p_type) is null or p_key is null then
    raise exception 'Unknown lock %/%', p_type, p_key using errcode = '22023';
  end if;
  if not can_edit(edit_lock_module(p_type)) then
    raise exception 'You do not have permission to edit %', edit_lock_module(p_type) using errcode = '42501';
  end if;

  select * into v_lock from public.edit_locks
  where entity_type = p_type and entity_key = p_key for update;

  if not found or v_lock.user_id = v_me or v_lock.heartbeat_at < now() - edit_lock_ttl() then
    insert into public.edit_locks (entity_type, entity_key, user_id, locked_at, heartbeat_at)
    values (p_type, p_key, v_me, now(), now())
    on conflict (entity_type, entity_key) do update
      set user_id = excluded.user_id,
          locked_at = case when public.edit_locks.user_id = excluded.user_id
                            and public.edit_locks.heartbeat_at >= now() - edit_lock_ttl()
                           then public.edit_locks.locked_at else now() end,
          heartbeat_at = now();
    return jsonb_build_object('acquired', true);
  end if;

  select name into v_holder from public.users where id = v_lock.user_id;
  if p_take_over and is_admin() then
    update public.edit_locks set user_id = v_me, locked_at = now(), heartbeat_at = now()
    where entity_type = p_type and entity_key = p_key;
    return jsonb_build_object('acquired', true, 'took_over_from', v_holder);
  end if;
  return jsonb_build_object('acquired', false, 'holder', v_holder, 'since', v_lock.locked_at,
                            'can_take_over', is_admin());
end;
$$;


--
-- Name: addition_lots_delete_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.addition_lots_delete_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_net numeric;
begin
  select sum(quantity) into v_net from public.stock_movements
   where (tg_table_name = 'batch_dosing_checks' and dosing_check_id = old.id)
      or (tg_table_name = 'fermentation_log_entry_tags' and log_entry_tag_id = old.id);
  if coalesce(v_net, 0) > 0.0000005 then
    raise exception 'Lots are booked out on this addition: remove the tick (or tag) itself first, so the lots go back to stock.';
  end if;
  return old;
end;
$$;


--
-- Name: admin_get_last_logins(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_get_last_logins() RETURNS TABLE(id uuid, last_login_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if not is_admin() then
    raise exception 'Not authorized';
  end if;
  return query select au.id, au.last_sign_in_at from auth.users au;
end;
$$;


--
-- Name: apply_cellar_plan_order(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.apply_cellar_plan_order() RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  r record;
  v_n integer := 0;
begin
  -- auth.uid() is empty only for the migration owner (below).
  if auth.uid() is not null and not (can_edit('settings') and can_edit('recipes')) then
    raise exception 'needs edit rights on settings and recipes' using errcode = '42501';
  end if;
  for r in select id from recipes
           where status = 'active' or id in (select recipe_id from batches where status = 'planned')
           order by id loop
    perform generate_recipe_cellar_steps(r.id, true);
    v_n := v_n + 1;
  end loop;

  delete from batch_cellar_steps s
  using batches b
  where b.id = s.batch_id and b.status = 'planned'
    and not exists (select 1 from fermentation_log_entries e where e.batch_id = b.id);
  perform snapshot_batch_cellar_steps(b.id)
  from batches b
  where b.status = 'planned'
    and not exists (select 1 from batch_cellar_steps s where s.batch_id = b.id);
  return v_n;
end;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: batch_cellar_steps; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_cellar_steps (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    recipe_cellar_step_id bigint,
    sort_order integer NOT NULL,
    tag_id bigint NOT NULL,
    title text NOT NULL,
    description text,
    trigger_type text NOT NULL,
    trigger_value numeric,
    trigger_tol numeric,
    planned_day numeric,
    recipe_ingredient_ids bigint[] DEFAULT '{}'::bigint[] NOT NULL,
    starts_lagering boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    batch_ingredient_ids bigint[] DEFAULT '{}'::bigint[] NOT NULL,
    CONSTRAINT batch_cellar_steps_trigger_type_check CHECK ((trigger_type = ANY (ARRAY['extract'::text, 'day'::text, 'after_previous'::text, 'temperature'::text])))
);


--
-- Name: COLUMN batch_cellar_steps.batch_ingredient_ids; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.batch_cellar_steps.batch_ingredient_ids IS 'Batch lines (batch_ingredients.id) of this step that are not in the recipe, e.g. a cellar addition added on the batch. Recipe lines stay in recipe_ingredient_ids.';


--
-- Name: batch_cellar_step_lines_gone(public.batch_cellar_steps); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.batch_cellar_step_lines_gone(p_step public.batch_cellar_steps) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: batch_hbts_release_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.batch_hbts_release_guard() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if coalesce(current_setting('jerp.lab_release', true), '') = 'on' then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.released_at := null;
    new.released_by := null;
  elsif new.released_at is distinct from old.released_at or new.released_by is distinct from old.released_by then
    raise exception 'An HBT is released by Lab, in the Quality tab of the batch report';
  end if;
  return new;
end;
$$;


--
-- Name: batch_ingredients_sync_cellar_steps(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.batch_ingredients_sync_cellar_steps() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: batches_cellar_additions_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.batches_cellar_additions_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_open text;
begin
  if new.lots_from_stock and new.cellar_additions_done and not coalesce(old.cellar_additions_done, false) then
    select string_agg(coalesce(i.name, '?'), ', ' order by bi.addition_type desc, bi.sort_order, bi.id) into v_open
      from public.batch_ingredients bi
      left join public.ingredients i on i.id = bi.ingredient_id
     where bi.batch_id = new.id and not coalesce(bi.is_removed, false)
       and bi.addition_type in ('cellar_addition', 'yeast')
       and coalesce(bi.quantity, 0) <> 0
       and coalesce((select sum(m.quantity) from public.stock_movements m where m.batch_ingredient_id = bi.id), 0) <= 0;
    if v_open is not null then
      raise exception 'Cellar adds are not complete: no lot yet for %.', v_open;
    end if;
  end if;
  return new;
end;
$$;


--
-- Name: batches_order_picking_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.batches_order_picking_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_open text;
begin
  if new.lots_from_stock and new.order_picking_completed_at is not null and old.order_picking_completed_at is null then
    select string_agg(coalesce(i.name, '?'), ', ' order by bi.sort_order, bi.id) into v_open
      from public.batch_ingredients bi
      left join public.ingredients i on i.id = bi.ingredient_id
     where bi.batch_id = new.id and not coalesce(bi.is_removed, false)
       and bi.addition_type in ('malt', 'boil_hop', 'brewhouse_addition', 'dry_hop')
       and coalesce(bi.quantity, 0) <> 0
       and coalesce((select sum(m.quantity) from public.stock_movements m
                      where m.batch_ingredient_id = bi.id and m.source = 'order_picking'), 0) <= 0;
    if v_open is not null then
      raise exception 'Order picking is not complete: no lot yet for %.', v_open;
    end if;
  end if;
  return new;
end;
$$;


--
-- Name: book_addition_lots(bigint, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.book_addition_lots(p_batch_id bigint, p_lots jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if not public.can_edit('batches') then raise exception 'No edit rights on batches.'; end if;
  if jsonb_array_length(coalesce(p_lots, '[]'::jsonb)) = 0 then raise exception 'Choose a lot.'; end if;
  perform public.book_addition_lots_internal(p_batch_id, p_lots, null, null);
end;
$$;


--
-- Name: book_addition_lots_internal(bigint, jsonb, bigint, bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.book_addition_lots_internal(p_batch_id bigint, p_lots jsonb, p_dosing_check_id bigint, p_log_entry_tag_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_item jsonb;
  v_line public.batch_ingredients;
  v_q numeric;
  v_from_stock boolean;
begin
  select coalesce(lots_from_stock, false) into v_from_stock from public.batches where id = p_batch_id;
  for v_item in select * from jsonb_array_elements(coalesce(p_lots, '[]'::jsonb)) loop
    select * into v_line from public.batch_ingredients where id = (v_item->>'batch_ingredient_id')::bigint;
    if v_line.id is null or v_line.batch_id <> p_batch_id then
      raise exception 'This addition line is not on this batch.';
    end if;
    if not (v_line.addition_type in ('cellar_addition', 'yeast')
            or (v_line.addition_type = 'dry_hop' and not v_from_stock)) then
      raise exception 'Only yeast and cellar additions are booked here.';
    end if;
    v_q := (v_item->>'quantity')::numeric;
    if v_q is null or v_q <= 0 then
      raise exception 'Enter an amount above 0 for every lot.';
    end if;
    insert into public.stock_movements (lot_id, movement_type, quantity, batch_id, batch_ingredient_id, source, reason,
                                        dosing_check_id, log_entry_tag_id, created_by)
    values ((v_item->>'lot_id')::bigint, 'consumption', v_q, p_batch_id, v_line.id, 'addition', 'normal',
            p_dosing_check_id, p_log_entry_tag_id, auth.uid());
  end loop;
end;
$$;


--
-- Name: can_delete(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_delete(p_module_key text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select is_admin() or exists (
    select 1 from role_permissions rp
    where rp.role_id = current_role_id() and rp.module_key = p_module_key and rp.can_delete
  );
$$;


--
-- Name: can_edit(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_edit(p_module_key text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select is_admin() or exists (
    select 1 from role_permissions rp
    where rp.role_id = current_role_id() and rp.module_key = p_module_key and rp.can_edit
  );
$$;


--
-- Name: can_view(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_view(p_module_key text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select is_admin() or exists (
    select 1 from role_permissions rp
    where rp.role_id = current_role_id() and rp.module_key = p_module_key and rp.can_view
  );
$$;


--
-- Name: check_ingredient_mdrank_codes(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_ingredient_mdrank_codes() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_code text;
  v_other text;
begin
  if new.version_status <> 'current' then
    return new;
  end if;
  foreach v_code in array array_remove(array[new.mdrank_code, new.mdrank_code_2], null) loop
    select i.name into v_other
    from public.ingredients i
    where i.version_status = 'current'
      and i.ingredient_group_id is distinct from new.ingredient_group_id
      and i.id <> new.id
      and v_code in (i.mdrank_code, i.mdrank_code_2)
    limit 1;
    if found then
      raise exception 'MDrank code % is already on another ingredient (%).', v_code, v_other
        using errcode = 'unique_violation';
    end if;
  end loop;
  return new;
end;
$$;


--
-- Name: coa_reset_qa_review(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.coa_reset_qa_review() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_lot bigint := coalesce(new.lot_id, old.lot_id);
begin
  if v_lot is null then
    return coalesce(new, old);
  end if;
  perform set_config('jopen.qa_review', 'on', true);
  update lots set qa_status = null, qa_reviewed_by = null, qa_reviewed_at = null, qa_note = null
  where id = v_lot and qa_status is not null;
  perform set_config('jopen.qa_review', 'off', true);
  return coalesce(new, old);
end;
$$;


--
-- Name: convert_quantity(numeric, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.convert_quantity(q numeric, p_from text, p_to text) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'public'
    AS $$
  select case
    when p_from = p_to then q
    when p_from = 'g' and p_to = 'kg' then q / 1000
    when p_from = 'kg' and p_to = 'g' then q * 1000
    when p_from = 'ml' and p_to = 'l' then q / 1000
    when p_from = 'l' and p_to = 'ml' then q * 1000
  end;
$$;


--
-- Name: create_ingredient_major_version(bigint, jsonb, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_ingredient_major_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text) RETURNS bigint
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $_$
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
$_$;


--
-- Name: create_ingredient_minor_version(bigint, jsonb, text, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_ingredient_minor_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text, p_expected_minor integer) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $_$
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
$_$;


--
-- Name: current_role_id(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.current_role_id() RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select role_id from users where id = auth.uid() and is_active and mfa_satisfied();
$$;


--
-- Name: edit_lock_module(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.edit_lock_module(p_type text) RETURNS text
    LANGUAGE sql IMMUTABLE
    AS $$
  select case p_type when 'recipe' then 'recipes' when 'ingredient' then 'ingredients' end
$$;


--
-- Name: edit_lock_ttl(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.edit_lock_ttl() RETURNS interval
    LANGUAGE sql IMMUTABLE
    AS $$ select interval '10 minutes' $$;


--
-- Name: filling_sessions_block_check(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.filling_sessions_block_check() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_reason text;
  v_tank text;
begin
  if new.batch_hbt_id is null
     or (tg_op = 'UPDATE' and new.batch_hbt_id is not distinct from old.batch_hbt_id)
     or public.lab_hbt_state(new.batch_hbt_id) <> 'blocked' then
    return new;
  end if;
  select d.reason into v_reason from public.lab_hbt_decisions d
   where d.batch_hbt_id = new.batch_hbt_id order by d.id desc limit 1;
  select t.code into v_tank from public.batch_hbts h join public.tanks t on t.id = h.tank_id where h.id = new.batch_hbt_id;
  raise exception 'HBT % is blocked by Lab (%): filling cannot start', coalesce(v_tank, new.batch_hbt_id::text), v_reason;
end;
$$;


--
-- Name: generate_recipe_cellar_steps(bigint, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.generate_recipe_cellar_steps(p_recipe_id bigint, p_reset_order boolean DEFAULT false) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $_$
declare
  v_ferm      recipe_fermentation%rowtype;
  v_ps        recipe_process_steps%rowtype;
  v_spec      recipe_specs%rowtype;
  v_lag_temp  numeric;
  v_lag_label text;
  v_part      record;
  v_cold      record;
  v_line      record;
  v_n         integer := 0;
  v_count     integer;
  v_cooled    boolean := false;   -- a cooling step is already planned
  v_cold_hop  boolean := false;   -- a cold dry hop comes before the lagering cooling
  v_tag       text;               -- tag of the part (Settings › Cellar plan)
begin
  -- auth.uid() is empty only for the migration owner (backfill below).
  if auth.uid() is not null and not can_edit('recipes') then
    raise exception 'no edit rights on recipes' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtext('generate_recipe_cellar_steps'), p_recipe_id::integer);

  select * into v_ferm from recipe_fermentation where recipe_id = p_recipe_id;
  select * into v_ps from recipe_process_steps where recipe_id = p_recipe_id;
  select * into v_spec from recipe_specs where recipe_id = p_recipe_id;
  v_lag_temp := v_ferm.lagering_temp;
  -- 0 °P final extract / warm dry hop extract means "not filled in".
  v_spec.final_extract := nullif(v_spec.final_extract, 0);
  v_ferm.dry_hop_warm_extract_1 := nullif(v_ferm.dry_hop_warm_extract_1, 0);
  v_lag_label := coalesce(v_lag_temp::float8 || ' °C', 'lagering temperature');

  create temporary table if not exists _gen_steps (
    n integer, generated_key text, tag_code text, title text, description text,
    trigger_type text, trigger_value numeric, trigger_tol numeric, planned_day numeric,
    recipe_ingredient_ids bigint[], starts_lagering boolean
  ) on commit drop;

  for v_part in select * from cellar_plan_parts where shows_on = 'cellar_plan' order by sort_order, id loop
    select t.code into v_tag from cellar_action_tags t where t.id = v_part.tag_id;

    if v_part.kind = 'dry_warm' then
      if exists (select 1 from recipe_ingredients where recipe_id = p_recipe_id and addition_type = 'dry_hop'
                 and lower(btrim(timing)) like 'warm%') then
        v_n := v_n + 1;
        insert into _gen_steps
        select v_n, 'dry_warm', v_tag, 'Dry warm',
               nullif(concat_ws(' · ',
                 case when v_ferm.dry_hop_warm_temp is not null then 'at ' || v_ferm.dry_hop_warm_temp::float8 || ' °C' end,
                 nullif(btrim(v_ps.dry_hop_method_warm), ''), nullif(btrim(v_ps.dry_hop_comment_warm), '')), ''),
               case when v_ferm.dry_hop_warm_extract_1 is not null then 'extract'
                    when v_ps.dry_hop_1_day is not null then 'day' else 'after_previous' end,
               v_ferm.dry_hop_warm_extract_1,
               case when v_ferm.dry_hop_warm_extract_1 is not null then tolerance_value(v_ferm.dry_hop_warm_extract_1_tol) end,
               v_ps.dry_hop_1_day,
               array(select id from recipe_ingredients where recipe_id = p_recipe_id and addition_type = 'dry_hop'
                     and lower(btrim(timing)) like 'warm%' order by sort_order, id),
               false;
      end if;

    elsif v_part.kind = 'cold_dry_hop' then
      -- Per cold dry hop temperature above the lagering temperature (warmest
      -- first): cool, then dry hop.
      for v_cold in
        select (substring(lower(btrim(timing)) from '^cold_(-?[0-9]+(?:\.[0-9]+)?)$'))::numeric as temp,
               array_agg(id order by sort_order, id) as ids
        from recipe_ingredients
        where recipe_id = p_recipe_id and addition_type = 'dry_hop' and lower(btrim(timing)) ~ '^cold_-?[0-9]'
        group by 1
        having v_lag_temp is null or (substring(lower(btrim(timing)) from '^cold_(-?[0-9]+(?:\.[0-9]+)?)$'))::numeric > v_lag_temp
        order by 1 desc
      loop
        v_n := v_n + 1;
        insert into _gen_steps values (v_n, 'cooling_dry_hop:' || v_cold.temp::float8, v_tag,
          'Cooling to ' || v_cold.temp::float8 || ' °C', null,
          case when v_cooled or v_spec.final_extract is null then 'after_previous' else 'extract' end,
          case when v_cooled then null else v_spec.final_extract end,
          case when v_cooled then null else tolerance_value(v_spec.final_extract_tol) end,
          null, '{}', false);
        v_n := v_n + 1;
        insert into _gen_steps values (v_n, 'dry_hop:' || v_cold.temp::float8, 'dryhopping',
          'Dryhopping @' || v_cold.temp::float8 || ' °C',
          nullif(concat_ws(' · ', nullif(btrim(v_ps.dry_hop_method_16c), ''), nullif(btrim(v_ps.dry_hop_comment_16c), '')), ''),
          'after_previous', null, null, null, v_cold.ids, false);
        v_cooled := true;
        v_cold_hop := true;
      end loop;
      -- Dry hops without a timing: shown here so they are not forgotten.
      if exists (select 1 from recipe_ingredients where recipe_id = p_recipe_id and addition_type = 'dry_hop'
                 and nullif(btrim(timing), '') is null) then
        v_n := v_n + 1;
        insert into _gen_steps
        select v_n, 'dry_hop:unset', 'dryhopping', 'Dryhopping', 'Timing not set in the recipe',
               'after_previous', null, null, null,
               array(select id from recipe_ingredients where recipe_id = p_recipe_id and addition_type = 'dry_hop'
                     and nullif(btrim(timing), '') is null order by sort_order, id),
               false;
        v_cold_hop := true;
      end if;

    elsif v_part.kind = 'cooling_lagering' then
      v_n := v_n + 1;
      insert into _gen_steps values (v_n, 'cooling_lagering', v_tag, 'Cooling to ' || v_lag_label,
        nullif(concat_ws(' · ', 'Lagering temperature from recipe',
          case when v_ferm.lagering_time is not null then v_ferm.lagering_time::float8 || ' days' end,
          case when v_cold_hop then 'cool < 24 h after the dry hop' end), ''),
        case when v_cooled or v_spec.final_extract is null then 'after_previous' else 'extract' end,
        case when v_cooled then null else v_spec.final_extract end,
        case when v_cooled then null else tolerance_value(v_spec.final_extract_tol) end,
        null, '{}', true);
      v_cooled := true;

    elsif v_part.kind = 'sample_lab' then
      v_n := v_n + 1;
      insert into _gen_steps values (v_n, 'sample_lab', v_tag, 'Anton Paar sample', 'Always after cooling',
        'after_previous', null, null, null, '{}', false);

    elsif v_part.kind = 'dry_hop_at_lagering' then
      -- Cold dry hop at or below the lagering temperature (e.g. cold_2 with
      -- lagering at 2 °C).
      for v_cold in
        select (substring(lower(btrim(timing)) from '^cold_(-?[0-9]+(?:\.[0-9]+)?)$'))::numeric as temp,
               array_agg(id order by sort_order, id) as ids
        from recipe_ingredients
        where recipe_id = p_recipe_id and addition_type = 'dry_hop' and lower(btrim(timing)) ~ '^cold_-?[0-9]'
        group by 1
        having v_lag_temp is not null and (substring(lower(btrim(timing)) from '^cold_(-?[0-9]+(?:\.[0-9]+)?)$'))::numeric <= v_lag_temp
        order by 1 desc
      loop
        v_n := v_n + 1;
        insert into _gen_steps values (v_n, 'dry_hop:' || v_cold.temp::float8, v_tag,
          'Dryhopping @' || v_cold.temp::float8 || ' °C',
          nullif(concat_ws(' · ', nullif(btrim(v_ps.dry_hop_method_16c), ''), nullif(btrim(v_ps.dry_hop_comment_16c), '')), ''),
          'after_previous', null, null, null, v_cold.ids, false);
      end loop;

    else
      -- A timing value of cellar additions: one step per line with it.
      for v_line in
        select ri.id, coalesce(i.name, nullif(btrim(ri.note), ''), 'cellar addition') as name, ri.note
        from recipe_ingredients ri left join ingredients i on i.id = ri.ingredient_id
        where ri.recipe_id = p_recipe_id and ri.addition_type = 'cellar_addition'
          and lower(btrim(ri.timing)) = v_part.code
        order by ri.sort_order, ri.id
      loop
        v_n := v_n + 1;
        insert into _gen_steps values (v_n, 'addition:' || v_line.id, v_tag, 'Addition · ' || v_line.name,
          nullif(concat_ws(' · ', case when not v_part.on_addition_day then lower(left(v_part.label, 1)) || substr(v_part.label, 2) end,
                                  nullif(btrim(v_line.note), '')), ''),
          case when v_part.on_addition_day and v_ps.cellar_addition_day is not null then 'day' else 'after_previous' end,
          null, null,
          case when v_part.on_addition_day then v_ps.cellar_addition_day end,
          array[v_line.id], false);
      end loop;
    end if;
  end loop;

  -- Cellar additions with a timing that is not a value in Settings (or none):
  -- at the end, to check in the recipe.
  for v_line in
    select ri.id, coalesce(i.name, nullif(btrim(ri.note), ''), 'cellar addition') as name, ri.note
    from recipe_ingredients ri left join ingredients i on i.id = ri.ingredient_id
    where ri.recipe_id = p_recipe_id and ri.addition_type = 'cellar_addition'
      and not exists (select 1 from cellar_plan_parts p where p.kind = 'addition_timing' and p.code = lower(btrim(ri.timing)))
    order by ri.sort_order, ri.id
  loop
    v_n := v_n + 1;
    insert into _gen_steps values (v_n, 'addition:' || v_line.id, 'addition', 'Addition · ' || v_line.name,
      nullif(concat_ws(' · ', 'timing to check in the recipe', nullif(btrim(v_line.note), '')), ''),
      case when v_ps.cellar_addition_day is not null then 'day' else 'after_previous' end,
      null, null, v_ps.cellar_addition_day, array[v_line.id], false);
  end loop;

  -- Apply: generated rows take the new content (their place in the plan is
  -- kept, it may have been moved by hand); rows changed by hand only get
  -- their linked lines refreshed; generated rows not asked for go.
  delete from recipe_cellar_steps s
  where s.recipe_id = p_recipe_id and s.is_generated
    and not exists (select 1 from _gen_steps g where g.generated_key = s.generated_key);

  update recipe_cellar_steps s
  set tag_id = t.id, title = g.title, description = g.description, trigger_type = g.trigger_type,
      trigger_value = g.trigger_value, trigger_tol = g.trigger_tol, planned_day = g.planned_day,
      recipe_ingredient_ids = g.recipe_ingredient_ids, starts_lagering = g.starts_lagering,
      updated_by = auth.uid()
  from _gen_steps g join cellar_action_tags t on t.code = g.tag_code
  where s.recipe_id = p_recipe_id and s.is_generated and s.generated_key = g.generated_key
    and (s.tag_id, s.title, s.description, s.trigger_type, s.trigger_value, s.trigger_tol, s.planned_day,
         s.recipe_ingredient_ids, s.starts_lagering)
        is distinct from
        (t.id, g.title, g.description, g.trigger_type, g.trigger_value, g.trigger_tol, g.planned_day,
         g.recipe_ingredient_ids, g.starts_lagering);

  update recipe_cellar_steps s
  set recipe_ingredient_ids = g.recipe_ingredient_ids, updated_by = auth.uid()
  from _gen_steps g
  where s.recipe_id = p_recipe_id and not s.is_generated and s.generated_key = g.generated_key
    and s.recipe_ingredient_ids is distinct from g.recipe_ingredient_ids;

  -- New generated steps go right after the step generated before them.
  insert into recipe_cellar_steps (recipe_id, sort_order, tag_id, title, description, trigger_type,
    trigger_value, trigger_tol, planned_day, recipe_ingredient_ids, starts_lagering, is_generated, generated_key)
  select p_recipe_id,
         coalesce((select max(s.sort_order) from recipe_cellar_steps s join _gen_steps p on p.generated_key = s.generated_key
                   where s.recipe_id = p_recipe_id and p.n < g.n), 0) + 1,
         t.id, g.title, g.description, g.trigger_type, g.trigger_value, g.trigger_tol, g.planned_day,
         g.recipe_ingredient_ids, g.starts_lagering, true, g.generated_key
  from _gen_steps g join cellar_action_tags t on t.code = g.tag_code
  where not exists (select 1 from recipe_cellar_steps s where s.recipe_id = p_recipe_id and s.generated_key = g.generated_key)
  order by g.n;

  -- Renumber 10, 20, 30 … in the resulting order. With p_reset_order a step
  -- with a generated key takes its place in the generated order; any other
  -- step stays right after the keyed step it followed.
  update recipe_cellar_steps s
  set sort_order = o.rn * 10
  from (
    select x.id, row_number() over (
             order by case when p_reset_order then coalesce(x.n, x.anchor_n) else 0 end,
                      case when p_reset_order and x.n is null then 1 else 0 end, x.sort_order, x.id) as rn
    from (
      select s2.id, s2.sort_order, g.n,
             coalesce((select max(g3.n) from recipe_cellar_steps s3 join _gen_steps g3 on g3.generated_key = s3.generated_key
                       where s3.recipe_id = p_recipe_id
                         and (s3.sort_order < s2.sort_order or (s3.sort_order = s2.sort_order and s3.id < s2.id))), 0) as anchor_n
      from recipe_cellar_steps s2
      left join _gen_steps g on g.generated_key = s2.generated_key
      where s2.recipe_id = p_recipe_id
    ) x
  ) o
  where s.id = o.id and s.sort_order <> o.rn * 10;

  drop table _gen_steps;   -- the next call may run as another role
  select count(*) into v_count from recipe_cellar_steps where recipe_id = p_recipe_id;
  return v_count;
end;
$_$;


--
-- Name: is_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select exists (
    select 1 from users u join roles r on r.id = u.role_id
    where u.id = auth.uid() and u.is_active and r.name = 'admin'
  ) and mfa_satisfied();
$$;


--
-- Name: lab_hbt_decide(bigint, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_hbt_decide(p_batch_hbt_id bigint, p_decision text, p_reason text DEFAULT NULL::text) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_batch_id bigint;
  v_state text;
  v_reason text := nullif(btrim(p_reason), '');
  v_id bigint;
begin
  if not public.can_edit('lab') then
    raise exception 'Only Lab can release or block an HBT';
  end if;
  if p_decision not in ('released', 'blocked', 'withdrawn') then
    raise exception 'Unknown decision %', p_decision;
  end if;
  select batch_id into v_batch_id from public.batch_hbts where id = p_batch_hbt_id for update;
  if v_batch_id is null then
    raise exception 'HBT % does not exist', p_batch_hbt_id;
  end if;
  v_state := public.lab_hbt_state(p_batch_hbt_id);
  if p_decision = v_state then
    raise exception 'This HBT is already %', p_decision;
  end if;
  if p_decision = 'withdrawn' and v_state = 'waiting' then
    raise exception 'This HBT has no release or block to withdraw';
  end if;
  if v_reason is null and (p_decision <> 'released' or v_state = 'blocked') then
    raise exception 'Give a reason';
  end if;

  insert into public.lab_hbt_decisions (batch_id, batch_hbt_id, decision, reason)
  values (v_batch_id, p_batch_hbt_id, p_decision, v_reason)
  returning id into v_id;

  -- released_at follows the release; the guard below lets only this through
  perform set_config('jerp.lab_release', 'on', true);
  update public.batch_hbts
     set released_at = case when p_decision = 'released' then now() end,
         released_by = case when p_decision = 'released' then auth.uid() end
   where id = p_batch_hbt_id;
  perform set_config('jerp.lab_release', 'off', true);
  return v_id;
end;
$$;


--
-- Name: lab_hbt_state(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_hbt_state(p_batch_hbt_id bigint) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce((
    select case when d.decision = 'withdrawn' then 'waiting' else d.decision end
    from public.lab_hbt_decisions d
    where d.batch_hbt_id = p_batch_hbt_id
    order by d.id desc
    limit 1), 'waiting');
$$;


--
-- Name: lab_import_samples(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_import_samples(p_samples jsonb) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  s jsonb;
  v_id bigint;
  n integer := 0;
begin
  for s in select value from jsonb_array_elements(p_samples) loop
    v_id := null;
    insert into public.lab_samples (sample_type, batch_id, stage, tank_id, package_type, location_note, sampled_at, source, import_ref)
    select x.sample_type, x.batch_id, x.stage, x.tank_id, x.package_type, x.location_note, x.sampled_at, 'import', x.import_ref
    from jsonb_populate_record(null::public.lab_samples, s->'sample') x
    on conflict (import_ref) do nothing
    returning id into v_id;
    if v_id is null then continue; end if;
    insert into public.lab_results (sample_id, parameter_id, value_number, value_bool, target, tl_low, cl_low, cl_high, tl_high, comment, measured_at)
    select v_id, r.parameter_id, r.value_number, r.value_bool, r.target, r.tl_low, r.cl_low, r.cl_high, r.tl_high, r.comment, r.measured_at
    from jsonb_populate_recordset(null::public.lab_results, s->'results') r;
    n := n + 1;
  end loop;
  return n;
end $$;


--
-- Name: lab_judge(text, numeric, boolean, numeric, numeric, numeric, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_judge(p_value_type text, p_value_number numeric, p_value_bool boolean, p_tl_low numeric, p_cl_low numeric, p_cl_high numeric, p_tl_high numeric) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select case
    when p_value_type = 'number' then case
      when p_value_number is null then 'no_value'
      when coalesce(p_tl_low, p_cl_low, p_cl_high, p_tl_high) is null then 'no_spec'
      when p_value_number < p_tl_low or p_value_number > p_tl_high then 'out_of_spec'
      when p_value_number < p_cl_low or p_value_number > p_cl_high then 'warning'
      else 'in_spec' end
    when p_value_type = 'presence' then case
      when p_value_bool is null then 'no_value'
      when p_tl_high is null then 'no_spec'
      when p_value_bool and p_tl_high = 0 then 'out_of_spec'
      else 'in_spec' end
    when p_value_type = 'pass_fail' then case
      when p_value_bool is null then 'no_value'
      when p_value_bool then 'in_spec'
      else 'out_of_spec' end
    else 'no_spec'  -- text values are not judged
  end;
$$;


--
-- Name: lab_micro_delete_round(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_micro_delete_round(p_round_id bigint) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_controls bigint[];
begin
  if exists (select 1 from public.lab_micro_plates p join public.lab_results r on r.sample_id = p.sample_id
             where p.round_id = p_round_id and (r.colony_count is not null or r.value_number is not null or r.value_bool is not null)) then
    raise exception 'This round has counts already: it cannot be undone';
  end if;
  select array_agg(sample_id) into v_controls from public.lab_micro_plates where round_id = p_round_id and position in (0, 6);
  delete from public.lab_micro_rounds where id = p_round_id;
  if not found then
    raise exception 'Micro round % not found', p_round_id;
  end if;
  delete from public.lab_samples where id = any(v_controls);
end;
$$;


--
-- Name: lab_micro_start_round(date, jsonb, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_micro_start_round(p_plated_on date, p_samples jsonb, p_read_on date DEFAULT NULL::date) RETURNS bigint
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_round_id bigint;
  v_round_no smallint;
  v_pos smallint := 0;
  v_all bigint[] := '{}';
  v_ids bigint[];
  s jsonb;
  v_sample public.lab_samples;
  v_control_id bigint;
begin
  if jsonb_typeof(p_samples) <> 'array' or jsonb_array_length(p_samples) not between 1 and 5 then
    raise exception 'A round holds 1 to 5 samples';
  end if;
  -- the lowest free round of the day (an undone round frees its number)
  select min(n) into v_round_no from generate_series(1, 4) n
   where not exists (select 1 from public.lab_micro_rounds where plated_on = p_plated_on and round_no = n);
  if v_round_no is null then
    raise exception 'At most 4 rounds a day: % already has 4', to_char(p_plated_on, 'DD-MM-YYYY');
  end if;
  insert into public.lab_micro_rounds (plated_on, round_no, read_on)
  values (p_plated_on, v_round_no, coalesce(p_read_on, p_plated_on + 5))
  returning id into v_round_id;

  for s in select * from jsonb_array_elements(p_samples) loop
    v_pos := v_pos + 1;
    select * into v_sample from public.lab_samples where id = (s->>'sample_id')::bigint;
    if not found then
      raise exception 'Sample % not found', s->>'sample_id';
    end if;
    if exists (select 1 from public.lab_micro_plates where sample_id = v_sample.id) then
      raise exception 'Sample % is already plated', v_sample.id;
    end if;
    select coalesce(array_agg(x::bigint), '{}') into v_ids from jsonb_array_elements_text(s->'parameter_ids') x;
    if not exists (select 1 from public.lab_parameters where id = any(v_ids) and category = 'micro') then
      raise exception 'Choose at least one agar for sample %', v_sample.id;
    end if;
    delete from public.lab_results r using public.lab_parameters p
     where r.sample_id = v_sample.id and p.id = r.parameter_id and p.category = 'micro'
       and r.parameter_id <> all(v_ids)
       and r.value_number is null and r.value_bool is null and r.colony_count is null;
    insert into public.lab_results (sample_id, parameter_id)
    select v_sample.id, p.id from public.lab_parameters p where p.id = any(v_ids) and p.category = 'micro'
    on conflict (sample_id, parameter_id) do nothing;
    insert into public.lab_micro_plates (round_id, position, sample_id, volume_ml)
    values (v_round_id, v_pos, v_sample.id, coalesce((s->>'volume_ml')::numeric, 50));
    v_all := v_all || v_ids;
  end loop;

  -- The two control plates, on every agar of the round; limit 0.
  for v_pos in select unnest(array[0, 6]) loop
    insert into public.lab_samples (sample_type, location_note, sampled_at)
    values (case v_pos when 0 then 'flow_cabinet' else 'negative_control' end,
            case v_pos when 0 then 'Flow cabinet' else 'Sterile water' end
              || ' · round ' || v_round_no || ' · ' || to_char(p_plated_on, 'DD-MM-YYYY'),
            now())
    returning id into v_control_id;
    insert into public.lab_micro_plates (round_id, position, sample_id, volume_ml)
    values (v_round_id, v_pos, v_control_id, case v_pos when 0 then null else 100 end);
    insert into public.lab_results (sample_id, parameter_id, tl_high)
    select v_control_id, p.id, 0
    from public.lab_parameters p where p.id = any(v_all) and p.category = 'micro';
  end loop;
  return v_round_id;
end;
$$;


--
-- Name: lab_request_taken(bigint, timestamp with time zone, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_request_taken(p_request_id bigint, p_sampled_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_comment text DEFAULT NULL::text) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  r public.lab_requests;
  v_sample_id bigint;
begin
  if not ((select public.can_edit('batches')) or (select public.can_edit('lab'))) then
    raise exception 'Not allowed to mark a lab request as taken' using errcode = '42501';
  end if;
  update public.lab_requests
     set status = 'taken', taken_at = now(), taken_by = auth.uid()
   where id = p_request_id and status = 'open'
  returning * into r;
  if not found then
    raise exception 'Lab request % is not open', p_request_id;
  end if;
  insert into public.lab_samples (sample_type, batch_id, stage, tank_id, batch_hbt_id, package_type, location_note,
                                  sampled_at, lab_request_id, source, comment)
  values ('beer', r.batch_id, r.stage, r.tank_id, r.batch_hbt_id, r.package_type, r.sample_point,
          least(coalesce(p_sampled_at, now()), now()), r.id, 'request', nullif(btrim(coalesce(p_comment, '')), ''))
  returning id into v_sample_id;
  insert into public.lab_results (sample_id, parameter_id)
  select v_sample_id, rp.parameter_id from public.lab_request_parameters rp where rp.request_id = r.id;
  return v_sample_id;
end;
$$;


--
-- Name: lab_results_audit(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_results_audit() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_old jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  v_new jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
begin
  if tg_op = 'UPDATE' and v_old = v_new then
    return null;
  end if;
  insert into public.batch_audit_log (batch_id, table_name, row_id, action, old_data, new_data)
  select s.batch_id, tg_table_name, coalesce(new.id, old.id)::text, lower(tg_op), v_old, v_new
  from (select 1) x
  left join public.lab_samples s on s.id = coalesce(new.sample_id, old.sample_id);
  return null;
end;
$$;


--
-- Name: lab_results_colony_count(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_results_colony_count() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_volume numeric;
  v_plated boolean;
begin
  if new.colony_count is null then
    if tg_op = 'UPDATE' and old.colony_count is not null then
      new.value_number := null;   -- count cleared: the value goes with it
    end if;
    return new;
  end if;
  select true, p.volume_ml into v_plated, v_volume from public.lab_micro_plates p where p.sample_id = new.sample_id;
  if v_plated is null then
    raise exception 'A colony count needs the sample to be plated in a micro round';
  end if;
  new.value_number := case when v_volume is null then new.colony_count
                           else least(100, round(new.colony_count * 100.0 / v_volume)) end;
  return new;
end;
$$;


--
-- Name: lab_results_prepare(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_results_prepare() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: lab_spec_limits(bigint, text, bigint, text, smallint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_spec_limits(p_parameter_id bigint, p_stage text, p_recipe_id bigint, p_package_type text DEFAULT NULL::text, p_beer_group smallint DEFAULT NULL::smallint) RETURNS TABLE(rule_id bigint, target numeric, tl_low numeric, cl_low numeric, cl_high numeric, tl_high numeric)
    LANGUAGE sql STABLE
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
$$;


--
-- Name: lab_spec_rules_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_spec_rules_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  insert into public.lab_spec_rules_history (rule_id, changed_by, action, old_values, new_values)
  values (coalesce(new.id, old.id), auth.uid(), lower(tg_op),
          case when tg_op <> 'INSERT' then to_jsonb(old) - 'updated_at' - 'updated_by' end,
          case when tg_op <> 'DELETE' then to_jsonb(new) - 'updated_at' - 'updated_by' end);
  return null;
end;
$$;


--
-- Name: lab_stamp(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lab_stamp() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end;
$$;


--
-- Name: list_edit_locks(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.list_edit_locks(p_type text) RETURNS TABLE(entity_key uuid, holder text, since timestamp with time zone, is_mine boolean)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select l.entity_key, u.name, l.locked_at, l.user_id = auth.uid()
  from public.edit_locks l
  join public.users u on u.id = l.user_id
  where l.entity_type = p_type
    and l.heartbeat_at >= now() - edit_lock_ttl()
    and can_view(edit_lock_module(p_type));
$$;


--
-- Name: log_batch_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.log_batch_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_old    jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  v_new    jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
  v_row    jsonb := coalesce(v_new, v_old);
  v_row_id text;
begin
  if tg_op = 'UPDATE' and v_old = v_new then
    return null;
  end if;

  if tg_nargs = 0 then
    v_row_id := v_row ->> 'id';
  else
    select string_agg(v_row ->> k, ':' order by ord)
    into v_row_id
    from unnest(tg_argv) with ordinality as a(k, ord);
  end if;

  insert into batch_audit_log (batch_id, table_name, row_id, action, old_data, new_data)
  values (
    -- the batches row is its own batch (security phase 6)
    coalesce((v_row ->> 'batch_id')::bigint,
             case when tg_table_name = 'batches' then (v_row ->> 'id')::bigint end),
    tg_table_name, v_row_id, lower(tg_op), v_old, v_new);

  return null;
end;
$$;


--
-- Name: log_brew_planning_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.log_brew_planning_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if (TG_OP = 'INSERT') then
    insert into brew_planning_history (brew_planning_id, action, after, updated_by)
    values (new.id, 'created', to_jsonb(new), auth.uid());
    return new;
  elsif (TG_OP = 'UPDATE') then
    insert into brew_planning_history (brew_planning_id, action, before, after, updated_by)
    values (new.id, 'updated', to_jsonb(old), to_jsonb(new), auth.uid());
    return new;
  elsif (TG_OP = 'DELETE') then
    insert into brew_planning_history (brew_planning_id, action, before, updated_by)
    values (old.id, 'deleted', to_jsonb(old), auth.uid());
    return old;
  end if;
  return null;
end;
$$;


--
-- Name: log_inventory_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.log_inventory_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_old jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  v_new jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
begin
  if tg_op = 'UPDATE' and v_old = v_new then
    return null;
  end if;
  insert into inventory_audit_log (table_name, row_id, action, old_data, new_data)
  values (tg_table_name, coalesce(v_new, v_old) ->> 'id', lower(tg_op), v_old, v_new);
  return null;
end;
$$;


--
-- Name: lots_guard_qa(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lots_guard_qa() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if coalesce(current_setting('jopen.qa_review', true), '') = 'on' then
    return new;
  end if;
  if tg_op = 'INSERT' then
    if new.qa_status is not null or new.qa_reviewed_by is not null or new.qa_reviewed_at is not null or new.qa_note is not null then
      raise exception 'QA review fields are set by QA sign-off only';
    end if;
  elsif (new.qa_status, new.qa_reviewed_by, new.qa_reviewed_at, new.qa_note)
        is distinct from (old.qa_status, old.qa_reviewed_by, old.qa_reviewed_at, old.qa_note) then
    raise exception 'QA review fields are set by QA sign-off only';
  end if;
  return new;
end;
$$;


--
-- Name: lots_pick_contract_line(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.lots_pick_contract_line() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  line_unit text;
begin
  if tg_op = 'INSERT' then
    if new.contract_line_id is null and new.supplier is not null then
      new.contract_line_id := pick_contract_line(new.supplier, new.ingredient_id,
        coalesce(new.order_date, new.received_date), new.unit);
    end if;
    return new;
  end if;

  -- UPDATE
  if old.contract_line_id is null and old.created_at < timestamptz '2026-11-10' then
    return new;
  end if;
  if new.contract_line_id is not null then
    select unit into line_unit from contract_lines where id = new.contract_line_id;
  end if;
  if new.supplier is distinct from old.supplier
     or new.ingredient_id is distinct from old.ingredient_id
     or coalesce(new.order_date, new.received_date) is distinct from coalesce(old.order_date, old.received_date)
     or (line_unit is not null and convert_quantity(1, coalesce(new.unit, line_unit), line_unit) is null) then
    new.contract_line_id := case when new.supplier is null then null
      else pick_contract_line(new.supplier, new.ingredient_id, coalesce(new.order_date, new.received_date), new.unit) end;
  end if;
  return new;
end;
$$;


--
-- Name: mfa_satisfied(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mfa_satisfied() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce((select auth.jwt() ->> 'aal'), 'aal1') = 'aal2'
      or (
        not exists (
          select 1 from auth.mfa_factors f
          where f.user_id = (select auth.uid()) and f.status = 'verified'
        )
        and not coalesce((
          select r.mfa_required
          from public.users u join public.roles r on r.id = u.role_id
          where u.id = (select auth.uid())
        ), false)
      );
$$;


--
-- Name: pick_contract_line(text, bigint, date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.pick_contract_line(p_supplier text, p_ingredient_id bigint, p_date date, p_unit text) RETURNS bigint
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  with candidates as (
    select s.id, s.open, s.start_date
    from contract_line_status s
    join ingredients i on i.id = p_ingredient_id
    where s.supplier = p_supplier
      and s.ingredient_group_id = i.ingredient_group_id
      and s.start_date <= coalesce(p_date, current_date)
      and convert_quantity(1, coalesce(p_unit, s.unit), s.unit) is not null
  )
  select coalesce(
    (select id from candidates where open > 0 order by start_date, id limit 1),
    (select id from candidates order by start_date desc, id desc limit 1));
$$;


--
-- Name: product_sheet_calculated_color(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.product_sheet_calculated_color(p_recipe_id bigint) RETURNS numeric
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
                                                                                                                                                                                             select round(
                                                                                                                                                                                                 coalesce(sum(ri.quantity * ri.color_ebc * 0.08), 0) / nullif(r.brew_volume_hl, 0) + 1.75
                                                                                                                                                                                                   , 2)
                                                                                                                                                                                                     from recipes r
                                                                                                                                                                                                       left join recipe_ingredients ri on ri.recipe_id = r.id and ri.addition_type = 'malt'
                                                                                                                                                                                                         where r.id = p_recipe_id
                                                                                                                                                                                                           group by r.brew_volume_hl
                                                                                                                                                                                                           $$;


--
-- Name: product_sheet_relevant_hash(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.product_sheet_relevant_hash(p_recipe_group_id uuid) RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
                                                                                                                                                                                                             select md5(
                                                                                                                                                                                                                 coalesce(s.original_extract::text,'') || '|' || coalesce(s.original_extract_tol,'') || '|' ||
                                                                                                                                                                                                                     coalesce(s.final_extract::text,'') || '|' || coalesce(s.final_extract_tol,'') || '|' ||
                                                                                                                                                                                                                         coalesce(s.alcohol::text,'') || '|' || coalesce(s.alcohol_tol,'') || '|' ||
                                                                                                                                                                                                                             coalesce(s.bitterness::text,'') || '|' || coalesce(s.bitterness_tol,'') || '|' ||
                                                                                                                                                                                                                                 coalesce(product_sheet_calculated_color(r.id)::text,'') || '|' || coalesce(s.color_tol,'') || '|' ||
                                                                                                                                                                                                                                     coalesce(s.ph::text,'') || '|' || coalesce(s.ph_tol,'') || '|' ||
                                                                                                                                                                                                                                         coalesce(s.turbidity_lab::text,'') || '|' || coalesce(s.turbidity_lab_tol,'') || '|' ||
                                                                                                                                                                                                                                             coalesce(s.co2_bottle::text,'') || '|' || coalesce(s.co2_bottle_tol,'') || '|' ||
                                                                                                                                                                                                                                                 coalesce(s.co2_can::text,'') || '|' || coalesce(s.co2_can_tol,'') || '|' ||
                                                                                                                                                                                                                                                     coalesce(s.co2_keg::text,'') || '|' || coalesce(s.co2_keg_tol,'') || '|' ||
                                                                                                                                                                                                                                                         coalesce(s.headspace_o2::text,'') || '|' || coalesce(s.headspace_o2_tol,'') || '|' ||
                                                                                                                                                                                                                                                             coalesce(s.dissolved_o2::text,'') || '|' || coalesce(s.dissolved_o2_tol,'') || '|' ||
                                                                                                                                                                                                                                                                 coalesce(r.flavor_description,'') || '|' ||
                                                                                                                                                                                                                                                                     coalesce(array_to_string(r.flavor_keywords, ','),'') || '|' ||
                                                                                                                                                                                                                                                                         coalesce(r.color_free_text,'') || '|' ||
                                                                                                                                                                                                                                                                             coalesce(r.serving_temperature::text,'') || '|' ||
                                                                                                                                                                                                                                                                                 coalesce((
                                                                                                                                                                                                                                                                                       select string_agg(ri.ingredient_id::text || ':' || coalesce(ri.quantity::text,'') || ':' || coalesce(ri.unit,'') || ':' || ri.addition_type, ',' order by ri.ingredient_id, ri.addition_type)
                                                                                                                                                                                                                                                                                             from recipe_ingredients ri where ri.recipe_id = r.id
                                                                                                                                                                                                                                                                                                 ), '') || '|' ||
                                                                                                                                                                                                                                                                                                     coalesce((
                                                                                                                                                                                                                                                                                                           select string_agg(coalesce(i.ingredient_declaration,'') || ':' || coalesce(i.allergens, '[]'::jsonb)::text, ',' order by i.id)
                                                                                                                                                                                                                                                                                                                 from recipe_ingredients ri2 join ingredients i on i.id = ri2.ingredient_id
                                                                                                                                                                                                                                                                                                                       where ri2.recipe_id = r.id
                                                                                                                                                                                                                                                                                                                           ), '')
                                                                                                                                                                                                                                                                                                                             )
                                                                                                                                                                                                                                                                                                                               from recipes r
                                                                                                                                                                                                                                                                                                                                 left join recipe_specs s on s.recipe_id = r.id
                                                                                                                                                                                                                                                                                                                                   where r.id = product_sheet_relevant_recipe_id(p_recipe_group_id)
                                                                                                                                                                                                                                                                                                                                   $$;


--
-- Name: product_sheet_relevant_recipe_id(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.product_sheet_relevant_recipe_id(p_recipe_group_id uuid) RETURNS bigint
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
                                                                                                                                                                                     select id from recipes
                                                                                                                                                                                       where recipe_group_id = p_recipe_group_id
                                                                                                                                                                                         order by version_major desc, version_minor desc
                                                                                                                                                                                           limit 1
                                                                                                                                                                                           $$;


--
-- Name: purchase_orders_guard_cancel(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.purchase_orders_guard_cancel() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if new.cancelled_at is not null and old.cancelled_at is null and exists (
    select 1 from lots l join purchase_order_lines pl on pl.id = l.purchase_order_line_id
    where pl.purchase_order_id = new.id
  ) then
    raise exception 'Order % already has book-ins: close the open lines instead of cancelling', new.order_number;
  end if;
  return new;
end;
$$;


--
-- Name: qa_review_lot(bigint, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.qa_review_lot(p_lot_id bigint, p_decision text, p_note text DEFAULT NULL::text) RETURNS json
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  result json;
begin
  if not can_edit('qa_signoff') then
    raise exception 'You do not have the QA sign-off right';
  end if;
  if p_decision not in ('approved', 'rejected', 'reset') then
    raise exception 'Unknown decision %', p_decision;
  end if;
  if not exists (select 1 from lots where id = p_lot_id) then
    raise exception 'Book-in % not found', p_lot_id;
  end if;
  if p_decision = 'approved' and not exists (select 1 from ingredient_documents where lot_id = p_lot_id) then
    raise exception 'Upload the CoA before signing off';
  end if;
  if p_decision = 'rejected' and coalesce(btrim(p_note), '') = '' then
    raise exception 'Give a reason for the rejection';
  end if;
  perform set_config('jopen.qa_review', 'on', true);
  update lots set
    qa_status = case when p_decision = 'reset' then null else p_decision end,
    qa_reviewed_by = case when p_decision = 'reset' then null else auth.uid() end,
    qa_reviewed_at = case when p_decision = 'reset' then null else now() end,
    qa_note = case when p_decision = 'rejected' then btrim(p_note) else null end
  where id = p_lot_id;
  perform set_config('jopen.qa_review', 'off', true);
  select json_build_object('qa_status', qa_status, 'qa_reviewed_by', qa_reviewed_by, 'qa_reviewed_at', qa_reviewed_at, 'qa_note', qa_note)
    into result from lots where id = p_lot_id;
  return result;
end;
$$;


--
-- Name: recipe_line_use_current_ingredient(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.recipe_line_use_current_ingredient() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: recipe_lines_follow_current_ingredient(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.recipe_lines_follow_current_ingredient() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: recipe_reactivated_use_current_ingredients(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.recipe_reactivated_use_current_ingredients() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: recipe_vital_checks_stamp(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.recipe_vital_checks_stamp() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  select r.recipe_group_id into new.recipe_group_id from public.recipes r where r.id = new.recipe_id;
  new.checked_by := auth.uid();
  new.checked_at := now();
  return new;
end;
$$;


--
-- Name: reconcile_batch_cellar_steps(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reconcile_batch_cellar_steps(p_batch_id bigint) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: release_edit_lock(text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.release_edit_lock(p_type text, p_key uuid) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  delete from public.edit_locks
  where entity_type = p_type and entity_key = p_key and user_id = auth.uid();
$$;


--
-- Name: renew_edit_lock(text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.renew_edit_lock(p_type text, p_key uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  update public.edit_locks set heartbeat_at = now()
  where entity_type = p_type and entity_key = p_key and user_id = auth.uid();
  return found;
end;
$$;


--
-- Name: report_recipients(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.report_recipients(p_report text) RETURNS TABLE(name text, email text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if not can_view('batches') then
    raise exception 'Not authorized';
  end if;
  return query
    select u.name, au.email::text
    from users u join auth.users au on au.id = u.id
    where u.is_active and p_report = any (u.report_subscriptions) and au.email is not null
    order by u.name;
end;
$$;


--
-- Name: require_addition_lots(bigint, bigint[], jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.require_addition_lots(p_batch_id bigint, p_line_ids bigint[], p_lots jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_missing text;
begin
  if not coalesce((select lots_from_stock from public.batches where id = p_batch_id), false) then return; end if;
  select string_agg(coalesce(i.name, '?'), ', ') into v_missing
    from public.batch_ingredients bi left join public.ingredients i on i.id = bi.ingredient_id
   where bi.id = any(p_line_ids) and not coalesce(bi.is_removed, false) and (bi.quantity is null or bi.quantity <> 0)
     and bi.addition_type in ('cellar_addition', 'yeast')
     and not exists (select 1 from jsonb_array_elements(coalesce(p_lots, '[]'::jsonb)) x
                      where (x->>'batch_ingredient_id')::bigint = bi.id and (x->>'quantity')::numeric > 0);
  if v_missing is not null then
    raise exception 'Choose the lot used for %.', v_missing;
  end if;
end;
$$;


--
-- Name: return_addition_lots_internal(bigint, bigint, bigint, boolean, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.return_addition_lots_internal(p_batch_id bigint, p_dosing_check_id bigint, p_log_entry_tag_id bigint, p_yeast boolean, p_note text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  -- The return keeps the link to the tick / tag, so its net is 0 before the tick goes.
  insert into public.stock_movements (lot_id, movement_type, quantity, batch_id, batch_ingredient_id, source, reason, note,
                                      dosing_check_id, log_entry_tag_id, created_by)
  select m.lot_id, 'consumption', -sum(m.quantity), p_batch_id, m.batch_ingredient_id, 'addition', 'correction', p_note,
         m.dosing_check_id, m.log_entry_tag_id, auth.uid()
    from public.stock_movements m
    join public.batch_ingredients bi on bi.id = m.batch_ingredient_id
   where m.batch_id = p_batch_id and m.source = 'addition'
     and ((p_dosing_check_id is not null and m.dosing_check_id = p_dosing_check_id)
       or (p_log_entry_tag_id is not null and m.log_entry_tag_id = p_log_entry_tag_id)
       or (p_yeast and bi.addition_type = 'yeast'))
   group by m.lot_id, m.batch_ingredient_id, m.dosing_check_id, m.log_entry_tag_id
  having abs(sum(m.quantity)) > 0.0000005;
end;
$$;


--
-- Name: save_recipe(bigint, text, jsonb, text, text, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_recipe(p_recipe_id bigint, p_mode text, p_data jsonb, p_change_description text, p_changed_by_name text, p_expected_major integer, p_expected_minor integer) RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $_$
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
$_$;


--
-- Name: save_recipe_cellar_steps(bigint, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_recipe_cellar_steps(p_recipe_id bigint, p_steps jsonb) RETURNS integer
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_keep bigint[];
begin
  if not can_edit('recipes') then
    raise exception 'no edit rights on recipes' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(p_steps, '[]'::jsonb)) <> 'array' then
    raise exception 'p_steps must be a JSON array';
  end if;

  select coalesce(array_agg((e ->> 'id')::bigint), '{}') into v_keep
  from jsonb_array_elements(coalesce(p_steps, '[]'::jsonb)) e
  where (e ->> 'id') is not null
    and exists (select 1 from recipe_cellar_steps s where s.id = (e ->> 'id')::bigint and s.recipe_id = p_recipe_id);

  delete from recipe_cellar_steps where recipe_id = p_recipe_id and id <> all (v_keep);

  update recipe_cellar_steps s
  set sort_order = (e ->> 'sort_order')::integer,
      tag_id = (e ->> 'tag_id')::bigint,
      title = e ->> 'title',
      description = nullif(btrim(e ->> 'description'), ''),
      trigger_type = e ->> 'trigger_type',
      trigger_value = (e ->> 'trigger_value')::numeric,
      trigger_tol = (e ->> 'trigger_tol')::numeric,
      planned_day = (e ->> 'planned_day')::numeric,
      starts_lagering = coalesce((e ->> 'starts_lagering')::boolean, false),
      is_generated = coalesce((e ->> 'is_generated')::boolean, false),
      updated_by = auth.uid()
  from jsonb_array_elements(p_steps) e
  where s.recipe_id = p_recipe_id and s.id = (e ->> 'id')::bigint
    and (s.sort_order, s.tag_id, s.title, s.description, s.trigger_type, s.trigger_value, s.trigger_tol,
         s.planned_day, s.starts_lagering, s.is_generated)
        is distinct from
        ((e ->> 'sort_order')::integer, (e ->> 'tag_id')::bigint, e ->> 'title', nullif(btrim(e ->> 'description'), ''),
         e ->> 'trigger_type', (e ->> 'trigger_value')::numeric, (e ->> 'trigger_tol')::numeric,
         (e ->> 'planned_day')::numeric, coalesce((e ->> 'starts_lagering')::boolean, false),
         coalesce((e ->> 'is_generated')::boolean, false));

  insert into recipe_cellar_steps (recipe_id, sort_order, tag_id, title, description, trigger_type,
    trigger_value, trigger_tol, planned_day, starts_lagering, is_generated, generated_key)
  select p_recipe_id, (e ->> 'sort_order')::integer, (e ->> 'tag_id')::bigint, e ->> 'title',
         nullif(btrim(e ->> 'description'), ''), e ->> 'trigger_type', (e ->> 'trigger_value')::numeric,
         (e ->> 'trigger_tol')::numeric, (e ->> 'planned_day')::numeric,
         coalesce((e ->> 'starts_lagering')::boolean, false), coalesce((e ->> 'is_generated')::boolean, false),
         e ->> 'generated_key'
  from jsonb_array_elements(coalesce(p_steps, '[]'::jsonb)) e
  where (e ->> 'id') is null or not ((e ->> 'id')::bigint = any (v_keep));

  return generate_recipe_cellar_steps(p_recipe_id);
end;
$$;


--
-- Name: save_recipe_ingredients(bigint, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.save_recipe_ingredients(p_recipe_id bigint, p_lines jsonb) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_keep bigint[];
begin
  -- RLS would only silently skip rows; say it instead
  if auth.uid() is not null and not can_edit('recipes') then
    raise exception 'no edit rights on recipes' using errcode = '42501';
  end if;

  if jsonb_typeof(coalesce(p_lines, '[]'::jsonb)) <> 'array' then
    raise exception 'p_lines must be a JSON array' using errcode = '22023';
  end if;

  if exists (
    select 1 from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) as l
    where l ->> 'id' is not null
    group by l ->> 'id' having count(*) > 1
  ) then
    raise exception 'the same ingredient line occurs twice' using errcode = '22023';
  end if;

  -- ids in the list that are lines of this recipe
  select coalesce(array_agg(ri.id), '{}')
  into v_keep
  from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) as l
  join recipe_ingredients ri on ri.id = (l ->> 'id')::bigint and ri.recipe_id = p_recipe_id;

  delete from recipe_ingredients
  where recipe_id = p_recipe_id
    and not (id = any (v_keep));

  update recipe_ingredients ri
  set ingredient_id          = (l ->> 'ingredient_id')::bigint,
      addition_type          = l ->> 'addition_type',
      quantity               = (l ->> 'quantity')::numeric,
      unit                   = l ->> 'unit',
      timing                 = l ->> 'timing',
      sort_order             = (l ->> 'sort_order')::integer,
      note                   = l ->> 'note',
      hop_dosing_tank        = (l ->> 'hop_dosing_tank')::integer,
      alpha_pct              = (l ->> 'alpha_pct')::numeric,
      color_ebc              = (l ->> 'color_ebc')::numeric,
      all_in_first_brew      = coalesce((l ->> 'all_in_first_brew')::boolean, false),
      source_recipe_group_id = (l ->> 'source_recipe_group_id')::uuid
  from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) as l
  where ri.id = (l ->> 'id')::bigint
    and ri.id = any (v_keep);

  insert into recipe_ingredients (
    recipe_id, ingredient_id, addition_type, quantity, unit, timing, sort_order,
    note, hop_dosing_tank, alpha_pct, color_ebc, all_in_first_brew, source_recipe_group_id)
  select p_recipe_id,
         (l ->> 'ingredient_id')::bigint,
         l ->> 'addition_type',
         (l ->> 'quantity')::numeric,
         l ->> 'unit',
         l ->> 'timing',
         (l ->> 'sort_order')::integer,
         l ->> 'note',
         (l ->> 'hop_dosing_tank')::integer,
         (l ->> 'alpha_pct')::numeric,
         (l ->> 'color_ebc')::numeric,
         coalesce((l ->> 'all_in_first_brew')::boolean, false),
         (l ->> 'source_recipe_group_id')::uuid
  from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) with ordinality as t(l, ord)
  where l ->> 'id' is null
     or not ((l ->> 'id')::bigint = any (v_keep))
  order by ord;
end;
$$;


--
-- Name: set_last_login(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_last_login() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  update users set last_login_at = now() where id = auth.uid();
end;
$$;


--
-- Name: set_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  new.updated_at := now();
  return new;
end;
$$;


--
-- Name: set_yeast_pitched_with_lots(bigint, date, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_yeast_pitched_with_lots(p_batch_id bigint, p_pitched_on date, p_lots jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_lines bigint[];
begin
  if not public.can_edit('batches') then raise exception 'No edit rights on batches.'; end if;
  if p_pitched_on is null then
    perform public.return_addition_lots_internal(p_batch_id, null, null, true, 'Returned: yeast pitch date cleared');
  else
    select array_agg(id) into v_lines from public.batch_ingredients where batch_id = p_batch_id and addition_type = 'yeast';
    perform public.require_addition_lots(p_batch_id, coalesce(v_lines, '{}'), p_lots);
    perform public.book_addition_lots_internal(p_batch_id, p_lots, null, null);
  end if;
  update public.batches set yeast_pitched_on = p_pitched_on where id = p_batch_id;
end;
$$;


--
-- Name: snapshot_batch_cellar_steps(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.snapshot_batch_cellar_steps(p_batch_id bigint) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: snapshot_batch_ingredients(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.snapshot_batch_ingredients(p_batch_id bigint) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_count integer;
begin
  if auth.uid() is not null and not can_view('batches') then
    raise exception 'no access to batches' using errcode = '42501';
  end if;

  -- two users opening the same batch at once must not both copy
  perform pg_advisory_xact_lock(hashtext('snapshot_batch_ingredients'), p_batch_id::integer);

  if exists (select 1 from batch_ingredients where batch_id = p_batch_id) then
    return 0;
  end if;

  insert into batch_ingredients (
    batch_id, recipe_ingredient_id, ingredient_id, addition_type, timing, unit, sort_order,
    recipe_quantity, quantity, recipe_alpha_pct, alpha_pct, recipe_color_ebc, color_ebc,
    hop_dosing_tank, all_in_first_brew, note, source_recipe_group_id)
  select b.id, ri.id, ri.ingredient_id, ri.addition_type, ri.timing, ri.unit, ri.sort_order,
         ri.quantity, ri.quantity, ri.alpha_pct, ri.alpha_pct, ri.color_ebc, ri.color_ebc,
         ri.hop_dosing_tank, ri.all_in_first_brew, ri.note, ri.source_recipe_group_id
  from batches b
  join recipe_ingredients ri on ri.recipe_id = b.recipe_id
  where b.id = p_batch_id
  order by ri.addition_type, ri.sort_order, ri.id;

  get diagnostics v_count = row_count;
  return v_count;
end;
$$;


--
-- Name: snapshot_new_batch(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.snapshot_new_batch() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  perform snapshot_batch_ingredients(new.id);
  perform snapshot_batch_cellar_steps(new.id);
  return null;
end;
$$;


--
-- Name: split_batch(bigint, timestamp with time zone, numeric, bigint, text, bigint, bigint, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.split_batch(p_batch_id bigint, p_transferred_at timestamp with time zone, p_volume_hl numeric, p_from_tank_id bigint, p_destination text, p_recipe_id bigint DEFAULT NULL::bigint, p_to_batch_id bigint DEFAULT NULL::bigint, p_reason text DEFAULT NULL::text, p_comment text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $_$
declare
  v_to_batch   bigint := p_to_batch_id;
  v_number     text;
  v_recipe_id   bigint;
  v_recipe_name text;
  v_yy         text := to_char(now() at time zone 'Europe/Amsterdam', 'YY');
  v_transfer   bigint;
  v_entry      bigint;
  v_tank       text;
  v_text       text;
  v_dot        text := ' ' || chr(183) || ' ';   -- space, middle dot, space
begin
  if auth.uid() is not null and not can_edit('batches') then
    raise exception 'no edit rights on batches' using errcode = '42501';
  end if;
  if p_destination not in ('new', 'batch', 'discard') then
    raise exception 'destination must be new, batch or discard' using errcode = '22023';
  end if;
  if p_volume_hl is null or p_volume_hl <= 0 then
    raise exception 'the volume must be more than 0 hl' using errcode = '22023';
  end if;
  if p_transferred_at is null then
    raise exception 'the transfer moment is missing' using errcode = '22023';
  end if;

  if p_destination = 'new' then
    select id, name into v_recipe_id, v_recipe_name from recipes where id = p_recipe_id;
    if not found then
      raise exception 'choose an existing recipe for the new batch' using errcode = '22023';
    end if;
    -- next number of this year (YY + 3 digits); two saves at once wait for each other
    perform pg_advisory_xact_lock(hashtext('next_batch_number'));
    select (coalesce(max(batch_number::integer), v_yy::integer * 1000) + 1)::text
    into v_number
    from batches
    where batch_number ~ ('^' || v_yy || '[0-9]{3}$');
    insert into batches (batch_number, recipe_id, brew_count, name, status, created_by)
    values (v_number, v_recipe_id, 0, v_recipe_name, 'planned', auth.uid())
    returning id into v_to_batch;
  elsif p_destination = 'batch' then
    select batch_number into v_number from batches where id = p_to_batch_id;
    if not found then
      raise exception 'the receiving batch does not exist' using errcode = '22023';
    end if;
  end if;

  insert into batch_transfers (batch_id, from_tank_id, destination, to_batch_id, volume_hl, transferred_at, reason, comment, updated_by)
  values (p_batch_id, p_from_tank_id, case when p_destination = 'discard' then 'discard' else 'batch' end,
          case when p_destination = 'discard' then null else v_to_batch end,
          p_volume_hl, p_transferred_at, nullif(btrim(p_reason), ''), nullif(btrim(p_comment), ''), auth.uid())
  returning id into v_transfer;

  select code into v_tank from tanks where id = p_from_tank_id;
  v_text := 'Transfer' || v_dot || trim(to_char(p_volume_hl, 'FM999990.0')) || ' hl'
            || coalesce(' from ' || v_tank, '')
            || case p_destination
                 when 'new' then ' to new batch ' || v_number || ' (' || v_recipe_name || ')'
                 when 'batch' then ' to batch ' || v_number
                 else ' discarded' || coalesce(v_dot || nullif(btrim(p_reason), ''), '')
               end
            || coalesce(v_dot || nullif(btrim(p_comment), ''), '');
  insert into fermentation_log_entries (batch_id, measured_at, comment, updated_by)
  values (p_batch_id, p_transferred_at, v_text, auth.uid())
  returning id into v_entry;
  insert into fermentation_log_entry_tags (entry_id, tag_id, batch_id)
  select v_entry, t.id, p_batch_id from cellar_action_tags t where t.special_function = 'transfer';

  return jsonb_build_object('transfer_id', v_transfer, 'to_batch_id', case when p_destination = 'discard' then null else v_to_batch end,
                            'batch_number', v_number, 'log_entry_id', v_entry);
end;
$_$;


--
-- Name: stock_movements_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.stock_movements_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_line  public.batch_ingredients;
  v_left  numeric;
begin
  if new.batch_ingredient_id is not null then
    select * into v_line from public.batch_ingredients where id = new.batch_ingredient_id;
    if v_line.batch_id is distinct from new.batch_id then
      raise exception 'The batch line belongs to another batch.';
    end if;
    if not exists (select 1 from public.lots l
                     join public.ingredients li on li.id = l.ingredient_id
                     join public.ingredients bi on bi.id = v_line.ingredient_id
                    where l.id = new.lot_id and li.ingredient_group_id = bi.ingredient_group_id) then
      raise exception 'This lot is not an ingredient of this batch line.';
    end if;
  end if;

  if new.lot_id is not null and new.movement_type = 'consumption' then
    select remaining into v_left from public.lot_balances where lot_id = new.lot_id;
    if v_left < -0.0005 then
      raise exception 'Lot has only % left: cannot book out more than its stock.',
        round(v_left + new.quantity - case when tg_op = 'UPDATE' then old.quantity else 0 end, 3);
    end if;
  end if;
  return null;
end;
$$;


--
-- Name: supplier_order_contact(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.supplier_order_contact(p_supplier text) RETURNS TABLE(name text, email text, is_order_contact boolean)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select c.name, btrim(c.email), c.is_order_contact
  from contacts c
  join suppliers s on s.id = c.supplier_id
  where s.name = p_supplier
    and coalesce(btrim(c.email), '') <> ''
    and can_edit('inventory')
  order by c.is_order_contact desc, c.sort_order, c.id
  limit 1;
$$;


--
-- Name: sync_batch_cellar_step_for_line(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.sync_batch_cellar_step_for_line(p_line_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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
  where id = coalesce(v_part.tag_id, (select id from public.cellar_action_tags where special_function = 'addition'));
  if v_tag is null then return; end if;

  -- Right after the last addition step of the plan, else at the end.
  select max(s.sort_order) into v_after from public.batch_cellar_steps s
  join public.cellar_action_tags t on t.id = s.tag_id
  where s.batch_id = v_line.batch_id and t.special_function = 'addition';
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


--
-- Name: sync_transport_filling(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.sync_transport_filling(p_batch_hbt_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_hbt     public.batch_hbts;
  v_article bigint;
  v_lpu     numeric;
  v_end     public.hbt_readings;
  v_date    date;
  v_session public.filling_sessions;
  v_qty     numeric;
begin
  select * into v_hbt from public.batch_hbts where id = p_batch_hbt_id;
  if not found then return; end if;

  select t.transport_article_id into v_article from public.tanks t where t.id = v_hbt.tank_id;
  if v_article is null then return; end if;   -- a normal HBT: nothing to do

  select * into v_session from public.filling_sessions
   where batch_hbt_id = v_hbt.id order by id limit 1;

  select * into v_end from public.hbt_readings
   where batch_hbt_id = v_hbt.id and level_hl is not null
   order by sort_order desc, id desc limit 1;

  if not found then
    -- no end value: no filling session (its article lines go with it)
    if v_session.id is not null then
      delete from public.filling_sessions where id = v_session.id;
    end if;
    return;
  end if;

  select ps.processing_date into v_date from public.processing_sessions ps where ps.id = v_end.processing_session_id;
  if v_date is null then
    select max(ps.processing_date) into v_date
      from public.hbt_readings r join public.processing_sessions ps on ps.id = r.processing_session_id
     where r.batch_hbt_id = v_hbt.id;
  end if;
  v_date := coalesce(v_date, v_session.filling_date, current_date);

  if v_session.id is null then
    insert into public.filling_sessions (batch_id, session_number, filling_date, batch_hbt_id, package_format, volume_hl, is_hbt_finished)
    values (v_hbt.batch_id,
            coalesce((select max(session_number) from public.filling_sessions where batch_id = v_hbt.batch_id), 0) + 1,
            v_date, v_hbt.id, 'tank', v_end.level_hl, true)
    returning * into v_session;
  elsif v_session.filling_date is distinct from v_date or v_session.package_format is distinct from 'tank'
     or v_session.volume_hl is distinct from v_end.level_hl or not v_session.is_hbt_finished then
    update public.filling_sessions
       set filling_date = v_date, package_format = 'tank', volume_hl = v_end.level_hl, is_hbt_finished = true
     where id = v_session.id;
  end if;

  select liters_per_unit into v_lpu from public.packaging_articles where id = v_article;
  v_qty := round(v_end.level_hl * 100 / v_lpu, 2);

  -- one article line: the tank's transport article
  delete from public.filling_session_articles
   where filling_session_id = v_session.id and article_id <> v_article;
  insert into public.filling_session_articles (batch_id, filling_session_id, article_id, quantity)
  values (v_hbt.batch_id, v_session.id, v_article, v_qty)
  on conflict (filling_session_id, article_id)
  do update set quantity = excluded.quantity
   where public.filling_session_articles.quantity is distinct from excluded.quantity;
end;
$$;


--
-- Name: FUNCTION sync_transport_filling(p_batch_hbt_id bigint); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.sync_transport_filling(p_batch_hbt_id bigint) IS 'Makes / updates / removes the filling session (and filling report line) of a fill on a transport tank from its Processing readings.';


--
-- Name: fermentation_log_entry_tags; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.fermentation_log_entry_tags (
    entry_id bigint NOT NULL,
    tag_id bigint NOT NULL,
    batch_id bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    id bigint NOT NULL,
    batch_cellar_step_id bigint,
    temperature_c numeric
);


--
-- Name: COLUMN fermentation_log_entry_tags.temperature_c; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.fermentation_log_entry_tags.temperature_c IS 'Cooling tag: the temperature cooled to (°C), asked when the tag is added.';


--
-- Name: tag_log_entry_with_lots(bigint, bigint, bigint, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.tag_log_entry_with_lots(p_entry_id bigint, p_tag_id bigint, p_step_id bigint, p_lots jsonb) RETURNS public.fermentation_log_entry_tags
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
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


--
-- Name: batch_dosing_checks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_dosing_checks (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    batch_ingredient_id bigint NOT NULL,
    batch_brew_id bigint,
    batch_hbt_id bigint,
    checked_at timestamp with time zone DEFAULT now() NOT NULL,
    checked_by uuid DEFAULT auth.uid(),
    CONSTRAINT batch_dosing_checks_one_target CHECK ((num_nonnulls(batch_brew_id, batch_hbt_id) = 1))
);


--
-- Name: tick_addition_with_lots(bigint, bigint, bigint, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.tick_addition_with_lots(p_batch_id bigint, p_batch_ingredient_id bigint, p_batch_hbt_id bigint, p_lots jsonb) RETURNS public.batch_dosing_checks
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_check public.batch_dosing_checks;
begin
  if not public.can_edit('batches') then raise exception 'No edit rights on batches.'; end if;
  perform public.require_addition_lots(p_batch_id, array[p_batch_ingredient_id], p_lots);
  insert into public.batch_dosing_checks (batch_id, batch_ingredient_id, batch_hbt_id, checked_by, checked_at)
  values (p_batch_id, p_batch_ingredient_id, p_batch_hbt_id, auth.uid(), now())
  returning * into v_check;
  perform public.book_addition_lots_internal(p_batch_id, p_lots, v_check.id, null);
  return v_check;
end;
$$;


--
-- Name: tolerance_value(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.tolerance_value(p_text text) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'public'
    AS $$
  select abs(nullif(replace(substring(coalesce(p_text, '') from '-?[0-9]+(?:[.,][0-9]+)?'), ',', '.'), '')::numeric)
$$;


--
-- Name: trg_batch_hbts_transport(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.trg_batch_hbts_transport() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if exists (select 1 from public.tanks where id = old.tank_id and transport_article_id is not null)
     and (tg_op = 'DELETE' or not exists (select 1 from public.tanks where id = new.tank_id and transport_article_id is not null)) then
    delete from public.filling_sessions where batch_hbt_id = old.id and package_format = 'tank';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  perform public.sync_transport_filling(new.id);
  return new;
end;
$$;


--
-- Name: trg_hbt_readings_transport(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.trg_hbt_readings_transport() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  if tg_op <> 'INSERT' then perform public.sync_transport_filling(old.batch_hbt_id); end if;
  if tg_op <> 'DELETE' and (tg_op = 'INSERT' or new.batch_hbt_id <> old.batch_hbt_id) then
    perform public.sync_transport_filling(new.batch_hbt_id);
  end if;
  return null;
end;
$$;


--
-- Name: trg_processing_sessions_transport(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.trg_processing_sessions_transport() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_id bigint;
begin
  for v_id in
    select distinct r.batch_hbt_id from public.hbt_readings r where r.processing_session_id = new.id
  loop
    perform public.sync_transport_filling(v_id);
  end loop;
  return null;
end;
$$;


--
-- Name: untag_log_entry_with_lots(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.untag_log_entry_with_lots(p_entry_tag_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_tag public.fermentation_log_entry_tags;
begin
  if not public.can_delete('batches') then raise exception 'No delete rights on batches.'; end if;
  select * into v_tag from public.fermentation_log_entry_tags where id = p_entry_tag_id;
  if v_tag.id is null then raise exception 'This tag no longer exists.'; end if;
  perform public.return_addition_lots_internal(v_tag.batch_id, null, v_tag.id, false, 'Returned: fermentation log tag removed');
  delete from public.fermentation_log_entry_tags where id = v_tag.id;
end;
$$;


--
-- Name: untick_addition_with_lots(bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.untick_addition_with_lots(p_check_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_check public.batch_dosing_checks;
begin
  if not public.can_edit('batches') then raise exception 'No edit rights on batches.'; end if;
  select * into v_check from public.batch_dosing_checks where id = p_check_id;
  if v_check.id is null then raise exception 'This tick no longer exists.'; end if;
  perform public.return_addition_lots_internal(v_check.batch_id, v_check.id, null, false, 'Returned: processing tick removed');
  delete from public.batch_dosing_checks where id = v_check.id;
end;
$$;


--
-- Name: vital_settings_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.vital_settings_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  insert into public.vital_settings_history (changed_by, table_name, allergen, old_values, new_values)
  values (auth.uid(), tg_table_name,
          to_jsonb(new) ->> 'allergen',  -- null for vital_settings
          case when tg_op = 'UPDATE' then to_jsonb(old) - 'updated_at' - 'updated_by' end,
          to_jsonb(new) - 'updated_at' - 'updated_by');
  return new;
end;
$$;


--
-- Name: vital_settings_stamp(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.vital_settings_stamp() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end;
$$;


--
-- Name: water_settings_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.water_settings_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
                                                                           begin
                                                                             insert into water_settings_history (valid_from, updated_by, data)
                                                                                 values (new.updated_at, new.updated_by, to_jsonb(new));
                                                                                   return new;
                                                                                   end;
                                                                                   $$;


--
-- Name: water_settings_stamp(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.water_settings_stamp() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
                                                                     begin
                                                                       new.updated_at := now();
                                                                         new.updated_by := auth.uid();
                                                                           return new;
                                                                           end;
                                                                           $$;


--
-- Name: attendance(date, date); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.attendance(p_from date, p_to date) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  if not public.can_edit('tasting') then raise exception 'No right to see the attendance.' using errcode = '42501'; end if;
  return (
    with done as (
      select s.test_id, ra.sample_id, ra.user_id, lower(btrim(ra.taster_name)) as guest, btrim(ra.taster_name) as taster_name
      from sensory.tests t
      join sensory.samples s on s.test_id = t.id
      join sensory.ratings ra on ra.sample_id = s.id and ra.submitted_at is not null
      where (p_from is null or t.opens_on >= p_from) and (p_to is null or t.opens_on <= p_to)
    ), person as (
      select user_id, min(taster_name) as taster_name, count(distinct test_id) as tests, count(*) as samples from done group by user_id, guest
    )
    select jsonb_build_object(
      'tests', (select count(distinct test_id) from done),
      'samples', (select count(*) from sensory.samples s where s.test_id in (select test_id from done)),
      'people', coalesce((select jsonb_agg(jsonb_build_object('name', coalesce(u.name, p.taster_name), 'tests', coalesce(p.tests, 0), 'samples', coalesce(p.samples, 0)) order by coalesce(u.name, p.taster_name))
        from public.users u full join person p on p.user_id = u.id
        where p.tests is not null or u.is_active), '[]'::jsonb)));
end;
$$;


--
-- Name: beer_name(bigint); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.beer_name(p_recipe_id bigint) RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select coalesce(nullif(btrim(tp.display_name), ''), p.name, r.name)
  from public.recipes r
  left join sensory.taste_profiles tp on tp.recipe_group_id = r.recipe_group_id
  left join public.recipe_default_products dp on dp.recipe_group_id = r.recipe_group_id
  left join public.products p on p.id = dp.product_id
  where r.id = p_recipe_id;
$$;


--
-- Name: delete_test(bigint); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.delete_test(p_test_id bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.can_delete('tasting_deletion') then
    raise exception 'No right to delete a test with ratings.' using errcode = '42501';
  end if;
  delete from sensory.ratings where sample_id in (select id from sensory.samples where test_id = p_test_id);
  delete from sensory.tests where id = p_test_id;
  if not found then raise exception 'This test no longer exists.'; end if;
end;
$$;


--
-- Name: import_test(jsonb); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.import_test(p_test jsonb) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_test bigint;
  v_sample bigint;
  v_rating bigint;
  v_program bigint;
  v_batch bigint;
  v_tank bigint;
  v_user uuid;
  s jsonb;
  r jsonb;
  v_order integer := 0;
begin
  if not public.is_admin() then raise exception 'Only an admin can import tests.' using errcode = '42501'; end if;
  if exists (select 1 from sensory.samples x where x.source_ref in (select e ->> 'ref' from jsonb_array_elements(p_test -> 'samples') e)) then
    return 'skipped';
  end if;
  select id into v_program from sensory.programs where lower(btrim(name)) = lower(btrim(p_test ->> 'program'));
  if v_program is null then raise exception 'Program "%" does not exist.', p_test ->> 'program'; end if;

  -- Old results: closed, also when the last day is still to come.
  insert into sensory.tests (program_id, name, opens_on, closes_on, closed_at)
  values (v_program, p_test ->> 'name', (p_test ->> 'opens_on')::date, (p_test ->> 'closes_on')::date,
    case when (p_test ->> 'closes_on')::date >= (now() at time zone 'Europe/Amsterdam')::date then now() end)
  returning id into v_test;

  for s in select value from jsonb_array_elements(p_test -> 'samples') loop
    v_order := v_order + 10;
    v_batch := null;
    v_tank := null;
    if s ->> 'batch' is not null then
      select id into v_batch from public.batches where batch_number = s ->> 'batch';
      if v_batch is null then raise exception 'Batch % does not exist.', s ->> 'batch'; end if;
    end if;
    if s ->> 'tank' is not null then
      select id into v_tank from public.tanks where code = s ->> 'tank';
      if v_tank is null then raise exception 'Tank % does not exist.', s ->> 'tank'; end if;
    end if;
    insert into sensory.samples (test_id, test_type, batch_id, tank_id, package_format, filled_on, recipe_id, sample_code, sort_order, source_ref)
    values (v_test, s ->> 'test_type', v_batch, v_tank, s ->> 'package_format', (s ->> 'filled_on')::date,
      (s ->> 'recipe_id')::bigint, s ->> 'sample_code', v_order, s ->> 'ref')
    returning id into v_sample;

    for r in select value from jsonb_array_elements(s -> 'ratings') loop
      v_user := null;
      select u.id into v_user from auth.users a join public.users u on u.id = a.id where lower(a.email) = lower(r ->> 'email');
      insert into sensory.ratings (sample_id, user_id, taster_name, submitted_at, is_excluded)
      values (v_sample, v_user, case when v_user is null then btrim(r ->> 'name') end,
        (r ->> 'at')::timestamp at time zone 'Europe/Amsterdam', coalesce((r ->> 'is_excluded')::boolean, false))
      returning id into v_rating;
      insert into sensory.rating_aspects (rating_id, aspect, is_true_to_brand, score, comment)
      select v_rating, a.key, (a.value ->> 'is_true_to_brand')::boolean, (a.value ->> 'score')::smallint, nullif(btrim(a.value ->> 'comment'), '')
      from jsonb_each(coalesce(r -> 'aspects', '{}'::jsonb)) a;
      insert into sensory.rating_attributes (rating_id, attribute_code, level)
      select v_rating, a.key, a.value::smallint from jsonb_each_text(coalesce(r -> 'attributes', '{}'::jsonb)) a;
      insert into sensory.rating_aromas (rating_id, aroma_id, custom_name)
      select v_rating, l.id, case when l.id is null then left(btrim(a.name), 60) end
      from (select distinct on (lower(btrim(value))) value as name, ord
            from jsonb_array_elements_text(coalesce(r -> 'aromas', '[]'::jsonb)) with ordinality e(value, ord)
            order by lower(btrim(value)), ord) a
      left join sensory.aromas l on lower(btrim(l.name)) = lower(btrim(a.name))
      order by a.ord;
    end loop;
  end loop;
  return 'imported';
end;
$$;


--
-- Name: tests; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.tests (
    id bigint NOT NULL,
    program_id bigint NOT NULL,
    name text NOT NULL,
    opens_on date NOT NULL,
    closes_on date NOT NULL,
    closed_at timestamp with time zone,
    is_blind boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT tests_dates_check CHECK ((closes_on >= opens_on)),
    CONSTRAINT tests_name_check CHECK ((btrim(name) <> ''::text))
);


--
-- Name: COLUMN tests.closed_at; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.tests.closed_at IS 'Closed by hand before closes_on; null = open from opens_on up to and including closes_on.';


--
-- Name: is_test_open(sensory.tests); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.is_test_open(p_test sensory.tests) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select p_test.closed_at is null
     and (now() at time zone 'Europe/Amsterdam')::date between p_test.opens_on and p_test.closes_on;
$$;


--
-- Name: my_tests(boolean); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.my_tests(p_closed boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.can_view('tasting') then raise exception 'No access to tastings.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
        'id', t.id, 'name', t.name, 'program', pr.name, 'opens_on', t.opens_on, 'closes_on', t.closes_on, 'is_blind', t.is_blind,
        'samples', s.samples) order by t.closes_on desc, t.id desc)
    from sensory.tests t
    join sensory.programs pr on pr.id = t.program_id
    cross join lateral (
      select jsonb_agg(
          jsonb_build_object('id', x.id, 'test_type', x.test_type, 'number', x.number, 'sample_code', x.sample_code, 'rating', sensory.rating_json(x.rating_id))
          || case when t.is_blind and not p_closed then '{}'::jsonb else jsonb_build_object(
            'beer_name', coalesce(x.guest_name, sensory.beer_name(x.recipe)), 'is_guest', x.guest_name is not null, 'batch_number', x.batch_number, 'tank_code', x.tank_code,
            'package_format', x.package_format, 'filled_on', x.filled_on,
            'image_path', x.image_path,
            'target', case when x.test_type = 'true_to_brand' then
              jsonb_build_object('visual', x.visual, 'aroma', x.aroma, 'taste', x.taste, 'mouthfeel', x.mouthfeel) end) end
          order by x.number) as samples,
        count(x.submitted_at) as submitted
      from (
        select sa.*, row_number() over (order by sa.sort_order, sa.id) as number, b.batch_number, tk.code as tank_code,
          r.id as recipe, tp.image_path, tp.visual, tp.aroma, tp.taste, tp.mouthfeel, ra.id as rating_id, ra.submitted_at
        from sensory.samples sa
        left join public.batches b on b.id = sa.batch_id
        left join public.tanks tk on tk.id = sa.tank_id
        left join public.recipes r on r.id = coalesce(sa.recipe_id, b.recipe_id)
        left join sensory.taste_profiles tp on tp.recipe_group_id = r.recipe_group_id
        left join sensory.ratings ra on ra.sample_id = sa.id and ra.user_id = auth.uid()
        where sa.test_id = t.id
      ) x
    ) s
    where s.samples is not null
      and case when p_closed
        then s.submitted > 0 and not sensory.is_test_open(t) and t.closes_on > current_date - 366
        else sensory.is_test_open(t) end
  ), '[]'::jsonb);
end;
$$;


--
-- Name: rating_json(bigint); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.rating_json(p_rating_id bigint) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'id', r.id, 'submitted_at', r.submitted_at, 'is_excluded', r.is_excluded,
    'aspects', coalesce((select jsonb_object_agg(a.aspect, jsonb_build_object('is_true_to_brand', a.is_true_to_brand, 'score', a.score, 'comment', a.comment))
                         from sensory.rating_aspects a where a.rating_id = r.id), '{}'::jsonb),
    'attributes', coalesce((select jsonb_object_agg(a.attribute_code, a.level) from sensory.rating_attributes a where a.rating_id = r.id), '{}'::jsonb),
    'aromas', coalesce((select jsonb_agg(jsonb_build_object('aroma_id', a.aroma_id, 'name', coalesce(l.name, a.custom_name), 'intensity', a.intensity) order by a.id)
                        from sensory.rating_aromas a left join sensory.aromas l on l.id = a.aroma_id where a.rating_id = r.id), '[]'::jsonb))
  from sensory.ratings r where r.id = p_rating_id;
$$;


--
-- Name: save_rating(bigint, jsonb, boolean); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.save_rating(p_sample_id bigint, p_rating jsonb, p_submit boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_user uuid := auth.uid();
  v_type text;
  v_open boolean;
  v_id bigint;
  v_submitted timestamptz;
begin
  if not public.can_view('tasting') then raise exception 'No access to tastings.' using errcode = '42501'; end if;
  select s.test_type, sensory.is_test_open(t) into v_type, v_open
  from sensory.samples s join sensory.tests t on t.id = s.test_id where s.id = p_sample_id;
  if v_type is null then raise exception 'This sample is no longer in the test.'; end if;
  if not v_open then raise exception 'This test is closed.'; end if;

  insert into sensory.ratings as r (sample_id, user_id, submitted_at)
  values (p_sample_id, v_user, case when p_submit then now() end)
  on conflict (sample_id, user_id) do update set submitted_at = coalesce(r.submitted_at, excluded.submitted_at)
  returning id, submitted_at into v_id, v_submitted;

  delete from sensory.rating_aspects where rating_id = v_id;
  delete from sensory.rating_attributes where rating_id = v_id;
  delete from sensory.rating_aromas where rating_id = v_id;

  insert into sensory.rating_aspects (rating_id, aspect, is_true_to_brand, score, comment)
  select v_id, a.key,
    case when v_type = 'true_to_brand' then (a.value ->> 'is_true_to_brand')::boolean end,
    case when v_type <> 'description' then (a.value ->> 'score')::smallint end,
    left(nullif(btrim(a.value ->> 'comment'), ''), 4000)
  from jsonb_each(coalesce(p_rating -> 'aspects', '{}'::jsonb)) a
  where v_type = 'true_to_brand' or a.key = 'overall';

  if v_type = 'description' then
    insert into sensory.rating_attributes (rating_id, attribute_code, level)
    select v_id, a.key, a.value::smallint from jsonb_each_text(coalesce(p_rating -> 'attributes', '{}'::jsonb)) a;
    if exists (select 1 from sensory.rating_attributes ra join sensory.attributes at on at.code = ra.attribute_code
               where ra.rating_id = v_id and not (case when at.levels is null then ra.level between 2 and 40
                                                       else ra.level between 1 and cardinality(at.levels) end)) then
      raise exception 'A slider has a value outside its scale.';
    end if;
    insert into sensory.rating_aromas (rating_id, aroma_id, custom_name, intensity)
    select v_id, (a.value ->> 'aroma_id')::bigint,
      case when a.value ->> 'aroma_id' is null then left(btrim(a.value ->> 'name'), 60) end,
      (a.value ->> 'intensity')::smallint
    from jsonb_array_elements(coalesce(p_rating -> 'aromas', '[]'::jsonb)) with ordinality a(value, ord)
    order by a.ord;
  end if;

  if v_submitted is not null then
    if v_type = 'true_to_brand' and (select count(*) from sensory.rating_aspects where rating_id = v_id and is_true_to_brand is not null) < 5 then
      raise exception 'Answer yes or no for all five parts first.';
    elsif v_type = 'hedonic' and not exists (select 1 from sensory.rating_aspects where rating_id = v_id and score is not null) then
      raise exception 'Choose a score first.';
    elsif v_type = 'description' and not exists (select 1 from sensory.rating_attributes where rating_id = v_id)
      and not exists (select 1 from sensory.rating_aromas where rating_id = v_id) then
      raise exception 'Rate at least one attribute or add an aroma first.';
    end if;
  end if;
  return sensory.rating_json(v_id);
end;
$$;


--
-- Name: save_test(jsonb, jsonb); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.save_test(p_test jsonb, p_samples jsonb DEFAULT '[]'::jsonb) RETURNS bigint
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  v_id bigint := (p_test ->> 'id')::bigint;
begin
  if not public.can_edit('tasting') then raise exception 'No right to manage tests.' using errcode = '42501'; end if;
  if v_id is null then
    insert into sensory.tests (program_id, name, opens_on, closes_on, is_blind)
    values ((p_test ->> 'program_id')::bigint, btrim(p_test ->> 'name'), (p_test ->> 'opens_on')::date, (p_test ->> 'closes_on')::date,
            coalesce((p_test ->> 'is_blind')::boolean, false))
    returning id into v_id;
  else
    update sensory.tests set name = btrim(p_test ->> 'name'), opens_on = (p_test ->> 'opens_on')::date,
      closes_on = (p_test ->> 'closes_on')::date, is_blind = coalesce((p_test ->> 'is_blind')::boolean, false)
    where id = v_id;
    if not found then raise exception 'This test no longer exists.'; end if;
  end if;

  insert into sensory.samples (test_id, test_type, batch_id, tank_id, package_format, filled_on, recipe_id, sample_code, guest_brewery, guest_beer, sort_order)
  select v_id, s.value ->> 'test_type', (s.value ->> 'batch_id')::bigint, (s.value ->> 'tank_id')::bigint, s.value ->> 'package_format',
    (s.value ->> 'filled_on')::date, (s.value ->> 'recipe_id')::bigint, nullif(btrim(s.value ->> 'sample_code'), ''),
    left(nullif(btrim(s.value ->> 'guest_brewery'), ''), 80), left(nullif(btrim(s.value ->> 'guest_beer'), ''), 80),
    s.ord::integer + coalesce((select max(sort_order) from sensory.samples where test_id = v_id), 0)
  from jsonb_array_elements(p_samples) with ordinality s(value, ord);

  if not exists (select 1 from sensory.samples where test_id = v_id) then raise exception 'Choose at least one sample.'; end if;
  if exists (select 1 from sensory.tests t join sensory.samples s on s.test_id = t.id
             where t.id = v_id and t.is_blind and s.test_type = 'true_to_brand') then
    raise exception 'A True to Brand test cannot be blind: the target shows which beer it is.';
  end if;
  return v_id;
end;
$$;


--
-- Name: test_results(bigint); Type: FUNCTION; Schema: sensory; Owner: -
--

CREATE FUNCTION sensory.test_results(p_test_id bigint) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  if not public.can_edit('tasting') then raise exception 'No right to see the results.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
        'id', s.id, 'test_type', s.test_type, 'recipe_id', r.id, 'recipe_group_id', r.recipe_group_id, 'beer_name', coalesce(s.guest_name, sensory.beer_name(r.id)), 'is_guest', s.guest_name is not null,
        'batch_number', b.batch_number, 'tank_code', tk.code, 'package_format', s.package_format, 'filled_on', s.filled_on,
        'sample_code', s.sample_code, 'image_path', tp.image_path,
        'drafts', (select count(*) from sensory.ratings ra where ra.sample_id = s.id and ra.submitted_at is null),
        'ratings', coalesce((select jsonb_agg(sensory.rating_json(ra.id) || jsonb_build_object('user_name', coalesce(u.name, ra.taster_name)) order by ra.submitted_at)
                             from sensory.ratings ra left join public.users u on u.id = ra.user_id
                             where ra.sample_id = s.id and ra.submitted_at is not null), '[]'::jsonb))
      order by s.sort_order, s.id)
    from sensory.samples s
    left join public.batches b on b.id = s.batch_id
    left join public.tanks tk on tk.id = s.tank_id
    left join public.recipes r on r.id = coalesce(s.recipe_id, b.recipe_id)
    left join sensory.taste_profiles tp on tp.recipe_group_id = r.recipe_group_id
    where s.test_id = p_test_id), '[]'::jsonb);
end;
$$;


--
-- Name: access_tokens; Type: TABLE; Schema: claude_connector; Owner: -
--

CREATE TABLE claude_connector.access_tokens (
    id bigint NOT NULL,
    label text NOT NULL,
    token_sha256 text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    revoked_at timestamp with time zone,
    expires_at timestamp with time zone
);


--
-- Name: access_tokens_id_seq; Type: SEQUENCE; Schema: claude_connector; Owner: -
--

ALTER TABLE claude_connector.access_tokens ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME claude_connector.access_tokens_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: query_log; Type: TABLE; Schema: claude_connector; Owner: -
--

CREATE TABLE claude_connector.query_log (
    id bigint NOT NULL,
    at timestamp with time zone DEFAULT now() NOT NULL,
    token_id bigint,
    tool text NOT NULL,
    arguments jsonb,
    row_count integer,
    duration_ms integer,
    error text
);


--
-- Name: query_log_id_seq; Type: SEQUENCE; Schema: claude_connector; Owner: -
--

ALTER TABLE claude_connector.query_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME claude_connector.query_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_audit_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_audit_log (
    id bigint NOT NULL,
    batch_id bigint,
    table_name text NOT NULL,
    row_id text NOT NULL,
    action text NOT NULL,
    old_data jsonb,
    new_data jsonb,
    changed_by uuid DEFAULT auth.uid(),
    changed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT batch_audit_log_action_check CHECK ((action = ANY (ARRAY['insert'::text, 'update'::text, 'delete'::text])))
);


--
-- Name: batch_audit_log_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_audit_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_audit_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_brew_comments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_brew_comments (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    brew_number integer,
    comment_time time without time zone,
    comment text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT batch_brew_comments_brew_number_check CHECK ((brew_number > 0))
);


--
-- Name: batch_brew_comments_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_brew_comments ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_brew_comments_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_brews; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_brews (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    brew_number integer NOT NULL,
    software_order_number text,
    brewer_id uuid,
    mash_in_started_at timestamp with time zone,
    mash_water_hl numeric,
    mash_in_ph numeric,
    mash_acid_l numeric,
    mash_corrected_ph numeric,
    is_iodine_test_ok boolean,
    has_mash_schedule_deviation boolean,
    first_wort_extract numeric,
    last_runnings_extract numeric,
    cumulative_sparge_volume_hl numeric,
    last_runnings_ph numeric,
    first_wort_volume_hl numeric,
    sparge_water_hl numeric,
    sparge_runnings_hl numeric,
    lauter_time_min numeric,
    boil_start_ph numeric,
    boil_start_extract numeric,
    boil_start_volume_hl numeric,
    boil_acid_l numeric,
    boil_acid_ph_note text,
    boil_time_min numeric,
    boil_end_extract numeric,
    extra_addition text,
    whirlpool_volume_hl numeric,
    whirlpool_extract numeric,
    whirlpool_ph numeric,
    whirlpool_rest_min numeric,
    aeration_ppm numeric,
    water_addition_hl numeric,
    brew_volume_hl numeric,
    brewing_ended_at timestamp with time zone,
    process_pause text,
    is_aeration_filter_steamed boolean,
    is_wort_line_sterilized boolean,
    ckt_cip_program text,
    spent_grain_bin text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    brewer_end_id uuid,
    mash_rinse_water_hl numeric,
    efficiency_accepted_at timestamp with time zone,
    efficiency_accepted_by uuid,
    efficiency_accepted_reason text,
    wort_cooling_temp_c numeric,
    CONSTRAINT batch_brews_brew_number_check CHECK ((brew_number > 0)),
    CONSTRAINT batch_brews_ckt_cip_program_check CHECK ((ckt_cip_program = ANY (ARRAY['lo-de'::text, 'lo-zu-de'::text, 'lo-de-hw'::text, 'lo-zu-de-hw'::text]))),
    CONSTRAINT batch_brews_efficiency_accepted_check CHECK ((((efficiency_accepted_at IS NULL) AND (efficiency_accepted_by IS NULL) AND (efficiency_accepted_reason IS NULL)) OR ((efficiency_accepted_at IS NOT NULL) AND (efficiency_accepted_by IS NOT NULL) AND (NULLIF(btrim(efficiency_accepted_reason), ''::text) IS NOT NULL))))
);


--
-- Name: COLUMN batch_brews.brewer_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.batch_brews.brewer_id IS 'Brewer start';


--
-- Name: COLUMN batch_brews.brewer_end_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.batch_brews.brewer_end_id IS 'Brewer end';


--
-- Name: COLUMN batch_brews.mash_rinse_water_hl; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.batch_brews.mash_rinse_water_hl IS 'Rinse water (Spoelwater, mashing), hl';


--
-- Name: batch_brews_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_brews ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_brews_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_cellar_steps_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_cellar_steps ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_cellar_steps_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_documents; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_documents (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    document_type text NOT NULL,
    file_name text NOT NULL,
    storage_path text NOT NULL,
    size_bytes bigint,
    uploaded_by uuid DEFAULT auth.uid(),
    uploaded_at timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT batch_documents_document_type_check CHECK ((document_type = ANY (ARRAY['production_order'::text, 'filling_order'::text, 'filling_report'::text, 'other'::text])))
);


--
-- Name: batch_documents_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_documents ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_documents_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_dosing_checks_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_dosing_checks ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_dosing_checks_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_hbts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_hbts (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    tank_id bigint NOT NULL,
    intended_formats text[] DEFAULT '{}'::text[] NOT NULL,
    avg_inline_o2_ppb numeric,
    avg_pu numeric,
    avg_turbidity_ebc numeric,
    avg_flow_hl_h numeric,
    released_at timestamp with time zone,
    released_by uuid,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    nagardo_volume_l numeric,
    nagardo_ppm numeric,
    nagardo_checked_by_1 uuid,
    nagardo_checked_by_2 uuid,
    nagardo_checked_at timestamp with time zone,
    nagardo_weighed_by uuid,
    nagardo_weighed_at timestamp with time zone,
    alginate_volume_hl numeric,
    alginate_rate numeric,
    alginate_done_by uuid,
    alginate_done_at timestamp with time zone,
    CONSTRAINT batch_hbts_alginate_done_check CHECK (((alginate_done_at IS NULL) OR ((alginate_done_by IS NOT NULL) AND (alginate_volume_hl > (0)::numeric) AND (alginate_rate > (0)::numeric)))),
    CONSTRAINT batch_hbts_intended_formats_check CHECK ((intended_formats <@ ARRAY['bottle'::text, 'can'::text, 'keg'::text, 'tank'::text])),
    CONSTRAINT batch_hbts_nagardo_check CHECK ((((nagardo_checked_at IS NULL) OR ((nagardo_checked_by_1 IS NOT NULL) AND (nagardo_checked_by_2 IS NOT NULL) AND (nagardo_checked_by_1 <> nagardo_checked_by_2) AND (nagardo_volume_l IS NOT NULL) AND (nagardo_ppm IS NOT NULL))) AND ((nagardo_weighed_at IS NULL) OR ((nagardo_checked_at IS NOT NULL) AND (nagardo_weighed_by IS NOT NULL))))),
    CONSTRAINT batch_hbts_released_check CHECK (((released_at IS NULL) = (released_by IS NULL)))
);


--
-- Name: batch_hbts_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_hbts ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_hbts_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_ingredient_dosings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_ingredient_dosings (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    batch_ingredient_id bigint NOT NULL,
    dosing_check_id bigint,
    log_entry_tag_id bigint,
    quantity numeric NOT NULL,
    unit text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT batch_ingredient_dosings_one_source CHECK (((dosing_check_id IS NULL) <> (log_entry_tag_id IS NULL))),
    CONSTRAINT batch_ingredient_dosings_quantity_check CHECK ((quantity >= (0)::numeric))
);


--
-- Name: batch_ingredient_dosings_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_ingredient_dosings ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_ingredient_dosings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_ingredients; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_ingredients (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    recipe_ingredient_id bigint,
    ingredient_id bigint,
    is_added boolean DEFAULT false NOT NULL,
    addition_type text NOT NULL,
    timing text,
    unit text,
    sort_order integer,
    recipe_quantity numeric,
    quantity numeric,
    recipe_alpha_pct numeric,
    alpha_pct numeric,
    recipe_color_ebc numeric,
    color_ebc numeric,
    hop_dosing_tank integer,
    all_in_first_brew boolean DEFAULT false NOT NULL,
    note text,
    is_removed boolean DEFAULT false NOT NULL,
    deviation_reason text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    source_recipe_group_id uuid,
    lot_number text,
    CONSTRAINT batch_ingredients_added_has_ingredient CHECK (((NOT is_added) OR (ingredient_id IS NOT NULL))),
    CONSTRAINT batch_ingredients_addition_type_check CHECK ((addition_type = ANY (ARRAY['malt'::text, 'boil_hop'::text, 'dry_hop'::text, 'brewhouse_addition'::text, 'cellar_addition'::text, 'yeast'::text, 'base_beer'::text]))),
    CONSTRAINT batch_ingredients_base_beer_check CHECK (((addition_type = 'base_beer'::text) = (source_recipe_group_id IS NOT NULL)))
);


--
-- Name: batch_ingredients_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_ingredients ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_ingredients_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_nano_readings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_nano_readings (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    measured_at timestamp with time zone NOT NULL,
    ogw_added_hl numeric NOT NULL,
    alcohol_pct numeric NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT batch_nano_readings_alcohol_pct_check CHECK ((alcohol_pct > (0)::numeric)),
    CONSTRAINT batch_nano_readings_ogw_added_hl_check CHECK ((ogw_added_hl >= (0)::numeric))
);


--
-- Name: TABLE batch_nano_readings; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.batch_nano_readings IS 'Anton Paar readings during Nano Flavor dialysis: OGW added (hl) and alcohol (%) at a moment.';


--
-- Name: batch_nano_readings_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_nano_readings ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_nano_readings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_nano_runs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_nano_runs (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    initial_extract numeric,
    initial_volume_hl numeric,
    target_extract numeric,
    target_alcohol numeric,
    ogw_added_hl numeric,
    permeate_flow_hl_h numeric,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT batch_nano_runs_initial_volume_hl_check CHECK ((initial_volume_hl > (0)::numeric)),
    CONSTRAINT batch_nano_runs_ogw_added_hl_check CHECK ((ogw_added_hl >= (0)::numeric)),
    CONSTRAINT batch_nano_runs_permeate_flow_hl_h_check CHECK ((permeate_flow_hl_h > (0)::numeric)),
    CONSTRAINT batch_nano_runs_target_alcohol_check CHECK ((target_alcohol > (0)::numeric)),
    CONSTRAINT batch_nano_runs_target_extract_check CHECK ((target_extract > (0)::numeric))
);


--
-- Name: TABLE batch_nano_runs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.batch_nano_runs IS 'Nano Flavor de-alcoholisation run of a batch (one per batch): pre-concentration inputs and dialysis settings. Calculations in fermentation-log.js.';


--
-- Name: batch_nano_runs_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_nano_runs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_nano_runs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_transfers; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_transfers (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    from_tank_id bigint,
    destination text NOT NULL,
    to_batch_id bigint,
    volume_hl numeric NOT NULL,
    transferred_at timestamp with time zone NOT NULL,
    reason text,
    comment text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    empties_tank boolean DEFAULT false NOT NULL,
    CONSTRAINT batch_transfers_destination_check CHECK ((destination = ANY (ARRAY['batch'::text, 'discard'::text]))),
    CONSTRAINT batch_transfers_discard_reason CHECK (((destination <> 'discard'::text) OR (NULLIF(btrim(reason), ''::text) IS NOT NULL))),
    CONSTRAINT batch_transfers_not_self CHECK ((to_batch_id IS DISTINCT FROM batch_id)),
    CONSTRAINT batch_transfers_to_batch_check CHECK (((destination = 'batch'::text) = (to_batch_id IS NOT NULL))),
    CONSTRAINT batch_transfers_volume_hl_check CHECK ((volume_hl > (0)::numeric))
);


--
-- Name: batches; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batches (
    id bigint NOT NULL,
    batch_number text NOT NULL,
    recipe_id bigint NOT NULL,
    brew_count numeric,
    brew_date date,
    status text DEFAULT 'planned'::text NOT NULL,
    operator text,
    yeast_temp_start numeric,
    yeast_temp_max numeric,
    yeast_strain text,
    yeast_rehydrated boolean,
    yeast_weight numeric,
    yeast_with_first_brew boolean,
    yeast_pitched_on date,
    yeast_pitched_by uuid,
    yeast_program_on boolean,
    order_picking_date date,
    "extract" numeric,
    alcohol numeric,
    bitterness numeric,
    color numeric,
    ph numeric,
    glt_empty boolean,
    total_final_volume numeric,
    name text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid,
    order_picking_completed_at timestamp with time zone,
    order_picking_completed_by uuid,
    brewhouse_recipe_number text,
    glt_tank_id bigint,
    time_zero timestamp with time zone,
    lt_tank_id bigint,
    cellar_additions_done boolean DEFAULT false NOT NULL,
    tasting_comment text,
    tasting_result text,
    filling_report_checked_at timestamp with time zone,
    filling_report_checked_by uuid,
    mdrank_processed_at timestamp with time zone,
    mdrank_processed_by uuid,
    lagering_started_at timestamp with time zone,
    first_day_brew_count integer,
    is_received_beer boolean DEFAULT false NOT NULL,
    received_at timestamp with time zone,
    received_volume_hl numeric,
    lots_from_stock boolean DEFAULT true NOT NULL,
    CONSTRAINT batches_first_day_brew_count_check CHECK ((first_day_brew_count > 0)),
    CONSTRAINT batches_received_beer_check CHECK (((is_received_beer OR ((received_at IS NULL) AND (received_volume_hl IS NULL))) AND ((NOT is_received_beer) OR (COALESCE(brew_count, (0)::numeric) = (0)::numeric)) AND ((received_volume_hl IS NULL) OR (received_volume_hl > (0)::numeric)))),
    CONSTRAINT batches_status_check CHECK ((status = ANY (ARRAY['planned'::text, 'brewing'::text, 'fermenting'::text, 'processing'::text, 'filling'::text, 'completed'::text]))),
    CONSTRAINT batches_tasting_result_check CHECK ((tasting_result = ANY (ARRAY['go'::text, 'no_go'::text])))
);


--
-- Name: COLUMN batches.is_received_beer; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.batches.is_received_beer IS 'Beer brewed by another brewery (the recipe''s), received here only to process and fill: no brews.';


--
-- Name: COLUMN batches.received_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.batches.received_at IS 'When the received beer arrived (one delivery per batch).';


--
-- Name: COLUMN batches.received_volume_hl; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.batches.received_volume_hl IS 'Volume of the received beer in hl.';


--
-- Name: COLUMN batches.lots_from_stock; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.batches.lots_from_stock IS 'Malt, boil hops, brewing additions and dry hops are picked from stock lots (order picking) instead of typed lot numbers. False for batches brewed before 14-12-2026.';


--
-- Name: cellar_action_tags; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.cellar_action_tags (
    id bigint NOT NULL,
    code text NOT NULL,
    label text NOT NULL,
    is_milestone boolean DEFAULT false NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    special_function text,
    CONSTRAINT cellar_action_tags_code_check CHECK ((code ~ '^[a-z0-9_]+$'::text)),
    CONSTRAINT cellar_action_tags_special_function_check CHECK ((special_function = ANY (ARRAY['addition'::text, 'transfer'::text, 'transport'::text, 'processing_glt'::text, 'to_barrels'::text, 'cooling'::text, 'nano_flavor'::text])))
);


--
-- Name: COLUMN cellar_action_tags.special_function; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.cellar_action_tags.special_function IS 'What the tag does besides ticking off a plan step (Settings › Cellar action tags): addition, transfer, transport, processing_glt, to_barrels, cooling; null = none. At most one tag per function.';


--
-- Name: fermentation_log_entries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.fermentation_log_entries (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    measured_at timestamp with time zone NOT NULL,
    "extract" numeric,
    temp_high numeric,
    temp_low numeric,
    ph numeric,
    comment text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid
);


--
-- Name: filling_sessions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.filling_sessions (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    session_number integer NOT NULL,
    filling_date date,
    batch_hbt_id bigint,
    package_format text,
    volume_hl numeric,
    start_time time without time zone,
    end_time time without time zone,
    sampled_by uuid,
    is_first_package_checked boolean,
    is_fill_tube_checked_first boolean,
    is_fill_tube_checked_end boolean,
    are_burst_bottles_controlled boolean,
    is_hbt_finished boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    first_package_checked_by uuid,
    first_package_checked_by_2 uuid,
    fill_tube_checked_first_by uuid,
    fill_tube_checked_end_by uuid,
    burst_bottles_controlled_by uuid,
    product_id bigint,
    brewery_id bigint,
    best_before_date date,
    reported_by uuid,
    comment text,
    cleaning_start_by uuid,
    is_cleaning_start_na boolean DEFAULT false NOT NULL,
    cleaning_end_by uuid,
    is_cleaning_end_na boolean DEFAULT false NOT NULL,
    seamer_checked_by uuid,
    air_blower_checked_by uuid,
    can_pallets_checked integer,
    can_pallets_checked_by uuid,
    cork_width_checked_by uuid,
    rinser_checked_by uuid,
    line_clean_checked_by uuid,
    CONSTRAINT filling_sessions_best_before_date_check CHECK (((best_before_date IS NULL) OR (filling_date IS NULL) OR (best_before_date > filling_date))),
    CONSTRAINT filling_sessions_can_pallets_checked_check CHECK ((can_pallets_checked >= 0)),
    CONSTRAINT filling_sessions_package_format_check CHECK ((package_format = ANY (ARRAY['bottle'::text, 'can'::text, 'keg'::text, 'tank'::text]))),
    CONSTRAINT filling_sessions_session_number_check CHECK ((session_number > 0)),
    CONSTRAINT filling_sessions_volume_hl_check CHECK ((volume_hl >= (0)::numeric))
);


--
-- Name: COLUMN filling_sessions.product_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.filling_sessions.product_id IS 'Sales name filled in this session (default: recipe_default_products for the recipe).';


--
-- Name: COLUMN filling_sessions.brewery_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.filling_sessions.brewery_id IS 'Client of this filling (default: the product''s brewery, else the recipe''s).';


--
-- Name: COLUMN filling_sessions.best_before_date; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.filling_sessions.best_before_date IS 'Filling date + the product''s best-before months for this package; editable.';


--
-- Name: COLUMN filling_sessions.reported_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.filling_sessions.reported_by IS 'Who entered the numbers in the filling report (default: the logged-in user).';


--
-- Name: COLUMN filling_sessions.comment; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.filling_sessions.comment IS 'Free text from the filling report, shown in the Filling overview.';


--
-- Name: COLUMN filling_sessions.is_cleaning_start_na; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.filling_sessions.is_cleaning_start_na IS 'Cleaning at the start: not applicable (N.A. on the form).';


--
-- Name: COLUMN filling_sessions.is_cleaning_end_na; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.filling_sessions.is_cleaning_end_na IS 'Cleaning at the end: not applicable (N.A. on the form).';


--
-- Name: COLUMN filling_sessions.can_pallets_checked; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.filling_sessions.can_pallets_checked IS 'Empty can pallets of which the 1st layer was checked for foreign materials.';


--
-- Name: processing_sessions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.processing_sessions (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    session_number integer NOT NULL,
    started_by uuid,
    ended_by uuid,
    processing_date date,
    start_time time without time zone,
    end_time time without time zone,
    tank_id bigint,
    outlet text,
    discharge_count integer,
    discharge_interval_min numeric,
    centrifuge_in_time time without time zone,
    centrifuge_in_o2_ppb numeric,
    centrifuge_in_co2_gl numeric,
    centrifuge_out_time time without time zone,
    centrifuge_out_o2_ppb numeric,
    centrifuge_out_co2_gl numeric,
    start_flow_hl_h numeric,
    start_turbidity_ebc numeric,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT processing_sessions_discharge_count_check CHECK ((discharge_count >= 0)),
    CONSTRAINT processing_sessions_outlet_check CHECK ((outlet = ANY (ARRAY['standpipe'::text, 'bottom_valve'::text]))),
    CONSTRAINT processing_sessions_session_number_check CHECK ((session_number > 0))
);


--
-- Name: tanks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.tanks (
    id bigint NOT NULL,
    code text NOT NULL,
    tank_type text NOT NULL,
    number integer NOT NULL,
    location text NOT NULL,
    volume_hl numeric NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    transport_article_id bigint,
    CONSTRAINT tanks_location_check CHECK ((location = ANY (ARRAY['wp'::text, 'jk'::text]))),
    CONSTRAINT tanks_tank_type_check CHECK ((tank_type = ANY (ARRAY['ckt'::text, 'glt'::text, 'lt'::text, 'hbt'::text]))),
    CONSTRAINT tanks_volume_hl_check CHECK ((volume_hl > (0)::numeric))
);


--
-- Name: COLUMN tanks.transport_article_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.tanks.transport_article_id IS 'Set = transport tank: processed into directly (not through an HBT); the filling session and its filling report line (this article) are made from Processing.';


--
-- Name: batch_stages; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.batch_stages WITH (security_invoker='true') AS
 WITH step_link AS (
         SELECT et.batch_cellar_step_id AS step_id,
            min(e.measured_at) AS done_at
           FROM (public.fermentation_log_entry_tags et
             JOIN public.fermentation_log_entries e ON ((e.id = et.entry_id)))
          WHERE (et.batch_cellar_step_id IS NOT NULL)
          GROUP BY et.batch_cellar_step_id
        ), open_step AS (
         SELECT bcs.id,
            bcs.batch_id,
            bcs.tag_id,
            row_number() OVER (PARTITION BY bcs.batch_id, bcs.tag_id ORDER BY bcs.sort_order, bcs.id) AS occurrence
           FROM public.batch_cellar_steps bcs
          WHERE (NOT (EXISTS ( SELECT 1
                   FROM step_link l
                  WHERE (l.step_id = bcs.id))))
        ), free_tag AS (
         SELECT et.batch_id,
            et.tag_id,
            e.measured_at,
            row_number() OVER (PARTITION BY et.batch_id, et.tag_id ORDER BY e.measured_at, e.id, et.id) AS occurrence
           FROM (public.fermentation_log_entry_tags et
             JOIN public.fermentation_log_entries e ON ((e.id = et.entry_id)))
          WHERE (et.batch_cellar_step_id IS NULL)
        ), step_state AS (
         SELECT s.batch_id,
            s.id,
            s.sort_order,
            s.title,
            s.starts_lagering,
            COALESCE(l.done_at, f.measured_at) AS done_at
           FROM (((public.batch_cellar_steps s
             LEFT JOIN step_link l ON ((l.step_id = s.id)))
             LEFT JOIN open_step o ON ((o.id = s.id)))
             LEFT JOIN free_tag f ON (((f.batch_id = o.batch_id) AND (f.tag_id = o.tag_id) AND (f.occurrence = o.occurrence))))
        ), plan AS (
         SELECT step_state.batch_id,
            count(*) AS steps_total,
            count(step_state.done_at) AS steps_done,
            (array_agg(step_state.title ORDER BY step_state.sort_order, step_state.id) FILTER (WHERE (step_state.done_at IS NULL)))[1] AS next_step,
            min(step_state.done_at) FILTER (WHERE step_state.starts_lagering) AS lagering_started_at
           FROM step_state
          GROUP BY step_state.batch_id
        ), incoming AS (
         SELECT x.batch_id,
            sum(x.volume_hl) AS volume_hl,
            min(x.at) AS first_at
           FROM ( SELECT t.to_batch_id AS batch_id,
                    t.volume_hl,
                    t.transferred_at AS at
                   FROM public.batch_transfers t
                  WHERE (t.to_batch_id IS NOT NULL)
                UNION ALL
                 SELECT r.id,
                    r.received_volume_hl,
                    r.received_at
                   FROM public.batches r
                  WHERE (r.received_at IS NOT NULL)) x
          GROUP BY x.batch_id
        ), base AS (
         SELECT b_1.id,
            b_1.status,
            b_1.time_zero,
            b_1.brew_count,
            b_1.lagering_started_at AS manual_lagering_at,
            b_1.filling_report_checked_at,
            b_1.mdrank_processed_at,
            (ceil(COALESCE(b_1.brew_count, (0)::numeric)))::integer AS brews_planned,
            br.brews_started,
            br.brews_ended,
            br.first_mash_in_at,
            br.last_brew_ended_at,
            inc.volume_hl AS incoming_volume_hl,
            inc.first_at AS first_incoming_at,
            (((ceil(COALESCE(b_1.brew_count, (0)::numeric)) > (0)::numeric) AND ((COALESCE(br.brews_ended, (0)::bigint))::numeric >= ceil(b_1.brew_count))) OR ((COALESCE(br.brews_started, (0)::bigint) = 0) AND (inc.first_at IS NOT NULL))) AS is_brewed
           FROM ((public.batches b_1
             LEFT JOIN LATERAL ( SELECT count(*) FILTER (WHERE (bb.mash_in_started_at IS NOT NULL)) AS brews_started,
                    count(*) FILTER (WHERE (bb.brewing_ended_at IS NOT NULL)) AS brews_ended,
                    min(bb.mash_in_started_at) AS first_mash_in_at,
                    max(bb.brewing_ended_at) AS last_brew_ended_at
                   FROM public.batch_brews bb
                  WHERE (bb.batch_id = b_1.id)) br ON (true))
             LEFT JOIN incoming inc ON ((inc.batch_id = b_1.id)))
        )
 SELECT b.id AS batch_id,
        CASE
            WHEN ((b.status = 'completed'::text) OR ((b.filling_report_checked_at IS NOT NULL) AND (b.mdrank_processed_at IS NOT NULL)) OR (COALESCE(d.documents_uploaded, (0)::bigint) >= 3)) THEN 'closed'::text
            WHEN (((COALESCE(h.hbts_total, (0)::bigint) > 0) AND (fs.hbts_finished >= h.hbts_total)) OR (em.emptied_at IS NOT NULL)) THEN 'filled'::text
            WHEN (fs.first_filling_date IS NOT NULL) THEN 'filling'::text
            WHEN (ps.first_processing_date IS NOT NULL) THEN 'hbt'::text
            WHEN lt.on_barrels THEN 'barrel'::text
            WHEN (b.is_brewed AND (lag.started_at IS NOT NULL)) THEN 'lagering'::text
            WHEN b.is_brewed THEN 'fermentation'::text
            WHEN (COALESCE(b.brews_started, (0)::bigint) > 0) THEN 'brewing'::text
            ELSE 'raw'::text
        END AS stage,
    COALESCE(((b.first_mash_in_at AT TIME ZONE 'Europe/Amsterdam'::text))::date,
        CASE
            WHEN (COALESCE(b.brews_started, (0)::bigint) = 0) THEN ((b.first_incoming_at AT TIME ZONE 'Europe/Amsterdam'::text))::date
            ELSE NULL::date
        END) AS start_date,
        CASE
            WHEN ((b.filling_report_checked_at IS NOT NULL) AND (b.mdrank_processed_at IS NOT NULL)) THEN ((GREATEST(b.filling_report_checked_at, b.mdrank_processed_at) AT TIME ZONE 'Europe/Amsterdam'::text))::date
            ELSE NULL::date
        END AS end_date,
    b.brews_planned,
    (COALESCE(b.brews_started, (0)::bigint))::integer AS brews_started,
    (COALESCE(b.brews_ended, (0)::bigint))::integer AS brews_ended,
    b.last_brew_ended_at,
    COALESCE(b.time_zero, b.last_brew_ended_at,
        CASE
            WHEN (COALESCE(b.brews_started, (0)::bigint) = 0) THEN b.first_incoming_at
            ELSE NULL::timestamp with time zone
        END) AS time_zero,
    (COALESCE(p.steps_total, (0)::bigint))::integer AS cellar_steps_total,
    (COALESCE(p.steps_done, (0)::bigint))::integer AS cellar_steps_done,
    p.next_step AS next_cellar_step,
    lag.started_at AS lagering_started_at,
    ps.first_processing_date,
    (COALESCE(h.hbts_total, (0)::bigint))::integer AS hbts_total,
    (COALESCE(h.hbts_released, (0)::bigint))::integer AS hbts_released,
    h.hbt_codes,
    COALESCE(h.hbt_formats, '{}'::text[]) AS hbt_formats,
    fs.first_filling_date,
    (COALESCE(fs.hbts_finished, (0)::bigint))::integer AS hbts_finished,
    fs.filled_volume_hl,
    COALESCE(b.incoming_volume_hl, (0)::numeric) AS incoming_volume_hl,
    b.first_incoming_at,
    (COALESCE(d.documents_uploaded, (0)::bigint))::integer AS documents_uploaded,
    (COALESCE(d.other_documents, (0)::bigint))::integer AS other_documents,
    em.emptied_at,
    COALESCE(lt.on_barrels, false) AS on_barrels,
    b.filling_report_checked_at,
    b.mdrank_processed_at
   FROM ((((((((base b
     LEFT JOIN plan p ON ((p.batch_id = b.id)))
     LEFT JOIN LATERAL ( SELECT min(e.measured_at) FILTER (WHERE (t.special_function = 'cooling'::text)) AS cooled_at,
            bool_or((t.special_function = 'to_barrels'::text)) AS on_barrels
           FROM ((public.fermentation_log_entry_tags et
             JOIN public.fermentation_log_entries e ON ((e.id = et.entry_id)))
             JOIN public.cellar_action_tags t ON ((t.id = et.tag_id)))
          WHERE (et.batch_id = b.id)) lt ON (true))
     LEFT JOIN LATERAL ( SELECT LEAST(p.lagering_started_at, lt.cooled_at, b.manual_lagering_at,
                CASE
                    WHEN (COALESCE(b.brews_started, (0)::bigint) = 0) THEN b.first_incoming_at
                    ELSE NULL::timestamp with time zone
                END) AS started_at) lag ON (true))
     LEFT JOIN LATERAL ( SELECT max(t.transferred_at) AS emptied_at
           FROM public.batch_transfers t
          WHERE ((t.batch_id = b.id) AND t.empties_tank)) em ON (true))
     LEFT JOIN LATERAL ( SELECT count(DISTINCT bd.document_type) FILTER (WHERE (bd.document_type <> 'other'::text)) AS documents_uploaded,
            count(*) FILTER (WHERE (bd.document_type = 'other'::text)) AS other_documents
           FROM public.batch_documents bd
          WHERE (bd.batch_id = b.id)) d ON (true))
     LEFT JOIN LATERAL ( SELECT min(s.processing_date) AS first_processing_date
           FROM public.processing_sessions s
          WHERE (s.batch_id = b.id)) ps ON (true))
     LEFT JOIN LATERAL ( SELECT count(*) AS hbts_total,
            count(bh.released_at) AS hbts_released,
            string_agg(t.code, ((' '::text || chr(183)) || ' '::text) ORDER BY bh.sort_order, t.number) AS hbt_codes,
            ARRAY( SELECT DISTINCT f.f
                   FROM public.batch_hbts x,
                    LATERAL unnest(x.intended_formats) f(f)
                  WHERE (x.batch_id = b.id)
                  ORDER BY f.f) AS hbt_formats
           FROM (public.batch_hbts bh
             JOIN public.tanks t ON ((t.id = bh.tank_id)))
          WHERE (bh.batch_id = b.id)) h ON (true))
     LEFT JOIN LATERAL ( SELECT min(f.filling_date) AS first_filling_date,
            count(DISTINCT f.batch_hbt_id) FILTER (WHERE f.is_hbt_finished) AS hbts_finished,
            sum(f.volume_hl) AS filled_volume_hl
           FROM public.filling_sessions f
          WHERE (f.batch_id = b.id)) fs ON (true));


--
-- Name: batch_tank_moves; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.batch_tank_moves (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    entry_tag_id bigint NOT NULL,
    from_tank_id bigint,
    to_tank_id bigint NOT NULL,
    volume_hl numeric,
    o2_ppb numeric,
    co2_gl numeric,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    turbidity_ebc numeric,
    pu numeric,
    CONSTRAINT batch_tank_moves_co2_gl_check CHECK ((co2_gl >= (0)::numeric)),
    CONSTRAINT batch_tank_moves_o2_ppb_check CHECK ((o2_ppb >= (0)::numeric)),
    CONSTRAINT batch_tank_moves_volume_hl_check CHECK ((volume_hl > (0)::numeric))
);


--
-- Name: batch_tank_moves_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_tank_moves ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_tank_moves_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: batch_transfers_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batch_transfers ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batch_transfers_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: filling_session_articles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.filling_session_articles (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    filling_session_id bigint NOT NULL,
    article_id bigint NOT NULL,
    quantity numeric,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    comment text,
    CONSTRAINT filling_session_articles_quantity_check CHECK ((quantity >= (0)::numeric))
);


--
-- Name: hbt_readings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hbt_readings (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    batch_hbt_id bigint NOT NULL,
    processing_session_id bigint,
    sort_order integer NOT NULL,
    level_hl numeric,
    o2_ppb numeric,
    co2_gl numeric,
    co2_target text,
    comment text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    flow_hl_h numeric,
    turbidity_ebc numeric,
    CONSTRAINT hbt_readings_co2_target_check CHECK ((co2_target = ANY (ARRAY['bottle'::text, 'can'::text, 'keg'::text, 'tank'::text])))
);


--
-- Name: packaging_articles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.packaging_articles (
    id bigint NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    package_format text NOT NULL,
    liters_per_unit numeric NOT NULL,
    ean text,
    mdrank_article_number text,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT packaging_articles_code_check CHECK ((code ~ '^[a-z0-9_]+$'::text)),
    CONSTRAINT packaging_articles_liters_per_unit_check CHECK ((liters_per_unit > (0)::numeric)),
    CONSTRAINT packaging_articles_package_format_check CHECK ((package_format = ANY (ARRAY['bottle'::text, 'can'::text, 'keg'::text, 'tank'::text])))
);


--
-- Name: recipes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipes (
    id bigint NOT NULL,
    name text NOT NULL,
    beer_style text,
    location text,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    version_major integer DEFAULT 1 NOT NULL,
    version_minor integer DEFAULT 0 NOT NULL,
    created_by uuid,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    recipe_group_id uuid DEFAULT gen_random_uuid() NOT NULL,
    brew_volume_hl numeric,
    recipe_color text,
    flavor_description text,
    flavor_keywords text[],
    serving_temperature numeric,
    color_srm numeric,
    color_free_text text,
    brewery_id bigint,
    CONSTRAINT recipes_location_check CHECK ((location = ANY (ARRAY['wp'::text, 'jk'::text]))),
    CONSTRAINT recipes_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'active'::text, 'archived'::text])))
);


--
-- Name: batch_volume_balance; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.batch_volume_balance WITH (security_invoker='true') AS
 WITH glt AS (
         SELECT bb.batch_id,
            sum((bb.brew_volume_hl + COALESCE(bb.water_addition_hl, (0)::numeric))) AS glt_hl
           FROM public.batch_brews bb
          WHERE ((bb.brew_volume_hl IS NOT NULL) AND (bb.whirlpool_extract IS NOT NULL) AND ((bb.brew_volume_hl + COALESCE(bb.water_addition_hl, (0)::numeric)) <> (0)::numeric))
          GROUP BY bb.batch_id
        ), hbt_end AS (
         SELECT h.batch_id,
            h.tank_id,
            ( SELECT r_1.level_hl
                   FROM public.hbt_readings r_1
                  WHERE ((r_1.batch_hbt_id = h.id) AND (r_1.level_hl IS NOT NULL))
                  ORDER BY r_1.sort_order DESC, r_1.id DESC
                 LIMIT 1) AS end_hl
           FROM public.batch_hbts h
        ), hbt AS (
         SELECT hbt_end.batch_id,
            sum(COALESCE(hbt_end.end_hl, (0)::numeric)) AS in_hbt_hl,
            (count(*) FILTER (WHERE (hbt_end.end_hl IS NULL)))::integer AS hbts_without_level
           FROM hbt_end
          GROUP BY hbt_end.batch_id
        ), transfers AS (
         SELECT t.batch_id,
            COALESCE(sum(t.volume_hl) FILTER (WHERE (NOT (EXISTS ( SELECT 1
                   FROM public.batch_hbts h
                  WHERE ((h.batch_id = t.batch_id) AND (h.tank_id = t.from_tank_id)))))), (0)::numeric) AS splits_before_hl,
            COALESCE(sum(t.volume_hl) FILTER (WHERE (EXISTS ( SELECT 1
                   FROM public.batch_hbts h
                  WHERE ((h.batch_id = t.batch_id) AND (h.tank_id = t.from_tank_id))))), (0)::numeric) AS splits_after_hl
           FROM public.batch_transfers t
          GROUP BY t.batch_id
        ), packaged AS (
         SELECT a.batch_id,
            (COALESCE(sum((a.quantity * pa.liters_per_unit)) FILTER (WHERE (pa.package_format = 'bottle'::text)), (0)::numeric) / (100)::numeric) AS bottle_hl,
            (COALESCE(sum((a.quantity * pa.liters_per_unit)) FILTER (WHERE (pa.package_format = 'can'::text)), (0)::numeric) / (100)::numeric) AS can_hl,
            (COALESCE(sum((a.quantity * pa.liters_per_unit)) FILTER (WHERE (pa.package_format = 'keg'::text)), (0)::numeric) / (100)::numeric) AS keg_hl,
            (COALESCE(sum((a.quantity * pa.liters_per_unit)) FILTER (WHERE (pa.package_format = 'tank'::text)), (0)::numeric) / (100)::numeric) AS tank_hl
           FROM (public.filling_session_articles a
             JOIN public.packaging_articles pa ON ((pa.id = a.article_id)))
          GROUP BY a.batch_id
        )
 SELECT b.id AS batch_id,
    b.batch_number,
    b.recipe_id,
    r.recipe_group_id,
    s.stage,
    b.brew_count,
        CASE
            WHEN (b.batch_number ~ '^[0-9]{5}$'::text) THEN (2000 + ("left"(b.batch_number, 2))::integer)
            ELSE (EXTRACT(year FROM b.created_at))::integer
        END AS batch_year,
    glt.glt_hl,
    COALESCE(s.incoming_volume_hl, (0)::numeric) AS incoming_hl,
    COALESCE(tr.splits_before_hl, (0)::numeric) AS splits_before_hl,
    COALESCE(hbt.in_hbt_hl, (0)::numeric) AS in_hbt_hl,
    COALESCE(hbt.hbts_without_level, 0) AS hbts_without_level,
    COALESCE(tr.splits_after_hl, (0)::numeric) AS splits_after_hl,
    COALESCE(pk.bottle_hl, (0)::numeric) AS bottle_hl,
    COALESCE(pk.can_hl, (0)::numeric) AS can_hl,
    COALESCE(pk.keg_hl, (0)::numeric) AS keg_hl,
    COALESCE(pk.tank_hl, (0)::numeric) AS tank_hl
   FROM ((((((public.batches b
     JOIN public.recipes r ON ((r.id = b.recipe_id)))
     JOIN public.batch_stages s ON ((s.batch_id = b.id)))
     LEFT JOIN glt ON ((glt.batch_id = b.id)))
     LEFT JOIN hbt ON ((hbt.batch_id = b.id)))
     LEFT JOIN transfers tr ON ((tr.batch_id = b.id)))
     LEFT JOIN packaged pk ON ((pk.batch_id = b.id)));


--
-- Name: batches_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.batches ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.batches_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: brew_capacity; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.brew_capacity (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    capacity_group text NOT NULL,
    iso_year integer NOT NULL,
    week_number integer NOT NULL,
    max_brews numeric DEFAULT 0 NOT NULL,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT brew_capacity_capacity_group_check CHECK ((capacity_group = ANY (ARRAY['jk'::text, 'wp'::text]))),
    CONSTRAINT brew_capacity_week_number_check CHECK (((week_number >= 1) AND (week_number <= 53)))
);


--
-- Name: brew_planning; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.brew_planning (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    plan_group public.brew_plan_group NOT NULL,
    iso_year integer NOT NULL,
    week_number integer NOT NULL,
    recipe_id bigint,
    brew_count numeric DEFAULT 1 NOT NULL,
    hl numeric,
    is_priority boolean DEFAULT false NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    notes text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    recipe_group_id uuid,
    CONSTRAINT brew_planning_week_number_check CHECK (((week_number >= 1) AND (week_number <= 53)))
);


--
-- Name: brew_planning_history; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.brew_planning_history (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    brew_planning_id uuid NOT NULL,
    action text NOT NULL,
    before jsonb,
    after jsonb,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT brew_planning_history_action_check CHECK ((action = ANY (ARRAY['created'::text, 'updated'::text, 'deleted'::text])))
);


--
-- Name: users; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.users (
    id uuid NOT NULL,
    name text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    last_login_at timestamp with time zone,
    role_id integer,
    initials text,
    report_subscriptions text[] DEFAULT '{}'::text[] NOT NULL,
    CONSTRAINT users_report_subscriptions_check CHECK ((report_subscriptions <@ ARRAY['processing'::text]))
);


--
-- Name: brew_planning_history_detailed; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.brew_planning_history_detailed WITH (security_invoker='true') AS
 SELECT h.id,
    h.brew_planning_id,
    h.action,
    h.before,
    h.after,
    h.updated_by,
    u.name AS updated_by_name,
    h.updated_at
   FROM (public.brew_planning_history h
     LEFT JOIN public.users u ON ((u.id = h.updated_by)))
  ORDER BY h.updated_at DESC;


--
-- Name: brew_planning_splits; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.brew_planning_splits (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    brew_planning_id uuid NOT NULL,
    recipe_id bigint NOT NULL,
    recipe_group_id uuid,
    hl numeric NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: breweries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.breweries (
    id bigint NOT NULL,
    name text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: breweries_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.breweries ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.breweries_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: cellar_action_tags_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.cellar_action_tags ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.cellar_action_tags_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: cellar_plan_parts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.cellar_plan_parts (
    id bigint NOT NULL,
    code text NOT NULL,
    kind text NOT NULL,
    label text NOT NULL,
    shows_on text DEFAULT 'cellar_plan'::text NOT NULL,
    on_addition_day boolean DEFAULT false NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    tag_id bigint NOT NULL,
    CONSTRAINT cellar_plan_parts_code_check CHECK ((code ~ '^[a-z0-9_]+$'::text)),
    CONSTRAINT cellar_plan_parts_fixed_check CHECK (((kind = 'addition_timing'::text) OR ((code = kind) AND (shows_on = 'cellar_plan'::text) AND is_active))),
    CONSTRAINT cellar_plan_parts_kind_check CHECK ((kind = ANY (ARRAY['dry_warm'::text, 'cold_dry_hop'::text, 'cooling_lagering'::text, 'sample_lab'::text, 'dry_hop_at_lagering'::text, 'addition_timing'::text]))),
    CONSTRAINT cellar_plan_parts_shows_on_check CHECK ((shows_on = ANY (ARRAY['cellar_plan'::text, 'processing'::text])))
);


--
-- Name: cellar_plan_parts_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.cellar_plan_parts ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.cellar_plan_parts_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: contacts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.contacts (
    id bigint NOT NULL,
    supplier_id bigint,
    brewery_id bigint,
    name text NOT NULL,
    email text,
    phone text,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    is_order_contact boolean DEFAULT false NOT NULL,
    CONSTRAINT contacts_company_check CHECK ((num_nonnulls(supplier_id, brewery_id) = 1)),
    CONSTRAINT contacts_name_check CHECK ((btrim(name) <> ''::text)),
    CONSTRAINT contacts_order_contact_check CHECK (((NOT is_order_contact) OR ((supplier_id IS NOT NULL) AND (COALESCE(btrim(email), ''::text) <> ''::text))))
);


--
-- Name: TABLE contacts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.contacts IS 'Contact people of a supplier or a (contract) brewery; exactly one of supplier_id / brewery_id. People data.';


--
-- Name: COLUMN contacts.is_order_contact; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.contacts.is_order_contact IS 'This contact receives order emails from Order materials. At most one per supplier.';


--
-- Name: contacts_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.contacts ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.contacts_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: contract_line_status; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.contract_line_status AS
SELECT
    NULL::bigint AS id,
    NULL::bigint AS contract_id,
    NULL::bigint AS ingredient_id,
    NULL::uuid AS ingredient_group_id,
    NULL::numeric AS quantity,
    NULL::text AS unit,
    NULL::numeric AS price,
    NULL::text AS supplier,
    NULL::text AS contract_number,
    NULL::date AS start_date,
    NULL::date AS end_date,
    NULL::numeric AS booked,
    NULL::numeric AS open,
    NULL::bigint AS book_ins;


--
-- Name: contract_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.contract_lines (
    id bigint NOT NULL,
    contract_id bigint NOT NULL,
    ingredient_id bigint NOT NULL,
    quantity numeric NOT NULL,
    unit text NOT NULL,
    price numeric,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT contract_lines_price_check CHECK ((price >= (0)::numeric)),
    CONSTRAINT contract_lines_quantity_check CHECK ((quantity > (0)::numeric)),
    CONSTRAINT contract_lines_unit_check CHECK ((unit = ANY (ARRAY['g'::text, 'kg'::text, 'ml'::text, 'l'::text, 'pcs'::text])))
);


--
-- Name: COLUMN contract_lines.price; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.contract_lines.price IS 'Price per unit of the line (e.g. EUR per kg).';


--
-- Name: contract_lines_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.contract_lines ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.contract_lines_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: contracts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.contracts (
    id bigint NOT NULL,
    supplier text NOT NULL,
    contract_number text,
    start_date date NOT NULL,
    end_date date NOT NULL,
    note text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    CONSTRAINT contracts_period_check CHECK ((end_date >= start_date))
);


--
-- Name: contracts_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.contracts ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.contracts_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: document_types; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.document_types (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    code text NOT NULL,
    label text,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: edit_locks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.edit_locks (
    entity_type text NOT NULL,
    entity_key uuid NOT NULL,
    user_id uuid NOT NULL,
    locked_at timestamp with time zone DEFAULT now() NOT NULL,
    heartbeat_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT edit_locks_entity_type_check CHECK ((entity_type = ANY (ARRAY['recipe'::text, 'ingredient'::text])))
);


--
-- Name: email_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.email_log (
    id bigint NOT NULL,
    email_type text NOT NULL,
    recipients text[] NOT NULL,
    subject text NOT NULL,
    status text NOT NULL,
    error_message text,
    sent_by uuid,
    batch_id bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT email_log_email_type_check CHECK ((email_type = ANY (ARRAY['invite'::text, 'password_reset'::text, 'processing_report'::text]))),
    CONSTRAINT email_log_status_check CHECK ((status = ANY (ARRAY['sent'::text, 'failed'::text])))
);


--
-- Name: email_log_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.email_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.email_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: fermentation_log_entries_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.fermentation_log_entries ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.fermentation_log_entries_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: fermentation_log_entry_tags_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.fermentation_log_entry_tags ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.fermentation_log_entry_tags_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: filling_measurements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.filling_measurements (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    filling_session_id bigint NOT NULL,
    measured_time time without time zone,
    tpo_ppb numeric,
    hso_ppb numeric,
    do_ppb numeric,
    headspace_volume numeric,
    pressure_bar numeric,
    temp_c numeric,
    co2_gl numeric,
    keg_co2_gl numeric,
    keg_o2_ppb numeric,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    comment text
);


--
-- Name: filling_measurements_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.filling_measurements ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.filling_measurements_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: filling_session_articles_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.filling_session_articles ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.filling_session_articles_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: filling_session_materials; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.filling_session_materials (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    filling_session_id bigint NOT NULL,
    material_id bigint NOT NULL,
    quantity numeric,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    comment text,
    CONSTRAINT filling_session_materials_quantity_check CHECK ((quantity >= (0)::numeric))
);


--
-- Name: filling_session_materials_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.filling_session_materials ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.filling_session_materials_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: filling_sessions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.filling_sessions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.filling_sessions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: hbt_readings_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.hbt_readings ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.hbt_readings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: ingredient_categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ingredient_categories (
    id bigint NOT NULL,
    name text NOT NULL,
    uses_alpha_pct boolean DEFAULT false NOT NULL,
    uses_extract_pct boolean DEFAULT false NOT NULL,
    uses_yeast_factor boolean DEFAULT false NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    uses_malt_equivalent boolean DEFAULT false NOT NULL
);


--
-- Name: COLUMN ingredient_categories.uses_malt_equivalent; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredient_categories.uses_malt_equivalent IS 'Ingredients of this category show the Malt equivalent field (mash filter load).';


--
-- Name: ingredient_categories_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.ingredient_categories ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.ingredient_categories_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: ingredient_declarations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ingredient_declarations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    not_declarable boolean DEFAULT false NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: ingredient_documents; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ingredient_documents (
    id bigint NOT NULL,
    ingredient_id bigint NOT NULL,
    file_name text NOT NULL,
    storage_path text NOT NULL,
    size_bytes bigint,
    revision_date date NOT NULL,
    uploaded_by uuid,
    uploaded_at timestamp with time zone DEFAULT now() NOT NULL,
    document_type_id uuid NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    lot_id bigint,
    CONSTRAINT ingredient_documents_status_check CHECK ((status = ANY (ARRAY['active'::text, 'archived'::text])))
);


--
-- Name: COLUMN ingredient_documents.lot_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredient_documents.lot_id IS 'Book-in (lot) this CoA belongs to, uploaded on Book in material or QA intake control. One per lot.';


--
-- Name: ingredient_documents_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.ingredient_documents ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.ingredient_documents_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: ingredient_revisions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ingredient_revisions (
    id bigint NOT NULL,
    ingredient_id bigint NOT NULL,
    version_major integer NOT NULL,
    version_minor integer NOT NULL,
    date date DEFAULT CURRENT_DATE NOT NULL,
    changed_by_name text,
    change_description text,
    user_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: ingredient_revisions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.ingredient_revisions ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.ingredient_revisions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: recipe_ingredients; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_ingredients (
    id bigint NOT NULL,
    recipe_id bigint NOT NULL,
    ingredient_id bigint,
    addition_type text NOT NULL,
    quantity numeric,
    unit text,
    timing text,
    sort_order integer,
    note text,
    hop_dosing_tank integer,
    alpha_pct numeric,
    color_ebc numeric,
    all_in_first_brew boolean DEFAULT false NOT NULL,
    source_recipe_group_id uuid,
    CONSTRAINT recipe_ingredients_addition_type_check CHECK ((addition_type = ANY (ARRAY['malt'::text, 'boil_hop'::text, 'dry_hop'::text, 'brewhouse_addition'::text, 'cellar_addition'::text, 'yeast'::text, 'base_beer'::text]))),
    CONSTRAINT recipe_ingredients_base_beer_check CHECK ((((addition_type = 'base_beer'::text) = (source_recipe_group_id IS NOT NULL)) AND ((addition_type <> 'base_beer'::text) OR ((ingredient_id IS NULL) AND (quantity > (0)::numeric) AND (quantity <= (100)::numeric)))))
);


--
-- Name: ingredient_usage_counts; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.ingredient_usage_counts WITH (security_invoker='true') AS
 SELECT ingredient_id,
    count(DISTINCT recipe_id) AS recipe_count
   FROM public.recipe_ingredients
  WHERE (ingredient_id IS NOT NULL)
  GROUP BY ingredient_id;


--
-- Name: ingredients; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ingredients (
    id bigint NOT NULL,
    name text NOT NULL,
    unit text,
    price numeric,
    extract_pct numeric,
    alpha_pct numeric,
    yeast_factor numeric,
    supplier text,
    status text DEFAULT 'active'::text NOT NULL,
    created_by uuid,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    category_id bigint,
    version_major integer DEFAULT 1 NOT NULL,
    version_minor integer DEFAULT 0 NOT NULL,
    ingredient_group_id uuid DEFAULT gen_random_uuid() NOT NULL,
    version_status text DEFAULT 'current'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    supplier_2 text,
    price_2 numeric,
    price_unit_1 text,
    price_unit_2 text,
    color_ebc numeric,
    allergens jsonb,
    ingredient_declaration text,
    storage_temperature text,
    shelf_life numeric,
    shelf_life_after_opening numeric,
    density numeric,
    alcohol_pct numeric,
    shelf_life_unit text,
    shelf_life_after_opening_unit text,
    supplier_3 text,
    price_3 numeric,
    price_unit_3 text,
    price_per_kg numeric,
    price_per_kg_2 numeric,
    price_per_kg_3 numeric,
    minimum_stock numeric,
    malt_equivalent numeric,
    stock_unit text,
    mdrank_code text,
    mdrank_code_2 text,
    cross_contact_allergens jsonb,
    CONSTRAINT ingredients_cross_contact_allergens_check CHECK (((cross_contact_allergens IS NULL) OR ((jsonb_typeof(cross_contact_allergens) = 'array'::text) AND (NOT jsonb_path_exists(cross_contact_allergens, 'strict $[*]?(@.type() != "object")'::jsonpath)) AND (NOT jsonb_path_exists(cross_contact_allergens, '$[*]?((!(@."allergen" like_regex "^(gluten|crustaceans|eggs|fish|peanuts|soybeans|milk|nuts|celery|mustard|sesame|sulphites|lupin|molluscs)$") || !(@."unit" == "ppm" || @."unit" == "mg/kg")) || exists (@."max_mg_per_kg") && !(@."max_mg_per_kg" == null || @."max_mg_per_kg".type() == "number" && @."max_mg_per_kg" >= 0))'::jsonpath))))),
    CONSTRAINT ingredients_malt_equivalent_check CHECK (((malt_equivalent > (0)::numeric) AND (malt_equivalent <= 1.5))),
    CONSTRAINT ingredients_mdrank_code_2_check CHECK (((mdrank_code_2 IS NULL) OR ((mdrank_code_2 = btrim(mdrank_code_2)) AND (mdrank_code_2 <> ''::text) AND (mdrank_code IS NOT NULL) AND (mdrank_code_2 <> mdrank_code)))),
    CONSTRAINT ingredients_mdrank_code_check CHECK (((mdrank_code IS NULL) OR ((mdrank_code = btrim(mdrank_code)) AND (mdrank_code <> ''::text)))),
    CONSTRAINT ingredients_shelf_life_after_opening_unit_check CHECK (((shelf_life_after_opening_unit IS NULL) OR (shelf_life_after_opening_unit = ANY (ARRAY['hours'::text, 'days'::text, 'weeks'::text, 'months'::text, 'years'::text])))),
    CONSTRAINT ingredients_shelf_life_unit_check CHECK (((shelf_life_unit IS NULL) OR (shelf_life_unit = ANY (ARRAY['hours'::text, 'days'::text, 'weeks'::text, 'months'::text, 'years'::text])))),
    CONSTRAINT ingredients_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'active'::text, 'phasing_out'::text]))),
    CONSTRAINT ingredients_stock_unit_check CHECK (((stock_unit IS NULL) OR (stock_unit = ANY (ARRAY['kg'::text, 'g'::text, 'l'::text, 'ml'::text, 'hl'::text, 'pcs'::text])))),
    CONSTRAINT ingredients_version_status_check CHECK ((version_status = ANY (ARRAY['current'::text, 'archived'::text])))
);


--
-- Name: COLUMN ingredients.price_per_kg; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredients.price_per_kg IS 'Prijs per kg voor Supplier #1, los van prijs/eenheid_prijs_1 (die de doseereenheid volgt).';


--
-- Name: COLUMN ingredients.price_per_kg_2; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredients.price_per_kg_2 IS 'Prijs per kg voor Supplier #2.';


--
-- Name: COLUMN ingredients.price_per_kg_3; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredients.price_per_kg_3 IS 'Prijs per kg voor Supplier #3.';


--
-- Name: COLUMN ingredients.minimum_stock; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredients.minimum_stock IS 'Minimum stock in stock_unit; null = no minimum (ordered when needed).';


--
-- Name: COLUMN ingredients.malt_equivalent; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredients.malt_equivalent IS 'Mash filter load per kg relative to malt (Brewcalc ME factor). Empty = 1.';


--
-- Name: COLUMN ingredients.stock_unit; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredients.stock_unit IS 'Unit stock and minimum_stock are counted in (kg, g, l, ml, hl, pcs). Lots in another unit of the same kind are converted.';


--
-- Name: COLUMN ingredients.mdrank_code; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredients.mdrank_code IS 'MDrank article code of this ingredient (e.g. 010690): the link to the same material in MDrank.';


--
-- Name: COLUMN ingredients.mdrank_code_2; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredients.mdrank_code_2 IS 'Second MDrank article code, when MDrank holds this ingredient under two articles.';


--
-- Name: COLUMN ingredients.cross_contact_allergens; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ingredients.cross_contact_allergens IS 'Possible cross-contamination allergens from the supplier specification. null = not assessed, [] = none possible, [{allergen, max_mg_per_kg (null = no limit given), unit: ppm|mg/kg (as stated; same value), note}]. See allergens.js.';


--
-- Name: lots; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lots (
    id bigint NOT NULL,
    ingredient_id bigint NOT NULL,
    supplier text,
    lot_code text,
    received_date date DEFAULT CURRENT_DATE NOT NULL,
    quantity_received numeric NOT NULL,
    unit text,
    package_count text,
    location text,
    receiving_check boolean DEFAULT false NOT NULL,
    incoming_inspection boolean DEFAULT false NOT NULL,
    best_before_date date,
    alpha_pct numeric,
    status text DEFAULT 'active'::text NOT NULL,
    document_path text,
    note text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    received_by uuid,
    order_date date,
    order_number text,
    contract_line_id bigint,
    qa_status text,
    qa_reviewed_by uuid,
    qa_reviewed_at timestamp with time zone,
    qa_note text,
    purchase_order_line_id bigint,
    CONSTRAINT lots_qa_status_check CHECK (((qa_status IS NULL) OR (qa_status = ANY (ARRAY['approved'::text, 'rejected'::text])))),
    CONSTRAINT lots_status_check CHECK ((status = ANY (ARRAY['active'::text, 'empty'::text, 'closed'::text])))
);


--
-- Name: COLUMN lots.order_date; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lots.order_date IS 'Date the material was ordered (Book in material). Decides which contract a book-in counts against.';


--
-- Name: COLUMN lots.order_number; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lots.order_number IS 'Order number at the supplier (Book in material).';


--
-- Name: COLUMN lots.contract_line_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lots.contract_line_id IS 'Contract line this book-in counts against; set on insert by lots_pick_contract_line().';


--
-- Name: COLUMN lots.qa_status; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lots.qa_status IS 'QA intake control: approved / rejected / null (not reviewed). Set only by qa_review_lot().';


--
-- Name: COLUMN lots.qa_note; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lots.qa_note IS 'QA intake control: reason of a rejection.';


--
-- Name: COLUMN lots.purchase_order_line_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lots.purchase_order_line_id IS 'Order line this book-in delivers (Book in from Ordered materials).';


--
-- Name: ingredient_version_drift; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.ingredient_version_drift WITH (security_invoker='true') AS
 SELECT 'recipe line'::text AS kind,
    ri.id AS row_id,
    r.name AS context,
    i.id AS ingredient_id,
    i.name AS ingredient,
    ((i.version_major || '.'::text) || i.version_minor) AS version
   FROM ((public.recipe_ingredients ri
     JOIN public.recipes r ON ((r.id = ri.recipe_id)))
     JOIN public.ingredients i ON ((i.id = ri.ingredient_id)))
  WHERE ((r.status = ANY (ARRAY['active'::text, 'draft'::text])) AND (i.version_status = 'archived'::text))
UNION ALL
 SELECT 'lot'::text AS kind,
    l.id AS row_id,
    l.lot_code AS context,
    i.id AS ingredient_id,
    i.name AS ingredient,
    ((i.version_major || '.'::text) || i.version_minor) AS version
   FROM (public.lots l
     JOIN public.ingredients i ON ((i.id = l.ingredient_id)))
  WHERE (i.version_status = 'archived'::text)
UNION ALL
 SELECT 'contract line'::text AS kind,
    cl.id AS row_id,
    c.contract_number AS context,
    i.id AS ingredient_id,
    i.name AS ingredient,
    ((i.version_major || '.'::text) || i.version_minor) AS version
   FROM ((public.contract_lines cl
     JOIN public.contracts c ON ((c.id = cl.contract_id)))
     JOIN public.ingredients i ON ((i.id = cl.ingredient_id)))
  WHERE (i.version_status = 'archived'::text)
UNION ALL
 SELECT 'ingredient without current version'::text AS kind,
    NULL::bigint AS row_id,
    NULL::text AS context,
    min(i.id) AS ingredient_id,
    min(i.name) AS ingredient,
    NULL::text AS version
   FROM public.ingredients i
  GROUP BY i.ingredient_group_id
 HAVING (count(*) FILTER (WHERE (i.version_status = 'current'::text)) = 0);


--
-- Name: ingredients_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.ingredients ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.ingredients_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: inventory_audit_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.inventory_audit_log (
    id bigint NOT NULL,
    table_name text NOT NULL,
    row_id text NOT NULL,
    action text NOT NULL,
    old_data jsonb,
    new_data jsonb,
    changed_by uuid DEFAULT auth.uid(),
    changed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT inventory_audit_log_action_check CHECK ((action = ANY (ARRAY['insert'::text, 'update'::text, 'delete'::text])))
);


--
-- Name: TABLE inventory_audit_log; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.inventory_audit_log IS 'Who changed what in lots and stock_movements (security phase 6). Written only by log_inventory_change(); append-only.';


--
-- Name: inventory_audit_log_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.inventory_audit_log ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.inventory_audit_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_hbt_decisions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_hbt_decisions (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    batch_hbt_id bigint NOT NULL,
    decision text NOT NULL,
    reason text,
    decided_at timestamp with time zone DEFAULT now() NOT NULL,
    decided_by uuid DEFAULT auth.uid() NOT NULL,
    CONSTRAINT lab_hbt_decisions_check CHECK (((decision = 'released'::text) OR (NULLIF(btrim(reason), ''::text) IS NOT NULL))),
    CONSTRAINT lab_hbt_decisions_decision_check CHECK ((decision = ANY (ARRAY['released'::text, 'blocked'::text, 'withdrawn'::text])))
);


--
-- Name: TABLE lab_hbt_decisions; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_hbt_decisions IS 'Lab release / block of an HBT, append only; the newest row per HBT is its state (withdrawn = waiting). Written by lab_hbt_decide().';


--
-- Name: lab_hbt_decisions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_hbt_decisions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_hbt_decisions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_micro_plates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_micro_plates (
    id bigint NOT NULL,
    round_id bigint NOT NULL,
    "position" smallint NOT NULL,
    sample_id bigint NOT NULL,
    volume_ml numeric,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT lab_micro_plates_check CHECK ((("position" = 0) = (volume_ml IS NULL))),
    CONSTRAINT lab_micro_plates_position_check CHECK ((("position" >= 0) AND ("position" <= 6))),
    CONSTRAINT lab_micro_plates_volume_ml_check CHECK ((volume_ml > (0)::numeric))
);


--
-- Name: TABLE lab_micro_plates; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_micro_plates IS 'A sample plated in a micro round. Position 0 = flow cabinet, 1–5 = samples, 6 = negative control. Plate number on the day sheet: (round_no - 1) * 6 + position.';


--
-- Name: lab_micro_plates_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_micro_plates ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_micro_plates_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_micro_rounds; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_micro_rounds (
    id bigint NOT NULL,
    plated_on date DEFAULT CURRENT_DATE NOT NULL,
    round_no smallint NOT NULL,
    read_on date NOT NULL,
    plated_by uuid DEFAULT auth.uid(),
    counts_entered_at timestamp with time zone,
    counts_entered_by uuid,
    comment text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT lab_micro_rounds_check CHECK ((read_on >= plated_on)),
    CONSTRAINT lab_micro_rounds_check1 CHECK (((counts_entered_at IS NULL) = (counts_entered_by IS NULL))),
    CONSTRAINT lab_micro_rounds_round_no_check CHECK (((round_no >= 1) AND (round_no <= 4)))
);


--
-- Name: TABLE lab_micro_rounds; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_micro_rounds IS 'A micro plating round: round 1–4 of a plating day, read on read_on.';


--
-- Name: lab_micro_rounds_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_micro_rounds ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_micro_rounds_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_parameters; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_parameters (
    id bigint NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    unit text,
    category text NOT NULL,
    value_type text DEFAULT 'number'::text NOT NULL,
    decimals smallint,
    agar text,
    organism text,
    recipe_target text,
    instrument text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT lab_parameters_agar_check CHECK ((agar = ANY (ARRAY['nbb_a'::text, 'nbb_b'::text, 'wln'::text, 'rr'::text, 'macconkey'::text, 'wld'::text]))),
    CONSTRAINT lab_parameters_category_check CHECK ((category = ANY (ARRAY['process'::text, 'physical'::text, 'yeast'::text, 'micro'::text, 'sensory'::text]))),
    CONSTRAINT lab_parameters_check CHECK (((category = 'micro'::text) OR ((agar IS NULL) AND (organism IS NULL)))),
    CONSTRAINT lab_parameters_code_check CHECK ((code ~ '^[a-z0-9_]+$'::text)),
    CONSTRAINT lab_parameters_decimals_check CHECK (((decimals >= 0) AND (decimals <= 4))),
    CONSTRAINT lab_parameters_instrument_check CHECK ((btrim(instrument) <> ''::text)),
    CONSTRAINT lab_parameters_name_check CHECK ((btrim(name) <> ''::text)),
    CONSTRAINT lab_parameters_organism_check CHECK ((organism = ANY (ARRAY['bacteria'::text, 'yeast'::text]))),
    CONSTRAINT lab_parameters_recipe_target_check CHECK ((recipe_target = ANY (ARRAY['original_extract'::text, 'final_extract'::text, 'alcohol'::text, 'bitterness'::text, 'color'::text, 'ph'::text, 'adf_pct'::text, 'turbidity_lab'::text, 'headspace_o2'::text, 'dissolved_o2'::text, 'co2_by_package'::text]))),
    CONSTRAINT lab_parameters_value_type_check CHECK ((value_type = ANY (ARRAY['number'::text, 'presence'::text, 'pass_fail'::text, 'text'::text])))
);


--
-- Name: TABLE lab_parameters; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_parameters IS 'Lab parameters (alcohol, RE, pH, WLN, ...). The target comes from recipe_specs (recipe_target) or from the spec rule.';


--
-- Name: COLUMN lab_parameters.recipe_target; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lab_parameters.recipe_target IS 'recipe_specs column with the beer''s target; null = the target is fixed in the spec rule.';


--
-- Name: lab_parameters_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_parameters ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_parameters_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_request_parameters; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_request_parameters (
    request_id bigint NOT NULL,
    parameter_id bigint NOT NULL
);


--
-- Name: TABLE lab_request_parameters; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_request_parameters IS 'Analyses asked for in a lab request.';


--
-- Name: lab_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_requests (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    stage text NOT NULL,
    tank_id bigint,
    batch_hbt_id bigint,
    package_type text,
    sample_point text,
    reason text,
    due_at timestamp with time zone,
    status text DEFAULT 'open'::text NOT NULL,
    taken_at timestamp with time zone,
    taken_by uuid,
    cancelled_at timestamp with time zone,
    cancelled_by uuid,
    cancel_reason text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT lab_requests_check CHECK (((status = 'taken'::text) = ((taken_at IS NOT NULL) AND (taken_by IS NOT NULL)))),
    CONSTRAINT lab_requests_check1 CHECK (((status = 'cancelled'::text) = ((cancelled_at IS NOT NULL) AND (cancelled_by IS NOT NULL)))),
    CONSTRAINT lab_requests_package_type_check CHECK ((package_type = ANY (ARRAY['bottle'::text, 'can'::text, 'keg'::text]))),
    CONSTRAINT lab_requests_stage_check CHECK ((stage = ANY (ARRAY['cellar'::text, 'processing'::text, 'hbt'::text, 'end_product'::text]))),
    CONSTRAINT lab_requests_status_check CHECK ((status = ANY (ARRAY['open'::text, 'taken'::text, 'cancelled'::text])))
);


--
-- Name: TABLE lab_requests; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_requests IS 'Lab asks for a sample of a batch. Shown on Active batches; marking it taken registers the sample (lab_samples.lab_request_id).';


--
-- Name: lab_requests_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_requests ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_requests_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_results; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_results (
    id bigint NOT NULL,
    sample_id bigint NOT NULL,
    parameter_id bigint NOT NULL,
    value_number numeric,
    value_bool boolean,
    value_text text,
    spec_rule_id bigint,
    target numeric,
    tl_low numeric,
    cl_low numeric,
    cl_high numeric,
    tl_high numeric,
    verdict text DEFAULT 'no_spec'::text NOT NULL,
    comment text,
    measured_at timestamp with time zone DEFAULT now() NOT NULL,
    measured_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    colony_count integer,
    CONSTRAINT lab_results_check CHECK ((num_nonnulls(value_number, value_bool, value_text) <= 1)),
    CONSTRAINT lab_results_colony_count_check CHECK ((colony_count >= 0)),
    CONSTRAINT lab_results_verdict_check CHECK ((verdict = ANY (ARRAY['in_spec'::text, 'warning'::text, 'out_of_spec'::text, 'no_spec'::text, 'no_value'::text])))
);


--
-- Name: TABLE lab_results; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_results IS 'One value per parameter of a lab sample, with a copy of the limits and the verdict.';


--
-- Name: COLUMN lab_results.value_bool; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lab_results.value_bool IS 'presence: true = detected; pass_fail: true = pass.';


--
-- Name: COLUMN lab_results.colony_count; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lab_results.colony_count IS 'Micro: colonies counted on the plate. value_number is then cfu/100 ml from the plated volume (capped at 100).';


--
-- Name: lab_results_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_results ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_results_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_sample_type_parameters; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_sample_type_parameters (
    sample_type text NOT NULL,
    parameter_id bigint NOT NULL
);


--
-- Name: TABLE lab_sample_type_parameters; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_sample_type_parameters IS 'The analyses that can be done on a sample type.';


--
-- Name: lab_sample_types; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_sample_types (
    code text NOT NULL,
    name text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    CONSTRAINT lab_sample_types_code_check CHECK ((code ~ '^[a-z0-9_]+$'::text)),
    CONSTRAINT lab_sample_types_name_check CHECK ((btrim(name) <> ''::text))
);


--
-- Name: TABLE lab_sample_types; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_sample_types IS 'Kinds of lab sample (beer; later CIP, water, swabs ...), each with its own analyses.';


--
-- Name: lab_samples; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_samples (
    id bigint NOT NULL,
    sample_type text DEFAULT 'beer'::text NOT NULL,
    batch_id bigint,
    stage text,
    tank_id bigint,
    batch_hbt_id bigint,
    filling_session_id bigint,
    package_type text,
    location_note text,
    sampled_at timestamp with time zone DEFAULT now() NOT NULL,
    lab_request_id bigint,
    source text DEFAULT 'manual'::text NOT NULL,
    import_ref text,
    comment text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT lab_samples_check CHECK (((batch_id IS NOT NULL) OR (btrim(COALESCE(location_note, ''::text)) <> ''::text))),
    CONSTRAINT lab_samples_check1 CHECK (((sample_type = 'beer'::text) = (stage IS NOT NULL))),
    CONSTRAINT lab_samples_check2 CHECK (((source = 'request'::text) = (lab_request_id IS NOT NULL))),
    CONSTRAINT lab_samples_check3 CHECK (((source = 'import'::text) = (import_ref IS NOT NULL))),
    CONSTRAINT lab_samples_package_type_check CHECK ((package_type = ANY (ARRAY['bottle'::text, 'can'::text, 'keg'::text]))),
    CONSTRAINT lab_samples_source_check CHECK ((source = ANY (ARRAY['manual'::text, 'request'::text, 'import'::text]))),
    CONSTRAINT lab_samples_stage_check CHECK ((stage = ANY (ARRAY['cellar'::text, 'processing'::text, 'hbt'::text, 'end_product'::text])))
);


--
-- Name: TABLE lab_samples; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_samples IS 'A lab sample: beer of a batch (or a place) at a stage, or another sample_type. Added by hand for now.';


--
-- Name: COLUMN lab_samples.location_note; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lab_samples.location_note IS 'Where the sample came from when it is not a batch tank, or extra detail (e.g. "Can 33 cl, start of filling").';


--
-- Name: lab_samples_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_samples ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_samples_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_spec_rules; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_spec_rules (
    id bigint NOT NULL,
    parameter_id bigint NOT NULL,
    stage text NOT NULL,
    band_parameter_id bigint,
    band_from numeric,
    band_to numeric,
    beer_group smallint,
    package_type text,
    limit_mode text NOT NULL,
    target_value numeric,
    target_offset numeric DEFAULT 0 NOT NULL,
    tl_low numeric,
    cl_low numeric,
    cl_high numeric,
    tl_high numeric,
    frequency text,
    comment text,
    bible_version text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    recorded_in text,
    condition_text text,
    spec_text text,
    CONSTRAINT lab_spec_rules_beer_group_check CHECK ((beer_group = ANY (ARRAY[1, 2]))),
    CONSTRAINT lab_spec_rules_bible_version_check CHECK ((btrim(bible_version) <> ''::text)),
    CONSTRAINT lab_spec_rules_check CHECK (((band_parameter_id IS NOT NULL) OR ((band_from IS NULL) AND (band_to IS NULL)))),
    CONSTRAINT lab_spec_rules_check1 CHECK (((band_from IS NULL) OR (band_to IS NULL) OR (band_from <= band_to))),
    CONSTRAINT lab_spec_rules_check2 CHECK (((limit_mode = 'absolute'::text) OR ((COALESCE(tl_low, (0)::numeric) >= (0)::numeric) AND (COALESCE(cl_low, (0)::numeric) >= (0)::numeric) AND (COALESCE(cl_high, (0)::numeric) >= (0)::numeric) AND (COALESCE(tl_high, (0)::numeric) >= (0)::numeric)))),
    CONSTRAINT lab_spec_rules_check3 CHECK (((COALESCE(tl_low, cl_low, cl_high, tl_high) IS NOT NULL) OR (spec_text IS NOT NULL))),
    CONSTRAINT lab_spec_rules_condition_text_check CHECK ((btrim(condition_text) <> ''::text)),
    CONSTRAINT lab_spec_rules_limit_mode_check CHECK ((limit_mode = ANY (ARRAY['deviation'::text, 'absolute'::text]))),
    CONSTRAINT lab_spec_rules_package_type_check CHECK ((package_type = ANY (ARRAY['bottle'::text, 'can'::text, 'keg'::text]))),
    CONSTRAINT lab_spec_rules_spec_text_check CHECK ((btrim(spec_text) <> ''::text)),
    CONSTRAINT lab_spec_rules_stage_check CHECK ((stage = ANY (ARRAY['fermentation'::text, 'cellar'::text, 'processing'::text, 'hbt'::text, 'end_product'::text])))
);


--
-- Name: TABLE lab_spec_rules; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_spec_rules IS 'Spec bible: allowed deviation (TL-, CL-, CL+, TL+) per parameter and stage, optionally per band, beer group or package.';


--
-- Name: COLUMN lab_spec_rules.band_to; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lab_spec_rules.band_to IS 'The band ends before this target value (target < band_to); band_from is included.';


--
-- Name: COLUMN lab_spec_rules.recorded_in; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lab_spec_rules.recorded_in IS 'Where the value is recorded (the Link column of the Excel spec bible), e.g. Control charts, Batch report.';


--
-- Name: COLUMN lab_spec_rules.condition_text; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lab_spec_rules.condition_text IS 'A condition in words that the app does not apply itself (e.g. "Lag phase", "Lager yeast type"); shown in the When column of the spec bible.';


--
-- Name: COLUMN lab_spec_rules.spec_text; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lab_spec_rules.spec_text IS 'A spec in words (e.g. the organoleptic requirements). A rule with only a spec_text is shown in the spec bible but not used for judging.';


--
-- Name: lab_spec_rules_history; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_spec_rules_history (
    id bigint NOT NULL,
    rule_id bigint NOT NULL,
    changed_at timestamp with time zone DEFAULT now() NOT NULL,
    changed_by uuid,
    action text NOT NULL,
    old_values jsonb,
    new_values jsonb,
    CONSTRAINT lab_spec_rules_history_action_check CHECK ((action = ANY (ARRAY['insert'::text, 'update'::text, 'delete'::text])))
);


--
-- Name: lab_spec_rules_history_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_spec_rules_history ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_spec_rules_history_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_spec_rules_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_spec_rules ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_spec_rules_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: lab_spec_versions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lab_spec_versions (
    id bigint NOT NULL,
    stage text NOT NULL,
    version text NOT NULL,
    issued_on date NOT NULL,
    change text NOT NULL,
    initials text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT lab_spec_versions_change_check CHECK ((btrim(change) <> ''::text)),
    CONSTRAINT lab_spec_versions_stage_check CHECK ((stage = ANY (ARRAY['fermentation'::text, 'cellar'::text, 'processing'::text, 'hbt'::text, 'end_product'::text]))),
    CONSTRAINT lab_spec_versions_version_check CHECK ((btrim(version) <> ''::text))
);


--
-- Name: TABLE lab_spec_versions; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lab_spec_versions IS 'Document history of the spec bible per stage (sheet): version, what changed, date and initials, as at the bottom of each Excel sheet.';


--
-- Name: lab_spec_versions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lab_spec_versions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lab_spec_versions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: stock_movements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.stock_movements (
    id bigint NOT NULL,
    lot_id bigint,
    movement_type text NOT NULL,
    quantity numeric NOT NULL,
    batch_id bigint,
    recipe_ingredient_id bigint,
    note text,
    booked_in_accounting boolean DEFAULT false NOT NULL,
    booked_by uuid,
    booked_at timestamp with time zone,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    entered_quantity numeric,
    entered_unit text,
    reason text NOT NULL,
    source text DEFAULT 'manual'::text NOT NULL,
    batch_ingredient_id bigint,
    dosing_check_id bigint,
    log_entry_tag_id bigint,
    CONSTRAINT stock_movements_batch_reason_check CHECK (((reason <> ALL (ARRAY['normal'::text, 'off_recipe'::text])) OR (batch_id IS NOT NULL))),
    CONSTRAINT stock_movements_movement_type_check CHECK ((movement_type = ANY (ARRAY['receipt'::text, 'reservation'::text, 'consumption'::text, 'correction'::text]))),
    CONSTRAINT stock_movements_picking_line_check CHECK (((source = 'manual'::text) OR ((batch_ingredient_id IS NOT NULL) AND (batch_id IS NOT NULL) AND (lot_id IS NOT NULL)))),
    CONSTRAINT stock_movements_reason_check CHECK ((reason = ANY (ARRAY['normal'::text, 'off_recipe'::text, 'spoilage'::text, 'correction'::text, 'on_loan'::text]))),
    CONSTRAINT stock_movements_source_check CHECK ((source = ANY (ARRAY['manual'::text, 'order_picking'::text, 'addition'::text])))
);


--
-- Name: COLUMN stock_movements.reason; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.stock_movements.reason IS 'Why it is booked out: normal (addition as planned), off_recipe, spoilage, correction. Exactly one, required.';


--
-- Name: COLUMN stock_movements.source; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.stock_movements.source IS 'manual = Book out material / Stock overview; order_picking = picked on the batch Overview; addition = yeast or cellar addition booked when it was added (Brewing, Fermentation log, Processing). Only normal order picking skips accounting sign-off.';


--
-- Name: COLUMN stock_movements.batch_ingredient_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.stock_movements.batch_ingredient_id IS 'The batch line (batch_ingredients) a picked lot is for. Quantities are in the lot unit; a negative quantity returns stock to the lot.';


--
-- Name: COLUMN stock_movements.dosing_check_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.stock_movements.dosing_check_id IS 'The Processing tick (batch_dosing_checks) this addition book-out belongs to; removing the tick returns the lots first.';


--
-- Name: COLUMN stock_movements.log_entry_tag_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.stock_movements.log_entry_tag_id IS 'The Fermentation log action tag this addition book-out belongs to; removing the tag returns the lots first.';


--
-- Name: lot_balances; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.lot_balances WITH (security_invoker='true') AS
 SELECT l.id AS lot_id,
    l.ingredient_id,
    i.ingredient_group_id,
    l.lot_code,
    l.unit,
    l.status,
    l.received_date,
    l.best_before_date,
    l.quantity_received,
    COALESCE(m.booked_out, (0)::numeric) AS booked_out,
    (l.quantity_received - COALESCE(m.booked_out, (0)::numeric)) AS remaining
   FROM ((public.lots l
     JOIN public.ingredients i ON ((i.id = l.ingredient_id)))
     LEFT JOIN ( SELECT stock_movements.lot_id,
            sum(stock_movements.quantity) AS booked_out
           FROM public.stock_movements
          WHERE (stock_movements.movement_type = 'consumption'::text)
          GROUP BY stock_movements.lot_id) m ON ((m.lot_id = l.id)));


--
-- Name: VIEW lot_balances; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON VIEW public.lot_balances IS 'Per lot: received, booked out (consumption, negative = returned) and remaining, in the lot unit.';


--
-- Name: lots_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.lots ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.lots_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: order_email_templates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.order_email_templates (
    language text NOT NULL,
    subject text NOT NULL,
    body text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid DEFAULT auth.uid(),
    CONSTRAINT order_email_templates_body_check CHECK ((POSITION(('{lines}'::text) IN (body)) > 0)),
    CONSTRAINT order_email_templates_language_check CHECK ((language = ANY (ARRAY['nl'::text, 'en'::text]))),
    CONSTRAINT order_email_templates_subject_check CHECK ((btrim(subject) <> ''::text))
);


--
-- Name: TABLE order_email_templates; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.order_email_templates IS 'Standard order email per language for Order materials; placeholders {contact} {lines} {order_number} {delivery_date} {sender}.';


--
-- Name: packaging_article_materials; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.packaging_article_materials (
    id bigint NOT NULL,
    article_id bigint NOT NULL,
    material_id bigint NOT NULL,
    quantity numeric NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    sort_order integer DEFAULT 0 NOT NULL,
    CONSTRAINT packaging_article_materials_quantity_check CHECK ((quantity > (0)::numeric))
);


--
-- Name: COLUMN packaging_article_materials.sort_order; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.packaging_article_materials.sort_order IS 'Order of the material lines within an SKU (Packaging, drag and drop; Filling report book-out list).';


--
-- Name: packaging_article_materials_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.packaging_article_materials ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.packaging_article_materials_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: packaging_articles_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.packaging_articles ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.packaging_articles_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: packaging_materials; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.packaging_materials (
    id bigint NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    unit text DEFAULT 'pcs'::text NOT NULL,
    mdrank_article_number text,
    sort_order integer DEFAULT 0 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    category text DEFAULT 'other'::text NOT NULL,
    reorder_level numeric,
    CONSTRAINT packaging_materials_category_check CHECK ((category = ANY (ARRAY['bottle'::text, 'can'::text, 'label'::text, 'closure'::text, 'box'::text, 'keg'::text, 'other'::text]))),
    CONSTRAINT packaging_materials_code_check CHECK ((code ~ '^[a-z0-9_]+$'::text)),
    CONSTRAINT packaging_materials_reorder_level_check CHECK ((reorder_level >= (0)::numeric))
);


--
-- Name: COLUMN packaging_materials.category; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.packaging_materials.category IS 'Kind of material, groups the Materials list and later the packaging stock: bottle, can, label, closure, box, keg, other.';


--
-- Name: COLUMN packaging_materials.reorder_level; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.packaging_materials.reorder_level IS 'Minimum stock in the material unit; below this the material should be ordered. Empty = no warning. For the packaging stock keeping to come.';


--
-- Name: packaging_materials_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.packaging_materials ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.packaging_materials_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: permission_modules; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.permission_modules (
    module_key text NOT NULL,
    name text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL
);


--
-- Name: processing_comments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.processing_comments (
    id bigint NOT NULL,
    batch_id bigint NOT NULL,
    comment_time time without time zone,
    comment text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid
);


--
-- Name: processing_comments_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.processing_comments ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.processing_comments_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: processing_sessions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.processing_sessions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.processing_sessions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: product_articles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.product_articles (
    id bigint NOT NULL,
    product_id bigint NOT NULL,
    article_id bigint NOT NULL,
    ean text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT product_articles_ean_check CHECK (((ean IS NULL) OR (ean ~ '^([0-9]{8}|[0-9]{12,14})$'::text)))
);


--
-- Name: TABLE product_articles; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.product_articles IS 'Which packaging articles a product is sold in, with the EAN of each.';


--
-- Name: product_articles_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.product_articles ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.product_articles_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: product_sheet_revisions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.product_sheet_revisions (
    id bigint NOT NULL,
    product_sheet_id bigint NOT NULL,
    version integer NOT NULL,
    recipe_version_major integer,
    recipe_version_minor integer,
    date date DEFAULT CURRENT_DATE NOT NULL,
    changed_by_name text,
    change_description text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: product_sheet_revisions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.product_sheet_revisions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.product_sheet_revisions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: product_sheets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.product_sheets (
    id bigint NOT NULL,
    recipe_group_id uuid NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    current_version integer DEFAULT 1 NOT NULL,
    excise_tax_category text,
    barrel_aged_hl numeric,
    barrel_type text,
    barrel_days numeric,
    energy_kj numeric,
    energy_kcal numeric,
    fat_g numeric,
    carbohydrates_g numeric,
    protein_g numeric,
    salt_g numeric,
    remarks text,
    sync_snapshot jsonb,
    based_on_version_major integer,
    based_on_version_minor integer,
    updated_at timestamp with time zone,
    updated_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid,
    CONSTRAINT product_sheets_status_check CHECK ((status = ANY (ARRAY['active'::text, 'archived'::text])))
);


--
-- Name: COLUMN product_sheets.sync_snapshot; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.product_sheets.sync_snapshot IS 'Snapshot van alleen de label-relevante receptvelden bij de laatste Update, voor de rood/groen sync-status. Vergelijk live tegen dezelfde velden, niet tegen recipes.versie_major/minor als geheel.';


--
-- Name: product_sheet_status; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.product_sheet_status WITH (security_invoker='true') AS
 SELECT id AS product_sheet_id,
    recipe_group_id,
    status,
    current_version,
    updated_at,
    based_on_version_major,
    based_on_version_minor,
    (sync_snapshot ->> 'hash'::text) AS stored_hash,
    public.product_sheet_relevant_hash(recipe_group_id) AS current_hash,
    COALESCE(((sync_snapshot ->> 'hash'::text) = public.product_sheet_relevant_hash(recipe_group_id)), false) AS in_sync
   FROM public.product_sheets ps
  WHERE (status <> 'archived'::text);


--
-- Name: product_sheets_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.product_sheets ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.product_sheets_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: products; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.products (
    id bigint NOT NULL,
    name text NOT NULL,
    brewery_id bigint NOT NULL,
    best_before_bottle_months integer,
    best_before_can_months integer,
    best_before_keg_months integer,
    is_active boolean DEFAULT true NOT NULL,
    comment text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT products_best_before_bottle_months_check CHECK ((best_before_bottle_months > 0)),
    CONSTRAINT products_best_before_can_months_check CHECK ((best_before_can_months > 0)),
    CONSTRAINT products_best_before_keg_months_check CHECK ((best_before_keg_months > 0)),
    CONSTRAINT products_name_check CHECK ((btrim(name) <> ''::text))
);


--
-- Name: TABLE products; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.products IS 'Beer as it is sold (sales name), kept by planning. Client, best-before months per package, EANs in product_articles.';


--
-- Name: COLUMN products.brewery_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.products.brewery_id IS 'Client: the brewery the product is filled for (Jopen for own beer).';


--
-- Name: COLUMN products.best_before_keg_months; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.products.best_before_keg_months IS 'Best before for kegs and tank beer, in months after the filling date (18 = 1.5 years, 240 = barrel aged).';


--
-- Name: COLUMN products.is_active; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.products.is_active IS 'false = old product: kept for history, not offered on the filling report.';


--
-- Name: products_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.products ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.products_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: purchase_order_line_status; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.purchase_order_line_status AS
SELECT
    NULL::bigint AS id,
    NULL::bigint AS purchase_order_id,
    NULL::bigint AS ingredient_id,
    NULL::numeric AS quantity,
    NULL::text AS unit,
    NULL::integer AS sort_order,
    NULL::timestamp with time zone AS closed_at,
    NULL::numeric AS booked,
    NULL::bigint AS book_ins,
    NULL::text AS state;


--
-- Name: purchase_order_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.purchase_order_lines (
    id bigint NOT NULL,
    purchase_order_id bigint NOT NULL,
    ingredient_id bigint NOT NULL,
    quantity numeric NOT NULL,
    unit text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    closed_at timestamp with time zone,
    closed_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT purchase_order_lines_quantity_check CHECK ((quantity > (0)::numeric)),
    CONSTRAINT purchase_order_lines_unit_check CHECK ((unit = ANY (ARRAY['g'::text, 'kg'::text, 'ml'::text, 'l'::text, 'pcs'::text])))
);


--
-- Name: COLUMN purchase_order_lines.closed_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.purchase_order_lines.closed_at IS 'Set when a partly delivered line is closed by hand: the rest will not come.';


--
-- Name: purchase_order_lines_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.purchase_order_lines ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.purchase_order_lines_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: purchase_order_status; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.purchase_order_status AS
SELECT
    NULL::bigint AS id,
    NULL::text AS supplier,
    NULL::text AS order_number,
    NULL::date AS order_date,
    NULL::date AS expected_delivery_date,
    NULL::text AS note,
    NULL::text AS email_language,
    NULL::timestamp with time zone AS cancelled_at,
    NULL::text AS cancel_reason,
    NULL::timestamp with time zone AS created_at,
    NULL::bigint AS line_count,
    NULL::bigint AS lines_done,
    NULL::numeric AS book_ins,
    NULL::text AS status;


--
-- Name: purchase_orders; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.purchase_orders (
    id bigint NOT NULL,
    supplier text NOT NULL,
    order_number text NOT NULL,
    order_date date DEFAULT CURRENT_DATE NOT NULL,
    expected_delivery_date date,
    note text,
    email_language text,
    cancelled_at timestamp with time zone,
    cancelled_by uuid,
    cancel_reason text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    CONSTRAINT purchase_orders_email_language_check CHECK ((email_language = ANY (ARRAY['nl'::text, 'en'::text]))),
    CONSTRAINT purchase_orders_order_number_check CHECK ((btrim(order_number) <> ''::text))
);


--
-- Name: TABLE purchase_orders; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.purchase_orders IS 'Orders placed at a supplier on Order materials. Status comes from purchase_order_status.';


--
-- Name: COLUMN purchase_orders.email_language; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.purchase_orders.email_language IS 'Language of the order email (nl / en); null = ordered without an email (e.g. in a webshop).';


--
-- Name: purchase_orders_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.purchase_orders ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.purchase_orders_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: recipe_brewing_specs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_brewing_specs (
    recipe_id bigint NOT NULL,
    mash_filter_chambers numeric,
    roller_mill text,
    mash_thickness numeric,
    boil_volume numeric,
    wort_precooler_temp numeric,
    brew_final_volume numeric,
    target_evaporation numeric,
    boil_intensity numeric,
    whirlpool_rest numeric,
    lauter_factor numeric,
    special_bin_load_kg numeric,
    special_bin_name text,
    mash_in_temp numeric,
    mash_in_time numeric,
    mash_step1_temp numeric,
    mash_step1_time numeric,
    mash_step2_temp numeric,
    mash_step2_time numeric,
    mash_step3_temp numeric,
    mash_step3_time numeric,
    mash_step4_temp numeric,
    mash_step4_time numeric,
    mash_out_temp numeric,
    mash_out_time numeric,
    cumulative_sparge_volume numeric,
    expected_extract_boil_start numeric,
    water_addition_volume_cooling numeric,
    sparge_1 numeric,
    sparge_2 numeric,
    sparge_3 numeric,
    sparge_4 numeric,
    first_wort numeric,
    sparge_water numeric,
    sparge_runoff numeric,
    total_lautered_volume numeric,
    mash_in_acid_l numeric,
    mash_in_tannins_l numeric,
    boil_acid_l numeric,
    inline_sparge_acid_l numeric,
    mash_water numeric,
    ph_mash text,
    ph_boil_start text,
    ph_boil_end text,
    aeration numeric,
    original_gravity_correction_brewhouse numeric,
    brewhouse_recipe_name_wp text,
    brewhouse_recipe_name_jk text,
    boil_time_min numeric,
    design_cast_extract numeric,
    design_hop_correction numeric,
    design_whirlpool_loss_pct numeric,
    design_brewhouse_loss_pct numeric,
    CONSTRAINT recipe_brewing_specs_design_check CHECK ((((design_cast_extract IS NULL) OR ((design_cast_extract > (0)::numeric) AND (design_cast_extract < (40)::numeric))) AND ((design_hop_correction IS NULL) OR ((design_hop_correction >= (0)::numeric) AND (design_hop_correction <= (10)::numeric))) AND ((design_whirlpool_loss_pct IS NULL) OR ((design_whirlpool_loss_pct >= (0)::numeric) AND (design_whirlpool_loss_pct < (100)::numeric))) AND ((design_brewhouse_loss_pct IS NULL) OR ((design_brewhouse_loss_pct >= (0)::numeric) AND (design_brewhouse_loss_pct < (100)::numeric)))))
);


--
-- Name: COLUMN recipe_brewing_specs.design_cast_extract; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.recipe_brewing_specs.design_cast_extract IS 'Brewhouse design: extract at casting (deg P); above the original extract means dilution water.';


--
-- Name: COLUMN recipe_brewing_specs.design_hop_correction; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.recipe_brewing_specs.design_hop_correction IS 'Brewhouse design: factor on the whirlpool loss for the hop load (Brewcalc 3 for hoppy beers).';


--
-- Name: COLUMN recipe_brewing_specs.design_whirlpool_loss_pct; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.recipe_brewing_specs.design_whirlpool_loss_pct IS 'Brewhouse design: standard whirlpool loss in % (Brewcalc 2).';


--
-- Name: COLUMN recipe_brewing_specs.design_brewhouse_loss_pct; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.recipe_brewing_specs.design_brewhouse_loss_pct IS 'Brewhouse design: mash and filter loss in % of the lab extract (lab extract to the start of the boil). Empty = 7.';


--
-- Name: recipe_cellar_steps; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_cellar_steps (
    id bigint NOT NULL,
    recipe_id bigint NOT NULL,
    sort_order integer NOT NULL,
    tag_id bigint NOT NULL,
    title text NOT NULL,
    description text,
    trigger_type text NOT NULL,
    trigger_value numeric,
    trigger_tol numeric,
    planned_day numeric,
    recipe_ingredient_ids bigint[] DEFAULT '{}'::bigint[] NOT NULL,
    starts_lagering boolean DEFAULT false NOT NULL,
    is_generated boolean DEFAULT true NOT NULL,
    generated_key text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT recipe_cellar_steps_day_check CHECK (((trigger_type <> 'day'::text) OR (planned_day IS NOT NULL))),
    CONSTRAINT recipe_cellar_steps_trigger_type_check CHECK ((trigger_type = ANY (ARRAY['extract'::text, 'day'::text, 'after_previous'::text, 'temperature'::text])))
);


--
-- Name: recipe_cellar_steps_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.recipe_cellar_steps ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.recipe_cellar_steps_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: recipe_comments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_comments (
    recipe_id bigint NOT NULL,
    comments text[]
);


--
-- Name: recipe_costs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_costs (
    recipe_id bigint NOT NULL,
    cost_cellar_per_kge numeric,
    cost_brewhouse_per_kge numeric,
    cost_ingredients_per_hl numeric,
    beer_loss_pct numeric
);


--
-- Name: recipe_default_products; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_default_products (
    recipe_group_id uuid NOT NULL,
    product_id bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid
);


--
-- Name: TABLE recipe_default_products; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.recipe_default_products IS 'Default product per recipe (all versions: recipes.recipe_group_id), proposed on the Filling tab. Managed on the Products page.';


--
-- Name: recipe_fermentation; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_fermentation (
    recipe_id bigint NOT NULL,
    pitching_temp numeric,
    main_ferm_temp numeric,
    release_temp numeric,
    dry_hop_warm_temp numeric,
    dry_hop_warm_extract_1 numeric,
    dry_hop_warm_extract_2 numeric,
    dry_hop_warm_extract_3 numeric,
    fermentation_time numeric,
    lagering_time numeric,
    lagering_temp numeric,
    pasteurization numeric,
    turbidity_after_separation numeric,
    beer_risk text,
    beer_status text,
    pitching_temp_tol text,
    main_ferm_temp_tol text,
    release_temp_tol text,
    dry_hop_warm_temp_tol text,
    dry_hop_warm_extract_1_tol text,
    dry_hop_warm_extract_2_tol text,
    dry_hop_warm_extract_3_tol text,
    fermentation_time_tol text,
    lagering_time_tol text,
    lagering_temp_tol text,
    pasteurization_tol text,
    turbidity_after_separation_tol text,
    bitterness_brewhouse numeric,
    bitterness_brewhouse_tol text,
    CONSTRAINT recipe_fermentation_beer_risk_check CHECK (((beer_risk IS NULL) OR (beer_risk = ANY (ARRAY['standard'::text, 'dangerous'::text, 'contains_sugar'::text, 'sensitive'::text])))),
    CONSTRAINT recipe_fermentation_beer_status_check CHECK (((beer_status IS NULL) OR (beer_status = ANY (ARRAY['standard'::text, 'npi'::text, 'to_improve'::text]))))
);


--
-- Name: recipe_ingredients_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.recipe_ingredients ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.recipe_ingredients_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: recipe_packaging; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_packaging (
    recipe_id bigint NOT NULL,
    ean_bottle text,
    best_before_bottle_months numeric,
    best_before_keg_months numeric,
    best_before_can_months numeric,
    abv_pct numeric,
    formats jsonb,
    tpo_spec numeric,
    hso_spec numeric,
    do_spec numeric,
    co2_bottle_can_spec numeric,
    co2_bottle_can_tolerance numeric,
    co2_keg_spec numeric,
    co2_keg_tolerance numeric,
    o2_keg_spec numeric
);


--
-- Name: recipe_process_steps; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_process_steps (
    recipe_id bigint NOT NULL,
    dry_hop_warm boolean DEFAULT false,
    dry_hop_cold boolean DEFAULT false,
    hopsteiner boolean DEFAULT false,
    bevasil boolean DEFAULT false,
    nagardo boolean DEFAULT false,
    gluten_test boolean DEFAULT false,
    sample_to_lab boolean DEFAULT false,
    fuge_after_cooling boolean DEFAULT false,
    cool_to_7c boolean DEFAULT false,
    cool_to_0c boolean DEFAULT false,
    check_hbt_addition boolean DEFAULT false,
    cellar_split boolean DEFAULT false,
    cellar_add_1 boolean DEFAULT false,
    cellar_add_2 boolean DEFAULT false,
    cellar_add_3 boolean DEFAULT false,
    cellar_add_4 boolean DEFAULT false,
    dry_hop_0c boolean,
    dry_hop_comment_warm text,
    dry_hop_method_warm text,
    dry_hop_comment_16c text,
    dry_hop_method_16c text,
    dry_hop_1_day integer,
    dry_hop_2_day integer,
    cellar_addition_day integer,
    processing_comment text,
    total_wp_hop numeric,
    total_dry_hop numeric
);


--
-- Name: recipe_revisions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_revisions (
    id bigint NOT NULL,
    recipe_id bigint NOT NULL,
    date date,
    changed_by_name text,
    change_description text,
    version_major integer,
    version_minor integer,
    user_id uuid
);


--
-- Name: recipe_revisions_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.recipe_revisions ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.recipe_revisions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: recipe_specs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_specs (
    recipe_id bigint NOT NULL,
    original_extract numeric,
    final_extract numeric,
    alcohol numeric,
    bitterness numeric,
    color numeric,
    ph numeric,
    adf_pct numeric,
    turbidity_lab numeric,
    co2_bottle numeric,
    co2_can numeric,
    co2_keg numeric,
    headspace_o2 numeric,
    dissolved_o2 numeric,
    original_extract_tol text,
    final_extract_tol text,
    alcohol_tol text,
    bitterness_tol text,
    color_tol text,
    ph_tol text,
    adf_pct_tol text,
    turbidity_lab_tol text,
    co2_bottle_tol text,
    co2_can_tol text,
    co2_keg_tol text,
    headspace_o2_tol text,
    dissolved_o2_tol text
);


--
-- Name: recipe_vital_checks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_vital_checks (
    id bigint NOT NULL,
    recipe_id bigint NOT NULL,
    recipe_group_id uuid NOT NULL,
    inputs jsonb NOT NULL,
    result jsonb NOT NULL,
    reference text,
    note text,
    checked_by uuid DEFAULT auth.uid(),
    checked_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE recipe_vital_checks; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.recipe_vital_checks IS 'QA check of the VITAL cross-contamination calculation of a recipe version; valid for later versions with the same inputs.';


--
-- Name: recipe_vital_checks_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.recipe_vital_checks ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.recipe_vital_checks_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: recipe_water; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_water (
    recipe_id bigint NOT NULL,
    ca numeric,
    mg numeric,
    na numeric,
    cl numeric,
    so4 numeric,
    ratio_cl_so4 numeric,
    alkalinity numeric
);


--
-- Name: recipes_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.recipes ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.recipes_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: role_permissions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.role_permissions (
    role_id bigint NOT NULL,
    module_key text NOT NULL,
    can_view boolean DEFAULT false NOT NULL,
    can_edit boolean DEFAULT false NOT NULL,
    can_delete boolean DEFAULT false NOT NULL
);


--
-- Name: roles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.roles (
    id bigint NOT NULL,
    name text NOT NULL,
    is_system_role boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    mfa_required boolean DEFAULT false NOT NULL,
    CONSTRAINT roles_admin_mfa_required CHECK (((name <> 'admin'::text) OR mfa_required))
);


--
-- Name: roles_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.roles ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.roles_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: stock_movements_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.stock_movements ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.stock_movements_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: suppliers; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.suppliers (
    id bigint NOT NULL,
    name text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    product text,
    CONSTRAINT suppliers_name_check CHECK ((btrim(name) <> ''::text))
);


--
-- Name: COLUMN suppliers.product; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.suppliers.product IS 'What the supplier delivers, e.g. Hops, Malt (free text).';


--
-- Name: suppliers_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.suppliers ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.suppliers_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: tanks_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.tanks ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.tanks_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: units; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.units (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    code text NOT NULL,
    label text,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: vital_reference_doses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.vital_reference_doses (
    allergen text NOT NULL,
    reference_dose_mg numeric,
    fixed_limit_mg_per_kg numeric,
    source text,
    note text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT vital_reference_doses_allergen_check CHECK ((allergen = ANY (ARRAY['gluten'::text, 'crustaceans'::text, 'eggs'::text, 'fish'::text, 'peanuts'::text, 'soybeans'::text, 'milk'::text, 'nuts'::text, 'celery'::text, 'mustard'::text, 'sesame'::text, 'sulphites'::text, 'lupin'::text, 'molluscs'::text]))),
    CONSTRAINT vital_reference_doses_check CHECK (((reference_dose_mg IS NULL) OR (fixed_limit_mg_per_kg IS NULL))),
    CONSTRAINT vital_reference_doses_fixed_limit_mg_per_kg_check CHECK ((fixed_limit_mg_per_kg > (0)::numeric)),
    CONSTRAINT vital_reference_doses_reference_dose_mg_check CHECK ((reference_dose_mg > (0)::numeric))
);


--
-- Name: TABLE vital_reference_doses; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.vital_reference_doses IS 'VITAL reference dose per allergen (mg total protein, ED05) or a fixed limit in mg/kg (sulphites). null = not set yet.';


--
-- Name: vital_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.vital_settings (
    id smallint DEFAULT 1 NOT NULL,
    consumption_size_kg numeric DEFAULT 0.33 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT vital_settings_consumption_size_kg_check CHECK ((consumption_size_kg > (0)::numeric)),
    CONSTRAINT vital_settings_id_check CHECK ((id = 1))
);


--
-- Name: TABLE vital_settings; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.vital_settings IS 'VITAL: consumption size (kg beer per eating occasion), one value for all allergens.';


--
-- Name: vital_settings_history; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.vital_settings_history (
    id bigint NOT NULL,
    changed_at timestamp with time zone DEFAULT now() NOT NULL,
    changed_by uuid,
    table_name text NOT NULL,
    allergen text,
    old_values jsonb,
    new_values jsonb
);


--
-- Name: vital_settings_history_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.vital_settings_history ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.vital_settings_history_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: water_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.water_settings (
    id smallint DEFAULT 1 NOT NULL,
    description text DEFAULT 'Jopen ambient water'::text NOT NULL,
    measured_on date,
    ca numeric NOT NULL,
    mg numeric NOT NULL,
    na numeric NOT NULL,
    cl numeric NOT NULL,
    so4 numeric NOT NULL,
    alkalinity numeric,
    max_ca numeric DEFAULT 300 NOT NULL,
    max_mg numeric DEFAULT 30 NOT NULL,
    max_cl numeric DEFAULT 400 NOT NULL,
    max_so4 numeric DEFAULT 600 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid,
    CONSTRAINT water_settings_id_check CHECK ((id = 1))
);


--
-- Name: water_settings_history; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.water_settings_history (
    id bigint NOT NULL,
    valid_from timestamp with time zone NOT NULL,
    updated_by uuid,
    data jsonb NOT NULL
);


--
-- Name: water_settings_history_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.water_settings_history ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.water_settings_history_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: aroma_links; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.aroma_links (
    compound_id bigint NOT NULL,
    aroma_id bigint NOT NULL,
    CONSTRAINT aroma_links_check CHECK ((compound_id <> aroma_id))
);


--
-- Name: aromas; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.aromas (
    id bigint NOT NULL,
    parent_id bigint,
    name text NOT NULL,
    is_compound boolean DEFAULT false NOT NULL,
    note text,
    is_active boolean DEFAULT true NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT aromas_name_check CHECK ((btrim(name) <> ''::text)),
    CONSTRAINT aromas_parent_check CHECK ((parent_id <> id))
);


--
-- Name: TABLE aromas; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON TABLE sensory.aromas IS 'Aroma list (group > sub group > aroma) for the tastings and the recipe flavor keywords.';


--
-- Name: COLUMN aromas.is_compound; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.aromas.is_compound IS 'Chemical (Diacetyl, …); aroma_links says what it smells of.';


--
-- Name: COLUMN aromas.is_active; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.aromas.is_active IS 'false = hidden: no longer offered, kept in old ratings.';


--
-- Name: aromas_id_seq; Type: SEQUENCE; Schema: sensory; Owner: -
--

ALTER TABLE sensory.aromas ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME sensory.aromas_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: attributes; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.attributes (
    code text NOT NULL,
    category text NOT NULL,
    name text NOT NULL,
    levels text[],
    is_extra boolean DEFAULT false NOT NULL,
    sort_order integer NOT NULL,
    CONSTRAINT attributes_category_check CHECK ((category = ANY (ARRAY['visual'::text, 'taste'::text, 'mouthfeel'::text])))
);


--
-- Name: TABLE attributes; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON TABLE sensory.attributes IS 'Sliders of the Description test. levels: labels of level 1, 2, …; null = beer color, level is the SRM value (2-40).';


--
-- Name: samples; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.samples (
    id bigint NOT NULL,
    test_id bigint NOT NULL,
    test_type text NOT NULL,
    batch_id bigint,
    tank_id bigint,
    package_format text,
    filled_on date,
    recipe_id bigint,
    sample_code text,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    source_ref text,
    guest_brewery text,
    guest_beer text,
    guest_name text GENERATED ALWAYS AS ((COALESCE((guest_brewery || ' // '::text), ''::text) || guest_beer)) STORED,
    CONSTRAINT samples_origin_check CHECK (
CASE
    WHEN (guest_beer IS NOT NULL) THEN ((btrim(guest_beer) <> ''::text) AND (batch_id IS NULL) AND (recipe_id IS NULL) AND (test_type <> 'true_to_brand'::text))
    ELSE ((guest_brewery IS NULL) AND (((batch_id IS NOT NULL) AND (recipe_id IS NULL)) OR ((batch_id IS NULL) AND (recipe_id IS NOT NULL) AND (btrim(COALESCE(sample_code, ''::text)) <> ''::text))))
END),
    CONSTRAINT samples_test_type_check CHECK ((test_type = ANY (ARRAY['true_to_brand'::text, 'hedonic'::text, 'description'::text])))
);


--
-- Name: TABLE samples; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON TABLE sensory.samples IS 'A beer in a test: a filled batch (recipe via the batch) or a trial sample (recipe_id + sample_code).';


--
-- Name: COLUMN samples.tank_id; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.samples.tank_id IS 'HBT the sample was filled from.';


--
-- Name: COLUMN samples.filled_on; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.samples.filled_on IS 'First filling day of this batch, HBT and package in the chosen week.';


--
-- Name: COLUMN samples.source_ref; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.samples.source_ref IS 'Test id in DraughtLab, for imported samples.';


--
-- Name: COLUMN samples.guest_beer; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.samples.guest_beer IS 'A beer we did not brew: no batch and no recipe.';


--
-- Name: COLUMN samples.guest_name; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.samples.guest_name IS 'Brewery // Beer, as beer_name() gives it for our own beers. Empty for our own beers.';


--
-- Name: taste_profiles; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.taste_profiles (
    recipe_group_id uuid NOT NULL,
    display_name text,
    is_core boolean DEFAULT false NOT NULL,
    visual text,
    aroma text,
    taste text,
    mouthfeel text,
    image_path text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid DEFAULT auth.uid()
);


--
-- Name: TABLE taste_profiles; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON TABLE sensory.taste_profiles IS 'Target per recipe, for all its versions (recipes.recipe_group_id).';


--
-- Name: COLUMN taste_profiles.display_name; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.taste_profiles.display_name IS 'Name tasters see; empty = default product of the recipe, else the recipe name.';


--
-- Name: COLUMN taste_profiles.image_path; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.taste_profiles.image_path IS 'Picture in storage bucket tasting-images.';


--
-- Name: filled_samples; Type: VIEW; Schema: sensory; Owner: -
--

CREATE VIEW sensory.filled_samples WITH (security_invoker='true') AS
 SELECT (date_trunc('week'::text, (fs.filling_date)::timestamp with time zone))::date AS week_start,
    fs.batch_id,
    b.batch_number,
    h.tank_id,
    tk.code AS tank_code,
    fs.package_format,
    min(fs.filling_date) AS filled_on,
    max(fs.filling_date) AS last_filled_on,
    b.recipe_id,
    r.recipe_group_id,
    sensory.beer_name(b.recipe_id) AS beer_name,
    COALESCE(tp.is_core, false) AS is_core,
    tp.image_path,
    ((NULLIF(btrim(tp.visual), ''::text) IS NOT NULL) AND (NULLIF(btrim(tp.aroma), ''::text) IS NOT NULL) AND (NULLIF(btrim(tp.taste), ''::text) IS NOT NULL) AND (NULLIF(btrim(tp.mouthfeel), ''::text) IS NOT NULL)) AS has_target,
    ( SELECT array_agg(DISTINCT t.name) AS array_agg
           FROM (sensory.samples s
             JOIN sensory.tests t ON ((t.id = s.test_id)))
          WHERE ((s.batch_id = fs.batch_id) AND (NOT (s.tank_id IS DISTINCT FROM h.tank_id)) AND (s.package_format = fs.package_format))) AS test_names
   FROM (((((public.filling_sessions fs
     JOIN public.batches b ON ((b.id = fs.batch_id)))
     JOIN public.recipes r ON ((r.id = b.recipe_id)))
     LEFT JOIN public.batch_hbts h ON ((h.id = fs.batch_hbt_id)))
     LEFT JOIN public.tanks tk ON ((tk.id = h.tank_id)))
     LEFT JOIN sensory.taste_profiles tp ON ((tp.recipe_group_id = r.recipe_group_id)))
  WHERE ((fs.package_format = ANY (ARRAY['bottle'::text, 'can'::text])) AND (fs.filling_date IS NOT NULL))
  GROUP BY ((date_trunc('week'::text, (fs.filling_date)::timestamp with time zone))::date), fs.batch_id, b.batch_number, h.tank_id, tk.code, fs.package_format, b.recipe_id, r.recipe_group_id, tp.is_core, tp.image_path, tp.visual, tp.aroma, tp.taste, tp.mouthfeel;


--
-- Name: programs; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.programs (
    id bigint NOT NULL,
    name text NOT NULL,
    test_type text NOT NULL,
    sample_source text DEFAULT 'filling'::text NOT NULL,
    weeks_back integer DEFAULT 1 NOT NULL,
    is_blind boolean DEFAULT false NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT programs_name_check CHECK ((btrim(name) <> ''::text)),
    CONSTRAINT programs_sample_source_check CHECK (((sample_source = ANY (ARRAY['filling'::text, 'trial'::text])) OR ((sample_source = 'guest'::text) AND (test_type <> 'true_to_brand'::text)))),
    CONSTRAINT programs_test_type_check CHECK ((test_type = ANY (ARRAY['true_to_brand'::text, 'hedonic'::text, 'description'::text]))),
    CONSTRAINT programs_weeks_back_check CHECK (((weeks_back >= 0) AND (weeks_back <= 104)))
);


--
-- Name: TABLE programs; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON TABLE sensory.programs IS 'Why we taste (weekly core beer, warm room, complaint, …). Defaults for a new test.';


--
-- Name: COLUMN programs.weeks_back; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.programs.weeks_back IS 'Filling week proposed for a new test, in weeks before the current one.';


--
-- Name: programs_id_seq; Type: SEQUENCE; Schema: sensory; Owner: -
--

ALTER TABLE sensory.programs ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME sensory.programs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: rating_aromas; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.rating_aromas (
    id bigint NOT NULL,
    rating_id bigint NOT NULL,
    aroma_id bigint,
    custom_name text,
    intensity smallint,
    CONSTRAINT rating_aromas_intensity_check CHECK (((intensity >= 1) AND (intensity <= 10))),
    CONSTRAINT rating_aromas_one_check CHECK (((aroma_id IS NULL) <> (btrim(COALESCE(custom_name, ''::text)) = ''::text)))
);


--
-- Name: COLUMN rating_aromas.intensity; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.rating_aromas.intensity IS 'How strong, 1 to 10. Empty: tasted before the slider existed.';


--
-- Name: rating_aromas_id_seq; Type: SEQUENCE; Schema: sensory; Owner: -
--

ALTER TABLE sensory.rating_aromas ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME sensory.rating_aromas_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: rating_aspects; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.rating_aspects (
    rating_id bigint NOT NULL,
    aspect text NOT NULL,
    is_true_to_brand boolean,
    score smallint,
    comment text,
    CONSTRAINT rating_aspects_aspect_check CHECK ((aspect = ANY (ARRAY['visual'::text, 'aroma'::text, 'taste'::text, 'mouthfeel'::text, 'overall'::text]))),
    CONSTRAINT rating_aspects_score_check CHECK (((score >= 1) AND (score <= 9)))
);


--
-- Name: COLUMN rating_aspects.score; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.rating_aspects.score IS 'Hedonic scale: 1 = Dislike Extremely, 5 = Neither Like Nor Dislike, 9 = Like Extremely.';


--
-- Name: rating_attributes; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.rating_attributes (
    rating_id bigint NOT NULL,
    attribute_code text NOT NULL,
    level smallint NOT NULL
);


--
-- Name: ratings; Type: TABLE; Schema: sensory; Owner: -
--

CREATE TABLE sensory.ratings (
    id bigint NOT NULL,
    sample_id bigint NOT NULL,
    user_id uuid,
    submitted_at timestamp with time zone,
    is_excluded boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    taster_name text,
    CONSTRAINT ratings_taster_check CHECK (((user_id IS NULL) <> (btrim(COALESCE(taster_name, ''::text)) = ''::text)))
);


--
-- Name: COLUMN ratings.submitted_at; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.ratings.submitted_at IS 'null = draft: not in the results.';


--
-- Name: COLUMN ratings.is_excluded; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.ratings.is_excluded IS 'Left out of the averages by a test manager.';


--
-- Name: COLUMN ratings.taster_name; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON COLUMN sensory.ratings.taster_name IS 'Taster without an account (imported results); empty when user_id is filled.';


--
-- Name: ratings_id_seq; Type: SEQUENCE; Schema: sensory; Owner: -
--

ALTER TABLE sensory.ratings ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME sensory.ratings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: recipe_profiles; Type: VIEW; Schema: sensory; Owner: -
--

CREATE VIEW sensory.recipe_profiles WITH (security_invoker='true') AS
 SELECT r.id,
    r.recipe_group_id,
    r.name AS recipe_name,
    r.beer_style,
    sensory.beer_name(r.id) AS beer_name,
    tp.display_name,
    COALESCE(tp.is_core, false) AS is_core,
    tp.visual,
    tp.aroma,
    tp.taste,
    tp.mouthfeel,
    tp.image_path,
    r.flavor_description
   FROM (public.recipes r
     LEFT JOIN sensory.taste_profiles tp ON ((tp.recipe_group_id = r.recipe_group_id)))
  WHERE (r.status = 'active'::text);


--
-- Name: sample_results; Type: VIEW; Schema: sensory; Owner: -
--

CREATE VIEW sensory.sample_results WITH (security_invoker='true') AS
 SELECT s.id,
    s.test_id,
    t.name AS test_name,
    t.program_id,
    pr.name AS program_name,
    t.opens_on,
    t.closes_on,
    s.test_type,
    r.recipe_group_id,
    COALESCE(s.guest_name, sensory.beer_name(r.id)) AS beer_name,
    COALESCE(s.guest_brewery, br.name) AS brewery,
    ( SELECT tp.image_path
           FROM sensory.taste_profiles tp
          WHERE (tp.recipe_group_id = r.recipe_group_id)) AS image_path,
    s.batch_id,
    b.batch_number,
    tk.code AS tank_code,
    s.package_format,
    s.filled_on,
    s.sample_code,
    ( SELECT count(*) AS count
           FROM sensory.ratings ra
          WHERE ((ra.sample_id = s.id) AND (ra.submitted_at IS NOT NULL) AND (NOT ra.is_excluded))) AS tasters,
    ( SELECT count(*) AS count
           FROM sensory.ratings ra
          WHERE ((ra.sample_id = s.id) AND (ra.submitted_at IS NOT NULL) AND ra.is_excluded)) AS left_out,
    COALESCE(( SELECT jsonb_object_agg(x.aspect, jsonb_build_object('yes', x.yes, 'answered', x.answered, 'score_sum', x.score_sum, 'score_count', x.score_count)) AS jsonb_object_agg
           FROM ( SELECT a.aspect,
                    count(*) FILTER (WHERE a.is_true_to_brand) AS yes,
                    count(a.is_true_to_brand) AS answered,
                    COALESCE(sum(a.score), (0)::bigint) AS score_sum,
                    count(a.score) AS score_count
                   FROM (sensory.ratings ra
                     JOIN sensory.rating_aspects a ON ((a.rating_id = ra.id)))
                  WHERE ((ra.sample_id = s.id) AND (ra.submitted_at IS NOT NULL) AND (NOT ra.is_excluded))
                  GROUP BY a.aspect) x), '{}'::jsonb) AS aspects,
        CASE
            WHEN (s.test_type = 'description'::text) THEN jsonb_build_object('aromas', COALESCE(( SELECT jsonb_agg(jsonb_build_object('name', x.name, 'named', x.named, 'scored', x.scored, 'sum', x.total) ORDER BY x.name) AS jsonb_agg
               FROM ( SELECT COALESCE(l.name, a.custom_name) AS name,
                        count(*) AS named,
                        count(a.intensity) AS scored,
                        COALESCE(sum(a.intensity), (0)::bigint) AS total
                       FROM ((sensory.ratings ra
                         JOIN sensory.rating_aromas a ON ((a.rating_id = ra.id)))
                         LEFT JOIN sensory.aromas l ON ((l.id = a.aroma_id)))
                      WHERE ((ra.sample_id = s.id) AND (ra.submitted_at IS NOT NULL) AND (NOT ra.is_excluded))
                      GROUP BY COALESCE(l.name, a.custom_name)) x), '[]'::jsonb), 'attributes', COALESCE(( SELECT jsonb_object_agg(x.attribute_code, jsonb_build_object('count', x.n, 'sum', x.total)) AS jsonb_object_agg
               FROM ( SELECT a.attribute_code,
                        count(*) AS n,
                        sum(a.level) AS total
                       FROM (sensory.ratings ra
                         JOIN sensory.rating_attributes a ON ((a.rating_id = ra.id)))
                      WHERE ((ra.sample_id = s.id) AND (ra.submitted_at IS NOT NULL) AND (NOT ra.is_excluded))
                      GROUP BY a.attribute_code) x), '{}'::jsonb))
            ELSE NULL::jsonb
        END AS profile,
    (s.guest_name IS NOT NULL) AS is_guest
   FROM ((((((sensory.samples s
     JOIN sensory.tests t ON ((t.id = s.test_id)))
     JOIN sensory.programs pr ON ((pr.id = t.program_id)))
     LEFT JOIN public.batches b ON ((b.id = s.batch_id)))
     LEFT JOIN public.tanks tk ON ((tk.id = s.tank_id)))
     LEFT JOIN public.recipes r ON ((r.id = COALESCE(s.recipe_id, b.recipe_id))))
     LEFT JOIN public.breweries br ON ((br.id = r.brewery_id)));


--
-- Name: VIEW sample_results; Type: COMMENT; Schema: sensory; Owner: -
--

COMMENT ON VIEW sensory.sample_results IS 'Tasting result per sample, for the reports and the search in tests. Only readable with edit rights on tasting.';


--
-- Name: samples_id_seq; Type: SEQUENCE; Schema: sensory; Owner: -
--

ALTER TABLE sensory.samples ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME sensory.samples_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: tests_id_seq; Type: SEQUENCE; Schema: sensory; Owner: -
--

ALTER TABLE sensory.tests ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME sensory.tests_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: access_tokens access_tokens_pkey; Type: CONSTRAINT; Schema: claude_connector; Owner: -
--

ALTER TABLE ONLY claude_connector.access_tokens
    ADD CONSTRAINT access_tokens_pkey PRIMARY KEY (id);


--
-- Name: access_tokens access_tokens_token_sha256_key; Type: CONSTRAINT; Schema: claude_connector; Owner: -
--

ALTER TABLE ONLY claude_connector.access_tokens
    ADD CONSTRAINT access_tokens_token_sha256_key UNIQUE (token_sha256);


--
-- Name: query_log query_log_pkey; Type: CONSTRAINT; Schema: claude_connector; Owner: -
--

ALTER TABLE ONLY claude_connector.query_log
    ADD CONSTRAINT query_log_pkey PRIMARY KEY (id);


--
-- Name: batch_audit_log batch_audit_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_audit_log
    ADD CONSTRAINT batch_audit_log_pkey PRIMARY KEY (id);


--
-- Name: batch_brew_comments batch_brew_comments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brew_comments
    ADD CONSTRAINT batch_brew_comments_pkey PRIMARY KEY (id);


--
-- Name: batch_brews batch_brews_batch_brew_number_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brews
    ADD CONSTRAINT batch_brews_batch_brew_number_key UNIQUE (batch_id, brew_number);


--
-- Name: batch_brews batch_brews_id_batch_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brews
    ADD CONSTRAINT batch_brews_id_batch_key UNIQUE (id, batch_id);


--
-- Name: batch_brews batch_brews_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brews
    ADD CONSTRAINT batch_brews_pkey PRIMARY KEY (id);


--
-- Name: batch_cellar_steps batch_cellar_steps_id_batch_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_cellar_steps
    ADD CONSTRAINT batch_cellar_steps_id_batch_key UNIQUE (id, batch_id);


--
-- Name: batch_cellar_steps batch_cellar_steps_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_cellar_steps
    ADD CONSTRAINT batch_cellar_steps_pkey PRIMARY KEY (id);


--
-- Name: batch_documents batch_documents_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_documents
    ADD CONSTRAINT batch_documents_pkey PRIMARY KEY (id);


--
-- Name: batch_documents batch_documents_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_documents
    ADD CONSTRAINT batch_documents_storage_path_key UNIQUE (storage_path);


--
-- Name: batch_dosing_checks batch_dosing_checks_brew_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_dosing_checks
    ADD CONSTRAINT batch_dosing_checks_brew_key UNIQUE (batch_ingredient_id, batch_brew_id);


--
-- Name: batch_dosing_checks batch_dosing_checks_hbt_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_dosing_checks
    ADD CONSTRAINT batch_dosing_checks_hbt_key UNIQUE (batch_ingredient_id, batch_hbt_id);


--
-- Name: batch_dosing_checks batch_dosing_checks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_dosing_checks
    ADD CONSTRAINT batch_dosing_checks_pkey PRIMARY KEY (id);


--
-- Name: batch_hbts batch_hbts_id_batch_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_id_batch_key UNIQUE (id, batch_id);


--
-- Name: batch_hbts batch_hbts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_pkey PRIMARY KEY (id);


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredient_dosings
    ADD CONSTRAINT batch_ingredient_dosings_pkey PRIMARY KEY (id);


--
-- Name: batch_ingredients batch_ingredients_id_batch_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredients
    ADD CONSTRAINT batch_ingredients_id_batch_key UNIQUE (id, batch_id);


--
-- Name: batch_ingredients batch_ingredients_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredients
    ADD CONSTRAINT batch_ingredients_pkey PRIMARY KEY (id);


--
-- Name: batch_nano_readings batch_nano_readings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_nano_readings
    ADD CONSTRAINT batch_nano_readings_pkey PRIMARY KEY (id);


--
-- Name: batch_nano_runs batch_nano_runs_batch_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_nano_runs
    ADD CONSTRAINT batch_nano_runs_batch_id_key UNIQUE (batch_id);


--
-- Name: batch_nano_runs batch_nano_runs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_nano_runs
    ADD CONSTRAINT batch_nano_runs_pkey PRIMARY KEY (id);


--
-- Name: batch_tank_moves batch_tank_moves_entry_tag_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_tank_moves
    ADD CONSTRAINT batch_tank_moves_entry_tag_id_key UNIQUE (entry_tag_id);


--
-- Name: batch_tank_moves batch_tank_moves_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_tank_moves
    ADD CONSTRAINT batch_tank_moves_pkey PRIMARY KEY (id);


--
-- Name: batch_transfers batch_transfers_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_transfers
    ADD CONSTRAINT batch_transfers_pkey PRIMARY KEY (id);


--
-- Name: batches batches_batch_number_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_batch_number_key UNIQUE (batch_number);


--
-- Name: batches batches_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_pkey PRIMARY KEY (id);


--
-- Name: brew_capacity brew_capacity_group_year_week_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_capacity
    ADD CONSTRAINT brew_capacity_group_year_week_key UNIQUE (capacity_group, iso_year, week_number);


--
-- Name: brew_capacity brew_capacity_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_capacity
    ADD CONSTRAINT brew_capacity_pkey PRIMARY KEY (id);


--
-- Name: brew_planning_history brew_planning_history_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_planning_history
    ADD CONSTRAINT brew_planning_history_pkey PRIMARY KEY (id);


--
-- Name: brew_planning brew_planning_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_planning
    ADD CONSTRAINT brew_planning_pkey PRIMARY KEY (id);


--
-- Name: brew_planning_splits brew_planning_splits_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_planning_splits
    ADD CONSTRAINT brew_planning_splits_pkey PRIMARY KEY (id);


--
-- Name: breweries breweries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.breweries
    ADD CONSTRAINT breweries_pkey PRIMARY KEY (id);


--
-- Name: cellar_action_tags cellar_action_tags_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cellar_action_tags
    ADD CONSTRAINT cellar_action_tags_code_key UNIQUE (code);


--
-- Name: cellar_action_tags cellar_action_tags_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cellar_action_tags
    ADD CONSTRAINT cellar_action_tags_pkey PRIMARY KEY (id);


--
-- Name: cellar_plan_parts cellar_plan_parts_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cellar_plan_parts
    ADD CONSTRAINT cellar_plan_parts_code_key UNIQUE (code);


--
-- Name: cellar_plan_parts cellar_plan_parts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cellar_plan_parts
    ADD CONSTRAINT cellar_plan_parts_pkey PRIMARY KEY (id);


--
-- Name: contacts contacts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contacts
    ADD CONSTRAINT contacts_pkey PRIMARY KEY (id);


--
-- Name: contract_lines contract_lines_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contract_lines
    ADD CONSTRAINT contract_lines_key UNIQUE (contract_id, ingredient_id);


--
-- Name: contract_lines contract_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contract_lines
    ADD CONSTRAINT contract_lines_pkey PRIMARY KEY (id);


--
-- Name: contracts contracts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contracts
    ADD CONSTRAINT contracts_pkey PRIMARY KEY (id);


--
-- Name: document_types document_types_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.document_types
    ADD CONSTRAINT document_types_code_key UNIQUE (code);


--
-- Name: document_types document_types_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.document_types
    ADD CONSTRAINT document_types_pkey PRIMARY KEY (id);


--
-- Name: edit_locks edit_locks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.edit_locks
    ADD CONSTRAINT edit_locks_pkey PRIMARY KEY (entity_type, entity_key);


--
-- Name: email_log email_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.email_log
    ADD CONSTRAINT email_log_pkey PRIMARY KEY (id);


--
-- Name: fermentation_log_entries fermentation_log_entries_id_batch_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entries
    ADD CONSTRAINT fermentation_log_entries_id_batch_key UNIQUE (id, batch_id);


--
-- Name: fermentation_log_entries fermentation_log_entries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entries
    ADD CONSTRAINT fermentation_log_entries_pkey PRIMARY KEY (id);


--
-- Name: fermentation_log_entry_tags fermentation_log_entry_tags_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entry_tags
    ADD CONSTRAINT fermentation_log_entry_tags_pkey PRIMARY KEY (id);


--
-- Name: filling_measurements filling_measurements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_measurements
    ADD CONSTRAINT filling_measurements_pkey PRIMARY KEY (id);


--
-- Name: filling_session_articles filling_session_articles_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_articles
    ADD CONSTRAINT filling_session_articles_key UNIQUE (filling_session_id, article_id);


--
-- Name: filling_session_articles filling_session_articles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_articles
    ADD CONSTRAINT filling_session_articles_pkey PRIMARY KEY (id);


--
-- Name: filling_session_materials filling_session_materials_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_materials
    ADD CONSTRAINT filling_session_materials_key UNIQUE (filling_session_id, material_id);


--
-- Name: filling_session_materials filling_session_materials_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_materials
    ADD CONSTRAINT filling_session_materials_pkey PRIMARY KEY (id);


--
-- Name: filling_sessions filling_sessions_id_batch_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_id_batch_key UNIQUE (id, batch_id);


--
-- Name: filling_sessions filling_sessions_number_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_number_key UNIQUE (batch_id, session_number);


--
-- Name: filling_sessions filling_sessions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_pkey PRIMARY KEY (id);


--
-- Name: hbt_readings hbt_readings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hbt_readings
    ADD CONSTRAINT hbt_readings_pkey PRIMARY KEY (id);


--
-- Name: ingredient_categories ingredient_categories_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_categories
    ADD CONSTRAINT ingredient_categories_name_key UNIQUE (name);


--
-- Name: ingredient_categories ingredient_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_categories
    ADD CONSTRAINT ingredient_categories_pkey PRIMARY KEY (id);


--
-- Name: ingredient_declarations ingredient_declarations_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_declarations
    ADD CONSTRAINT ingredient_declarations_name_key UNIQUE (name);


--
-- Name: ingredient_declarations ingredient_declarations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_declarations
    ADD CONSTRAINT ingredient_declarations_pkey PRIMARY KEY (id);


--
-- Name: ingredient_documents ingredient_documents_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_documents
    ADD CONSTRAINT ingredient_documents_pkey PRIMARY KEY (id);


--
-- Name: ingredient_documents ingredient_documents_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_documents
    ADD CONSTRAINT ingredient_documents_storage_path_key UNIQUE (storage_path);


--
-- Name: ingredient_revisions ingredient_revisions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_revisions
    ADD CONSTRAINT ingredient_revisions_pkey PRIMARY KEY (id);


--
-- Name: ingredients ingredients_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredients
    ADD CONSTRAINT ingredients_pkey PRIMARY KEY (id);


--
-- Name: inventory_audit_log inventory_audit_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.inventory_audit_log
    ADD CONSTRAINT inventory_audit_log_pkey PRIMARY KEY (id);


--
-- Name: lab_hbt_decisions lab_hbt_decisions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_hbt_decisions
    ADD CONSTRAINT lab_hbt_decisions_pkey PRIMARY KEY (id);


--
-- Name: lab_micro_plates lab_micro_plates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_plates
    ADD CONSTRAINT lab_micro_plates_pkey PRIMARY KEY (id);


--
-- Name: lab_micro_plates lab_micro_plates_round_id_position_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_plates
    ADD CONSTRAINT lab_micro_plates_round_id_position_key UNIQUE (round_id, "position");


--
-- Name: lab_micro_plates lab_micro_plates_sample_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_plates
    ADD CONSTRAINT lab_micro_plates_sample_id_key UNIQUE (sample_id);


--
-- Name: lab_micro_rounds lab_micro_rounds_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_rounds
    ADD CONSTRAINT lab_micro_rounds_pkey PRIMARY KEY (id);


--
-- Name: lab_micro_rounds lab_micro_rounds_plated_on_round_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_rounds
    ADD CONSTRAINT lab_micro_rounds_plated_on_round_no_key UNIQUE (plated_on, round_no);


--
-- Name: lab_parameters lab_parameters_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_parameters
    ADD CONSTRAINT lab_parameters_code_key UNIQUE (code);


--
-- Name: lab_parameters lab_parameters_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_parameters
    ADD CONSTRAINT lab_parameters_pkey PRIMARY KEY (id);


--
-- Name: lab_request_parameters lab_request_parameters_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_request_parameters
    ADD CONSTRAINT lab_request_parameters_pkey PRIMARY KEY (request_id, parameter_id);


--
-- Name: lab_requests lab_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_requests
    ADD CONSTRAINT lab_requests_pkey PRIMARY KEY (id);


--
-- Name: lab_results lab_results_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_results
    ADD CONSTRAINT lab_results_pkey PRIMARY KEY (id);


--
-- Name: lab_results lab_results_sample_id_parameter_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_results
    ADD CONSTRAINT lab_results_sample_id_parameter_id_key UNIQUE (sample_id, parameter_id);


--
-- Name: lab_sample_type_parameters lab_sample_type_parameters_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_sample_type_parameters
    ADD CONSTRAINT lab_sample_type_parameters_pkey PRIMARY KEY (sample_type, parameter_id);


--
-- Name: lab_sample_types lab_sample_types_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_sample_types
    ADD CONSTRAINT lab_sample_types_pkey PRIMARY KEY (code);


--
-- Name: lab_samples lab_samples_import_ref_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_import_ref_key UNIQUE (import_ref);


--
-- Name: lab_samples lab_samples_lab_request_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_lab_request_id_key UNIQUE (lab_request_id);


--
-- Name: lab_samples lab_samples_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_pkey PRIMARY KEY (id);


--
-- Name: lab_spec_rules_history lab_spec_rules_history_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_spec_rules_history
    ADD CONSTRAINT lab_spec_rules_history_pkey PRIMARY KEY (id);


--
-- Name: lab_spec_rules lab_spec_rules_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_spec_rules
    ADD CONSTRAINT lab_spec_rules_pkey PRIMARY KEY (id);


--
-- Name: lab_spec_versions lab_spec_versions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_spec_versions
    ADD CONSTRAINT lab_spec_versions_pkey PRIMARY KEY (id);


--
-- Name: lab_spec_versions lab_spec_versions_stage_version_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_spec_versions
    ADD CONSTRAINT lab_spec_versions_stage_version_key UNIQUE (stage, version);


--
-- Name: lots lots_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lots
    ADD CONSTRAINT lots_pkey PRIMARY KEY (id);


--
-- Name: order_email_templates order_email_templates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.order_email_templates
    ADD CONSTRAINT order_email_templates_pkey PRIMARY KEY (language);


--
-- Name: packaging_article_materials packaging_article_materials_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_article_materials
    ADD CONSTRAINT packaging_article_materials_key UNIQUE (article_id, material_id);


--
-- Name: packaging_article_materials packaging_article_materials_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_article_materials
    ADD CONSTRAINT packaging_article_materials_pkey PRIMARY KEY (id);


--
-- Name: packaging_articles packaging_articles_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_articles
    ADD CONSTRAINT packaging_articles_code_key UNIQUE (code);


--
-- Name: packaging_articles packaging_articles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_articles
    ADD CONSTRAINT packaging_articles_pkey PRIMARY KEY (id);


--
-- Name: packaging_materials packaging_materials_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_materials
    ADD CONSTRAINT packaging_materials_code_key UNIQUE (code);


--
-- Name: packaging_materials packaging_materials_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_materials
    ADD CONSTRAINT packaging_materials_pkey PRIMARY KEY (id);


--
-- Name: permission_modules permission_modules_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.permission_modules
    ADD CONSTRAINT permission_modules_pkey PRIMARY KEY (module_key);


--
-- Name: processing_comments processing_comments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_comments
    ADD CONSTRAINT processing_comments_pkey PRIMARY KEY (id);


--
-- Name: processing_sessions processing_sessions_id_batch_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_sessions
    ADD CONSTRAINT processing_sessions_id_batch_key UNIQUE (id, batch_id);


--
-- Name: processing_sessions processing_sessions_number_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_sessions
    ADD CONSTRAINT processing_sessions_number_key UNIQUE (batch_id, session_number);


--
-- Name: processing_sessions processing_sessions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_sessions
    ADD CONSTRAINT processing_sessions_pkey PRIMARY KEY (id);


--
-- Name: product_articles product_articles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_articles
    ADD CONSTRAINT product_articles_pkey PRIMARY KEY (id);


--
-- Name: product_articles product_articles_product_article_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_articles
    ADD CONSTRAINT product_articles_product_article_key UNIQUE (product_id, article_id);


--
-- Name: product_sheet_revisions product_sheet_revisions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_sheet_revisions
    ADD CONSTRAINT product_sheet_revisions_pkey PRIMARY KEY (id);


--
-- Name: product_sheets product_sheets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_sheets
    ADD CONSTRAINT product_sheets_pkey PRIMARY KEY (id);


--
-- Name: products products_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_pkey PRIMARY KEY (id);


--
-- Name: purchase_order_lines purchase_order_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_pkey PRIMARY KEY (id);


--
-- Name: purchase_orders purchase_orders_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_pkey PRIMARY KEY (id);


--
-- Name: recipe_brewing_specs recipe_brewing_specs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_brewing_specs
    ADD CONSTRAINT recipe_brewing_specs_pkey PRIMARY KEY (recipe_id);


--
-- Name: recipe_cellar_steps recipe_cellar_steps_key_unique; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_cellar_steps
    ADD CONSTRAINT recipe_cellar_steps_key_unique UNIQUE (recipe_id, generated_key);


--
-- Name: recipe_cellar_steps recipe_cellar_steps_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_cellar_steps
    ADD CONSTRAINT recipe_cellar_steps_pkey PRIMARY KEY (id);


--
-- Name: recipe_comments recipe_comments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_comments
    ADD CONSTRAINT recipe_comments_pkey PRIMARY KEY (recipe_id);


--
-- Name: recipe_costs recipe_costs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_costs
    ADD CONSTRAINT recipe_costs_pkey PRIMARY KEY (recipe_id);


--
-- Name: recipe_default_products recipe_default_products_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_default_products
    ADD CONSTRAINT recipe_default_products_pkey PRIMARY KEY (recipe_group_id);


--
-- Name: recipe_fermentation recipe_fermentation_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_fermentation
    ADD CONSTRAINT recipe_fermentation_pkey PRIMARY KEY (recipe_id);


--
-- Name: recipe_ingredients recipe_ingredients_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_ingredients
    ADD CONSTRAINT recipe_ingredients_pkey PRIMARY KEY (id);


--
-- Name: recipe_packaging recipe_packaging_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_packaging
    ADD CONSTRAINT recipe_packaging_pkey PRIMARY KEY (recipe_id);


--
-- Name: recipe_process_steps recipe_process_steps_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_process_steps
    ADD CONSTRAINT recipe_process_steps_pkey PRIMARY KEY (recipe_id);


--
-- Name: recipe_revisions recipe_revisions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_revisions
    ADD CONSTRAINT recipe_revisions_pkey PRIMARY KEY (id);


--
-- Name: recipe_specs recipe_specs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_specs
    ADD CONSTRAINT recipe_specs_pkey PRIMARY KEY (recipe_id);


--
-- Name: recipe_vital_checks recipe_vital_checks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_vital_checks
    ADD CONSTRAINT recipe_vital_checks_pkey PRIMARY KEY (id);


--
-- Name: recipe_water recipe_water_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_water
    ADD CONSTRAINT recipe_water_pkey PRIMARY KEY (recipe_id);


--
-- Name: recipes recipes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_pkey PRIMARY KEY (id);


--
-- Name: role_permissions role_permissions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_permissions
    ADD CONSTRAINT role_permissions_pkey PRIMARY KEY (role_id, module_key);


--
-- Name: roles roles_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.roles
    ADD CONSTRAINT roles_name_key UNIQUE (name);


--
-- Name: roles roles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.roles
    ADD CONSTRAINT roles_pkey PRIMARY KEY (id);


--
-- Name: stock_movements stock_movements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_pkey PRIMARY KEY (id);


--
-- Name: suppliers suppliers_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.suppliers
    ADD CONSTRAINT suppliers_name_key UNIQUE (name);


--
-- Name: suppliers suppliers_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.suppliers
    ADD CONSTRAINT suppliers_pkey PRIMARY KEY (id);


--
-- Name: tanks tanks_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tanks
    ADD CONSTRAINT tanks_code_key UNIQUE (code);


--
-- Name: tanks tanks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tanks
    ADD CONSTRAINT tanks_pkey PRIMARY KEY (id);


--
-- Name: units units_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.units
    ADD CONSTRAINT units_code_key UNIQUE (code);


--
-- Name: units units_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.units
    ADD CONSTRAINT units_pkey PRIMARY KEY (id);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (id);


--
-- Name: vital_reference_doses vital_reference_doses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vital_reference_doses
    ADD CONSTRAINT vital_reference_doses_pkey PRIMARY KEY (allergen);


--
-- Name: vital_settings_history vital_settings_history_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vital_settings_history
    ADD CONSTRAINT vital_settings_history_pkey PRIMARY KEY (id);


--
-- Name: vital_settings vital_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vital_settings
    ADD CONSTRAINT vital_settings_pkey PRIMARY KEY (id);


--
-- Name: water_settings_history water_settings_history_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.water_settings_history
    ADD CONSTRAINT water_settings_history_pkey PRIMARY KEY (id);


--
-- Name: water_settings water_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.water_settings
    ADD CONSTRAINT water_settings_pkey PRIMARY KEY (id);


--
-- Name: aroma_links aroma_links_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.aroma_links
    ADD CONSTRAINT aroma_links_pkey PRIMARY KEY (compound_id, aroma_id);


--
-- Name: aromas aromas_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.aromas
    ADD CONSTRAINT aromas_pkey PRIMARY KEY (id);


--
-- Name: attributes attributes_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.attributes
    ADD CONSTRAINT attributes_pkey PRIMARY KEY (code);


--
-- Name: programs programs_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.programs
    ADD CONSTRAINT programs_pkey PRIMARY KEY (id);


--
-- Name: rating_aromas rating_aromas_aroma_key; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.rating_aromas
    ADD CONSTRAINT rating_aromas_aroma_key UNIQUE (rating_id, aroma_id);


--
-- Name: rating_aromas rating_aromas_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.rating_aromas
    ADD CONSTRAINT rating_aromas_pkey PRIMARY KEY (id);


--
-- Name: rating_aspects rating_aspects_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.rating_aspects
    ADD CONSTRAINT rating_aspects_pkey PRIMARY KEY (rating_id, aspect);


--
-- Name: rating_attributes rating_attributes_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.rating_attributes
    ADD CONSTRAINT rating_attributes_pkey PRIMARY KEY (rating_id, attribute_code);


--
-- Name: ratings ratings_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.ratings
    ADD CONSTRAINT ratings_pkey PRIMARY KEY (id);


--
-- Name: ratings ratings_sample_user_key; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.ratings
    ADD CONSTRAINT ratings_sample_user_key UNIQUE (sample_id, user_id);


--
-- Name: samples samples_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.samples
    ADD CONSTRAINT samples_pkey PRIMARY KEY (id);


--
-- Name: taste_profiles taste_profiles_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.taste_profiles
    ADD CONSTRAINT taste_profiles_pkey PRIMARY KEY (recipe_group_id);


--
-- Name: tests tests_pkey; Type: CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.tests
    ADD CONSTRAINT tests_pkey PRIMARY KEY (id);


--
-- Name: query_log_at_idx; Type: INDEX; Schema: claude_connector; Owner: -
--

CREATE INDEX query_log_at_idx ON claude_connector.query_log USING btree (at DESC);


--
-- Name: batch_documents_type_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX batch_documents_type_key ON public.batch_documents USING btree (batch_id, document_type) WHERE (document_type <> 'other'::text);


--
-- Name: batch_ingredient_dosings_check_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX batch_ingredient_dosings_check_key ON public.batch_ingredient_dosings USING btree (batch_ingredient_id, dosing_check_id) WHERE (dosing_check_id IS NOT NULL);


--
-- Name: batch_ingredient_dosings_tag_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX batch_ingredient_dosings_tag_key ON public.batch_ingredient_dosings USING btree (batch_ingredient_id, log_entry_tag_id) WHERE (log_entry_tag_id IS NOT NULL);


--
-- Name: brew_planning_splits_brew_planning_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX brew_planning_splits_brew_planning_id_idx ON public.brew_planning_splits USING btree (brew_planning_id);


--
-- Name: breweries_name_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX breweries_name_key ON public.breweries USING btree (lower(name));


--
-- Name: cellar_action_tags_special_function_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX cellar_action_tags_special_function_key ON public.cellar_action_tags USING btree (special_function) WHERE (special_function IS NOT NULL);


--
-- Name: contacts_one_order_contact; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX contacts_one_order_contact ON public.contacts USING btree (supplier_id) WHERE is_order_contact;


--
-- Name: idx_batch_audit_log_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_audit_log_batch_id ON public.batch_audit_log USING btree (batch_id, changed_at);


--
-- Name: idx_batch_brew_comments_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_brew_comments_batch_id ON public.batch_brew_comments USING btree (batch_id);


--
-- Name: idx_batch_brews_efficiency_accepted_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_brews_efficiency_accepted_by ON public.batch_brews USING btree (efficiency_accepted_by);


--
-- Name: idx_batch_cellar_steps_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_cellar_steps_batch_id ON public.batch_cellar_steps USING btree (batch_id, sort_order);


--
-- Name: idx_batch_documents_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_documents_batch_id ON public.batch_documents USING btree (batch_id);


--
-- Name: idx_batch_documents_uploaded_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_documents_uploaded_by ON public.batch_documents USING btree (uploaded_by);


--
-- Name: idx_batch_dosing_checks_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_dosing_checks_batch_id ON public.batch_dosing_checks USING btree (batch_id);


--
-- Name: idx_batch_dosing_checks_brew; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_dosing_checks_brew ON public.batch_dosing_checks USING btree (batch_brew_id, batch_id);


--
-- Name: idx_batch_dosing_checks_checked_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_dosing_checks_checked_by ON public.batch_dosing_checks USING btree (checked_by);


--
-- Name: idx_batch_dosing_checks_hbt; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_dosing_checks_hbt ON public.batch_dosing_checks USING btree (batch_hbt_id, batch_id);


--
-- Name: idx_batch_hbts_batch_tank; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_hbts_batch_tank ON public.batch_hbts USING btree (batch_id, tank_id);


--
-- Name: idx_batch_hbts_tank_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_hbts_tank_id ON public.batch_hbts USING btree (tank_id);


--
-- Name: idx_batch_ingredient_dosings_batch; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_ingredient_dosings_batch ON public.batch_ingredient_dosings USING btree (batch_id);


--
-- Name: idx_batch_ingredients_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_ingredients_batch_id ON public.batch_ingredients USING btree (batch_id);


--
-- Name: idx_batch_ingredients_ingredient_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_ingredients_ingredient_id ON public.batch_ingredients USING btree (ingredient_id);


--
-- Name: idx_batch_ingredients_recipe_ingredient_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_ingredients_recipe_ingredient_id ON public.batch_ingredients USING btree (recipe_ingredient_id);


--
-- Name: idx_batch_nano_readings_batch; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_nano_readings_batch ON public.batch_nano_readings USING btree (batch_id, measured_at);


--
-- Name: idx_batch_tank_moves_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_tank_moves_batch_id ON public.batch_tank_moves USING btree (batch_id);


--
-- Name: idx_batch_tank_moves_created_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_tank_moves_created_by ON public.batch_tank_moves USING btree (created_by);


--
-- Name: idx_batch_tank_moves_from_tank_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_tank_moves_from_tank_id ON public.batch_tank_moves USING btree (from_tank_id);


--
-- Name: idx_batch_tank_moves_to_tank_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_tank_moves_to_tank_id ON public.batch_tank_moves USING btree (to_tank_id);


--
-- Name: idx_batch_tank_moves_updated_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_tank_moves_updated_by ON public.batch_tank_moves USING btree (updated_by);


--
-- Name: idx_batch_transfers_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_transfers_batch_id ON public.batch_transfers USING btree (batch_id);


--
-- Name: idx_batch_transfers_from_tank_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_transfers_from_tank_id ON public.batch_transfers USING btree (from_tank_id);


--
-- Name: idx_batch_transfers_to_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batch_transfers_to_batch_id ON public.batch_transfers USING btree (to_batch_id);


--
-- Name: idx_batches_batch_number; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batches_batch_number ON public.batches USING btree (batch_number DESC);


--
-- Name: idx_batches_filling_report_checked_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batches_filling_report_checked_by ON public.batches USING btree (filling_report_checked_by);


--
-- Name: idx_batches_glt_tank_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batches_glt_tank_id ON public.batches USING btree (glt_tank_id);


--
-- Name: idx_batches_lt_tank_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batches_lt_tank_id ON public.batches USING btree (lt_tank_id);


--
-- Name: idx_batches_mdrank_processed_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batches_mdrank_processed_by ON public.batches USING btree (mdrank_processed_by);


--
-- Name: idx_batches_recipe_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_batches_recipe_id ON public.batches USING btree (recipe_id);


--
-- Name: idx_brew_capacity_year_week; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_brew_capacity_year_week ON public.brew_capacity USING btree (iso_year, week_number);


--
-- Name: idx_brew_planning_history_planning_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_brew_planning_history_planning_id ON public.brew_planning_history USING btree (brew_planning_id);


--
-- Name: idx_brew_planning_history_updated_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_brew_planning_history_updated_at ON public.brew_planning_history USING btree (updated_at DESC);


--
-- Name: idx_brew_planning_recipe; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_brew_planning_recipe ON public.brew_planning USING btree (recipe_id);


--
-- Name: idx_brew_planning_recipe_group_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_brew_planning_recipe_group_id ON public.brew_planning USING btree (recipe_group_id);


--
-- Name: idx_brew_planning_splits_recipe_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_brew_planning_splits_recipe_id ON public.brew_planning_splits USING btree (recipe_id);


--
-- Name: idx_brew_planning_year_week; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_brew_planning_year_week ON public.brew_planning USING btree (iso_year, week_number);


--
-- Name: idx_cellar_plan_parts_tag_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_cellar_plan_parts_tag_id ON public.cellar_plan_parts USING btree (tag_id);


--
-- Name: idx_contacts_brewery_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_contacts_brewery_id ON public.contacts USING btree (brewery_id);


--
-- Name: idx_contacts_supplier_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_contacts_supplier_id ON public.contacts USING btree (supplier_id);


--
-- Name: idx_contract_lines_ingredient; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_contract_lines_ingredient ON public.contract_lines USING btree (ingredient_id);


--
-- Name: idx_contracts_supplier; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_contracts_supplier ON public.contracts USING btree (supplier);


--
-- Name: idx_email_log_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_email_log_batch_id ON public.email_log USING btree (batch_id);


--
-- Name: idx_email_log_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_email_log_created_at ON public.email_log USING btree (created_at DESC);


--
-- Name: idx_email_log_sent_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_email_log_sent_by ON public.email_log USING btree (sent_by);


--
-- Name: idx_fermentation_log_entries_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_fermentation_log_entries_batch_id ON public.fermentation_log_entries USING btree (batch_id, measured_at);


--
-- Name: idx_fermentation_log_entry_tags_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_fermentation_log_entry_tags_batch_id ON public.fermentation_log_entry_tags USING btree (batch_id);


--
-- Name: idx_fermentation_log_entry_tags_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_fermentation_log_entry_tags_entry_id ON public.fermentation_log_entry_tags USING btree (entry_id);


--
-- Name: idx_fermentation_log_entry_tags_step; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_fermentation_log_entry_tags_step ON public.fermentation_log_entry_tags USING btree (batch_cellar_step_id, batch_id);


--
-- Name: idx_fermentation_log_entry_tags_tag_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_fermentation_log_entry_tags_tag_id ON public.fermentation_log_entry_tags USING btree (tag_id);


--
-- Name: idx_filling_measurements_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_measurements_batch_id ON public.filling_measurements USING btree (batch_id);


--
-- Name: idx_filling_measurements_session; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_measurements_session ON public.filling_measurements USING btree (filling_session_id, batch_id);


--
-- Name: idx_filling_session_articles_article; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_session_articles_article ON public.filling_session_articles USING btree (article_id);


--
-- Name: idx_filling_session_articles_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_session_articles_batch_id ON public.filling_session_articles USING btree (batch_id);


--
-- Name: idx_filling_session_articles_session; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_session_articles_session ON public.filling_session_articles USING btree (filling_session_id, batch_id);


--
-- Name: idx_filling_session_materials_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_session_materials_batch_id ON public.filling_session_materials USING btree (batch_id);


--
-- Name: idx_filling_session_materials_material; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_session_materials_material ON public.filling_session_materials USING btree (material_id);


--
-- Name: idx_filling_session_materials_session; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_session_materials_session ON public.filling_session_materials USING btree (filling_session_id, batch_id);


--
-- Name: idx_filling_sessions_brewery; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_sessions_brewery ON public.filling_sessions USING btree (brewery_id);


--
-- Name: idx_filling_sessions_hbt; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_sessions_hbt ON public.filling_sessions USING btree (batch_hbt_id, batch_id);


--
-- Name: idx_filling_sessions_product; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_filling_sessions_product ON public.filling_sessions USING btree (product_id);


--
-- Name: idx_hbt_readings_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_hbt_readings_batch_id ON public.hbt_readings USING btree (batch_id);


--
-- Name: idx_hbt_readings_hbt; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_hbt_readings_hbt ON public.hbt_readings USING btree (batch_hbt_id, batch_id, sort_order);


--
-- Name: idx_hbt_readings_session; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_hbt_readings_session ON public.hbt_readings USING btree (processing_session_id, batch_id);


--
-- Name: idx_ingredient_documents_ing_status_type; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_ingredient_documents_ing_status_type ON public.ingredient_documents USING btree (ingredient_id, status, document_type_id);


--
-- Name: idx_ingredient_documents_ingredient_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_ingredient_documents_ingredient_id ON public.ingredient_documents USING btree (ingredient_id);


--
-- Name: idx_ingredient_revisions_ingredient_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_ingredient_revisions_ingredient_id ON public.ingredient_revisions USING btree (ingredient_id);


--
-- Name: idx_ingredients_group_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_ingredients_group_id ON public.ingredients USING btree (ingredient_group_id);


--
-- Name: idx_inventory_audit_log_row; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_inventory_audit_log_row ON public.inventory_audit_log USING btree (table_name, row_id);


--
-- Name: idx_lots_contract_line; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lots_contract_line ON public.lots USING btree (contract_line_id);


--
-- Name: idx_lots_ingredient; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lots_ingredient ON public.lots USING btree (ingredient_id);


--
-- Name: idx_lots_qa_reviewed_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lots_qa_reviewed_by ON public.lots USING btree (qa_reviewed_by);


--
-- Name: idx_lots_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lots_status ON public.lots USING btree (status);


--
-- Name: idx_lots_supplier; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lots_supplier ON public.lots USING btree (supplier);


--
-- Name: idx_packaging_article_materials_material; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_packaging_article_materials_material ON public.packaging_article_materials USING btree (material_id);


--
-- Name: idx_processing_comments_batch_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_processing_comments_batch_id ON public.processing_comments USING btree (batch_id);


--
-- Name: idx_processing_sessions_tank_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_processing_sessions_tank_id ON public.processing_sessions USING btree (tank_id);


--
-- Name: idx_product_articles_article; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_product_articles_article ON public.product_articles USING btree (article_id);


--
-- Name: idx_product_articles_ean; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_product_articles_ean ON public.product_articles USING btree (ean);


--
-- Name: idx_products_brewery; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_products_brewery ON public.products USING btree (brewery_id);


--
-- Name: idx_recipe_cellar_steps_recipe_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_recipe_cellar_steps_recipe_id ON public.recipe_cellar_steps USING btree (recipe_id, sort_order);


--
-- Name: idx_recipe_default_products_product; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_recipe_default_products_product ON public.recipe_default_products USING btree (product_id);


--
-- Name: idx_recipe_ingredients_ingredient_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_recipe_ingredients_ingredient_id ON public.recipe_ingredients USING btree (ingredient_id);


--
-- Name: idx_recipe_ingredients_recipe_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_recipe_ingredients_recipe_id ON public.recipe_ingredients USING btree (recipe_id);


--
-- Name: idx_recipe_ingredients_source_group; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_recipe_ingredients_source_group ON public.recipe_ingredients USING btree (source_recipe_group_id) WHERE (source_recipe_group_id IS NOT NULL);


--
-- Name: idx_recipe_revisions_recipe_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_recipe_revisions_recipe_id ON public.recipe_revisions USING btree (recipe_id);


--
-- Name: idx_recipes_brewery_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_recipes_brewery_id ON public.recipes USING btree (brewery_id);


--
-- Name: idx_recipes_recipe_group_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_recipes_recipe_group_id ON public.recipes USING btree (recipe_group_id);


--
-- Name: idx_stock_movements_batch; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_stock_movements_batch ON public.stock_movements USING btree (batch_id);


--
-- Name: idx_stock_movements_lot; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_stock_movements_lot ON public.stock_movements USING btree (lot_id);


--
-- Name: idx_stock_movements_movement_type; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_stock_movements_movement_type ON public.stock_movements USING btree (movement_type);


--
-- Name: idx_stock_movements_recipe_ingredient_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_stock_movements_recipe_ingredient_id ON public.stock_movements USING btree (recipe_ingredient_id);


--
-- Name: ingredient_documents_one_coa_per_lot; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ingredient_documents_one_coa_per_lot ON public.ingredient_documents USING btree (lot_id) WHERE (lot_id IS NOT NULL);


--
-- Name: ingredients_mdrank_code_current_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ingredients_mdrank_code_current_key ON public.ingredients USING btree (mdrank_code) WHERE ((version_status = 'current'::text) AND (mdrank_code IS NOT NULL));


--
-- Name: lab_hbt_decisions_batch_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lab_hbt_decisions_batch_idx ON public.lab_hbt_decisions USING btree (batch_id);


--
-- Name: lab_hbt_decisions_hbt_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lab_hbt_decisions_hbt_idx ON public.lab_hbt_decisions USING btree (batch_hbt_id, id);


--
-- Name: lab_micro_plates_round_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lab_micro_plates_round_idx ON public.lab_micro_plates USING btree (round_id);


--
-- Name: lab_requests_open_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lab_requests_open_idx ON public.lab_requests USING btree (batch_id) WHERE (status = 'open'::text);


--
-- Name: lab_results_parameter_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lab_results_parameter_idx ON public.lab_results USING btree (parameter_id, measured_at);


--
-- Name: lab_samples_batch_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lab_samples_batch_idx ON public.lab_samples USING btree (batch_id, sampled_at);


--
-- Name: lab_samples_sampled_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lab_samples_sampled_at_idx ON public.lab_samples USING btree (sampled_at);


--
-- Name: lab_spec_rules_history_rule_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lab_spec_rules_history_rule_idx ON public.lab_spec_rules_history USING btree (rule_id);


--
-- Name: lab_spec_rules_parameter_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lab_spec_rules_parameter_idx ON public.lab_spec_rules USING btree (parameter_id, stage);


--
-- Name: lots_purchase_order_line; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lots_purchase_order_line ON public.lots USING btree (purchase_order_line_id) WHERE (purchase_order_line_id IS NOT NULL);


--
-- Name: product_sheet_revisions_product_sheet_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX product_sheet_revisions_product_sheet_id_idx ON public.product_sheet_revisions USING btree (product_sheet_id);


--
-- Name: product_sheets_recipe_group_id_active_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX product_sheets_recipe_group_id_active_idx ON public.product_sheets USING btree (recipe_group_id) WHERE (status <> 'archived'::text);


--
-- Name: products_name_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX products_name_key ON public.products USING btree (lower(btrim(name)));


--
-- Name: purchase_order_lines_order; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX purchase_order_lines_order ON public.purchase_order_lines USING btree (purchase_order_id);


--
-- Name: purchase_orders_order_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX purchase_orders_order_date ON public.purchase_orders USING btree (order_date DESC);


--
-- Name: purchase_orders_order_number; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX purchase_orders_order_number ON public.purchase_orders USING btree (order_number);


--
-- Name: recipe_vital_checks_group_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX recipe_vital_checks_group_idx ON public.recipe_vital_checks USING btree (recipe_group_id);


--
-- Name: recipe_vital_checks_recipe_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX recipe_vital_checks_recipe_idx ON public.recipe_vital_checks USING btree (recipe_id);


--
-- Name: stock_movements_batch_ingredient_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX stock_movements_batch_ingredient_idx ON public.stock_movements USING btree (batch_ingredient_id);


--
-- Name: stock_movements_dosing_check_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX stock_movements_dosing_check_idx ON public.stock_movements USING btree (dosing_check_id);


--
-- Name: stock_movements_log_entry_tag_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX stock_movements_log_entry_tag_idx ON public.stock_movements USING btree (log_entry_tag_id);


--
-- Name: stock_movements_lot_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX stock_movements_lot_idx ON public.stock_movements USING btree (lot_id);


--
-- Name: suppliers_name_lower_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX suppliers_name_lower_key ON public.suppliers USING btree (lower(name));


--
-- Name: users_initials_key; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX users_initials_key ON public.users USING btree (upper(initials)) WHERE (initials IS NOT NULL);


--
-- Name: aromas_name_key; Type: INDEX; Schema: sensory; Owner: -
--

CREATE UNIQUE INDEX aromas_name_key ON sensory.aromas USING btree (lower(btrim(name)));


--
-- Name: idx_aroma_links_aroma; Type: INDEX; Schema: sensory; Owner: -
--

CREATE INDEX idx_aroma_links_aroma ON sensory.aroma_links USING btree (aroma_id);


--
-- Name: idx_aromas_parent; Type: INDEX; Schema: sensory; Owner: -
--

CREATE INDEX idx_aromas_parent ON sensory.aromas USING btree (parent_id);


--
-- Name: idx_rating_aromas_aroma; Type: INDEX; Schema: sensory; Owner: -
--

CREATE INDEX idx_rating_aromas_aroma ON sensory.rating_aromas USING btree (aroma_id);


--
-- Name: idx_rating_attributes_code; Type: INDEX; Schema: sensory; Owner: -
--

CREATE INDEX idx_rating_attributes_code ON sensory.rating_attributes USING btree (attribute_code);


--
-- Name: idx_ratings_user; Type: INDEX; Schema: sensory; Owner: -
--

CREATE INDEX idx_ratings_user ON sensory.ratings USING btree (user_id);


--
-- Name: idx_samples_batch; Type: INDEX; Schema: sensory; Owner: -
--

CREATE INDEX idx_samples_batch ON sensory.samples USING btree (batch_id);


--
-- Name: idx_samples_recipe; Type: INDEX; Schema: sensory; Owner: -
--

CREATE INDEX idx_samples_recipe ON sensory.samples USING btree (recipe_id);


--
-- Name: idx_samples_test; Type: INDEX; Schema: sensory; Owner: -
--

CREATE INDEX idx_samples_test ON sensory.samples USING btree (test_id);


--
-- Name: idx_tests_program; Type: INDEX; Schema: sensory; Owner: -
--

CREATE INDEX idx_tests_program ON sensory.tests USING btree (program_id);


--
-- Name: programs_name_key; Type: INDEX; Schema: sensory; Owner: -
--

CREATE UNIQUE INDEX programs_name_key ON sensory.programs USING btree (lower(btrim(name)));


--
-- Name: ratings_sample_taster_key; Type: INDEX; Schema: sensory; Owner: -
--

CREATE UNIQUE INDEX ratings_sample_taster_key ON sensory.ratings USING btree (sample_id, lower(btrim(taster_name))) WHERE (taster_name IS NOT NULL);


--
-- Name: samples_source_ref_key; Type: INDEX; Schema: sensory; Owner: -
--

CREATE UNIQUE INDEX samples_source_ref_key ON sensory.samples USING btree (source_ref) WHERE (source_ref IS NOT NULL);


--
-- Name: contract_line_status _RETURN; Type: RULE; Schema: public; Owner: -
--

CREATE OR REPLACE VIEW public.contract_line_status WITH (security_invoker='true') AS
 SELECT cl.id,
    cl.contract_id,
    cl.ingredient_id,
    i.ingredient_group_id,
    cl.quantity,
    cl.unit,
    cl.price,
    c.supplier,
    c.contract_number,
    c.start_date,
    c.end_date,
    COALESCE(sum(public.convert_quantity(l.quantity_received, COALESCE(l.unit, cl.unit), cl.unit)), (0)::numeric) AS booked,
    (cl.quantity - COALESCE(sum(public.convert_quantity(l.quantity_received, COALESCE(l.unit, cl.unit), cl.unit)), (0)::numeric)) AS open,
    count(l.id) AS book_ins
   FROM (((public.contract_lines cl
     JOIN public.contracts c ON ((c.id = cl.contract_id)))
     JOIN public.ingredients i ON ((i.id = cl.ingredient_id)))
     LEFT JOIN public.lots l ON ((l.contract_line_id = cl.id)))
  GROUP BY cl.id, i.ingredient_group_id, c.id;


--
-- Name: purchase_order_line_status _RETURN; Type: RULE; Schema: public; Owner: -
--

CREATE OR REPLACE VIEW public.purchase_order_line_status WITH (security_invoker='true') AS
 SELECT pl.id,
    pl.purchase_order_id,
    pl.ingredient_id,
    pl.quantity,
    pl.unit,
    pl.sort_order,
    pl.closed_at,
    COALESCE(sum(COALESCE(public.convert_quantity(l.quantity_received, COALESCE(l.unit, pl.unit), pl.unit), l.quantity_received)), (0)::numeric) AS booked,
    count(l.id) AS book_ins,
        CASE
            WHEN (pl.closed_at IS NOT NULL) THEN 'done'::text
            WHEN (COALESCE(sum(COALESCE(public.convert_quantity(l.quantity_received, COALESCE(l.unit, pl.unit), pl.unit), l.quantity_received)), (0)::numeric) >= pl.quantity) THEN 'done'::text
            WHEN (count(l.id) > 0) THEN 'partial'::text
            ELSE 'open'::text
        END AS state
   FROM (public.purchase_order_lines pl
     LEFT JOIN public.lots l ON ((l.purchase_order_line_id = pl.id)))
  GROUP BY pl.id;


--
-- Name: purchase_order_status _RETURN; Type: RULE; Schema: public; Owner: -
--

CREATE OR REPLACE VIEW public.purchase_order_status WITH (security_invoker='true') AS
 SELECT po.id,
    po.supplier,
    po.order_number,
    po.order_date,
    po.expected_delivery_date,
    po.note,
    po.email_language,
    po.cancelled_at,
    po.cancel_reason,
    po.created_at,
    count(ls.id) AS line_count,
    count(ls.id) FILTER (WHERE (ls.state = 'done'::text)) AS lines_done,
    COALESCE(sum(ls.book_ins), (0)::numeric) AS book_ins,
        CASE
            WHEN (po.cancelled_at IS NOT NULL) THEN 'cancelled'::text
            WHEN ((count(ls.id) > 0) AND (count(ls.id) FILTER (WHERE (ls.state = 'done'::text)) = count(ls.id))) THEN 'delivered'::text
            WHEN (count(ls.id) FILTER (WHERE (ls.state <> 'open'::text)) > 0) THEN 'partly_delivered'::text
            ELSE 'in_order'::text
        END AS status
   FROM (public.purchase_orders po
     LEFT JOIN public.purchase_order_line_status ls ON ((ls.purchase_order_id = po.id)))
  GROUP BY po.id;


--
-- Name: batch_brew_comments trg_batch_brew_comments_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_brew_comments_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_brew_comments FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_brew_comments trg_batch_brew_comments_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_brew_comments_updated_at BEFORE UPDATE ON public.batch_brew_comments FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_brews trg_batch_brews_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_brews_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_brews FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_brews trg_batch_brews_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_brews_updated_at BEFORE UPDATE ON public.batch_brews FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_cellar_steps trg_batch_cellar_steps_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_cellar_steps_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_cellar_steps FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_cellar_steps trg_batch_cellar_steps_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_cellar_steps_updated_at BEFORE UPDATE ON public.batch_cellar_steps FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_documents trg_batch_documents_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_documents_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_documents FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_documents trg_batch_documents_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_documents_updated_at BEFORE UPDATE ON public.batch_documents FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_dosing_checks trg_batch_dosing_checks_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_dosing_checks_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_dosing_checks FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_dosing_checks trg_batch_dosing_checks_lots_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_dosing_checks_lots_guard BEFORE DELETE ON public.batch_dosing_checks FOR EACH ROW EXECUTE FUNCTION public.addition_lots_delete_guard();


--
-- Name: batch_hbts trg_batch_hbts_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_hbts_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_hbts FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_hbts trg_batch_hbts_release_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_hbts_release_guard BEFORE INSERT OR UPDATE OF released_at, released_by ON public.batch_hbts FOR EACH ROW EXECUTE FUNCTION public.batch_hbts_release_guard();


--
-- Name: batch_hbts trg_batch_hbts_transport_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_hbts_transport_delete BEFORE DELETE ON public.batch_hbts FOR EACH ROW EXECUTE FUNCTION public.trg_batch_hbts_transport();


--
-- Name: batch_hbts trg_batch_hbts_transport_tank; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_hbts_transport_tank AFTER UPDATE OF tank_id ON public.batch_hbts FOR EACH ROW WHEN ((old.tank_id IS DISTINCT FROM new.tank_id)) EXECUTE FUNCTION public.trg_batch_hbts_transport();


--
-- Name: batch_hbts trg_batch_hbts_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_hbts_updated_at BEFORE UPDATE ON public.batch_hbts FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_ingredient_dosings trg_batch_ingredient_dosings_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_ingredient_dosings_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_ingredient_dosings FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_ingredient_dosings trg_batch_ingredient_dosings_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_ingredient_dosings_updated_at BEFORE UPDATE ON public.batch_ingredient_dosings FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_ingredients trg_batch_ingredients_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_ingredients_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_ingredients FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_ingredients trg_batch_ingredients_sync_cellar_steps; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_ingredients_sync_cellar_steps AFTER INSERT OR DELETE OR UPDATE OF is_removed, addition_type, ingredient_id ON public.batch_ingredients FOR EACH ROW EXECUTE FUNCTION public.batch_ingredients_sync_cellar_steps();


--
-- Name: batch_ingredients trg_batch_ingredients_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_ingredients_updated_at BEFORE UPDATE ON public.batch_ingredients FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_nano_readings trg_batch_nano_readings_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_nano_readings_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_nano_readings FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_nano_readings trg_batch_nano_readings_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_nano_readings_updated_at BEFORE UPDATE ON public.batch_nano_readings FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_nano_runs trg_batch_nano_runs_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_nano_runs_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_nano_runs FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_nano_runs trg_batch_nano_runs_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_nano_runs_updated_at BEFORE UPDATE ON public.batch_nano_runs FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_tank_moves trg_batch_tank_moves_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_tank_moves_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_tank_moves FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_tank_moves trg_batch_tank_moves_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_tank_moves_updated_at BEFORE UPDATE ON public.batch_tank_moves FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batch_transfers trg_batch_transfers_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_transfers_audit AFTER INSERT OR DELETE OR UPDATE ON public.batch_transfers FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batch_transfers trg_batch_transfers_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_transfers_updated_at BEFORE UPDATE ON public.batch_transfers FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: batches trg_batches_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batches_audit AFTER INSERT OR DELETE OR UPDATE ON public.batches FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: batches trg_batches_cellar_additions_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batches_cellar_additions_guard BEFORE UPDATE OF cellar_additions_done ON public.batches FOR EACH ROW EXECUTE FUNCTION public.batches_cellar_additions_guard();


--
-- Name: batches trg_batches_order_picking_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batches_order_picking_guard BEFORE UPDATE OF order_picking_completed_at ON public.batches FOR EACH ROW EXECUTE FUNCTION public.batches_order_picking_guard();


--
-- Name: batches trg_batches_snapshot_ingredients; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batches_snapshot_ingredients AFTER INSERT ON public.batches FOR EACH ROW EXECUTE FUNCTION public.snapshot_new_batch();


--
-- Name: brew_planning trg_brew_planning_history; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_brew_planning_history AFTER INSERT OR DELETE OR UPDATE ON public.brew_planning FOR EACH ROW EXECUTE FUNCTION public.log_brew_planning_change();


--
-- Name: cellar_action_tags trg_cellar_action_tags_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_cellar_action_tags_updated_at BEFORE UPDATE ON public.cellar_action_tags FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: cellar_plan_parts trg_cellar_plan_parts_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_cellar_plan_parts_updated_at BEFORE UPDATE ON public.cellar_plan_parts FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: ingredient_documents trg_coa_reset_qa_review; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_coa_reset_qa_review AFTER INSERT OR DELETE ON public.ingredient_documents FOR EACH ROW EXECUTE FUNCTION public.coa_reset_qa_review();


--
-- Name: contacts trg_contacts_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_contacts_updated_at BEFORE UPDATE ON public.contacts FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: fermentation_log_entries trg_fermentation_log_entries_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_fermentation_log_entries_audit AFTER INSERT OR DELETE OR UPDATE ON public.fermentation_log_entries FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: fermentation_log_entries trg_fermentation_log_entries_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_fermentation_log_entries_updated_at BEFORE UPDATE ON public.fermentation_log_entries FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: fermentation_log_entry_tags trg_fermentation_log_entry_tags_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_fermentation_log_entry_tags_audit AFTER INSERT OR DELETE OR UPDATE ON public.fermentation_log_entry_tags FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: fermentation_log_entry_tags trg_fermentation_log_entry_tags_lots_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_fermentation_log_entry_tags_lots_guard BEFORE DELETE ON public.fermentation_log_entry_tags FOR EACH ROW EXECUTE FUNCTION public.addition_lots_delete_guard();


--
-- Name: filling_measurements trg_filling_measurements_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_filling_measurements_audit AFTER INSERT OR DELETE OR UPDATE ON public.filling_measurements FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: filling_measurements trg_filling_measurements_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_filling_measurements_updated_at BEFORE UPDATE ON public.filling_measurements FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: filling_session_articles trg_filling_session_articles_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_filling_session_articles_audit AFTER INSERT OR DELETE OR UPDATE ON public.filling_session_articles FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: filling_session_articles trg_filling_session_articles_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_filling_session_articles_updated_at BEFORE UPDATE ON public.filling_session_articles FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: filling_session_materials trg_filling_session_materials_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_filling_session_materials_audit AFTER INSERT OR DELETE OR UPDATE ON public.filling_session_materials FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: filling_session_materials trg_filling_session_materials_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_filling_session_materials_updated_at BEFORE UPDATE ON public.filling_session_materials FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: filling_sessions trg_filling_sessions_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_filling_sessions_audit AFTER INSERT OR DELETE OR UPDATE ON public.filling_sessions FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: filling_sessions trg_filling_sessions_block_check; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_filling_sessions_block_check BEFORE INSERT OR UPDATE OF batch_hbt_id ON public.filling_sessions FOR EACH ROW EXECUTE FUNCTION public.filling_sessions_block_check();


--
-- Name: filling_sessions trg_filling_sessions_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_filling_sessions_updated_at BEFORE UPDATE ON public.filling_sessions FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: hbt_readings trg_hbt_readings_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_hbt_readings_audit AFTER INSERT OR DELETE OR UPDATE ON public.hbt_readings FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: hbt_readings trg_hbt_readings_transport; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_hbt_readings_transport AFTER INSERT OR DELETE OR UPDATE OF level_hl, sort_order, processing_session_id, batch_hbt_id ON public.hbt_readings FOR EACH ROW EXECUTE FUNCTION public.trg_hbt_readings_transport();


--
-- Name: hbt_readings trg_hbt_readings_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_hbt_readings_updated_at BEFORE UPDATE ON public.hbt_readings FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: ingredients trg_ingredients_mdrank_codes; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_ingredients_mdrank_codes BEFORE INSERT OR UPDATE OF mdrank_code, mdrank_code_2, version_status ON public.ingredients FOR EACH ROW EXECUTE FUNCTION public.check_ingredient_mdrank_codes();


--
-- Name: ingredients trg_ingredients_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_ingredients_updated_at BEFORE UPDATE ON public.ingredients FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: lab_hbt_decisions trg_lab_hbt_decisions_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_hbt_decisions_audit AFTER INSERT OR DELETE OR UPDATE ON public.lab_hbt_decisions FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: lab_micro_plates trg_lab_micro_plates_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_micro_plates_audit AFTER INSERT OR DELETE OR UPDATE ON public.lab_micro_plates FOR EACH ROW EXECUTE FUNCTION public.lab_results_audit();


--
-- Name: lab_micro_rounds trg_lab_micro_rounds_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_micro_rounds_stamp BEFORE UPDATE ON public.lab_micro_rounds FOR EACH ROW EXECUTE FUNCTION public.lab_stamp();


--
-- Name: lab_parameters trg_lab_parameters_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_parameters_stamp BEFORE INSERT OR UPDATE ON public.lab_parameters FOR EACH ROW EXECUTE FUNCTION public.lab_stamp();


--
-- Name: lab_requests trg_lab_requests_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_requests_audit AFTER INSERT OR DELETE OR UPDATE ON public.lab_requests FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: lab_requests trg_lab_requests_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_requests_stamp BEFORE UPDATE ON public.lab_requests FOR EACH ROW EXECUTE FUNCTION public.lab_stamp();


--
-- Name: lab_results trg_lab_results_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_results_audit AFTER INSERT OR DELETE OR UPDATE ON public.lab_results FOR EACH ROW EXECUTE FUNCTION public.lab_results_audit();


--
-- Name: lab_results trg_lab_results_count; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_results_count BEFORE INSERT OR UPDATE ON public.lab_results FOR EACH ROW EXECUTE FUNCTION public.lab_results_colony_count();


--
-- Name: lab_results trg_lab_results_prepare; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_results_prepare BEFORE INSERT OR UPDATE ON public.lab_results FOR EACH ROW EXECUTE FUNCTION public.lab_results_prepare();


--
-- Name: lab_samples trg_lab_samples_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_samples_audit AFTER INSERT OR DELETE OR UPDATE ON public.lab_samples FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: lab_samples trg_lab_samples_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_samples_stamp BEFORE UPDATE ON public.lab_samples FOR EACH ROW EXECUTE FUNCTION public.lab_stamp();


--
-- Name: lab_spec_rules trg_lab_spec_rules_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_spec_rules_log AFTER INSERT OR DELETE OR UPDATE ON public.lab_spec_rules FOR EACH ROW EXECUTE FUNCTION public.lab_spec_rules_log();


--
-- Name: lab_spec_rules trg_lab_spec_rules_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_spec_rules_stamp BEFORE INSERT OR UPDATE ON public.lab_spec_rules FOR EACH ROW EXECUTE FUNCTION public.lab_stamp();


--
-- Name: lab_spec_versions trg_lab_spec_versions_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lab_spec_versions_stamp BEFORE INSERT OR UPDATE ON public.lab_spec_versions FOR EACH ROW EXECUTE FUNCTION public.lab_stamp();


--
-- Name: lots trg_lots_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lots_audit AFTER INSERT OR DELETE OR UPDATE ON public.lots FOR EACH ROW EXECUTE FUNCTION public.log_inventory_change();


--
-- Name: lots trg_lots_guard_qa; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lots_guard_qa BEFORE INSERT OR UPDATE ON public.lots FOR EACH ROW EXECUTE FUNCTION public.lots_guard_qa();


--
-- Name: lots trg_lots_pick_contract_line; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_lots_pick_contract_line BEFORE INSERT OR UPDATE ON public.lots FOR EACH ROW EXECUTE FUNCTION public.lots_pick_contract_line();


--
-- Name: order_email_templates trg_order_email_templates_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_order_email_templates_updated_at BEFORE UPDATE ON public.order_email_templates FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: packaging_article_materials trg_packaging_article_materials_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_packaging_article_materials_updated_at BEFORE UPDATE ON public.packaging_article_materials FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: packaging_articles trg_packaging_articles_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_packaging_articles_updated_at BEFORE UPDATE ON public.packaging_articles FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: packaging_materials trg_packaging_materials_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_packaging_materials_updated_at BEFORE UPDATE ON public.packaging_materials FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: processing_comments trg_processing_comments_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_processing_comments_audit AFTER INSERT OR DELETE OR UPDATE ON public.processing_comments FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: processing_comments trg_processing_comments_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_processing_comments_updated_at BEFORE UPDATE ON public.processing_comments FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: processing_sessions trg_processing_sessions_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_processing_sessions_audit AFTER INSERT OR DELETE OR UPDATE ON public.processing_sessions FOR EACH ROW EXECUTE FUNCTION public.log_batch_change();


--
-- Name: processing_sessions trg_processing_sessions_transport; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_processing_sessions_transport AFTER UPDATE OF processing_date ON public.processing_sessions FOR EACH ROW WHEN ((old.processing_date IS DISTINCT FROM new.processing_date)) EXECUTE FUNCTION public.trg_processing_sessions_transport();


--
-- Name: processing_sessions trg_processing_sessions_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_processing_sessions_updated_at BEFORE UPDATE ON public.processing_sessions FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: product_articles trg_product_articles_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_product_articles_updated_at BEFORE UPDATE ON public.product_articles FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: products trg_products_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_products_updated_at BEFORE UPDATE ON public.products FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: purchase_order_lines trg_purchase_order_lines_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_purchase_order_lines_audit AFTER INSERT OR DELETE OR UPDATE ON public.purchase_order_lines FOR EACH ROW EXECUTE FUNCTION public.log_inventory_change();


--
-- Name: purchase_orders trg_purchase_orders_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_purchase_orders_audit AFTER INSERT OR DELETE OR UPDATE ON public.purchase_orders FOR EACH ROW EXECUTE FUNCTION public.log_inventory_change();


--
-- Name: purchase_orders trg_purchase_orders_guard_cancel; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_purchase_orders_guard_cancel BEFORE UPDATE ON public.purchase_orders FOR EACH ROW EXECUTE FUNCTION public.purchase_orders_guard_cancel();


--
-- Name: recipe_cellar_steps trg_recipe_cellar_steps_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_recipe_cellar_steps_updated_at BEFORE UPDATE ON public.recipe_cellar_steps FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: recipe_default_products trg_recipe_default_products_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_recipe_default_products_updated_at BEFORE UPDATE ON public.recipe_default_products FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: recipe_ingredients trg_recipe_line_use_current_ingredient; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_recipe_line_use_current_ingredient BEFORE INSERT OR UPDATE OF ingredient_id ON public.recipe_ingredients FOR EACH ROW EXECUTE FUNCTION public.recipe_line_use_current_ingredient();


--
-- Name: ingredients trg_recipe_lines_follow_current_ingredient; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_recipe_lines_follow_current_ingredient AFTER INSERT OR UPDATE OF version_status ON public.ingredients FOR EACH ROW WHEN ((new.version_status = 'current'::text)) EXECUTE FUNCTION public.recipe_lines_follow_current_ingredient();


--
-- Name: recipes trg_recipe_reactivated_use_current_ingredients; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_recipe_reactivated_use_current_ingredients AFTER UPDATE OF status ON public.recipes FOR EACH ROW WHEN (((new.status = ANY (ARRAY['active'::text, 'draft'::text])) AND (old.status IS DISTINCT FROM new.status))) EXECUTE FUNCTION public.recipe_reactivated_use_current_ingredients();


--
-- Name: recipe_vital_checks trg_recipe_vital_checks_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_recipe_vital_checks_stamp BEFORE INSERT ON public.recipe_vital_checks FOR EACH ROW EXECUTE FUNCTION public.recipe_vital_checks_stamp();


--
-- Name: recipes trg_recipes_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_recipes_updated_at BEFORE UPDATE ON public.recipes FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: stock_movements trg_stock_movements_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_stock_movements_audit AFTER INSERT OR DELETE OR UPDATE ON public.stock_movements FOR EACH ROW EXECUTE FUNCTION public.log_inventory_change();


--
-- Name: stock_movements trg_stock_movements_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_stock_movements_guard AFTER INSERT OR UPDATE ON public.stock_movements FOR EACH ROW EXECUTE FUNCTION public.stock_movements_guard();


--
-- Name: tanks trg_tanks_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_tanks_updated_at BEFORE UPDATE ON public.tanks FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: vital_reference_doses trg_vital_reference_doses_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_vital_reference_doses_log AFTER UPDATE ON public.vital_reference_doses FOR EACH ROW EXECUTE FUNCTION public.vital_settings_log();


--
-- Name: vital_reference_doses trg_vital_reference_doses_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_vital_reference_doses_stamp BEFORE UPDATE ON public.vital_reference_doses FOR EACH ROW EXECUTE FUNCTION public.vital_settings_stamp();


--
-- Name: vital_settings trg_vital_settings_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_vital_settings_log AFTER UPDATE ON public.vital_settings FOR EACH ROW EXECUTE FUNCTION public.vital_settings_log();


--
-- Name: vital_settings trg_vital_settings_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_vital_settings_stamp BEFORE UPDATE ON public.vital_settings FOR EACH ROW EXECUTE FUNCTION public.vital_settings_stamp();


--
-- Name: water_settings trg_water_settings_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_water_settings_log AFTER INSERT OR UPDATE ON public.water_settings FOR EACH ROW EXECUTE FUNCTION public.water_settings_log();


--
-- Name: water_settings trg_water_settings_stamp; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_water_settings_stamp BEFORE UPDATE ON public.water_settings FOR EACH ROW EXECUTE FUNCTION public.water_settings_stamp();


--
-- Name: aromas trg_aromas_updated_at; Type: TRIGGER; Schema: sensory; Owner: -
--

CREATE TRIGGER trg_aromas_updated_at BEFORE UPDATE ON sensory.aromas FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: programs trg_programs_updated_at; Type: TRIGGER; Schema: sensory; Owner: -
--

CREATE TRIGGER trg_programs_updated_at BEFORE UPDATE ON sensory.programs FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: ratings trg_ratings_updated_at; Type: TRIGGER; Schema: sensory; Owner: -
--

CREATE TRIGGER trg_ratings_updated_at BEFORE UPDATE ON sensory.ratings FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: taste_profiles trg_taste_profiles_updated_at; Type: TRIGGER; Schema: sensory; Owner: -
--

CREATE TRIGGER trg_taste_profiles_updated_at BEFORE UPDATE ON sensory.taste_profiles FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: tests trg_tests_updated_at; Type: TRIGGER; Schema: sensory; Owner: -
--

CREATE TRIGGER trg_tests_updated_at BEFORE UPDATE ON sensory.tests FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: query_log query_log_token_id_fkey; Type: FK CONSTRAINT; Schema: claude_connector; Owner: -
--

ALTER TABLE ONLY claude_connector.query_log
    ADD CONSTRAINT query_log_token_id_fkey FOREIGN KEY (token_id) REFERENCES claude_connector.access_tokens(id);


--
-- Name: batch_brew_comments batch_brew_comments_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brew_comments
    ADD CONSTRAINT batch_brew_comments_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_brew_comments batch_brew_comments_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brew_comments
    ADD CONSTRAINT batch_brew_comments_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_brew_comments batch_brew_comments_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brew_comments
    ADD CONSTRAINT batch_brew_comments_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_brews batch_brews_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brews
    ADD CONSTRAINT batch_brews_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_brews batch_brews_brewer_end_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brews
    ADD CONSTRAINT batch_brews_brewer_end_id_fkey FOREIGN KEY (brewer_end_id) REFERENCES public.users(id);


--
-- Name: batch_brews batch_brews_brewer_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brews
    ADD CONSTRAINT batch_brews_brewer_id_fkey FOREIGN KEY (brewer_id) REFERENCES public.users(id);


--
-- Name: batch_brews batch_brews_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brews
    ADD CONSTRAINT batch_brews_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_brews batch_brews_efficiency_accepted_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brews
    ADD CONSTRAINT batch_brews_efficiency_accepted_by_fkey FOREIGN KEY (efficiency_accepted_by) REFERENCES public.users(id);


--
-- Name: batch_brews batch_brews_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_brews
    ADD CONSTRAINT batch_brews_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_cellar_steps batch_cellar_steps_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_cellar_steps
    ADD CONSTRAINT batch_cellar_steps_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_cellar_steps batch_cellar_steps_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_cellar_steps
    ADD CONSTRAINT batch_cellar_steps_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_cellar_steps batch_cellar_steps_recipe_cellar_step_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_cellar_steps
    ADD CONSTRAINT batch_cellar_steps_recipe_cellar_step_id_fkey FOREIGN KEY (recipe_cellar_step_id) REFERENCES public.recipe_cellar_steps(id) ON DELETE SET NULL;


--
-- Name: batch_cellar_steps batch_cellar_steps_tag_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_cellar_steps
    ADD CONSTRAINT batch_cellar_steps_tag_id_fkey FOREIGN KEY (tag_id) REFERENCES public.cellar_action_tags(id);


--
-- Name: batch_cellar_steps batch_cellar_steps_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_cellar_steps
    ADD CONSTRAINT batch_cellar_steps_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_documents batch_documents_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_documents
    ADD CONSTRAINT batch_documents_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_documents batch_documents_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_documents
    ADD CONSTRAINT batch_documents_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_documents batch_documents_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_documents
    ADD CONSTRAINT batch_documents_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_documents batch_documents_uploaded_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_documents
    ADD CONSTRAINT batch_documents_uploaded_by_fkey FOREIGN KEY (uploaded_by) REFERENCES public.users(id);


--
-- Name: batch_dosing_checks batch_dosing_checks_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_dosing_checks
    ADD CONSTRAINT batch_dosing_checks_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_dosing_checks batch_dosing_checks_brew_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_dosing_checks
    ADD CONSTRAINT batch_dosing_checks_brew_fkey FOREIGN KEY (batch_brew_id, batch_id) REFERENCES public.batch_brews(id, batch_id) ON DELETE CASCADE;


--
-- Name: batch_dosing_checks batch_dosing_checks_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_dosing_checks
    ADD CONSTRAINT batch_dosing_checks_checked_by_fkey FOREIGN KEY (checked_by) REFERENCES public.users(id);


--
-- Name: batch_dosing_checks batch_dosing_checks_hbt_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_dosing_checks
    ADD CONSTRAINT batch_dosing_checks_hbt_fkey FOREIGN KEY (batch_hbt_id, batch_id) REFERENCES public.batch_hbts(id, batch_id) ON DELETE CASCADE;


--
-- Name: batch_dosing_checks batch_dosing_checks_ingredient_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_dosing_checks
    ADD CONSTRAINT batch_dosing_checks_ingredient_fkey FOREIGN KEY (batch_ingredient_id, batch_id) REFERENCES public.batch_ingredients(id, batch_id) ON DELETE CASCADE;


--
-- Name: batch_hbts batch_hbts_alginate_done_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_alginate_done_by_fkey FOREIGN KEY (alginate_done_by) REFERENCES public.users(id);


--
-- Name: batch_hbts batch_hbts_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_hbts batch_hbts_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_hbts batch_hbts_nagardo_checked_by_1_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_nagardo_checked_by_1_fkey FOREIGN KEY (nagardo_checked_by_1) REFERENCES public.users(id);


--
-- Name: batch_hbts batch_hbts_nagardo_checked_by_2_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_nagardo_checked_by_2_fkey FOREIGN KEY (nagardo_checked_by_2) REFERENCES public.users(id);


--
-- Name: batch_hbts batch_hbts_nagardo_weighed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_nagardo_weighed_by_fkey FOREIGN KEY (nagardo_weighed_by) REFERENCES public.users(id);


--
-- Name: batch_hbts batch_hbts_released_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_released_by_fkey FOREIGN KEY (released_by) REFERENCES public.users(id);


--
-- Name: batch_hbts batch_hbts_tank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_tank_id_fkey FOREIGN KEY (tank_id) REFERENCES public.tanks(id);


--
-- Name: batch_hbts batch_hbts_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_hbts
    ADD CONSTRAINT batch_hbts_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredient_dosings
    ADD CONSTRAINT batch_ingredient_dosings_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_batch_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredient_dosings
    ADD CONSTRAINT batch_ingredient_dosings_batch_ingredient_id_fkey FOREIGN KEY (batch_ingredient_id) REFERENCES public.batch_ingredients(id) ON DELETE CASCADE;


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredient_dosings
    ADD CONSTRAINT batch_ingredient_dosings_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_dosing_check_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredient_dosings
    ADD CONSTRAINT batch_ingredient_dosings_dosing_check_id_fkey FOREIGN KEY (dosing_check_id) REFERENCES public.batch_dosing_checks(id) ON DELETE CASCADE;


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_log_entry_tag_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredient_dosings
    ADD CONSTRAINT batch_ingredient_dosings_log_entry_tag_id_fkey FOREIGN KEY (log_entry_tag_id) REFERENCES public.fermentation_log_entry_tags(id) ON DELETE CASCADE;


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredient_dosings
    ADD CONSTRAINT batch_ingredient_dosings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_ingredients batch_ingredients_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredients
    ADD CONSTRAINT batch_ingredients_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_ingredients batch_ingredients_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredients
    ADD CONSTRAINT batch_ingredients_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_ingredients batch_ingredients_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredients
    ADD CONSTRAINT batch_ingredients_ingredient_id_fkey FOREIGN KEY (ingredient_id) REFERENCES public.ingredients(id);


--
-- Name: batch_ingredients batch_ingredients_recipe_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredients
    ADD CONSTRAINT batch_ingredients_recipe_ingredient_id_fkey FOREIGN KEY (recipe_ingredient_id) REFERENCES public.recipe_ingredients(id) ON DELETE SET NULL;


--
-- Name: batch_ingredients batch_ingredients_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_ingredients
    ADD CONSTRAINT batch_ingredients_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_nano_readings batch_nano_readings_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_nano_readings
    ADD CONSTRAINT batch_nano_readings_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_nano_readings batch_nano_readings_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_nano_readings
    ADD CONSTRAINT batch_nano_readings_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_nano_readings batch_nano_readings_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_nano_readings
    ADD CONSTRAINT batch_nano_readings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_nano_runs batch_nano_runs_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_nano_runs
    ADD CONSTRAINT batch_nano_runs_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_nano_runs batch_nano_runs_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_nano_runs
    ADD CONSTRAINT batch_nano_runs_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_nano_runs batch_nano_runs_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_nano_runs
    ADD CONSTRAINT batch_nano_runs_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_tank_moves batch_tank_moves_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_tank_moves
    ADD CONSTRAINT batch_tank_moves_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_tank_moves batch_tank_moves_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_tank_moves
    ADD CONSTRAINT batch_tank_moves_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_tank_moves batch_tank_moves_entry_tag_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_tank_moves
    ADD CONSTRAINT batch_tank_moves_entry_tag_id_fkey FOREIGN KEY (entry_tag_id) REFERENCES public.fermentation_log_entry_tags(id) ON DELETE CASCADE;


--
-- Name: batch_tank_moves batch_tank_moves_from_tank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_tank_moves
    ADD CONSTRAINT batch_tank_moves_from_tank_id_fkey FOREIGN KEY (from_tank_id) REFERENCES public.tanks(id);


--
-- Name: batch_tank_moves batch_tank_moves_to_tank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_tank_moves
    ADD CONSTRAINT batch_tank_moves_to_tank_id_fkey FOREIGN KEY (to_tank_id) REFERENCES public.tanks(id);


--
-- Name: batch_tank_moves batch_tank_moves_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_tank_moves
    ADD CONSTRAINT batch_tank_moves_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batch_transfers batch_transfers_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_transfers
    ADD CONSTRAINT batch_transfers_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: batch_transfers batch_transfers_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_transfers
    ADD CONSTRAINT batch_transfers_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batch_transfers batch_transfers_from_tank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_transfers
    ADD CONSTRAINT batch_transfers_from_tank_id_fkey FOREIGN KEY (from_tank_id) REFERENCES public.tanks(id);


--
-- Name: batch_transfers batch_transfers_to_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_transfers
    ADD CONSTRAINT batch_transfers_to_batch_id_fkey FOREIGN KEY (to_batch_id) REFERENCES public.batches(id);


--
-- Name: batch_transfers batch_transfers_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batch_transfers
    ADD CONSTRAINT batch_transfers_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: batches batches_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: batches batches_filling_report_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_filling_report_checked_by_fkey FOREIGN KEY (filling_report_checked_by) REFERENCES public.users(id);


--
-- Name: batches batches_glt_tank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_glt_tank_id_fkey FOREIGN KEY (glt_tank_id) REFERENCES public.tanks(id);


--
-- Name: batches batches_lt_tank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_lt_tank_id_fkey FOREIGN KEY (lt_tank_id) REFERENCES public.tanks(id);


--
-- Name: batches batches_mdrank_processed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_mdrank_processed_by_fkey FOREIGN KEY (mdrank_processed_by) REFERENCES public.users(id);


--
-- Name: batches batches_order_picking_completed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_order_picking_completed_by_fkey FOREIGN KEY (order_picking_completed_by) REFERENCES public.users(id);


--
-- Name: batches batches_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id);


--
-- Name: batches batches_yeast_pitched_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.batches
    ADD CONSTRAINT batches_yeast_pitched_by_fkey FOREIGN KEY (yeast_pitched_by) REFERENCES public.users(id);


--
-- Name: brew_capacity brew_capacity_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_capacity
    ADD CONSTRAINT brew_capacity_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: brew_planning brew_planning_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_planning
    ADD CONSTRAINT brew_planning_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: brew_planning_history brew_planning_history_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_planning_history
    ADD CONSTRAINT brew_planning_history_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: brew_planning brew_planning_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_planning
    ADD CONSTRAINT brew_planning_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id);


--
-- Name: brew_planning_splits brew_planning_splits_brew_planning_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_planning_splits
    ADD CONSTRAINT brew_planning_splits_brew_planning_id_fkey FOREIGN KEY (brew_planning_id) REFERENCES public.brew_planning(id) ON DELETE CASCADE;


--
-- Name: brew_planning_splits brew_planning_splits_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brew_planning_splits
    ADD CONSTRAINT brew_planning_splits_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id);


--
-- Name: cellar_action_tags cellar_action_tags_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cellar_action_tags
    ADD CONSTRAINT cellar_action_tags_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: cellar_action_tags cellar_action_tags_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cellar_action_tags
    ADD CONSTRAINT cellar_action_tags_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: cellar_plan_parts cellar_plan_parts_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cellar_plan_parts
    ADD CONSTRAINT cellar_plan_parts_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: cellar_plan_parts cellar_plan_parts_tag_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cellar_plan_parts
    ADD CONSTRAINT cellar_plan_parts_tag_id_fkey FOREIGN KEY (tag_id) REFERENCES public.cellar_action_tags(id);


--
-- Name: cellar_plan_parts cellar_plan_parts_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cellar_plan_parts
    ADD CONSTRAINT cellar_plan_parts_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: contacts contacts_brewery_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contacts
    ADD CONSTRAINT contacts_brewery_id_fkey FOREIGN KEY (brewery_id) REFERENCES public.breweries(id) ON DELETE CASCADE;


--
-- Name: contacts contacts_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contacts
    ADD CONSTRAINT contacts_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: contacts contacts_supplier_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contacts
    ADD CONSTRAINT contacts_supplier_id_fkey FOREIGN KEY (supplier_id) REFERENCES public.suppliers(id) ON DELETE CASCADE;


--
-- Name: contacts contacts_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contacts
    ADD CONSTRAINT contacts_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: contract_lines contract_lines_contract_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contract_lines
    ADD CONSTRAINT contract_lines_contract_id_fkey FOREIGN KEY (contract_id) REFERENCES public.contracts(id) ON DELETE CASCADE;


--
-- Name: contract_lines contract_lines_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contract_lines
    ADD CONSTRAINT contract_lines_ingredient_id_fkey FOREIGN KEY (ingredient_id) REFERENCES public.ingredients(id);


--
-- Name: contracts contracts_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contracts
    ADD CONSTRAINT contracts_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: contracts contracts_supplier_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contracts
    ADD CONSTRAINT contracts_supplier_fkey FOREIGN KEY (supplier) REFERENCES public.suppliers(name) ON UPDATE CASCADE;


--
-- Name: edit_locks edit_locks_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.edit_locks
    ADD CONSTRAINT edit_locks_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: email_log email_log_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.email_log
    ADD CONSTRAINT email_log_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE SET NULL;


--
-- Name: email_log email_log_sent_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.email_log
    ADD CONSTRAINT email_log_sent_by_fkey FOREIGN KEY (sent_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: fermentation_log_entries fermentation_log_entries_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entries
    ADD CONSTRAINT fermentation_log_entries_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: fermentation_log_entries fermentation_log_entries_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entries
    ADD CONSTRAINT fermentation_log_entries_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: fermentation_log_entries fermentation_log_entries_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entries
    ADD CONSTRAINT fermentation_log_entries_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: fermentation_log_entry_tags fermentation_log_entry_tags_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entry_tags
    ADD CONSTRAINT fermentation_log_entry_tags_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: fermentation_log_entry_tags fermentation_log_entry_tags_entry_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entry_tags
    ADD CONSTRAINT fermentation_log_entry_tags_entry_fkey FOREIGN KEY (entry_id, batch_id) REFERENCES public.fermentation_log_entries(id, batch_id) ON DELETE CASCADE;


--
-- Name: fermentation_log_entry_tags fermentation_log_entry_tags_step_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entry_tags
    ADD CONSTRAINT fermentation_log_entry_tags_step_fkey FOREIGN KEY (batch_cellar_step_id, batch_id) REFERENCES public.batch_cellar_steps(id, batch_id) ON DELETE SET NULL (batch_cellar_step_id);


--
-- Name: fermentation_log_entry_tags fermentation_log_entry_tags_tag_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.fermentation_log_entry_tags
    ADD CONSTRAINT fermentation_log_entry_tags_tag_id_fkey FOREIGN KEY (tag_id) REFERENCES public.cellar_action_tags(id);


--
-- Name: filling_measurements filling_measurements_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_measurements
    ADD CONSTRAINT filling_measurements_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: filling_measurements filling_measurements_session_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_measurements
    ADD CONSTRAINT filling_measurements_session_fkey FOREIGN KEY (filling_session_id, batch_id) REFERENCES public.filling_sessions(id, batch_id) ON DELETE CASCADE;


--
-- Name: filling_measurements filling_measurements_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_measurements
    ADD CONSTRAINT filling_measurements_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: filling_session_articles filling_session_articles_article_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_articles
    ADD CONSTRAINT filling_session_articles_article_id_fkey FOREIGN KEY (article_id) REFERENCES public.packaging_articles(id);


--
-- Name: filling_session_articles filling_session_articles_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_articles
    ADD CONSTRAINT filling_session_articles_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: filling_session_articles filling_session_articles_session_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_articles
    ADD CONSTRAINT filling_session_articles_session_fkey FOREIGN KEY (filling_session_id, batch_id) REFERENCES public.filling_sessions(id, batch_id) ON DELETE CASCADE;


--
-- Name: filling_session_articles filling_session_articles_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_articles
    ADD CONSTRAINT filling_session_articles_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: filling_session_materials filling_session_materials_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_materials
    ADD CONSTRAINT filling_session_materials_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: filling_session_materials filling_session_materials_material_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_materials
    ADD CONSTRAINT filling_session_materials_material_id_fkey FOREIGN KEY (material_id) REFERENCES public.packaging_materials(id);


--
-- Name: filling_session_materials filling_session_materials_session_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_materials
    ADD CONSTRAINT filling_session_materials_session_fkey FOREIGN KEY (filling_session_id, batch_id) REFERENCES public.filling_sessions(id, batch_id) ON DELETE CASCADE;


--
-- Name: filling_session_materials filling_session_materials_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_session_materials
    ADD CONSTRAINT filling_session_materials_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_air_blower_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_air_blower_checked_by_fkey FOREIGN KEY (air_blower_checked_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: filling_sessions filling_sessions_brewery_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_brewery_id_fkey FOREIGN KEY (brewery_id) REFERENCES public.breweries(id);


--
-- Name: filling_sessions filling_sessions_burst_bottles_controlled_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_burst_bottles_controlled_by_fkey FOREIGN KEY (burst_bottles_controlled_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_can_pallets_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_can_pallets_checked_by_fkey FOREIGN KEY (can_pallets_checked_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_cleaning_end_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_cleaning_end_by_fkey FOREIGN KEY (cleaning_end_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_cleaning_start_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_cleaning_start_by_fkey FOREIGN KEY (cleaning_start_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_cork_width_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_cork_width_checked_by_fkey FOREIGN KEY (cork_width_checked_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_fill_tube_checked_end_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_fill_tube_checked_end_by_fkey FOREIGN KEY (fill_tube_checked_end_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_fill_tube_checked_first_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_fill_tube_checked_first_by_fkey FOREIGN KEY (fill_tube_checked_first_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_first_package_checked_by_2_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_first_package_checked_by_2_fkey FOREIGN KEY (first_package_checked_by_2) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_first_package_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_first_package_checked_by_fkey FOREIGN KEY (first_package_checked_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_hbt_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_hbt_fkey FOREIGN KEY (batch_hbt_id, batch_id) REFERENCES public.batch_hbts(id, batch_id) ON DELETE SET NULL (batch_hbt_id);


--
-- Name: filling_sessions filling_sessions_line_clean_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_line_clean_checked_by_fkey FOREIGN KEY (line_clean_checked_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id);


--
-- Name: filling_sessions filling_sessions_reported_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_reported_by_fkey FOREIGN KEY (reported_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: filling_sessions filling_sessions_rinser_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_rinser_checked_by_fkey FOREIGN KEY (rinser_checked_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_sampled_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_sampled_by_fkey FOREIGN KEY (sampled_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_seamer_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_seamer_checked_by_fkey FOREIGN KEY (seamer_checked_by) REFERENCES public.users(id);


--
-- Name: filling_sessions filling_sessions_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.filling_sessions
    ADD CONSTRAINT filling_sessions_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: hbt_readings hbt_readings_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hbt_readings
    ADD CONSTRAINT hbt_readings_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: hbt_readings hbt_readings_hbt_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hbt_readings
    ADD CONSTRAINT hbt_readings_hbt_fkey FOREIGN KEY (batch_hbt_id, batch_id) REFERENCES public.batch_hbts(id, batch_id) ON DELETE CASCADE;


--
-- Name: hbt_readings hbt_readings_session_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hbt_readings
    ADD CONSTRAINT hbt_readings_session_fkey FOREIGN KEY (processing_session_id, batch_id) REFERENCES public.processing_sessions(id, batch_id) ON DELETE SET NULL (processing_session_id);


--
-- Name: hbt_readings hbt_readings_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hbt_readings
    ADD CONSTRAINT hbt_readings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: ingredient_documents ingredient_documents_document_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_documents
    ADD CONSTRAINT ingredient_documents_document_type_id_fkey FOREIGN KEY (document_type_id) REFERENCES public.document_types(id);


--
-- Name: ingredient_documents ingredient_documents_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_documents
    ADD CONSTRAINT ingredient_documents_ingredient_id_fkey FOREIGN KEY (ingredient_id) REFERENCES public.ingredients(id) ON DELETE CASCADE;


--
-- Name: ingredient_documents ingredient_documents_lot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_documents
    ADD CONSTRAINT ingredient_documents_lot_id_fkey FOREIGN KEY (lot_id) REFERENCES public.lots(id) ON DELETE SET NULL;


--
-- Name: ingredient_documents ingredient_documents_uploaded_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_documents
    ADD CONSTRAINT ingredient_documents_uploaded_by_fkey FOREIGN KEY (uploaded_by) REFERENCES public.users(id);


--
-- Name: ingredient_revisions ingredient_revisions_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_revisions
    ADD CONSTRAINT ingredient_revisions_ingredient_id_fkey FOREIGN KEY (ingredient_id) REFERENCES public.ingredients(id) ON DELETE CASCADE;


--
-- Name: ingredient_revisions ingredient_revisions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredient_revisions
    ADD CONSTRAINT ingredient_revisions_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: ingredients ingredients_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredients
    ADD CONSTRAINT ingredients_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.ingredient_categories(id);


--
-- Name: ingredients ingredients_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredients
    ADD CONSTRAINT ingredients_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: ingredients ingredients_supplier_2_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredients
    ADD CONSTRAINT ingredients_supplier_2_fkey FOREIGN KEY (supplier_2) REFERENCES public.suppliers(name) ON UPDATE CASCADE;


--
-- Name: ingredients ingredients_supplier_3_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredients
    ADD CONSTRAINT ingredients_supplier_3_fkey FOREIGN KEY (supplier_3) REFERENCES public.suppliers(name) ON UPDATE CASCADE;


--
-- Name: ingredients ingredients_supplier_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredients
    ADD CONSTRAINT ingredients_supplier_fkey FOREIGN KEY (supplier) REFERENCES public.suppliers(name) ON UPDATE CASCADE;


--
-- Name: ingredients ingredients_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ingredients
    ADD CONSTRAINT ingredients_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: lab_hbt_decisions lab_hbt_decisions_batch_hbt_id_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_hbt_decisions
    ADD CONSTRAINT lab_hbt_decisions_batch_hbt_id_batch_id_fkey FOREIGN KEY (batch_hbt_id, batch_id) REFERENCES public.batch_hbts(id, batch_id) ON DELETE CASCADE;


--
-- Name: lab_hbt_decisions lab_hbt_decisions_decided_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_hbt_decisions
    ADD CONSTRAINT lab_hbt_decisions_decided_by_fkey FOREIGN KEY (decided_by) REFERENCES public.users(id);


--
-- Name: lab_micro_plates lab_micro_plates_round_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_plates
    ADD CONSTRAINT lab_micro_plates_round_id_fkey FOREIGN KEY (round_id) REFERENCES public.lab_micro_rounds(id) ON DELETE CASCADE;


--
-- Name: lab_micro_plates lab_micro_plates_sample_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_plates
    ADD CONSTRAINT lab_micro_plates_sample_id_fkey FOREIGN KEY (sample_id) REFERENCES public.lab_samples(id) ON DELETE CASCADE;


--
-- Name: lab_micro_rounds lab_micro_rounds_counts_entered_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_rounds
    ADD CONSTRAINT lab_micro_rounds_counts_entered_by_fkey FOREIGN KEY (counts_entered_by) REFERENCES public.users(id);


--
-- Name: lab_micro_rounds lab_micro_rounds_plated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_rounds
    ADD CONSTRAINT lab_micro_rounds_plated_by_fkey FOREIGN KEY (plated_by) REFERENCES public.users(id);


--
-- Name: lab_micro_rounds lab_micro_rounds_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_micro_rounds
    ADD CONSTRAINT lab_micro_rounds_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: lab_parameters lab_parameters_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_parameters
    ADD CONSTRAINT lab_parameters_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: lab_request_parameters lab_request_parameters_parameter_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_request_parameters
    ADD CONSTRAINT lab_request_parameters_parameter_id_fkey FOREIGN KEY (parameter_id) REFERENCES public.lab_parameters(id);


--
-- Name: lab_request_parameters lab_request_parameters_request_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_request_parameters
    ADD CONSTRAINT lab_request_parameters_request_id_fkey FOREIGN KEY (request_id) REFERENCES public.lab_requests(id) ON DELETE CASCADE;


--
-- Name: lab_requests lab_requests_batch_hbt_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_requests
    ADD CONSTRAINT lab_requests_batch_hbt_id_fkey FOREIGN KEY (batch_hbt_id) REFERENCES public.batch_hbts(id);


--
-- Name: lab_requests lab_requests_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_requests
    ADD CONSTRAINT lab_requests_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id);


--
-- Name: lab_requests lab_requests_cancelled_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_requests
    ADD CONSTRAINT lab_requests_cancelled_by_fkey FOREIGN KEY (cancelled_by) REFERENCES public.users(id);


--
-- Name: lab_requests lab_requests_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_requests
    ADD CONSTRAINT lab_requests_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: lab_requests lab_requests_taken_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_requests
    ADD CONSTRAINT lab_requests_taken_by_fkey FOREIGN KEY (taken_by) REFERENCES public.users(id);


--
-- Name: lab_requests lab_requests_tank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_requests
    ADD CONSTRAINT lab_requests_tank_id_fkey FOREIGN KEY (tank_id) REFERENCES public.tanks(id);


--
-- Name: lab_requests lab_requests_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_requests
    ADD CONSTRAINT lab_requests_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: lab_results lab_results_measured_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_results
    ADD CONSTRAINT lab_results_measured_by_fkey FOREIGN KEY (measured_by) REFERENCES public.users(id);


--
-- Name: lab_results lab_results_parameter_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_results
    ADD CONSTRAINT lab_results_parameter_id_fkey FOREIGN KEY (parameter_id) REFERENCES public.lab_parameters(id);


--
-- Name: lab_results lab_results_sample_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_results
    ADD CONSTRAINT lab_results_sample_id_fkey FOREIGN KEY (sample_id) REFERENCES public.lab_samples(id) ON DELETE CASCADE;


--
-- Name: lab_results lab_results_spec_rule_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_results
    ADD CONSTRAINT lab_results_spec_rule_id_fkey FOREIGN KEY (spec_rule_id) REFERENCES public.lab_spec_rules(id) ON DELETE SET NULL;


--
-- Name: lab_results lab_results_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_results
    ADD CONSTRAINT lab_results_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: lab_sample_type_parameters lab_sample_type_parameters_parameter_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_sample_type_parameters
    ADD CONSTRAINT lab_sample_type_parameters_parameter_id_fkey FOREIGN KEY (parameter_id) REFERENCES public.lab_parameters(id);


--
-- Name: lab_sample_type_parameters lab_sample_type_parameters_sample_type_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_sample_type_parameters
    ADD CONSTRAINT lab_sample_type_parameters_sample_type_fkey FOREIGN KEY (sample_type) REFERENCES public.lab_sample_types(code) ON UPDATE CASCADE;


--
-- Name: lab_samples lab_samples_batch_hbt_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_batch_hbt_id_fkey FOREIGN KEY (batch_hbt_id) REFERENCES public.batch_hbts(id);


--
-- Name: lab_samples lab_samples_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id);


--
-- Name: lab_samples lab_samples_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: lab_samples lab_samples_filling_session_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_filling_session_id_fkey FOREIGN KEY (filling_session_id) REFERENCES public.filling_sessions(id);


--
-- Name: lab_samples lab_samples_lab_request_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_lab_request_id_fkey FOREIGN KEY (lab_request_id) REFERENCES public.lab_requests(id);


--
-- Name: lab_samples lab_samples_sample_type_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_sample_type_fkey FOREIGN KEY (sample_type) REFERENCES public.lab_sample_types(code) ON UPDATE CASCADE;


--
-- Name: lab_samples lab_samples_tank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_tank_id_fkey FOREIGN KEY (tank_id) REFERENCES public.tanks(id);


--
-- Name: lab_samples lab_samples_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_samples
    ADD CONSTRAINT lab_samples_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: lab_spec_rules lab_spec_rules_band_parameter_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_spec_rules
    ADD CONSTRAINT lab_spec_rules_band_parameter_id_fkey FOREIGN KEY (band_parameter_id) REFERENCES public.lab_parameters(id);


--
-- Name: lab_spec_rules_history lab_spec_rules_history_changed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_spec_rules_history
    ADD CONSTRAINT lab_spec_rules_history_changed_by_fkey FOREIGN KEY (changed_by) REFERENCES public.users(id);


--
-- Name: lab_spec_rules lab_spec_rules_parameter_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_spec_rules
    ADD CONSTRAINT lab_spec_rules_parameter_id_fkey FOREIGN KEY (parameter_id) REFERENCES public.lab_parameters(id);


--
-- Name: lab_spec_rules lab_spec_rules_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_spec_rules
    ADD CONSTRAINT lab_spec_rules_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: lab_spec_versions lab_spec_versions_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lab_spec_versions
    ADD CONSTRAINT lab_spec_versions_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: lots lots_contract_line_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lots
    ADD CONSTRAINT lots_contract_line_id_fkey FOREIGN KEY (contract_line_id) REFERENCES public.contract_lines(id);


--
-- Name: lots lots_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lots
    ADD CONSTRAINT lots_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: lots lots_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lots
    ADD CONSTRAINT lots_ingredient_id_fkey FOREIGN KEY (ingredient_id) REFERENCES public.ingredients(id);


--
-- Name: lots lots_purchase_order_line_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lots
    ADD CONSTRAINT lots_purchase_order_line_id_fkey FOREIGN KEY (purchase_order_line_id) REFERENCES public.purchase_order_lines(id);


--
-- Name: lots lots_qa_reviewed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lots
    ADD CONSTRAINT lots_qa_reviewed_by_fkey FOREIGN KEY (qa_reviewed_by) REFERENCES public.users(id);


--
-- Name: lots lots_received_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lots
    ADD CONSTRAINT lots_received_by_fkey FOREIGN KEY (received_by) REFERENCES public.users(id);


--
-- Name: lots lots_supplier_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lots
    ADD CONSTRAINT lots_supplier_fkey FOREIGN KEY (supplier) REFERENCES public.suppliers(name) ON UPDATE CASCADE;


--
-- Name: order_email_templates order_email_templates_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.order_email_templates
    ADD CONSTRAINT order_email_templates_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: packaging_article_materials packaging_article_materials_article_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_article_materials
    ADD CONSTRAINT packaging_article_materials_article_id_fkey FOREIGN KEY (article_id) REFERENCES public.packaging_articles(id) ON DELETE CASCADE;


--
-- Name: packaging_article_materials packaging_article_materials_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_article_materials
    ADD CONSTRAINT packaging_article_materials_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: packaging_article_materials packaging_article_materials_material_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_article_materials
    ADD CONSTRAINT packaging_article_materials_material_id_fkey FOREIGN KEY (material_id) REFERENCES public.packaging_materials(id);


--
-- Name: packaging_article_materials packaging_article_materials_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_article_materials
    ADD CONSTRAINT packaging_article_materials_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: packaging_articles packaging_articles_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_articles
    ADD CONSTRAINT packaging_articles_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: packaging_articles packaging_articles_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_articles
    ADD CONSTRAINT packaging_articles_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: packaging_materials packaging_materials_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_materials
    ADD CONSTRAINT packaging_materials_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: packaging_materials packaging_materials_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.packaging_materials
    ADD CONSTRAINT packaging_materials_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: processing_comments processing_comments_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_comments
    ADD CONSTRAINT processing_comments_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: processing_comments processing_comments_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_comments
    ADD CONSTRAINT processing_comments_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: processing_comments processing_comments_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_comments
    ADD CONSTRAINT processing_comments_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: processing_sessions processing_sessions_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_sessions
    ADD CONSTRAINT processing_sessions_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id) ON DELETE CASCADE;


--
-- Name: processing_sessions processing_sessions_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_sessions
    ADD CONSTRAINT processing_sessions_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: processing_sessions processing_sessions_ended_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_sessions
    ADD CONSTRAINT processing_sessions_ended_by_fkey FOREIGN KEY (ended_by) REFERENCES public.users(id);


--
-- Name: processing_sessions processing_sessions_started_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_sessions
    ADD CONSTRAINT processing_sessions_started_by_fkey FOREIGN KEY (started_by) REFERENCES public.users(id);


--
-- Name: processing_sessions processing_sessions_tank_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_sessions
    ADD CONSTRAINT processing_sessions_tank_id_fkey FOREIGN KEY (tank_id) REFERENCES public.tanks(id);


--
-- Name: processing_sessions processing_sessions_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.processing_sessions
    ADD CONSTRAINT processing_sessions_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: product_articles product_articles_article_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_articles
    ADD CONSTRAINT product_articles_article_id_fkey FOREIGN KEY (article_id) REFERENCES public.packaging_articles(id);


--
-- Name: product_articles product_articles_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_articles
    ADD CONSTRAINT product_articles_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: product_articles product_articles_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_articles
    ADD CONSTRAINT product_articles_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: product_articles product_articles_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_articles
    ADD CONSTRAINT product_articles_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: product_sheet_revisions product_sheet_revisions_product_sheet_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_sheet_revisions
    ADD CONSTRAINT product_sheet_revisions_product_sheet_id_fkey FOREIGN KEY (product_sheet_id) REFERENCES public.product_sheets(id) ON DELETE CASCADE;


--
-- Name: product_sheets product_sheets_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_sheets
    ADD CONSTRAINT product_sheets_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: product_sheets product_sheets_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_sheets
    ADD CONSTRAINT product_sheets_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: products products_brewery_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_brewery_id_fkey FOREIGN KEY (brewery_id) REFERENCES public.breweries(id);


--
-- Name: products products_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: products products_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: purchase_order_lines purchase_order_lines_closed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_closed_by_fkey FOREIGN KEY (closed_by) REFERENCES public.users(id);


--
-- Name: purchase_order_lines purchase_order_lines_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_ingredient_id_fkey FOREIGN KEY (ingredient_id) REFERENCES public.ingredients(id);


--
-- Name: purchase_order_lines purchase_order_lines_purchase_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_purchase_order_id_fkey FOREIGN KEY (purchase_order_id) REFERENCES public.purchase_orders(id);


--
-- Name: purchase_orders purchase_orders_cancelled_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_cancelled_by_fkey FOREIGN KEY (cancelled_by) REFERENCES public.users(id);


--
-- Name: purchase_orders purchase_orders_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: purchase_orders purchase_orders_supplier_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_supplier_fkey FOREIGN KEY (supplier) REFERENCES public.suppliers(name) ON UPDATE CASCADE;


--
-- Name: recipe_brewing_specs recipe_brewing_specs_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_brewing_specs
    ADD CONSTRAINT recipe_brewing_specs_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_cellar_steps recipe_cellar_steps_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_cellar_steps
    ADD CONSTRAINT recipe_cellar_steps_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: recipe_cellar_steps recipe_cellar_steps_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_cellar_steps
    ADD CONSTRAINT recipe_cellar_steps_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_cellar_steps recipe_cellar_steps_tag_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_cellar_steps
    ADD CONSTRAINT recipe_cellar_steps_tag_id_fkey FOREIGN KEY (tag_id) REFERENCES public.cellar_action_tags(id);


--
-- Name: recipe_cellar_steps recipe_cellar_steps_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_cellar_steps
    ADD CONSTRAINT recipe_cellar_steps_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: recipe_comments recipe_comments_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_comments
    ADD CONSTRAINT recipe_comments_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_costs recipe_costs_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_costs
    ADD CONSTRAINT recipe_costs_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_default_products recipe_default_products_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_default_products
    ADD CONSTRAINT recipe_default_products_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: recipe_default_products recipe_default_products_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_default_products
    ADD CONSTRAINT recipe_default_products_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: recipe_default_products recipe_default_products_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_default_products
    ADD CONSTRAINT recipe_default_products_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: recipe_fermentation recipe_fermentation_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_fermentation
    ADD CONSTRAINT recipe_fermentation_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_ingredients recipe_ingredients_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_ingredients
    ADD CONSTRAINT recipe_ingredients_ingredient_id_fkey FOREIGN KEY (ingredient_id) REFERENCES public.ingredients(id);


--
-- Name: recipe_ingredients recipe_ingredients_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_ingredients
    ADD CONSTRAINT recipe_ingredients_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_packaging recipe_packaging_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_packaging
    ADD CONSTRAINT recipe_packaging_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_process_steps recipe_process_steps_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_process_steps
    ADD CONSTRAINT recipe_process_steps_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_revisions recipe_revisions_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_revisions
    ADD CONSTRAINT recipe_revisions_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_revisions recipe_revisions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_revisions
    ADD CONSTRAINT recipe_revisions_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: recipe_specs recipe_specs_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_specs
    ADD CONSTRAINT recipe_specs_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_vital_checks recipe_vital_checks_checked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_vital_checks
    ADD CONSTRAINT recipe_vital_checks_checked_by_fkey FOREIGN KEY (checked_by) REFERENCES public.users(id);


--
-- Name: recipe_vital_checks recipe_vital_checks_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_vital_checks
    ADD CONSTRAINT recipe_vital_checks_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipe_water recipe_water_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_water
    ADD CONSTRAINT recipe_water_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id) ON DELETE CASCADE;


--
-- Name: recipes recipes_brewery_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_brewery_id_fkey FOREIGN KEY (brewery_id) REFERENCES public.breweries(id);


--
-- Name: recipes recipes_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: recipes recipes_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: role_permissions role_permissions_module_key_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_permissions
    ADD CONSTRAINT role_permissions_module_key_fkey FOREIGN KEY (module_key) REFERENCES public.permission_modules(module_key) ON DELETE CASCADE;


--
-- Name: role_permissions role_permissions_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.role_permissions
    ADD CONSTRAINT role_permissions_role_id_fkey FOREIGN KEY (role_id) REFERENCES public.roles(id) ON DELETE CASCADE;


--
-- Name: stock_movements stock_movements_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id);


--
-- Name: stock_movements stock_movements_batch_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_batch_ingredient_id_fkey FOREIGN KEY (batch_ingredient_id) REFERENCES public.batch_ingredients(id);


--
-- Name: stock_movements stock_movements_booked_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_booked_by_fkey FOREIGN KEY (booked_by) REFERENCES public.users(id);


--
-- Name: stock_movements stock_movements_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: stock_movements stock_movements_dosing_check_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_dosing_check_id_fkey FOREIGN KEY (dosing_check_id) REFERENCES public.batch_dosing_checks(id) ON DELETE SET NULL;


--
-- Name: stock_movements stock_movements_log_entry_tag_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_log_entry_tag_id_fkey FOREIGN KEY (log_entry_tag_id) REFERENCES public.fermentation_log_entry_tags(id) ON DELETE SET NULL;


--
-- Name: stock_movements stock_movements_lot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_lot_id_fkey FOREIGN KEY (lot_id) REFERENCES public.lots(id);


--
-- Name: stock_movements stock_movements_recipe_ingredient_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_recipe_ingredient_id_fkey FOREIGN KEY (recipe_ingredient_id) REFERENCES public.recipe_ingredients(id);


--
-- Name: tanks tanks_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tanks
    ADD CONSTRAINT tanks_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id);


--
-- Name: tanks tanks_transport_article_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tanks
    ADD CONSTRAINT tanks_transport_article_id_fkey FOREIGN KEY (transport_article_id) REFERENCES public.packaging_articles(id);


--
-- Name: tanks tanks_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tanks
    ADD CONSTRAINT tanks_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: users users_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: users users_role_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_role_id_fkey FOREIGN KEY (role_id) REFERENCES public.roles(id);


--
-- Name: vital_reference_doses vital_reference_doses_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vital_reference_doses
    ADD CONSTRAINT vital_reference_doses_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: vital_settings_history vital_settings_history_changed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vital_settings_history
    ADD CONSTRAINT vital_settings_history_changed_by_fkey FOREIGN KEY (changed_by) REFERENCES public.users(id);


--
-- Name: vital_settings vital_settings_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vital_settings
    ADD CONSTRAINT vital_settings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: water_settings_history water_settings_history_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.water_settings_history
    ADD CONSTRAINT water_settings_history_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: water_settings water_settings_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.water_settings
    ADD CONSTRAINT water_settings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id);


--
-- Name: aroma_links aroma_links_aroma_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.aroma_links
    ADD CONSTRAINT aroma_links_aroma_id_fkey FOREIGN KEY (aroma_id) REFERENCES sensory.aromas(id) ON DELETE CASCADE;


--
-- Name: aroma_links aroma_links_compound_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.aroma_links
    ADD CONSTRAINT aroma_links_compound_id_fkey FOREIGN KEY (compound_id) REFERENCES sensory.aromas(id) ON DELETE CASCADE;


--
-- Name: aromas aromas_parent_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.aromas
    ADD CONSTRAINT aromas_parent_id_fkey FOREIGN KEY (parent_id) REFERENCES sensory.aromas(id);


--
-- Name: programs programs_created_by_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.programs
    ADD CONSTRAINT programs_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: rating_aromas rating_aromas_aroma_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.rating_aromas
    ADD CONSTRAINT rating_aromas_aroma_id_fkey FOREIGN KEY (aroma_id) REFERENCES sensory.aromas(id);


--
-- Name: rating_aromas rating_aromas_rating_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.rating_aromas
    ADD CONSTRAINT rating_aromas_rating_id_fkey FOREIGN KEY (rating_id) REFERENCES sensory.ratings(id) ON DELETE CASCADE;


--
-- Name: rating_aspects rating_aspects_rating_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.rating_aspects
    ADD CONSTRAINT rating_aspects_rating_id_fkey FOREIGN KEY (rating_id) REFERENCES sensory.ratings(id) ON DELETE CASCADE;


--
-- Name: rating_attributes rating_attributes_attribute_code_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.rating_attributes
    ADD CONSTRAINT rating_attributes_attribute_code_fkey FOREIGN KEY (attribute_code) REFERENCES sensory.attributes(code);


--
-- Name: rating_attributes rating_attributes_rating_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.rating_attributes
    ADD CONSTRAINT rating_attributes_rating_id_fkey FOREIGN KEY (rating_id) REFERENCES sensory.ratings(id) ON DELETE CASCADE;


--
-- Name: ratings ratings_sample_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.ratings
    ADD CONSTRAINT ratings_sample_id_fkey FOREIGN KEY (sample_id) REFERENCES sensory.samples(id);


--
-- Name: ratings ratings_user_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.ratings
    ADD CONSTRAINT ratings_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id);


--
-- Name: samples samples_batch_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.samples
    ADD CONSTRAINT samples_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.batches(id);


--
-- Name: samples samples_recipe_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.samples
    ADD CONSTRAINT samples_recipe_id_fkey FOREIGN KEY (recipe_id) REFERENCES public.recipes(id);


--
-- Name: samples samples_tank_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.samples
    ADD CONSTRAINT samples_tank_id_fkey FOREIGN KEY (tank_id) REFERENCES public.tanks(id);


--
-- Name: samples samples_test_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.samples
    ADD CONSTRAINT samples_test_id_fkey FOREIGN KEY (test_id) REFERENCES sensory.tests(id) ON DELETE CASCADE;


--
-- Name: taste_profiles taste_profiles_updated_by_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.taste_profiles
    ADD CONSTRAINT taste_profiles_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: tests tests_created_by_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.tests
    ADD CONSTRAINT tests_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: tests tests_program_id_fkey; Type: FK CONSTRAINT; Schema: sensory; Owner: -
--

ALTER TABLE ONLY sensory.tests
    ADD CONSTRAINT tests_program_id_fkey FOREIGN KEY (program_id) REFERENCES sensory.programs(id);


--
-- Name: access_tokens; Type: ROW SECURITY; Schema: claude_connector; Owner: -
--

ALTER TABLE claude_connector.access_tokens ENABLE ROW LEVEL SECURITY;

--
-- Name: access_tokens access_tokens_reader_login_select; Type: POLICY; Schema: claude_connector; Owner: -
--

CREATE POLICY access_tokens_reader_login_select ON claude_connector.access_tokens FOR SELECT TO claude_reader_login USING (true);


--
-- Name: query_log; Type: ROW SECURITY; Schema: claude_connector; Owner: -
--

ALTER TABLE claude_connector.query_log ENABLE ROW LEVEL SECURITY;

--
-- Name: query_log query_log_reader_login_insert; Type: POLICY; Schema: claude_connector; Owner: -
--

CREATE POLICY query_log_reader_login_insert ON claude_connector.query_log FOR INSERT TO claude_reader_login WITH CHECK (true);


--
-- Name: batch_audit_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_audit_log ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_audit_log batch_audit_log_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_audit_log_select ON public.batch_audit_log FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_brew_comments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_brew_comments ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_brew_comments batch_brew_comments_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_brew_comments_delete ON public.batch_brew_comments FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: batch_brew_comments batch_brew_comments_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_brew_comments_insert ON public.batch_brew_comments FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_brew_comments batch_brew_comments_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_brew_comments_select ON public.batch_brew_comments FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_brew_comments batch_brew_comments_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_brew_comments_update ON public.batch_brew_comments FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_brews; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_brews ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_brews batch_brews_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_brews_delete ON public.batch_brews FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: batch_brews batch_brews_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_brews_insert ON public.batch_brews FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_brews batch_brews_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_brews_select ON public.batch_brews FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_brews batch_brews_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_brews_update ON public.batch_brews FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_cellar_steps; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_cellar_steps ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_cellar_steps batch_cellar_steps_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_cellar_steps_delete ON public.batch_cellar_steps FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: batch_cellar_steps batch_cellar_steps_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_cellar_steps_insert ON public.batch_cellar_steps FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_cellar_steps batch_cellar_steps_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_cellar_steps_select ON public.batch_cellar_steps FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_cellar_steps batch_cellar_steps_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_cellar_steps_update ON public.batch_cellar_steps FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_documents; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_documents ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_documents batch_documents_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_documents_delete ON public.batch_documents FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: batch_documents batch_documents_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_documents_insert ON public.batch_documents FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_documents batch_documents_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_documents_select ON public.batch_documents FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_documents batch_documents_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_documents_update ON public.batch_documents FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_dosing_checks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_dosing_checks ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_dosing_checks batch_dosing_checks_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_dosing_checks_delete ON public.batch_dosing_checks FOR DELETE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_dosing_checks batch_dosing_checks_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_dosing_checks_insert ON public.batch_dosing_checks FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_dosing_checks batch_dosing_checks_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_dosing_checks_select ON public.batch_dosing_checks FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_hbts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_hbts ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_hbts batch_hbts_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_hbts_delete ON public.batch_hbts FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: batch_hbts batch_hbts_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_hbts_insert ON public.batch_hbts FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_hbts batch_hbts_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_hbts_select ON public.batch_hbts FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_hbts batch_hbts_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_hbts_update ON public.batch_hbts FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_ingredient_dosings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_ingredient_dosings ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_ingredient_dosings_delete ON public.batch_ingredient_dosings FOR DELETE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_ingredient_dosings_insert ON public.batch_ingredient_dosings FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_ingredient_dosings_select ON public.batch_ingredient_dosings FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_ingredient_dosings batch_ingredient_dosings_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_ingredient_dosings_update ON public.batch_ingredient_dosings FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_ingredients; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_ingredients ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_ingredients batch_ingredients_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_ingredients_delete ON public.batch_ingredients FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: batch_ingredients batch_ingredients_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_ingredients_insert ON public.batch_ingredients FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_ingredients batch_ingredients_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_ingredients_select ON public.batch_ingredients FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_ingredients batch_ingredients_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_ingredients_update ON public.batch_ingredients FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_nano_readings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_nano_readings ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_nano_readings batch_nano_readings_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_nano_readings_delete ON public.batch_nano_readings FOR DELETE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_nano_readings batch_nano_readings_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_nano_readings_insert ON public.batch_nano_readings FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_nano_readings batch_nano_readings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_nano_readings_select ON public.batch_nano_readings FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_nano_readings batch_nano_readings_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_nano_readings_update ON public.batch_nano_readings FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_nano_runs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_nano_runs ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_nano_runs batch_nano_runs_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_nano_runs_delete ON public.batch_nano_runs FOR DELETE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_nano_runs batch_nano_runs_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_nano_runs_insert ON public.batch_nano_runs FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_nano_runs batch_nano_runs_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_nano_runs_select ON public.batch_nano_runs FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_nano_runs batch_nano_runs_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_nano_runs_update ON public.batch_nano_runs FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_tank_moves; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_tank_moves ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_tank_moves batch_tank_moves_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_tank_moves_delete ON public.batch_tank_moves FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: batch_tank_moves batch_tank_moves_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_tank_moves_insert ON public.batch_tank_moves FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_tank_moves batch_tank_moves_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_tank_moves_select ON public.batch_tank_moves FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_tank_moves batch_tank_moves_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_tank_moves_update ON public.batch_tank_moves FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_transfers; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batch_transfers ENABLE ROW LEVEL SECURITY;

--
-- Name: batch_transfers batch_transfers_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_transfers_delete ON public.batch_transfers FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: batch_transfers batch_transfers_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_transfers_insert ON public.batch_transfers FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batch_transfers batch_transfers_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_transfers_select ON public.batch_transfers FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batch_transfers batch_transfers_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batch_transfers_update ON public.batch_transfers FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batches; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.batches ENABLE ROW LEVEL SECURITY;

--
-- Name: batches batches_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batches_delete ON public.batches FOR DELETE TO authenticated USING (( SELECT public.can_delete('batch_deletion'::text) AS can_delete));


--
-- Name: batches batches_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batches_insert ON public.batches FOR INSERT WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: batches batches_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batches_select ON public.batches FOR SELECT USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: batches batches_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY batches_update ON public.batches FOR UPDATE USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: brew_capacity; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.brew_capacity ENABLE ROW LEVEL SECURITY;

--
-- Name: brew_capacity brew_capacity_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_capacity_delete ON public.brew_capacity FOR DELETE USING (( SELECT public.can_delete('brewing_planning'::text) AS can_delete));


--
-- Name: brew_capacity brew_capacity_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_capacity_insert ON public.brew_capacity FOR INSERT WITH CHECK (( SELECT public.can_edit('brewing_planning'::text) AS can_edit));


--
-- Name: brew_capacity brew_capacity_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_capacity_select ON public.brew_capacity FOR SELECT USING (( SELECT public.can_view('brewing_planning'::text) AS can_view));


--
-- Name: brew_capacity brew_capacity_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_capacity_update ON public.brew_capacity FOR UPDATE USING (( SELECT public.can_edit('brewing_planning'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('brewing_planning'::text) AS can_edit));


--
-- Name: brew_planning; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.brew_planning ENABLE ROW LEVEL SECURITY;

--
-- Name: brew_planning brew_planning_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_planning_delete ON public.brew_planning FOR DELETE USING (( SELECT public.can_delete('brewing_planning'::text) AS can_delete));


--
-- Name: brew_planning_history; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.brew_planning_history ENABLE ROW LEVEL SECURITY;

--
-- Name: brew_planning_history brew_planning_history_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_planning_history_select ON public.brew_planning_history FOR SELECT USING (( SELECT public.can_view('brewing_planning'::text) AS can_view));


--
-- Name: brew_planning brew_planning_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_planning_insert ON public.brew_planning FOR INSERT WITH CHECK (( SELECT public.can_edit('brewing_planning'::text) AS can_edit));


--
-- Name: brew_planning brew_planning_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_planning_select ON public.brew_planning FOR SELECT USING (( SELECT public.can_view('brewing_planning'::text) AS can_view));


--
-- Name: brew_planning_splits; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.brew_planning_splits ENABLE ROW LEVEL SECURITY;

--
-- Name: brew_planning_splits brew_planning_splits_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_planning_splits_delete ON public.brew_planning_splits FOR DELETE USING (( SELECT public.can_edit('brewing_planning'::text) AS can_edit));


--
-- Name: brew_planning_splits brew_planning_splits_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_planning_splits_insert ON public.brew_planning_splits FOR INSERT WITH CHECK (( SELECT public.can_edit('brewing_planning'::text) AS can_edit));


--
-- Name: brew_planning_splits brew_planning_splits_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_planning_splits_select ON public.brew_planning_splits FOR SELECT USING (( SELECT public.can_view('brewing_planning'::text) AS can_view));


--
-- Name: brew_planning_splits brew_planning_splits_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_planning_splits_update ON public.brew_planning_splits FOR UPDATE USING (( SELECT public.can_edit('brewing_planning'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('brewing_planning'::text) AS can_edit));


--
-- Name: brew_planning brew_planning_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY brew_planning_update ON public.brew_planning FOR UPDATE USING (( SELECT public.can_edit('brewing_planning'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('brewing_planning'::text) AS can_edit));


--
-- Name: breweries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.breweries ENABLE ROW LEVEL SECURITY;

--
-- Name: breweries breweries_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY breweries_delete ON public.breweries FOR DELETE TO authenticated USING ((( SELECT public.can_delete('settings'::text) AS can_delete) OR ( SELECT public.can_delete('suppliers'::text) AS can_delete)));


--
-- Name: breweries breweries_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY breweries_insert ON public.breweries FOR INSERT TO authenticated WITH CHECK ((( SELECT public.can_edit('settings'::text) AS can_edit) OR ( SELECT public.can_edit('suppliers'::text) AS can_edit)));


--
-- Name: breweries breweries_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY breweries_select ON public.breweries FOR SELECT TO authenticated USING (true);


--
-- Name: breweries breweries_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY breweries_update ON public.breweries FOR UPDATE TO authenticated USING ((( SELECT public.can_edit('settings'::text) AS can_edit) OR ( SELECT public.can_edit('suppliers'::text) AS can_edit))) WITH CHECK ((( SELECT public.can_edit('settings'::text) AS can_edit) OR ( SELECT public.can_edit('suppliers'::text) AS can_edit)));


--
-- Name: cellar_action_tags; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.cellar_action_tags ENABLE ROW LEVEL SECURITY;

--
-- Name: cellar_action_tags cellar_action_tags_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY cellar_action_tags_delete ON public.cellar_action_tags FOR DELETE TO authenticated USING (( SELECT public.can_delete('settings'::text) AS can_delete));


--
-- Name: cellar_action_tags cellar_action_tags_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY cellar_action_tags_insert ON public.cellar_action_tags FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: cellar_action_tags cellar_action_tags_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY cellar_action_tags_select ON public.cellar_action_tags FOR SELECT TO authenticated USING (true);


--
-- Name: cellar_action_tags cellar_action_tags_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY cellar_action_tags_update ON public.cellar_action_tags FOR UPDATE TO authenticated USING (( SELECT public.can_edit('settings'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: cellar_plan_parts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.cellar_plan_parts ENABLE ROW LEVEL SECURITY;

--
-- Name: cellar_plan_parts cellar_plan_parts_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY cellar_plan_parts_delete ON public.cellar_plan_parts FOR DELETE TO authenticated USING ((( SELECT public.can_delete('settings'::text) AS can_delete) AND (kind = 'addition_timing'::text)));


--
-- Name: cellar_plan_parts cellar_plan_parts_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY cellar_plan_parts_insert ON public.cellar_plan_parts FOR INSERT TO authenticated WITH CHECK ((( SELECT public.can_edit('settings'::text) AS can_edit) AND (kind = 'addition_timing'::text)));


--
-- Name: cellar_plan_parts cellar_plan_parts_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY cellar_plan_parts_select ON public.cellar_plan_parts FOR SELECT TO authenticated USING (true);


--
-- Name: cellar_plan_parts cellar_plan_parts_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY cellar_plan_parts_update ON public.cellar_plan_parts FOR UPDATE TO authenticated USING (( SELECT public.can_edit('settings'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: contacts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.contacts ENABLE ROW LEVEL SECURITY;

--
-- Name: contacts contacts_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contacts_delete ON public.contacts FOR DELETE TO authenticated USING (( SELECT public.can_delete('suppliers'::text) AS can_delete));


--
-- Name: contacts contacts_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contacts_insert ON public.contacts FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('suppliers'::text) AS can_edit));


--
-- Name: contacts contacts_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contacts_select ON public.contacts FOR SELECT TO authenticated USING (( SELECT public.can_view('suppliers'::text) AS can_view));


--
-- Name: contacts contacts_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contacts_update ON public.contacts FOR UPDATE TO authenticated USING (( SELECT public.can_edit('suppliers'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('suppliers'::text) AS can_edit));


--
-- Name: contract_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.contract_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: contract_lines contract_lines_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contract_lines_delete ON public.contract_lines FOR DELETE TO authenticated USING (( SELECT public.can_delete('inventory'::text) AS can_delete));


--
-- Name: contract_lines contract_lines_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contract_lines_insert ON public.contract_lines FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: contract_lines contract_lines_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contract_lines_select ON public.contract_lines FOR SELECT TO authenticated USING (( SELECT public.can_view('inventory'::text) AS can_view));


--
-- Name: contract_lines contract_lines_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contract_lines_update ON public.contract_lines FOR UPDATE TO authenticated USING (( SELECT public.can_edit('inventory'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: contracts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.contracts ENABLE ROW LEVEL SECURITY;

--
-- Name: contracts contracts_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contracts_delete ON public.contracts FOR DELETE TO authenticated USING (( SELECT public.can_delete('inventory'::text) AS can_delete));


--
-- Name: contracts contracts_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contracts_insert ON public.contracts FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: contracts contracts_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contracts_select ON public.contracts FOR SELECT TO authenticated USING (( SELECT public.can_view('inventory'::text) AS can_view));


--
-- Name: contracts contracts_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY contracts_update ON public.contracts FOR UPDATE TO authenticated USING (( SELECT public.can_edit('inventory'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: document_types; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.document_types ENABLE ROW LEVEL SECURITY;

--
-- Name: document_types document_types_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY document_types_delete ON public.document_types FOR DELETE USING (( SELECT public.can_delete('settings'::text) AS can_delete));


--
-- Name: document_types document_types_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY document_types_insert ON public.document_types FOR INSERT WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: document_types document_types_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY document_types_select ON public.document_types FOR SELECT TO authenticated USING (true);


--
-- Name: document_types document_types_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY document_types_update ON public.document_types FOR UPDATE USING (( SELECT public.can_edit('settings'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: edit_locks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.edit_locks ENABLE ROW LEVEL SECURITY;

--
-- Name: edit_locks edit_locks_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY edit_locks_select ON public.edit_locks FOR SELECT TO authenticated USING (( SELECT public.can_view(
        CASE edit_locks.entity_type
            WHEN 'recipe'::text THEN 'recipes'::text
            ELSE 'ingredients'::text
        END) AS can_view));


--
-- Name: email_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.email_log ENABLE ROW LEVEL SECURITY;

--
-- Name: email_log email_log_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY email_log_select ON public.email_log FOR SELECT TO authenticated USING (( SELECT public.can_view('user_management'::text) AS can_view));


--
-- Name: fermentation_log_entries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.fermentation_log_entries ENABLE ROW LEVEL SECURITY;

--
-- Name: fermentation_log_entries fermentation_log_entries_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY fermentation_log_entries_delete ON public.fermentation_log_entries FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: fermentation_log_entries fermentation_log_entries_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY fermentation_log_entries_insert ON public.fermentation_log_entries FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: fermentation_log_entries fermentation_log_entries_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY fermentation_log_entries_select ON public.fermentation_log_entries FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: fermentation_log_entries fermentation_log_entries_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY fermentation_log_entries_update ON public.fermentation_log_entries FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: fermentation_log_entry_tags; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.fermentation_log_entry_tags ENABLE ROW LEVEL SECURITY;

--
-- Name: fermentation_log_entry_tags fermentation_log_entry_tags_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY fermentation_log_entry_tags_delete ON public.fermentation_log_entry_tags FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: fermentation_log_entry_tags fermentation_log_entry_tags_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY fermentation_log_entry_tags_insert ON public.fermentation_log_entry_tags FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: fermentation_log_entry_tags fermentation_log_entry_tags_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY fermentation_log_entry_tags_select ON public.fermentation_log_entry_tags FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: fermentation_log_entry_tags fermentation_log_entry_tags_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY fermentation_log_entry_tags_update ON public.fermentation_log_entry_tags FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: filling_measurements; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.filling_measurements ENABLE ROW LEVEL SECURITY;

--
-- Name: filling_measurements filling_measurements_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_measurements_delete ON public.filling_measurements FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: filling_measurements filling_measurements_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_measurements_insert ON public.filling_measurements FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: filling_measurements filling_measurements_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_measurements_select ON public.filling_measurements FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: filling_measurements filling_measurements_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_measurements_update ON public.filling_measurements FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: filling_session_articles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.filling_session_articles ENABLE ROW LEVEL SECURITY;

--
-- Name: filling_session_articles filling_session_articles_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_session_articles_delete ON public.filling_session_articles FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: filling_session_articles filling_session_articles_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_session_articles_insert ON public.filling_session_articles FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: filling_session_articles filling_session_articles_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_session_articles_select ON public.filling_session_articles FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: filling_session_articles filling_session_articles_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_session_articles_update ON public.filling_session_articles FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: filling_session_materials; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.filling_session_materials ENABLE ROW LEVEL SECURITY;

--
-- Name: filling_session_materials filling_session_materials_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_session_materials_delete ON public.filling_session_materials FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: filling_session_materials filling_session_materials_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_session_materials_insert ON public.filling_session_materials FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: filling_session_materials filling_session_materials_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_session_materials_select ON public.filling_session_materials FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: filling_session_materials filling_session_materials_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_session_materials_update ON public.filling_session_materials FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: filling_sessions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.filling_sessions ENABLE ROW LEVEL SECURITY;

--
-- Name: filling_sessions filling_sessions_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_sessions_delete ON public.filling_sessions FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: filling_sessions filling_sessions_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_sessions_insert ON public.filling_sessions FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: filling_sessions filling_sessions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_sessions_select ON public.filling_sessions FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: filling_sessions filling_sessions_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY filling_sessions_update ON public.filling_sessions FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: hbt_readings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hbt_readings ENABLE ROW LEVEL SECURITY;

--
-- Name: hbt_readings hbt_readings_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hbt_readings_delete ON public.hbt_readings FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: hbt_readings hbt_readings_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hbt_readings_insert ON public.hbt_readings FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: hbt_readings hbt_readings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hbt_readings_select ON public.hbt_readings FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: hbt_readings hbt_readings_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hbt_readings_update ON public.hbt_readings FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: ingredient_categories; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ingredient_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: ingredient_categories ingredient_categories_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_categories_delete ON public.ingredient_categories FOR DELETE USING (( SELECT public.can_delete('settings'::text) AS can_delete));


--
-- Name: ingredient_categories ingredient_categories_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_categories_insert ON public.ingredient_categories FOR INSERT WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: ingredient_categories ingredient_categories_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_categories_select ON public.ingredient_categories FOR SELECT TO authenticated USING (true);


--
-- Name: ingredient_categories ingredient_categories_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_categories_update ON public.ingredient_categories FOR UPDATE USING (( SELECT public.can_edit('settings'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: ingredient_declarations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ingredient_declarations ENABLE ROW LEVEL SECURITY;

--
-- Name: ingredient_declarations ingredient_declarations_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_declarations_delete ON public.ingredient_declarations FOR DELETE USING (( SELECT public.can_delete('settings'::text) AS can_delete));


--
-- Name: ingredient_declarations ingredient_declarations_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_declarations_insert ON public.ingredient_declarations FOR INSERT WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: ingredient_declarations ingredient_declarations_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_declarations_select ON public.ingredient_declarations FOR SELECT TO authenticated USING (true);


--
-- Name: ingredient_declarations ingredient_declarations_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_declarations_update ON public.ingredient_declarations FOR UPDATE USING (( SELECT public.can_edit('settings'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: ingredient_documents; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ingredient_documents ENABLE ROW LEVEL SECURITY;

--
-- Name: ingredient_documents ingredient_documents_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_documents_delete ON public.ingredient_documents FOR DELETE TO authenticated USING ((( SELECT public.can_delete('ingredients'::text) AS can_delete) OR ((lot_id IS NOT NULL) AND ( SELECT public.can_edit('inventory'::text) AS can_edit))));


--
-- Name: ingredient_documents ingredient_documents_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_documents_insert ON public.ingredient_documents FOR INSERT TO authenticated WITH CHECK ((( SELECT public.can_edit('ingredients'::text) AS can_edit) OR ((lot_id IS NOT NULL) AND ( SELECT public.can_edit('inventory'::text) AS can_edit))));


--
-- Name: ingredient_documents ingredient_documents_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_documents_select ON public.ingredient_documents FOR SELECT TO authenticated USING ((( SELECT public.can_view('ingredients'::text) AS can_view) OR ((lot_id IS NOT NULL) AND (( SELECT public.can_view('inventory'::text) AS can_view) OR ( SELECT public.can_view('qa_signoff'::text) AS can_view)))));


--
-- Name: ingredient_documents ingredient_documents_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_documents_update ON public.ingredient_documents FOR UPDATE USING (( SELECT public.can_edit('ingredients'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('ingredients'::text) AS can_edit));


--
-- Name: ingredient_revisions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ingredient_revisions ENABLE ROW LEVEL SECURITY;

--
-- Name: ingredient_revisions ingredient_revisions_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_revisions_insert ON public.ingredient_revisions FOR INSERT WITH CHECK (( SELECT public.can_edit('ingredients'::text) AS can_edit));


--
-- Name: ingredient_revisions ingredient_revisions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredient_revisions_select ON public.ingredient_revisions FOR SELECT USING (( SELECT public.can_view('ingredients'::text) AS can_view));


--
-- Name: ingredients; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ingredients ENABLE ROW LEVEL SECURITY;

--
-- Name: ingredients ingredients_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredients_delete ON public.ingredients FOR DELETE USING (( SELECT public.can_delete('ingredients'::text) AS can_delete));


--
-- Name: ingredients ingredients_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredients_insert ON public.ingredients FOR INSERT WITH CHECK (( SELECT public.can_edit('ingredients'::text) AS can_edit));


--
-- Name: ingredients ingredients_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredients_select ON public.ingredients FOR SELECT USING (( SELECT public.can_view('ingredients'::text) AS can_view));


--
-- Name: ingredients ingredients_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY ingredients_update ON public.ingredients FOR UPDATE USING (( SELECT public.can_edit('ingredients'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('ingredients'::text) AS can_edit));


--
-- Name: inventory_audit_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.inventory_audit_log ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory_audit_log inventory_audit_log_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY inventory_audit_log_select ON public.inventory_audit_log FOR SELECT TO authenticated USING (( SELECT public.can_view('inventory'::text) AS can_view));


--
-- Name: lab_hbt_decisions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_hbt_decisions ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_hbt_decisions lab_hbt_decisions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_hbt_decisions_select ON public.lab_hbt_decisions FOR SELECT TO authenticated USING ((( SELECT public.can_view('lab'::text) AS can_view) OR ( SELECT public.can_view('batches'::text) AS can_view)));


--
-- Name: lab_micro_plates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_micro_plates ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_micro_plates lab_micro_plates_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_micro_plates_delete ON public.lab_micro_plates FOR DELETE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_micro_plates lab_micro_plates_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_micro_plates_insert ON public.lab_micro_plates FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_micro_plates lab_micro_plates_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_micro_plates_select ON public.lab_micro_plates FOR SELECT TO authenticated USING ((( SELECT public.can_view('lab'::text) AS can_view) OR ( SELECT public.can_view('batches'::text) AS can_view)));


--
-- Name: lab_micro_plates lab_micro_plates_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_micro_plates_update ON public.lab_micro_plates FOR UPDATE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_micro_rounds; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_micro_rounds ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_micro_rounds lab_micro_rounds_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_micro_rounds_delete ON public.lab_micro_rounds FOR DELETE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_micro_rounds lab_micro_rounds_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_micro_rounds_insert ON public.lab_micro_rounds FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_micro_rounds lab_micro_rounds_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_micro_rounds_select ON public.lab_micro_rounds FOR SELECT TO authenticated USING ((( SELECT public.can_view('lab'::text) AS can_view) OR ( SELECT public.can_view('batches'::text) AS can_view)));


--
-- Name: lab_micro_rounds lab_micro_rounds_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_micro_rounds_update ON public.lab_micro_rounds FOR UPDATE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_parameters; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_parameters ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_parameters lab_parameters_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_parameters_delete ON public.lab_parameters FOR DELETE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_parameters lab_parameters_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_parameters_insert ON public.lab_parameters FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_parameters lab_parameters_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_parameters_select ON public.lab_parameters FOR SELECT TO authenticated USING (true);


--
-- Name: lab_parameters lab_parameters_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_parameters_update ON public.lab_parameters FOR UPDATE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_request_parameters; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_request_parameters ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_request_parameters lab_request_parameters_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_request_parameters_delete ON public.lab_request_parameters FOR DELETE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_request_parameters lab_request_parameters_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_request_parameters_insert ON public.lab_request_parameters FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_request_parameters lab_request_parameters_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_request_parameters_select ON public.lab_request_parameters FOR SELECT TO authenticated USING ((( SELECT public.can_view('lab'::text) AS can_view) OR ( SELECT public.can_view('batches'::text) AS can_view)));


--
-- Name: lab_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_requests lab_requests_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_requests_delete ON public.lab_requests FOR DELETE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_requests lab_requests_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_requests_insert ON public.lab_requests FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_requests lab_requests_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_requests_select ON public.lab_requests FOR SELECT TO authenticated USING ((( SELECT public.can_view('lab'::text) AS can_view) OR ( SELECT public.can_view('batches'::text) AS can_view)));


--
-- Name: lab_requests lab_requests_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_requests_update ON public.lab_requests FOR UPDATE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_results; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_results ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_results lab_results_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_results_delete ON public.lab_results FOR DELETE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_results lab_results_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_results_insert ON public.lab_results FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_results lab_results_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_results_select ON public.lab_results FOR SELECT TO authenticated USING ((( SELECT public.can_view('lab'::text) AS can_view) OR ( SELECT public.can_view('batches'::text) AS can_view)));


--
-- Name: lab_results lab_results_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_results_update ON public.lab_results FOR UPDATE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_sample_type_parameters; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_sample_type_parameters ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_sample_type_parameters lab_sample_type_parameters_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_sample_type_parameters_delete ON public.lab_sample_type_parameters FOR DELETE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_sample_type_parameters lab_sample_type_parameters_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_sample_type_parameters_insert ON public.lab_sample_type_parameters FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_sample_type_parameters lab_sample_type_parameters_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_sample_type_parameters_select ON public.lab_sample_type_parameters FOR SELECT TO authenticated USING (true);


--
-- Name: lab_sample_types; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_sample_types ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_sample_types lab_sample_types_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_sample_types_delete ON public.lab_sample_types FOR DELETE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_sample_types lab_sample_types_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_sample_types_insert ON public.lab_sample_types FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_sample_types lab_sample_types_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_sample_types_select ON public.lab_sample_types FOR SELECT TO authenticated USING (true);


--
-- Name: lab_sample_types lab_sample_types_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_sample_types_update ON public.lab_sample_types FOR UPDATE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_samples; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_samples ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_samples lab_samples_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_samples_delete ON public.lab_samples FOR DELETE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_samples lab_samples_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_samples_insert ON public.lab_samples FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_samples lab_samples_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_samples_select ON public.lab_samples FOR SELECT TO authenticated USING ((( SELECT public.can_view('lab'::text) AS can_view) OR ( SELECT public.can_view('batches'::text) AS can_view)));


--
-- Name: lab_samples lab_samples_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_samples_update ON public.lab_samples FOR UPDATE TO authenticated USING (( SELECT public.can_edit('lab'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('lab'::text) AS can_edit));


--
-- Name: lab_spec_rules; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_spec_rules ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_spec_rules lab_spec_rules_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_spec_rules_delete ON public.lab_spec_rules FOR DELETE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_spec_rules_history; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_spec_rules_history ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_spec_rules_history lab_spec_rules_history_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_spec_rules_history_select ON public.lab_spec_rules_history FOR SELECT TO authenticated USING (true);


--
-- Name: lab_spec_rules lab_spec_rules_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_spec_rules_insert ON public.lab_spec_rules FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_spec_rules lab_spec_rules_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_spec_rules_select ON public.lab_spec_rules FOR SELECT TO authenticated USING (true);


--
-- Name: lab_spec_rules lab_spec_rules_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_spec_rules_update ON public.lab_spec_rules FOR UPDATE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_spec_versions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lab_spec_versions ENABLE ROW LEVEL SECURITY;

--
-- Name: lab_spec_versions lab_spec_versions_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_spec_versions_delete ON public.lab_spec_versions FOR DELETE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_spec_versions lab_spec_versions_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_spec_versions_insert ON public.lab_spec_versions FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lab_spec_versions lab_spec_versions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_spec_versions_select ON public.lab_spec_versions FOR SELECT TO authenticated USING (true);


--
-- Name: lab_spec_versions lab_spec_versions_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lab_spec_versions_update ON public.lab_spec_versions FOR UPDATE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: lots; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lots ENABLE ROW LEVEL SECURITY;

--
-- Name: lots lots_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lots_delete ON public.lots FOR DELETE USING (( SELECT public.can_delete('inventory'::text) AS can_delete));


--
-- Name: lots lots_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lots_insert ON public.lots FOR INSERT WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: lots lots_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lots_select ON public.lots FOR SELECT TO authenticated USING ((( SELECT public.can_view('inventory'::text) AS can_view) OR ( SELECT public.can_view('qa_signoff'::text) AS can_view)));


--
-- Name: lots lots_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY lots_update ON public.lots FOR UPDATE USING (( SELECT public.can_edit('inventory'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: order_email_templates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.order_email_templates ENABLE ROW LEVEL SECURITY;

--
-- Name: order_email_templates order_email_templates_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY order_email_templates_delete ON public.order_email_templates FOR DELETE TO authenticated USING (( SELECT public.can_delete('inventory'::text) AS can_delete));


--
-- Name: order_email_templates order_email_templates_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY order_email_templates_insert ON public.order_email_templates FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: order_email_templates order_email_templates_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY order_email_templates_select ON public.order_email_templates FOR SELECT TO authenticated USING (( SELECT public.can_view('inventory'::text) AS can_view));


--
-- Name: order_email_templates order_email_templates_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY order_email_templates_update ON public.order_email_templates FOR UPDATE TO authenticated USING (( SELECT public.can_edit('inventory'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: packaging_article_materials; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.packaging_article_materials ENABLE ROW LEVEL SECURITY;

--
-- Name: packaging_article_materials packaging_article_materials_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_article_materials_delete ON public.packaging_article_materials FOR DELETE TO authenticated USING (( SELECT public.can_delete('packaging'::text) AS can_delete));


--
-- Name: packaging_article_materials packaging_article_materials_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_article_materials_insert ON public.packaging_article_materials FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('packaging'::text) AS can_edit));


--
-- Name: packaging_article_materials packaging_article_materials_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_article_materials_select ON public.packaging_article_materials FOR SELECT TO authenticated USING (true);


--
-- Name: packaging_article_materials packaging_article_materials_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_article_materials_update ON public.packaging_article_materials FOR UPDATE TO authenticated USING (( SELECT public.can_edit('packaging'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('packaging'::text) AS can_edit));


--
-- Name: packaging_articles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.packaging_articles ENABLE ROW LEVEL SECURITY;

--
-- Name: packaging_articles packaging_articles_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_articles_delete ON public.packaging_articles FOR DELETE TO authenticated USING (( SELECT public.can_delete('packaging'::text) AS can_delete));


--
-- Name: packaging_articles packaging_articles_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_articles_insert ON public.packaging_articles FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('packaging'::text) AS can_edit));


--
-- Name: packaging_articles packaging_articles_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_articles_select ON public.packaging_articles FOR SELECT TO authenticated USING (true);


--
-- Name: packaging_articles packaging_articles_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_articles_update ON public.packaging_articles FOR UPDATE TO authenticated USING (( SELECT public.can_edit('packaging'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('packaging'::text) AS can_edit));


--
-- Name: packaging_materials; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.packaging_materials ENABLE ROW LEVEL SECURITY;

--
-- Name: packaging_materials packaging_materials_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_materials_delete ON public.packaging_materials FOR DELETE TO authenticated USING (( SELECT public.can_delete('packaging'::text) AS can_delete));


--
-- Name: packaging_materials packaging_materials_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_materials_insert ON public.packaging_materials FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('packaging'::text) AS can_edit));


--
-- Name: packaging_materials packaging_materials_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_materials_select ON public.packaging_materials FOR SELECT TO authenticated USING (true);


--
-- Name: packaging_materials packaging_materials_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY packaging_materials_update ON public.packaging_materials FOR UPDATE TO authenticated USING (( SELECT public.can_edit('packaging'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('packaging'::text) AS can_edit));


--
-- Name: permission_modules; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.permission_modules ENABLE ROW LEVEL SECURITY;

--
-- Name: permission_modules permission_modules_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY permission_modules_select ON public.permission_modules FOR SELECT TO authenticated USING (true);


--
-- Name: processing_comments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.processing_comments ENABLE ROW LEVEL SECURITY;

--
-- Name: processing_comments processing_comments_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY processing_comments_delete ON public.processing_comments FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: processing_comments processing_comments_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY processing_comments_insert ON public.processing_comments FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: processing_comments processing_comments_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY processing_comments_select ON public.processing_comments FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: processing_comments processing_comments_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY processing_comments_update ON public.processing_comments FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: processing_sessions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.processing_sessions ENABLE ROW LEVEL SECURITY;

--
-- Name: processing_sessions processing_sessions_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY processing_sessions_delete ON public.processing_sessions FOR DELETE TO authenticated USING (( SELECT public.can_delete('batches'::text) AS can_delete));


--
-- Name: processing_sessions processing_sessions_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY processing_sessions_insert ON public.processing_sessions FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: processing_sessions processing_sessions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY processing_sessions_select ON public.processing_sessions FOR SELECT TO authenticated USING (( SELECT public.can_view('batches'::text) AS can_view));


--
-- Name: processing_sessions processing_sessions_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY processing_sessions_update ON public.processing_sessions FOR UPDATE TO authenticated USING (( SELECT public.can_edit('batches'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('batches'::text) AS can_edit));


--
-- Name: product_articles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.product_articles ENABLE ROW LEVEL SECURITY;

--
-- Name: product_articles product_articles_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_articles_delete ON public.product_articles FOR DELETE TO authenticated USING (( SELECT public.can_delete('products'::text) AS can_delete));


--
-- Name: product_articles product_articles_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_articles_insert ON public.product_articles FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('products'::text) AS can_edit));


--
-- Name: product_articles product_articles_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_articles_select ON public.product_articles FOR SELECT TO authenticated USING (true);


--
-- Name: product_articles product_articles_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_articles_update ON public.product_articles FOR UPDATE TO authenticated USING (( SELECT public.can_edit('products'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('products'::text) AS can_edit));


--
-- Name: product_sheet_revisions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.product_sheet_revisions ENABLE ROW LEVEL SECURITY;

--
-- Name: product_sheet_revisions product_sheet_revisions_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_sheet_revisions_insert ON public.product_sheet_revisions FOR INSERT WITH CHECK (( SELECT public.can_edit('product_sheets'::text) AS can_edit));


--
-- Name: product_sheet_revisions product_sheet_revisions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_sheet_revisions_select ON public.product_sheet_revisions FOR SELECT USING (( SELECT public.can_view('product_sheets'::text) AS can_view));


--
-- Name: product_sheets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.product_sheets ENABLE ROW LEVEL SECURITY;

--
-- Name: product_sheets product_sheets_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_sheets_delete ON public.product_sheets FOR DELETE USING (( SELECT public.can_delete('product_sheets'::text) AS can_delete));


--
-- Name: product_sheets product_sheets_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_sheets_insert ON public.product_sheets FOR INSERT WITH CHECK (( SELECT public.can_edit('product_sheets'::text) AS can_edit));


--
-- Name: product_sheets product_sheets_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_sheets_select ON public.product_sheets FOR SELECT USING (( SELECT public.can_view('product_sheets'::text) AS can_view));


--
-- Name: product_sheets product_sheets_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY product_sheets_update ON public.product_sheets FOR UPDATE USING (( SELECT public.can_edit('product_sheets'::text) AS can_edit));


--
-- Name: products; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;

--
-- Name: products products_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY products_delete ON public.products FOR DELETE TO authenticated USING (( SELECT public.can_delete('products'::text) AS can_delete));


--
-- Name: products products_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY products_insert ON public.products FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('products'::text) AS can_edit));


--
-- Name: products products_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY products_select ON public.products FOR SELECT TO authenticated USING (true);


--
-- Name: products products_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY products_update ON public.products FOR UPDATE TO authenticated USING (( SELECT public.can_edit('products'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('products'::text) AS can_edit));


--
-- Name: purchase_order_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.purchase_order_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: purchase_order_lines purchase_order_lines_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY purchase_order_lines_delete ON public.purchase_order_lines FOR DELETE TO authenticated USING (( SELECT public.can_delete('inventory'::text) AS can_delete));


--
-- Name: purchase_order_lines purchase_order_lines_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY purchase_order_lines_insert ON public.purchase_order_lines FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: purchase_order_lines purchase_order_lines_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY purchase_order_lines_select ON public.purchase_order_lines FOR SELECT TO authenticated USING (( SELECT public.can_view('inventory'::text) AS can_view));


--
-- Name: purchase_order_lines purchase_order_lines_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY purchase_order_lines_update ON public.purchase_order_lines FOR UPDATE TO authenticated USING (( SELECT public.can_edit('inventory'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: purchase_orders; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.purchase_orders ENABLE ROW LEVEL SECURITY;

--
-- Name: purchase_orders purchase_orders_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY purchase_orders_delete ON public.purchase_orders FOR DELETE TO authenticated USING (( SELECT public.can_delete('inventory'::text) AS can_delete));


--
-- Name: purchase_orders purchase_orders_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY purchase_orders_insert ON public.purchase_orders FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: purchase_orders purchase_orders_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY purchase_orders_select ON public.purchase_orders FOR SELECT TO authenticated USING (( SELECT public.can_view('inventory'::text) AS can_view));


--
-- Name: purchase_orders purchase_orders_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY purchase_orders_update ON public.purchase_orders FOR UPDATE TO authenticated USING (( SELECT public.can_edit('inventory'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: recipe_brewing_specs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_brewing_specs ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_brewing_specs recipe_brewing_specs_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_brewing_specs_delete ON public.recipe_brewing_specs FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipe_brewing_specs recipe_brewing_specs_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_brewing_specs_insert ON public.recipe_brewing_specs FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_brewing_specs recipe_brewing_specs_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_brewing_specs_select ON public.recipe_brewing_specs FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_brewing_specs recipe_brewing_specs_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_brewing_specs_update ON public.recipe_brewing_specs FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_cellar_steps; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_cellar_steps ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_cellar_steps recipe_cellar_steps_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_cellar_steps_delete ON public.recipe_cellar_steps FOR DELETE TO authenticated USING (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_cellar_steps recipe_cellar_steps_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_cellar_steps_insert ON public.recipe_cellar_steps FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_cellar_steps recipe_cellar_steps_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_cellar_steps_select ON public.recipe_cellar_steps FOR SELECT TO authenticated USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_cellar_steps recipe_cellar_steps_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_cellar_steps_update ON public.recipe_cellar_steps FOR UPDATE TO authenticated USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_comments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_comments ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_comments recipe_comments_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_comments_delete ON public.recipe_comments FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipe_comments recipe_comments_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_comments_insert ON public.recipe_comments FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_comments recipe_comments_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_comments_select ON public.recipe_comments FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_comments recipe_comments_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_comments_update ON public.recipe_comments FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_costs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_costs ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_costs recipe_costs_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_costs_delete ON public.recipe_costs FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipe_costs recipe_costs_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_costs_insert ON public.recipe_costs FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_costs recipe_costs_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_costs_select ON public.recipe_costs FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_costs recipe_costs_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_costs_update ON public.recipe_costs FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_default_products; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_default_products ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_default_products recipe_default_products_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_default_products_delete ON public.recipe_default_products FOR DELETE TO authenticated USING (( SELECT public.can_delete('products'::text) AS can_delete));


--
-- Name: recipe_default_products recipe_default_products_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_default_products_insert ON public.recipe_default_products FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('products'::text) AS can_edit));


--
-- Name: recipe_default_products recipe_default_products_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_default_products_select ON public.recipe_default_products FOR SELECT TO authenticated USING (true);


--
-- Name: recipe_default_products recipe_default_products_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_default_products_update ON public.recipe_default_products FOR UPDATE TO authenticated USING (( SELECT public.can_edit('products'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('products'::text) AS can_edit));


--
-- Name: recipe_fermentation; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_fermentation ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_fermentation recipe_fermentation_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_fermentation_delete ON public.recipe_fermentation FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipe_fermentation recipe_fermentation_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_fermentation_insert ON public.recipe_fermentation FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_fermentation recipe_fermentation_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_fermentation_select ON public.recipe_fermentation FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_fermentation recipe_fermentation_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_fermentation_update ON public.recipe_fermentation FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_ingredients; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_ingredients ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_ingredients recipe_ingredients_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_ingredients_delete ON public.recipe_ingredients FOR DELETE USING (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_ingredients recipe_ingredients_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_ingredients_insert ON public.recipe_ingredients FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_ingredients recipe_ingredients_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_ingredients_select ON public.recipe_ingredients FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_ingredients recipe_ingredients_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_ingredients_update ON public.recipe_ingredients FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_packaging; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_packaging ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_packaging recipe_packaging_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_packaging_delete ON public.recipe_packaging FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipe_packaging recipe_packaging_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_packaging_insert ON public.recipe_packaging FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_packaging recipe_packaging_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_packaging_select ON public.recipe_packaging FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_packaging recipe_packaging_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_packaging_update ON public.recipe_packaging FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_process_steps; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_process_steps ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_process_steps recipe_process_steps_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_process_steps_delete ON public.recipe_process_steps FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipe_process_steps recipe_process_steps_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_process_steps_insert ON public.recipe_process_steps FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_process_steps recipe_process_steps_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_process_steps_select ON public.recipe_process_steps FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_process_steps recipe_process_steps_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_process_steps_update ON public.recipe_process_steps FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_revisions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_revisions ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_revisions recipe_revisions_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_revisions_delete ON public.recipe_revisions FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipe_revisions recipe_revisions_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_revisions_insert ON public.recipe_revisions FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_revisions recipe_revisions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_revisions_select ON public.recipe_revisions FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_revisions recipe_revisions_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_revisions_update ON public.recipe_revisions FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_specs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_specs ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_specs recipe_specs_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_specs_delete ON public.recipe_specs FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipe_specs recipe_specs_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_specs_insert ON public.recipe_specs FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_specs recipe_specs_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_specs_select ON public.recipe_specs FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_specs recipe_specs_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_specs_update ON public.recipe_specs FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_vital_checks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_vital_checks ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_vital_checks recipe_vital_checks_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_vital_checks_delete ON public.recipe_vital_checks FOR DELETE TO authenticated USING (( SELECT public.can_edit('qa_signoff'::text) AS can_edit));


--
-- Name: recipe_vital_checks recipe_vital_checks_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_vital_checks_insert ON public.recipe_vital_checks FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('qa_signoff'::text) AS can_edit));


--
-- Name: recipe_vital_checks recipe_vital_checks_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_vital_checks_select ON public.recipe_vital_checks FOR SELECT TO authenticated USING ((( SELECT public.can_view('recipes'::text) AS can_view) OR ( SELECT public.can_edit('qa_signoff'::text) AS can_edit)));


--
-- Name: recipe_water; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_water ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_water recipe_water_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_water_delete ON public.recipe_water FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipe_water recipe_water_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_water_insert ON public.recipe_water FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipe_water recipe_water_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_water_select ON public.recipe_water FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipe_water recipe_water_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipe_water_update ON public.recipe_water FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipes ENABLE ROW LEVEL SECURITY;

--
-- Name: recipes recipes_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipes_delete ON public.recipes FOR DELETE USING (( SELECT public.can_delete('recipes'::text) AS can_delete));


--
-- Name: recipes recipes_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipes_insert ON public.recipes FOR INSERT WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: recipes recipes_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipes_select ON public.recipes FOR SELECT USING (( SELECT public.can_view('recipes'::text) AS can_view));


--
-- Name: recipes recipes_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY recipes_update ON public.recipes FOR UPDATE USING (( SELECT public.can_edit('recipes'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('recipes'::text) AS can_edit));


--
-- Name: role_permissions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.role_permissions ENABLE ROW LEVEL SECURITY;

--
-- Name: role_permissions role_permissions_delete_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY role_permissions_delete_admin ON public.role_permissions FOR DELETE USING (( SELECT public.is_admin() AS is_admin));


--
-- Name: role_permissions role_permissions_insert_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY role_permissions_insert_admin ON public.role_permissions FOR INSERT WITH CHECK (( SELECT public.is_admin() AS is_admin));


--
-- Name: role_permissions role_permissions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY role_permissions_select ON public.role_permissions FOR SELECT TO authenticated USING (true);


--
-- Name: role_permissions role_permissions_update_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY role_permissions_update_admin ON public.role_permissions FOR UPDATE USING (( SELECT public.is_admin() AS is_admin)) WITH CHECK (( SELECT public.is_admin() AS is_admin));


--
-- Name: roles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.roles ENABLE ROW LEVEL SECURITY;

--
-- Name: roles roles_delete_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY roles_delete_admin ON public.roles FOR DELETE USING (( SELECT public.is_admin() AS is_admin));


--
-- Name: roles roles_insert_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY roles_insert_admin ON public.roles FOR INSERT WITH CHECK (( SELECT public.is_admin() AS is_admin));


--
-- Name: roles roles_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY roles_select ON public.roles FOR SELECT TO authenticated USING (true);


--
-- Name: roles roles_update_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY roles_update_admin ON public.roles FOR UPDATE USING (( SELECT public.is_admin() AS is_admin)) WITH CHECK (( SELECT public.is_admin() AS is_admin));


--
-- Name: stock_movements; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;

--
-- Name: stock_movements stock_movements_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY stock_movements_delete ON public.stock_movements FOR DELETE USING (( SELECT public.can_delete('inventory'::text) AS can_delete));


--
-- Name: stock_movements stock_movements_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY stock_movements_insert ON public.stock_movements FOR INSERT WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: stock_movements stock_movements_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY stock_movements_select ON public.stock_movements FOR SELECT USING (( SELECT public.can_view('inventory'::text) AS can_view));


--
-- Name: stock_movements stock_movements_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY stock_movements_update ON public.stock_movements FOR UPDATE USING (( SELECT public.can_edit('inventory'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('inventory'::text) AS can_edit));


--
-- Name: suppliers; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.suppliers ENABLE ROW LEVEL SECURITY;

--
-- Name: suppliers suppliers_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY suppliers_delete ON public.suppliers FOR DELETE TO authenticated USING ((( SELECT public.can_delete('settings'::text) AS can_delete) OR ( SELECT public.can_delete('suppliers'::text) AS can_delete)));


--
-- Name: suppliers suppliers_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY suppliers_insert ON public.suppliers FOR INSERT TO authenticated WITH CHECK ((( SELECT public.can_edit('settings'::text) AS can_edit) OR ( SELECT public.can_edit('suppliers'::text) AS can_edit)));


--
-- Name: suppliers suppliers_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY suppliers_select ON public.suppliers FOR SELECT TO authenticated USING (true);


--
-- Name: suppliers suppliers_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY suppliers_update ON public.suppliers FOR UPDATE TO authenticated USING ((( SELECT public.can_edit('settings'::text) AS can_edit) OR ( SELECT public.can_edit('suppliers'::text) AS can_edit))) WITH CHECK ((( SELECT public.can_edit('settings'::text) AS can_edit) OR ( SELECT public.can_edit('suppliers'::text) AS can_edit)));


--
-- Name: tanks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.tanks ENABLE ROW LEVEL SECURITY;

--
-- Name: tanks tanks_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tanks_delete ON public.tanks FOR DELETE TO authenticated USING (( SELECT public.can_delete('settings'::text) AS can_delete));


--
-- Name: tanks tanks_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tanks_insert ON public.tanks FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: tanks tanks_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tanks_select ON public.tanks FOR SELECT TO authenticated USING (true);


--
-- Name: tanks tanks_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tanks_update ON public.tanks FOR UPDATE TO authenticated USING (( SELECT public.can_edit('settings'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: units; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.units ENABLE ROW LEVEL SECURITY;

--
-- Name: units units_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY units_delete ON public.units FOR DELETE USING (( SELECT public.can_delete('settings'::text) AS can_delete));


--
-- Name: units units_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY units_insert ON public.units FOR INSERT WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: units units_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY units_select ON public.units FOR SELECT TO authenticated USING (true);


--
-- Name: units units_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY units_update ON public.units FOR UPDATE USING (( SELECT public.can_edit('settings'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: users; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;

--
-- Name: users users_delete_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY users_delete_admin ON public.users FOR DELETE TO authenticated USING (( SELECT public.is_admin() AS is_admin));


--
-- Name: users users_insert_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY users_insert_admin ON public.users FOR INSERT TO authenticated WITH CHECK (( SELECT public.is_admin() AS is_admin));


--
-- Name: users users_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY users_select ON public.users FOR SELECT TO authenticated USING (true);


--
-- Name: users users_update_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY users_update_admin ON public.users FOR UPDATE TO authenticated USING (( SELECT public.is_admin() AS is_admin)) WITH CHECK (( SELECT public.is_admin() AS is_admin));


--
-- Name: vital_reference_doses; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.vital_reference_doses ENABLE ROW LEVEL SECURITY;

--
-- Name: vital_reference_doses vital_reference_doses_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY vital_reference_doses_select ON public.vital_reference_doses FOR SELECT TO authenticated USING (true);


--
-- Name: vital_reference_doses vital_reference_doses_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY vital_reference_doses_update ON public.vital_reference_doses FOR UPDATE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: vital_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.vital_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: vital_settings_history; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.vital_settings_history ENABLE ROW LEVEL SECURITY;

--
-- Name: vital_settings_history vital_settings_history_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY vital_settings_history_select ON public.vital_settings_history FOR SELECT TO authenticated USING (true);


--
-- Name: vital_settings vital_settings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY vital_settings_select ON public.vital_settings FOR SELECT TO authenticated USING (true);


--
-- Name: vital_settings vital_settings_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY vital_settings_update ON public.vital_settings FOR UPDATE TO authenticated USING (( SELECT public.can_edit('settings_qa'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings_qa'::text) AS can_edit));


--
-- Name: water_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.water_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: water_settings_history; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.water_settings_history ENABLE ROW LEVEL SECURITY;

--
-- Name: water_settings_history water_settings_history_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY water_settings_history_select ON public.water_settings_history FOR SELECT TO authenticated USING (true);


--
-- Name: water_settings water_settings_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY water_settings_select ON public.water_settings FOR SELECT TO authenticated USING (true);


--
-- Name: water_settings water_settings_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY water_settings_update ON public.water_settings FOR UPDATE USING (( SELECT public.can_edit('settings'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('settings'::text) AS can_edit));


--
-- Name: aroma_links; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.aroma_links ENABLE ROW LEVEL SECURITY;

--
-- Name: aroma_links aroma_links_delete; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY aroma_links_delete ON sensory.aroma_links FOR DELETE TO authenticated USING (( SELECT public.can_delete('tasting'::text) AS can_delete));


--
-- Name: aroma_links aroma_links_insert; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY aroma_links_insert ON sensory.aroma_links FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: aroma_links aroma_links_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY aroma_links_select ON sensory.aroma_links FOR SELECT TO authenticated USING ((( SELECT public.can_view('tasting'::text) AS can_view) OR ( SELECT public.can_view('recipes'::text) AS can_view)));


--
-- Name: aroma_links aroma_links_update; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY aroma_links_update ON sensory.aroma_links FOR UPDATE TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: aromas; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.aromas ENABLE ROW LEVEL SECURITY;

--
-- Name: aromas aromas_delete; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY aromas_delete ON sensory.aromas FOR DELETE TO authenticated USING (( SELECT public.can_delete('tasting'::text) AS can_delete));


--
-- Name: aromas aromas_insert; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY aromas_insert ON sensory.aromas FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: aromas aromas_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY aromas_select ON sensory.aromas FOR SELECT TO authenticated USING ((( SELECT public.can_view('tasting'::text) AS can_view) OR ( SELECT public.can_view('recipes'::text) AS can_view)));


--
-- Name: aromas aromas_update; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY aromas_update ON sensory.aromas FOR UPDATE TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: attributes; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.attributes ENABLE ROW LEVEL SECURITY;

--
-- Name: attributes attributes_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY attributes_select ON sensory.attributes FOR SELECT TO authenticated USING (( SELECT public.can_view('tasting'::text) AS can_view));


--
-- Name: programs; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.programs ENABLE ROW LEVEL SECURITY;

--
-- Name: programs programs_delete; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY programs_delete ON sensory.programs FOR DELETE TO authenticated USING (( SELECT public.can_delete('tasting'::text) AS can_delete));


--
-- Name: programs programs_insert; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY programs_insert ON sensory.programs FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: programs programs_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY programs_select ON sensory.programs FOR SELECT TO authenticated USING ((( SELECT public.can_view('tasting'::text) AS can_view) OR ( SELECT public.can_view('recipes'::text) AS can_view)));


--
-- Name: programs programs_update; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY programs_update ON sensory.programs FOR UPDATE TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: rating_aromas; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.rating_aromas ENABLE ROW LEVEL SECURITY;

--
-- Name: rating_aromas rating_aromas_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY rating_aromas_select ON sensory.rating_aromas FOR SELECT TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: rating_aspects; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.rating_aspects ENABLE ROW LEVEL SECURITY;

--
-- Name: rating_aspects rating_aspects_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY rating_aspects_select ON sensory.rating_aspects FOR SELECT TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: rating_attributes; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.rating_attributes ENABLE ROW LEVEL SECURITY;

--
-- Name: rating_attributes rating_attributes_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY rating_attributes_select ON sensory.rating_attributes FOR SELECT TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: ratings; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.ratings ENABLE ROW LEVEL SECURITY;

--
-- Name: ratings ratings_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY ratings_select ON sensory.ratings FOR SELECT TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: ratings ratings_update; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY ratings_update ON sensory.ratings FOR UPDATE TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: samples; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.samples ENABLE ROW LEVEL SECURITY;

--
-- Name: samples samples_delete; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY samples_delete ON sensory.samples FOR DELETE TO authenticated USING (( SELECT public.can_delete('tasting'::text) AS can_delete));


--
-- Name: samples samples_insert; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY samples_insert ON sensory.samples FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: samples samples_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY samples_select ON sensory.samples FOR SELECT TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: samples samples_update; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY samples_update ON sensory.samples FOR UPDATE TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: taste_profiles; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.taste_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: taste_profiles taste_profiles_delete; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY taste_profiles_delete ON sensory.taste_profiles FOR DELETE TO authenticated USING (( SELECT public.can_delete('tasting'::text) AS can_delete));


--
-- Name: taste_profiles taste_profiles_insert; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY taste_profiles_insert ON sensory.taste_profiles FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: taste_profiles taste_profiles_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY taste_profiles_select ON sensory.taste_profiles FOR SELECT TO authenticated USING ((( SELECT public.can_view('tasting'::text) AS can_view) OR ( SELECT public.can_view('recipes'::text) AS can_view)));


--
-- Name: taste_profiles taste_profiles_update; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY taste_profiles_update ON sensory.taste_profiles FOR UPDATE TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: tests; Type: ROW SECURITY; Schema: sensory; Owner: -
--

ALTER TABLE sensory.tests ENABLE ROW LEVEL SECURITY;

--
-- Name: tests tests_delete; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY tests_delete ON sensory.tests FOR DELETE TO authenticated USING (( SELECT public.can_delete('tasting'::text) AS can_delete));


--
-- Name: tests tests_insert; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY tests_insert ON sensory.tests FOR INSERT TO authenticated WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: tests tests_select; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY tests_select ON sensory.tests FOR SELECT TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: tests tests_update; Type: POLICY; Schema: sensory; Owner: -
--

CREATE POLICY tests_update ON sensory.tests FOR UPDATE TO authenticated USING (( SELECT public.can_edit('tasting'::text) AS can_edit)) WITH CHECK (( SELECT public.can_edit('tasting'::text) AS can_edit));


--
-- Name: SCHEMA claude_connector; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA claude_connector TO claude_reader_login;


--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

REVOKE USAGE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;
GRANT USAGE ON SCHEMA public TO claude_reader;


--
-- Name: SCHEMA sensory; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA sensory TO authenticated;
GRANT USAGE ON SCHEMA sensory TO service_role;
GRANT USAGE ON SCHEMA sensory TO claude_reader;


--
-- Name: FUNCTION issue_token(p_label text, p_valid_for interval); Type: ACL; Schema: claude_connector; Owner: -
--

REVOKE ALL ON FUNCTION claude_connector.issue_token(p_label text, p_valid_for interval) FROM PUBLIC;


--
-- Name: FUNCTION acquire_edit_lock(p_type text, p_key uuid, p_take_over boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.acquire_edit_lock(p_type text, p_key uuid, p_take_over boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.acquire_edit_lock(p_type text, p_key uuid, p_take_over boolean) TO service_role;
GRANT ALL ON FUNCTION public.acquire_edit_lock(p_type text, p_key uuid, p_take_over boolean) TO authenticated;


--
-- Name: FUNCTION addition_lots_delete_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.addition_lots_delete_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.addition_lots_delete_guard() TO service_role;


--
-- Name: FUNCTION admin_get_last_logins(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_get_last_logins() FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_get_last_logins() TO service_role;
GRANT ALL ON FUNCTION public.admin_get_last_logins() TO authenticated;


--
-- Name: FUNCTION apply_cellar_plan_order(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.apply_cellar_plan_order() FROM PUBLIC;
GRANT ALL ON FUNCTION public.apply_cellar_plan_order() TO service_role;
GRANT ALL ON FUNCTION public.apply_cellar_plan_order() TO authenticated;


--
-- Name: TABLE batch_cellar_steps; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_cellar_steps TO authenticated;
GRANT ALL ON TABLE public.batch_cellar_steps TO service_role;
GRANT SELECT ON TABLE public.batch_cellar_steps TO claude_reader;


--
-- Name: FUNCTION batch_cellar_step_lines_gone(p_step public.batch_cellar_steps); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.batch_cellar_step_lines_gone(p_step public.batch_cellar_steps) FROM PUBLIC;
GRANT ALL ON FUNCTION public.batch_cellar_step_lines_gone(p_step public.batch_cellar_steps) TO service_role;
GRANT ALL ON FUNCTION public.batch_cellar_step_lines_gone(p_step public.batch_cellar_steps) TO authenticated;


--
-- Name: FUNCTION batch_hbts_release_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.batch_hbts_release_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.batch_hbts_release_guard() TO service_role;
GRANT ALL ON FUNCTION public.batch_hbts_release_guard() TO authenticated;


--
-- Name: FUNCTION batch_ingredients_sync_cellar_steps(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.batch_ingredients_sync_cellar_steps() FROM PUBLIC;
GRANT ALL ON FUNCTION public.batch_ingredients_sync_cellar_steps() TO service_role;


--
-- Name: FUNCTION batches_cellar_additions_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.batches_cellar_additions_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.batches_cellar_additions_guard() TO service_role;


--
-- Name: FUNCTION batches_order_picking_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.batches_order_picking_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.batches_order_picking_guard() TO service_role;


--
-- Name: FUNCTION book_addition_lots(p_batch_id bigint, p_lots jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.book_addition_lots(p_batch_id bigint, p_lots jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.book_addition_lots(p_batch_id bigint, p_lots jsonb) TO service_role;
GRANT ALL ON FUNCTION public.book_addition_lots(p_batch_id bigint, p_lots jsonb) TO authenticated;


--
-- Name: FUNCTION book_addition_lots_internal(p_batch_id bigint, p_lots jsonb, p_dosing_check_id bigint, p_log_entry_tag_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.book_addition_lots_internal(p_batch_id bigint, p_lots jsonb, p_dosing_check_id bigint, p_log_entry_tag_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.book_addition_lots_internal(p_batch_id bigint, p_lots jsonb, p_dosing_check_id bigint, p_log_entry_tag_id bigint) TO service_role;


--
-- Name: FUNCTION can_delete(p_module_key text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_delete(p_module_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_delete(p_module_key text) TO service_role;
GRANT ALL ON FUNCTION public.can_delete(p_module_key text) TO authenticated;


--
-- Name: FUNCTION can_edit(p_module_key text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_edit(p_module_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_edit(p_module_key text) TO service_role;
GRANT ALL ON FUNCTION public.can_edit(p_module_key text) TO authenticated;


--
-- Name: FUNCTION can_view(p_module_key text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.can_view(p_module_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.can_view(p_module_key text) TO service_role;
GRANT ALL ON FUNCTION public.can_view(p_module_key text) TO authenticated;


--
-- Name: FUNCTION check_ingredient_mdrank_codes(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.check_ingredient_mdrank_codes() FROM PUBLIC;
GRANT ALL ON FUNCTION public.check_ingredient_mdrank_codes() TO service_role;
GRANT ALL ON FUNCTION public.check_ingredient_mdrank_codes() TO authenticated;


--
-- Name: FUNCTION coa_reset_qa_review(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.coa_reset_qa_review() FROM PUBLIC;
GRANT ALL ON FUNCTION public.coa_reset_qa_review() TO service_role;


--
-- Name: FUNCTION convert_quantity(q numeric, p_from text, p_to text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.convert_quantity(q numeric, p_from text, p_to text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.convert_quantity(q numeric, p_from text, p_to text) TO service_role;
GRANT ALL ON FUNCTION public.convert_quantity(q numeric, p_from text, p_to text) TO authenticated;
GRANT ALL ON FUNCTION public.convert_quantity(q numeric, p_from text, p_to text) TO claude_reader;


--
-- Name: FUNCTION create_ingredient_major_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_ingredient_major_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_ingredient_major_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text) TO service_role;
GRANT ALL ON FUNCTION public.create_ingredient_major_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text) TO authenticated;


--
-- Name: FUNCTION create_ingredient_minor_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text, p_expected_minor integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_ingredient_minor_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text, p_expected_minor integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_ingredient_minor_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text, p_expected_minor integer) TO service_role;
GRANT ALL ON FUNCTION public.create_ingredient_minor_version(p_ingredient_id bigint, p_changes jsonb, p_change_description text, p_changed_by_name text, p_expected_minor integer) TO authenticated;


--
-- Name: FUNCTION current_role_id(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.current_role_id() FROM PUBLIC;
GRANT ALL ON FUNCTION public.current_role_id() TO service_role;
GRANT ALL ON FUNCTION public.current_role_id() TO authenticated;


--
-- Name: FUNCTION edit_lock_module(p_type text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.edit_lock_module(p_type text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.edit_lock_module(p_type text) TO service_role;
GRANT ALL ON FUNCTION public.edit_lock_module(p_type text) TO authenticated;


--
-- Name: FUNCTION edit_lock_ttl(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.edit_lock_ttl() FROM PUBLIC;
GRANT ALL ON FUNCTION public.edit_lock_ttl() TO service_role;
GRANT ALL ON FUNCTION public.edit_lock_ttl() TO authenticated;


--
-- Name: FUNCTION filling_sessions_block_check(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.filling_sessions_block_check() FROM PUBLIC;
GRANT ALL ON FUNCTION public.filling_sessions_block_check() TO service_role;
GRANT ALL ON FUNCTION public.filling_sessions_block_check() TO authenticated;


--
-- Name: FUNCTION generate_recipe_cellar_steps(p_recipe_id bigint, p_reset_order boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.generate_recipe_cellar_steps(p_recipe_id bigint, p_reset_order boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.generate_recipe_cellar_steps(p_recipe_id bigint, p_reset_order boolean) TO service_role;
GRANT ALL ON FUNCTION public.generate_recipe_cellar_steps(p_recipe_id bigint, p_reset_order boolean) TO authenticated;


--
-- Name: FUNCTION is_admin(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_admin() TO service_role;
GRANT ALL ON FUNCTION public.is_admin() TO authenticated;


--
-- Name: FUNCTION lab_hbt_decide(p_batch_hbt_id bigint, p_decision text, p_reason text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_hbt_decide(p_batch_hbt_id bigint, p_decision text, p_reason text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_hbt_decide(p_batch_hbt_id bigint, p_decision text, p_reason text) TO service_role;
GRANT ALL ON FUNCTION public.lab_hbt_decide(p_batch_hbt_id bigint, p_decision text, p_reason text) TO authenticated;


--
-- Name: FUNCTION lab_hbt_state(p_batch_hbt_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_hbt_state(p_batch_hbt_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_hbt_state(p_batch_hbt_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.lab_hbt_state(p_batch_hbt_id bigint) TO authenticated;


--
-- Name: FUNCTION lab_import_samples(p_samples jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_import_samples(p_samples jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_import_samples(p_samples jsonb) TO service_role;
GRANT ALL ON FUNCTION public.lab_import_samples(p_samples jsonb) TO authenticated;


--
-- Name: FUNCTION lab_judge(p_value_type text, p_value_number numeric, p_value_bool boolean, p_tl_low numeric, p_cl_low numeric, p_cl_high numeric, p_tl_high numeric); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_judge(p_value_type text, p_value_number numeric, p_value_bool boolean, p_tl_low numeric, p_cl_low numeric, p_cl_high numeric, p_tl_high numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_judge(p_value_type text, p_value_number numeric, p_value_bool boolean, p_tl_low numeric, p_cl_low numeric, p_cl_high numeric, p_tl_high numeric) TO service_role;
GRANT ALL ON FUNCTION public.lab_judge(p_value_type text, p_value_number numeric, p_value_bool boolean, p_tl_low numeric, p_cl_low numeric, p_cl_high numeric, p_tl_high numeric) TO authenticated;
GRANT ALL ON FUNCTION public.lab_judge(p_value_type text, p_value_number numeric, p_value_bool boolean, p_tl_low numeric, p_cl_low numeric, p_cl_high numeric, p_tl_high numeric) TO claude_reader;


--
-- Name: FUNCTION lab_micro_delete_round(p_round_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_micro_delete_round(p_round_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_micro_delete_round(p_round_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.lab_micro_delete_round(p_round_id bigint) TO authenticated;


--
-- Name: FUNCTION lab_micro_start_round(p_plated_on date, p_samples jsonb, p_read_on date); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_micro_start_round(p_plated_on date, p_samples jsonb, p_read_on date) FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_micro_start_round(p_plated_on date, p_samples jsonb, p_read_on date) TO service_role;
GRANT ALL ON FUNCTION public.lab_micro_start_round(p_plated_on date, p_samples jsonb, p_read_on date) TO authenticated;


--
-- Name: FUNCTION lab_request_taken(p_request_id bigint, p_sampled_at timestamp with time zone, p_comment text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_request_taken(p_request_id bigint, p_sampled_at timestamp with time zone, p_comment text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_request_taken(p_request_id bigint, p_sampled_at timestamp with time zone, p_comment text) TO service_role;
GRANT ALL ON FUNCTION public.lab_request_taken(p_request_id bigint, p_sampled_at timestamp with time zone, p_comment text) TO authenticated;


--
-- Name: FUNCTION lab_results_audit(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_results_audit() FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_results_audit() TO service_role;


--
-- Name: FUNCTION lab_results_colony_count(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_results_colony_count() FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_results_colony_count() TO service_role;
GRANT ALL ON FUNCTION public.lab_results_colony_count() TO authenticated;


--
-- Name: FUNCTION lab_results_prepare(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_results_prepare() FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_results_prepare() TO service_role;
GRANT ALL ON FUNCTION public.lab_results_prepare() TO authenticated;


--
-- Name: FUNCTION lab_spec_limits(p_parameter_id bigint, p_stage text, p_recipe_id bigint, p_package_type text, p_beer_group smallint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_spec_limits(p_parameter_id bigint, p_stage text, p_recipe_id bigint, p_package_type text, p_beer_group smallint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_spec_limits(p_parameter_id bigint, p_stage text, p_recipe_id bigint, p_package_type text, p_beer_group smallint) TO service_role;
GRANT ALL ON FUNCTION public.lab_spec_limits(p_parameter_id bigint, p_stage text, p_recipe_id bigint, p_package_type text, p_beer_group smallint) TO authenticated;
GRANT ALL ON FUNCTION public.lab_spec_limits(p_parameter_id bigint, p_stage text, p_recipe_id bigint, p_package_type text, p_beer_group smallint) TO claude_reader;


--
-- Name: FUNCTION lab_spec_rules_log(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_spec_rules_log() FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_spec_rules_log() TO service_role;
GRANT ALL ON FUNCTION public.lab_spec_rules_log() TO authenticated;


--
-- Name: FUNCTION lab_stamp(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lab_stamp() FROM PUBLIC;
GRANT ALL ON FUNCTION public.lab_stamp() TO service_role;
GRANT ALL ON FUNCTION public.lab_stamp() TO authenticated;


--
-- Name: FUNCTION list_edit_locks(p_type text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.list_edit_locks(p_type text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.list_edit_locks(p_type text) TO service_role;
GRANT ALL ON FUNCTION public.list_edit_locks(p_type text) TO authenticated;


--
-- Name: FUNCTION log_batch_change(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.log_batch_change() FROM PUBLIC;
GRANT ALL ON FUNCTION public.log_batch_change() TO service_role;


--
-- Name: FUNCTION log_brew_planning_change(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.log_brew_planning_change() FROM PUBLIC;
GRANT ALL ON FUNCTION public.log_brew_planning_change() TO service_role;


--
-- Name: FUNCTION log_inventory_change(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.log_inventory_change() FROM PUBLIC;
GRANT ALL ON FUNCTION public.log_inventory_change() TO service_role;


--
-- Name: FUNCTION lots_guard_qa(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lots_guard_qa() FROM PUBLIC;
GRANT ALL ON FUNCTION public.lots_guard_qa() TO service_role;


--
-- Name: FUNCTION lots_pick_contract_line(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.lots_pick_contract_line() FROM PUBLIC;
GRANT ALL ON FUNCTION public.lots_pick_contract_line() TO service_role;


--
-- Name: FUNCTION mfa_satisfied(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.mfa_satisfied() FROM PUBLIC;
GRANT ALL ON FUNCTION public.mfa_satisfied() TO service_role;
GRANT ALL ON FUNCTION public.mfa_satisfied() TO authenticated;


--
-- Name: FUNCTION pick_contract_line(p_supplier text, p_ingredient_id bigint, p_date date, p_unit text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.pick_contract_line(p_supplier text, p_ingredient_id bigint, p_date date, p_unit text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.pick_contract_line(p_supplier text, p_ingredient_id bigint, p_date date, p_unit text) TO service_role;
GRANT ALL ON FUNCTION public.pick_contract_line(p_supplier text, p_ingredient_id bigint, p_date date, p_unit text) TO authenticated;
GRANT ALL ON FUNCTION public.pick_contract_line(p_supplier text, p_ingredient_id bigint, p_date date, p_unit text) TO claude_reader;


--
-- Name: FUNCTION product_sheet_calculated_color(p_recipe_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.product_sheet_calculated_color(p_recipe_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.product_sheet_calculated_color(p_recipe_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.product_sheet_calculated_color(p_recipe_id bigint) TO authenticated;
GRANT ALL ON FUNCTION public.product_sheet_calculated_color(p_recipe_id bigint) TO claude_reader;


--
-- Name: FUNCTION product_sheet_relevant_hash(p_recipe_group_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.product_sheet_relevant_hash(p_recipe_group_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.product_sheet_relevant_hash(p_recipe_group_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.product_sheet_relevant_hash(p_recipe_group_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.product_sheet_relevant_hash(p_recipe_group_id uuid) TO claude_reader;


--
-- Name: FUNCTION product_sheet_relevant_recipe_id(p_recipe_group_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.product_sheet_relevant_recipe_id(p_recipe_group_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.product_sheet_relevant_recipe_id(p_recipe_group_id uuid) TO service_role;
GRANT ALL ON FUNCTION public.product_sheet_relevant_recipe_id(p_recipe_group_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.product_sheet_relevant_recipe_id(p_recipe_group_id uuid) TO claude_reader;


--
-- Name: FUNCTION purchase_orders_guard_cancel(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.purchase_orders_guard_cancel() FROM PUBLIC;
GRANT ALL ON FUNCTION public.purchase_orders_guard_cancel() TO service_role;


--
-- Name: FUNCTION qa_review_lot(p_lot_id bigint, p_decision text, p_note text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.qa_review_lot(p_lot_id bigint, p_decision text, p_note text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.qa_review_lot(p_lot_id bigint, p_decision text, p_note text) TO service_role;
GRANT ALL ON FUNCTION public.qa_review_lot(p_lot_id bigint, p_decision text, p_note text) TO authenticated;


--
-- Name: FUNCTION recipe_line_use_current_ingredient(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.recipe_line_use_current_ingredient() FROM PUBLIC;
GRANT ALL ON FUNCTION public.recipe_line_use_current_ingredient() TO service_role;
GRANT ALL ON FUNCTION public.recipe_line_use_current_ingredient() TO authenticated;


--
-- Name: FUNCTION recipe_lines_follow_current_ingredient(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.recipe_lines_follow_current_ingredient() FROM PUBLIC;
GRANT ALL ON FUNCTION public.recipe_lines_follow_current_ingredient() TO service_role;
GRANT ALL ON FUNCTION public.recipe_lines_follow_current_ingredient() TO authenticated;


--
-- Name: FUNCTION recipe_reactivated_use_current_ingredients(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.recipe_reactivated_use_current_ingredients() FROM PUBLIC;
GRANT ALL ON FUNCTION public.recipe_reactivated_use_current_ingredients() TO service_role;
GRANT ALL ON FUNCTION public.recipe_reactivated_use_current_ingredients() TO authenticated;


--
-- Name: FUNCTION recipe_vital_checks_stamp(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.recipe_vital_checks_stamp() FROM PUBLIC;
GRANT ALL ON FUNCTION public.recipe_vital_checks_stamp() TO service_role;
GRANT ALL ON FUNCTION public.recipe_vital_checks_stamp() TO authenticated;


--
-- Name: FUNCTION reconcile_batch_cellar_steps(p_batch_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.reconcile_batch_cellar_steps(p_batch_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.reconcile_batch_cellar_steps(p_batch_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.reconcile_batch_cellar_steps(p_batch_id bigint) TO authenticated;


--
-- Name: FUNCTION release_edit_lock(p_type text, p_key uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.release_edit_lock(p_type text, p_key uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.release_edit_lock(p_type text, p_key uuid) TO service_role;
GRANT ALL ON FUNCTION public.release_edit_lock(p_type text, p_key uuid) TO authenticated;


--
-- Name: FUNCTION renew_edit_lock(p_type text, p_key uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.renew_edit_lock(p_type text, p_key uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.renew_edit_lock(p_type text, p_key uuid) TO service_role;
GRANT ALL ON FUNCTION public.renew_edit_lock(p_type text, p_key uuid) TO authenticated;


--
-- Name: FUNCTION report_recipients(p_report text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.report_recipients(p_report text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.report_recipients(p_report text) TO service_role;
GRANT ALL ON FUNCTION public.report_recipients(p_report text) TO authenticated;


--
-- Name: FUNCTION require_addition_lots(p_batch_id bigint, p_line_ids bigint[], p_lots jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.require_addition_lots(p_batch_id bigint, p_line_ids bigint[], p_lots jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.require_addition_lots(p_batch_id bigint, p_line_ids bigint[], p_lots jsonb) TO service_role;


--
-- Name: FUNCTION return_addition_lots_internal(p_batch_id bigint, p_dosing_check_id bigint, p_log_entry_tag_id bigint, p_yeast boolean, p_note text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.return_addition_lots_internal(p_batch_id bigint, p_dosing_check_id bigint, p_log_entry_tag_id bigint, p_yeast boolean, p_note text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.return_addition_lots_internal(p_batch_id bigint, p_dosing_check_id bigint, p_log_entry_tag_id bigint, p_yeast boolean, p_note text) TO service_role;


--
-- Name: FUNCTION save_recipe(p_recipe_id bigint, p_mode text, p_data jsonb, p_change_description text, p_changed_by_name text, p_expected_major integer, p_expected_minor integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_recipe(p_recipe_id bigint, p_mode text, p_data jsonb, p_change_description text, p_changed_by_name text, p_expected_major integer, p_expected_minor integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_recipe(p_recipe_id bigint, p_mode text, p_data jsonb, p_change_description text, p_changed_by_name text, p_expected_major integer, p_expected_minor integer) TO service_role;
GRANT ALL ON FUNCTION public.save_recipe(p_recipe_id bigint, p_mode text, p_data jsonb, p_change_description text, p_changed_by_name text, p_expected_major integer, p_expected_minor integer) TO authenticated;


--
-- Name: FUNCTION save_recipe_cellar_steps(p_recipe_id bigint, p_steps jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_recipe_cellar_steps(p_recipe_id bigint, p_steps jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_recipe_cellar_steps(p_recipe_id bigint, p_steps jsonb) TO service_role;
GRANT ALL ON FUNCTION public.save_recipe_cellar_steps(p_recipe_id bigint, p_steps jsonb) TO authenticated;


--
-- Name: FUNCTION save_recipe_ingredients(p_recipe_id bigint, p_lines jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.save_recipe_ingredients(p_recipe_id bigint, p_lines jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.save_recipe_ingredients(p_recipe_id bigint, p_lines jsonb) TO service_role;
GRANT ALL ON FUNCTION public.save_recipe_ingredients(p_recipe_id bigint, p_lines jsonb) TO authenticated;


--
-- Name: FUNCTION set_last_login(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_last_login() FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_last_login() TO service_role;
GRANT ALL ON FUNCTION public.set_last_login() TO authenticated;


--
-- Name: FUNCTION set_updated_at(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_updated_at() FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_updated_at() TO service_role;


--
-- Name: FUNCTION set_yeast_pitched_with_lots(p_batch_id bigint, p_pitched_on date, p_lots jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.set_yeast_pitched_with_lots(p_batch_id bigint, p_pitched_on date, p_lots jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.set_yeast_pitched_with_lots(p_batch_id bigint, p_pitched_on date, p_lots jsonb) TO service_role;
GRANT ALL ON FUNCTION public.set_yeast_pitched_with_lots(p_batch_id bigint, p_pitched_on date, p_lots jsonb) TO authenticated;


--
-- Name: FUNCTION snapshot_batch_cellar_steps(p_batch_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.snapshot_batch_cellar_steps(p_batch_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.snapshot_batch_cellar_steps(p_batch_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.snapshot_batch_cellar_steps(p_batch_id bigint) TO authenticated;


--
-- Name: FUNCTION snapshot_batch_ingredients(p_batch_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.snapshot_batch_ingredients(p_batch_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.snapshot_batch_ingredients(p_batch_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.snapshot_batch_ingredients(p_batch_id bigint) TO authenticated;


--
-- Name: FUNCTION snapshot_new_batch(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.snapshot_new_batch() FROM PUBLIC;
GRANT ALL ON FUNCTION public.snapshot_new_batch() TO service_role;


--
-- Name: FUNCTION split_batch(p_batch_id bigint, p_transferred_at timestamp with time zone, p_volume_hl numeric, p_from_tank_id bigint, p_destination text, p_recipe_id bigint, p_to_batch_id bigint, p_reason text, p_comment text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.split_batch(p_batch_id bigint, p_transferred_at timestamp with time zone, p_volume_hl numeric, p_from_tank_id bigint, p_destination text, p_recipe_id bigint, p_to_batch_id bigint, p_reason text, p_comment text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.split_batch(p_batch_id bigint, p_transferred_at timestamp with time zone, p_volume_hl numeric, p_from_tank_id bigint, p_destination text, p_recipe_id bigint, p_to_batch_id bigint, p_reason text, p_comment text) TO service_role;
GRANT ALL ON FUNCTION public.split_batch(p_batch_id bigint, p_transferred_at timestamp with time zone, p_volume_hl numeric, p_from_tank_id bigint, p_destination text, p_recipe_id bigint, p_to_batch_id bigint, p_reason text, p_comment text) TO authenticated;


--
-- Name: FUNCTION stock_movements_guard(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.stock_movements_guard() FROM PUBLIC;
GRANT ALL ON FUNCTION public.stock_movements_guard() TO service_role;


--
-- Name: FUNCTION supplier_order_contact(p_supplier text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.supplier_order_contact(p_supplier text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.supplier_order_contact(p_supplier text) TO service_role;
GRANT ALL ON FUNCTION public.supplier_order_contact(p_supplier text) TO authenticated;


--
-- Name: FUNCTION sync_batch_cellar_step_for_line(p_line_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.sync_batch_cellar_step_for_line(p_line_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.sync_batch_cellar_step_for_line(p_line_id bigint) TO service_role;


--
-- Name: FUNCTION sync_transport_filling(p_batch_hbt_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.sync_transport_filling(p_batch_hbt_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.sync_transport_filling(p_batch_hbt_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.sync_transport_filling(p_batch_hbt_id bigint) TO authenticated;


--
-- Name: TABLE fermentation_log_entry_tags; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.fermentation_log_entry_tags TO authenticated;
GRANT ALL ON TABLE public.fermentation_log_entry_tags TO service_role;
GRANT SELECT ON TABLE public.fermentation_log_entry_tags TO claude_reader;


--
-- Name: FUNCTION tag_log_entry_with_lots(p_entry_id bigint, p_tag_id bigint, p_step_id bigint, p_lots jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.tag_log_entry_with_lots(p_entry_id bigint, p_tag_id bigint, p_step_id bigint, p_lots jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.tag_log_entry_with_lots(p_entry_id bigint, p_tag_id bigint, p_step_id bigint, p_lots jsonb) TO service_role;
GRANT ALL ON FUNCTION public.tag_log_entry_with_lots(p_entry_id bigint, p_tag_id bigint, p_step_id bigint, p_lots jsonb) TO authenticated;


--
-- Name: TABLE batch_dosing_checks; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_dosing_checks TO authenticated;
GRANT ALL ON TABLE public.batch_dosing_checks TO service_role;
GRANT SELECT ON TABLE public.batch_dosing_checks TO claude_reader;


--
-- Name: FUNCTION tick_addition_with_lots(p_batch_id bigint, p_batch_ingredient_id bigint, p_batch_hbt_id bigint, p_lots jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.tick_addition_with_lots(p_batch_id bigint, p_batch_ingredient_id bigint, p_batch_hbt_id bigint, p_lots jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.tick_addition_with_lots(p_batch_id bigint, p_batch_ingredient_id bigint, p_batch_hbt_id bigint, p_lots jsonb) TO service_role;
GRANT ALL ON FUNCTION public.tick_addition_with_lots(p_batch_id bigint, p_batch_ingredient_id bigint, p_batch_hbt_id bigint, p_lots jsonb) TO authenticated;


--
-- Name: FUNCTION tolerance_value(p_text text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.tolerance_value(p_text text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.tolerance_value(p_text text) TO service_role;
GRANT ALL ON FUNCTION public.tolerance_value(p_text text) TO authenticated;
GRANT ALL ON FUNCTION public.tolerance_value(p_text text) TO claude_reader;


--
-- Name: FUNCTION trg_batch_hbts_transport(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.trg_batch_hbts_transport() FROM PUBLIC;
GRANT ALL ON FUNCTION public.trg_batch_hbts_transport() TO service_role;


--
-- Name: FUNCTION trg_hbt_readings_transport(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.trg_hbt_readings_transport() FROM PUBLIC;
GRANT ALL ON FUNCTION public.trg_hbt_readings_transport() TO service_role;


--
-- Name: FUNCTION trg_processing_sessions_transport(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.trg_processing_sessions_transport() FROM PUBLIC;
GRANT ALL ON FUNCTION public.trg_processing_sessions_transport() TO service_role;


--
-- Name: FUNCTION untag_log_entry_with_lots(p_entry_tag_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.untag_log_entry_with_lots(p_entry_tag_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.untag_log_entry_with_lots(p_entry_tag_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.untag_log_entry_with_lots(p_entry_tag_id bigint) TO authenticated;


--
-- Name: FUNCTION untick_addition_with_lots(p_check_id bigint); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.untick_addition_with_lots(p_check_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION public.untick_addition_with_lots(p_check_id bigint) TO service_role;
GRANT ALL ON FUNCTION public.untick_addition_with_lots(p_check_id bigint) TO authenticated;


--
-- Name: FUNCTION vital_settings_log(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.vital_settings_log() FROM PUBLIC;
GRANT ALL ON FUNCTION public.vital_settings_log() TO service_role;
GRANT ALL ON FUNCTION public.vital_settings_log() TO authenticated;


--
-- Name: FUNCTION vital_settings_stamp(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.vital_settings_stamp() FROM PUBLIC;
GRANT ALL ON FUNCTION public.vital_settings_stamp() TO service_role;
GRANT ALL ON FUNCTION public.vital_settings_stamp() TO authenticated;


--
-- Name: FUNCTION water_settings_log(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.water_settings_log() FROM PUBLIC;
GRANT ALL ON FUNCTION public.water_settings_log() TO service_role;


--
-- Name: FUNCTION water_settings_stamp(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.water_settings_stamp() FROM PUBLIC;
GRANT ALL ON FUNCTION public.water_settings_stamp() TO service_role;


--
-- Name: FUNCTION attendance(p_from date, p_to date); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.attendance(p_from date, p_to date) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.attendance(p_from date, p_to date) TO authenticated;
GRANT ALL ON FUNCTION sensory.attendance(p_from date, p_to date) TO service_role;


--
-- Name: FUNCTION beer_name(p_recipe_id bigint); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.beer_name(p_recipe_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.beer_name(p_recipe_id bigint) TO authenticated;
GRANT ALL ON FUNCTION sensory.beer_name(p_recipe_id bigint) TO service_role;
GRANT ALL ON FUNCTION sensory.beer_name(p_recipe_id bigint) TO claude_reader;


--
-- Name: FUNCTION delete_test(p_test_id bigint); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.delete_test(p_test_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.delete_test(p_test_id bigint) TO authenticated;
GRANT ALL ON FUNCTION sensory.delete_test(p_test_id bigint) TO service_role;


--
-- Name: FUNCTION import_test(p_test jsonb); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.import_test(p_test jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.import_test(p_test jsonb) TO authenticated;
GRANT ALL ON FUNCTION sensory.import_test(p_test jsonb) TO service_role;


--
-- Name: TABLE tests; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE sensory.tests TO authenticated;
GRANT ALL ON TABLE sensory.tests TO service_role;
GRANT SELECT ON TABLE sensory.tests TO claude_reader;


--
-- Name: FUNCTION is_test_open(p_test sensory.tests); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.is_test_open(p_test sensory.tests) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.is_test_open(p_test sensory.tests) TO authenticated;
GRANT ALL ON FUNCTION sensory.is_test_open(p_test sensory.tests) TO service_role;
GRANT ALL ON FUNCTION sensory.is_test_open(p_test sensory.tests) TO claude_reader;


--
-- Name: FUNCTION my_tests(p_closed boolean); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.my_tests(p_closed boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.my_tests(p_closed boolean) TO authenticated;
GRANT ALL ON FUNCTION sensory.my_tests(p_closed boolean) TO service_role;


--
-- Name: FUNCTION rating_json(p_rating_id bigint); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.rating_json(p_rating_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.rating_json(p_rating_id bigint) TO authenticated;
GRANT ALL ON FUNCTION sensory.rating_json(p_rating_id bigint) TO service_role;


--
-- Name: FUNCTION save_rating(p_sample_id bigint, p_rating jsonb, p_submit boolean); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.save_rating(p_sample_id bigint, p_rating jsonb, p_submit boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.save_rating(p_sample_id bigint, p_rating jsonb, p_submit boolean) TO authenticated;
GRANT ALL ON FUNCTION sensory.save_rating(p_sample_id bigint, p_rating jsonb, p_submit boolean) TO service_role;


--
-- Name: FUNCTION save_test(p_test jsonb, p_samples jsonb); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.save_test(p_test jsonb, p_samples jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.save_test(p_test jsonb, p_samples jsonb) TO authenticated;
GRANT ALL ON FUNCTION sensory.save_test(p_test jsonb, p_samples jsonb) TO service_role;


--
-- Name: FUNCTION test_results(p_test_id bigint); Type: ACL; Schema: sensory; Owner: -
--

REVOKE ALL ON FUNCTION sensory.test_results(p_test_id bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION sensory.test_results(p_test_id bigint) TO authenticated;
GRANT ALL ON FUNCTION sensory.test_results(p_test_id bigint) TO service_role;


--
-- Name: COLUMN access_tokens.id; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT SELECT(id) ON TABLE claude_connector.access_tokens TO claude_reader_login;


--
-- Name: COLUMN access_tokens.token_sha256; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT SELECT(token_sha256) ON TABLE claude_connector.access_tokens TO claude_reader_login;


--
-- Name: COLUMN access_tokens.revoked_at; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT SELECT(revoked_at) ON TABLE claude_connector.access_tokens TO claude_reader_login;


--
-- Name: COLUMN access_tokens.expires_at; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT SELECT(expires_at) ON TABLE claude_connector.access_tokens TO claude_reader_login;


--
-- Name: COLUMN query_log.token_id; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT INSERT(token_id) ON TABLE claude_connector.query_log TO claude_reader_login;


--
-- Name: COLUMN query_log.tool; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT INSERT(tool) ON TABLE claude_connector.query_log TO claude_reader_login;


--
-- Name: COLUMN query_log.arguments; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT INSERT(arguments) ON TABLE claude_connector.query_log TO claude_reader_login;


--
-- Name: COLUMN query_log.row_count; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT INSERT(row_count) ON TABLE claude_connector.query_log TO claude_reader_login;


--
-- Name: COLUMN query_log.duration_ms; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT INSERT(duration_ms) ON TABLE claude_connector.query_log TO claude_reader_login;


--
-- Name: COLUMN query_log.error; Type: ACL; Schema: claude_connector; Owner: -
--

GRANT INSERT(error) ON TABLE claude_connector.query_log TO claude_reader_login;


--
-- Name: TABLE batch_audit_log; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.batch_audit_log TO authenticated;
GRANT ALL ON TABLE public.batch_audit_log TO service_role;


--
-- Name: SEQUENCE batch_audit_log_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_audit_log_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_audit_log_id_seq TO service_role;


--
-- Name: TABLE batch_brew_comments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_brew_comments TO authenticated;
GRANT ALL ON TABLE public.batch_brew_comments TO service_role;
GRANT SELECT ON TABLE public.batch_brew_comments TO claude_reader;


--
-- Name: SEQUENCE batch_brew_comments_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_brew_comments_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_brew_comments_id_seq TO service_role;


--
-- Name: TABLE batch_brews; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_brews TO authenticated;
GRANT ALL ON TABLE public.batch_brews TO service_role;
GRANT SELECT ON TABLE public.batch_brews TO claude_reader;


--
-- Name: SEQUENCE batch_brews_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_brews_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_brews_id_seq TO service_role;


--
-- Name: SEQUENCE batch_cellar_steps_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_cellar_steps_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_cellar_steps_id_seq TO service_role;


--
-- Name: TABLE batch_documents; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_documents TO authenticated;
GRANT ALL ON TABLE public.batch_documents TO service_role;
GRANT SELECT ON TABLE public.batch_documents TO claude_reader;


--
-- Name: SEQUENCE batch_documents_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_documents_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_documents_id_seq TO service_role;


--
-- Name: SEQUENCE batch_dosing_checks_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_dosing_checks_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_dosing_checks_id_seq TO service_role;


--
-- Name: TABLE batch_hbts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_hbts TO authenticated;
GRANT ALL ON TABLE public.batch_hbts TO service_role;
GRANT SELECT ON TABLE public.batch_hbts TO claude_reader;


--
-- Name: SEQUENCE batch_hbts_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_hbts_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_hbts_id_seq TO service_role;


--
-- Name: TABLE batch_ingredient_dosings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_ingredient_dosings TO authenticated;
GRANT ALL ON TABLE public.batch_ingredient_dosings TO service_role;
GRANT SELECT ON TABLE public.batch_ingredient_dosings TO claude_reader;


--
-- Name: SEQUENCE batch_ingredient_dosings_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_ingredient_dosings_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_ingredient_dosings_id_seq TO service_role;


--
-- Name: TABLE batch_ingredients; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_ingredients TO authenticated;
GRANT ALL ON TABLE public.batch_ingredients TO service_role;
GRANT SELECT ON TABLE public.batch_ingredients TO claude_reader;


--
-- Name: SEQUENCE batch_ingredients_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_ingredients_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_ingredients_id_seq TO service_role;


--
-- Name: TABLE batch_nano_readings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_nano_readings TO authenticated;
GRANT ALL ON TABLE public.batch_nano_readings TO service_role;
GRANT SELECT ON TABLE public.batch_nano_readings TO claude_reader;


--
-- Name: SEQUENCE batch_nano_readings_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_nano_readings_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_nano_readings_id_seq TO service_role;


--
-- Name: TABLE batch_nano_runs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_nano_runs TO authenticated;
GRANT ALL ON TABLE public.batch_nano_runs TO service_role;
GRANT SELECT ON TABLE public.batch_nano_runs TO claude_reader;


--
-- Name: SEQUENCE batch_nano_runs_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_nano_runs_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_nano_runs_id_seq TO service_role;


--
-- Name: TABLE batch_transfers; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_transfers TO authenticated;
GRANT ALL ON TABLE public.batch_transfers TO service_role;
GRANT SELECT ON TABLE public.batch_transfers TO claude_reader;


--
-- Name: TABLE batches; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batches TO authenticated;
GRANT ALL ON TABLE public.batches TO service_role;
GRANT SELECT ON TABLE public.batches TO claude_reader;


--
-- Name: TABLE cellar_action_tags; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.cellar_action_tags TO authenticated;
GRANT ALL ON TABLE public.cellar_action_tags TO service_role;
GRANT SELECT ON TABLE public.cellar_action_tags TO claude_reader;


--
-- Name: TABLE fermentation_log_entries; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.fermentation_log_entries TO authenticated;
GRANT ALL ON TABLE public.fermentation_log_entries TO service_role;
GRANT SELECT ON TABLE public.fermentation_log_entries TO claude_reader;


--
-- Name: TABLE filling_sessions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.filling_sessions TO authenticated;
GRANT ALL ON TABLE public.filling_sessions TO service_role;
GRANT SELECT ON TABLE public.filling_sessions TO claude_reader;


--
-- Name: TABLE processing_sessions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.processing_sessions TO authenticated;
GRANT ALL ON TABLE public.processing_sessions TO service_role;
GRANT SELECT ON TABLE public.processing_sessions TO claude_reader;


--
-- Name: TABLE tanks; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.tanks TO authenticated;
GRANT ALL ON TABLE public.tanks TO service_role;
GRANT SELECT ON TABLE public.tanks TO claude_reader;


--
-- Name: TABLE batch_stages; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_stages TO authenticated;
GRANT ALL ON TABLE public.batch_stages TO service_role;
GRANT SELECT ON TABLE public.batch_stages TO claude_reader;


--
-- Name: TABLE batch_tank_moves; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_tank_moves TO authenticated;
GRANT ALL ON TABLE public.batch_tank_moves TO service_role;
GRANT SELECT ON TABLE public.batch_tank_moves TO claude_reader;


--
-- Name: SEQUENCE batch_tank_moves_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_tank_moves_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_tank_moves_id_seq TO service_role;


--
-- Name: SEQUENCE batch_transfers_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batch_transfers_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batch_transfers_id_seq TO service_role;


--
-- Name: TABLE filling_session_articles; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.filling_session_articles TO authenticated;
GRANT ALL ON TABLE public.filling_session_articles TO service_role;
GRANT SELECT ON TABLE public.filling_session_articles TO claude_reader;


--
-- Name: TABLE hbt_readings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.hbt_readings TO authenticated;
GRANT ALL ON TABLE public.hbt_readings TO service_role;
GRANT SELECT ON TABLE public.hbt_readings TO claude_reader;


--
-- Name: TABLE packaging_articles; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.packaging_articles TO authenticated;
GRANT ALL ON TABLE public.packaging_articles TO service_role;
GRANT SELECT ON TABLE public.packaging_articles TO claude_reader;


--
-- Name: TABLE recipes; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipes TO authenticated;
GRANT ALL ON TABLE public.recipes TO service_role;
GRANT SELECT ON TABLE public.recipes TO claude_reader;


--
-- Name: TABLE batch_volume_balance; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.batch_volume_balance TO authenticated;
GRANT ALL ON TABLE public.batch_volume_balance TO service_role;
GRANT SELECT ON TABLE public.batch_volume_balance TO claude_reader;


--
-- Name: SEQUENCE batches_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.batches_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.batches_id_seq TO service_role;


--
-- Name: TABLE brew_capacity; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.brew_capacity TO authenticated;
GRANT ALL ON TABLE public.brew_capacity TO service_role;
GRANT SELECT ON TABLE public.brew_capacity TO claude_reader;


--
-- Name: TABLE brew_planning; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.brew_planning TO authenticated;
GRANT ALL ON TABLE public.brew_planning TO service_role;
GRANT SELECT ON TABLE public.brew_planning TO claude_reader;


--
-- Name: TABLE brew_planning_history; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.brew_planning_history TO authenticated;
GRANT ALL ON TABLE public.brew_planning_history TO service_role;
GRANT SELECT ON TABLE public.brew_planning_history TO claude_reader;


--
-- Name: TABLE users; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.users TO authenticated;
GRANT ALL ON TABLE public.users TO service_role;


--
-- Name: TABLE brew_planning_history_detailed; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.brew_planning_history_detailed TO authenticated;
GRANT ALL ON TABLE public.brew_planning_history_detailed TO service_role;


--
-- Name: TABLE brew_planning_splits; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.brew_planning_splits TO authenticated;
GRANT ALL ON TABLE public.brew_planning_splits TO service_role;
GRANT SELECT ON TABLE public.brew_planning_splits TO claude_reader;


--
-- Name: TABLE breweries; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.breweries TO authenticated;
GRANT ALL ON TABLE public.breweries TO service_role;
GRANT SELECT ON TABLE public.breweries TO claude_reader;


--
-- Name: SEQUENCE breweries_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.breweries_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.breweries_id_seq TO service_role;


--
-- Name: SEQUENCE cellar_action_tags_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.cellar_action_tags_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.cellar_action_tags_id_seq TO service_role;


--
-- Name: TABLE cellar_plan_parts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.cellar_plan_parts TO authenticated;
GRANT ALL ON TABLE public.cellar_plan_parts TO service_role;
GRANT SELECT ON TABLE public.cellar_plan_parts TO claude_reader;


--
-- Name: SEQUENCE cellar_plan_parts_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.cellar_plan_parts_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.cellar_plan_parts_id_seq TO service_role;


--
-- Name: TABLE contacts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.contacts TO authenticated;
GRANT ALL ON TABLE public.contacts TO service_role;


--
-- Name: SEQUENCE contacts_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.contacts_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.contacts_id_seq TO service_role;


--
-- Name: TABLE contract_line_status; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.contract_line_status TO authenticated;
GRANT ALL ON TABLE public.contract_line_status TO service_role;
GRANT SELECT ON TABLE public.contract_line_status TO claude_reader;


--
-- Name: TABLE contract_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.contract_lines TO authenticated;
GRANT ALL ON TABLE public.contract_lines TO service_role;
GRANT SELECT ON TABLE public.contract_lines TO claude_reader;


--
-- Name: SEQUENCE contract_lines_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.contract_lines_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.contract_lines_id_seq TO service_role;


--
-- Name: TABLE contracts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.contracts TO authenticated;
GRANT ALL ON TABLE public.contracts TO service_role;
GRANT SELECT ON TABLE public.contracts TO claude_reader;


--
-- Name: SEQUENCE contracts_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.contracts_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.contracts_id_seq TO service_role;


--
-- Name: TABLE document_types; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.document_types TO authenticated;
GRANT ALL ON TABLE public.document_types TO service_role;
GRANT SELECT ON TABLE public.document_types TO claude_reader;


--
-- Name: TABLE edit_locks; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.edit_locks TO service_role;
GRANT SELECT ON TABLE public.edit_locks TO authenticated;


--
-- Name: TABLE email_log; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.email_log TO authenticated;
GRANT ALL ON TABLE public.email_log TO service_role;
GRANT SELECT ON TABLE public.email_log TO claude_reader;


--
-- Name: SEQUENCE email_log_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.email_log_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.email_log_id_seq TO service_role;


--
-- Name: SEQUENCE fermentation_log_entries_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.fermentation_log_entries_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.fermentation_log_entries_id_seq TO service_role;


--
-- Name: SEQUENCE fermentation_log_entry_tags_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.fermentation_log_entry_tags_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.fermentation_log_entry_tags_id_seq TO service_role;


--
-- Name: TABLE filling_measurements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.filling_measurements TO authenticated;
GRANT ALL ON TABLE public.filling_measurements TO service_role;
GRANT SELECT ON TABLE public.filling_measurements TO claude_reader;


--
-- Name: SEQUENCE filling_measurements_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.filling_measurements_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.filling_measurements_id_seq TO service_role;


--
-- Name: SEQUENCE filling_session_articles_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.filling_session_articles_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.filling_session_articles_id_seq TO service_role;


--
-- Name: TABLE filling_session_materials; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.filling_session_materials TO authenticated;
GRANT ALL ON TABLE public.filling_session_materials TO service_role;
GRANT SELECT ON TABLE public.filling_session_materials TO claude_reader;


--
-- Name: SEQUENCE filling_session_materials_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.filling_session_materials_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.filling_session_materials_id_seq TO service_role;


--
-- Name: SEQUENCE filling_sessions_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.filling_sessions_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.filling_sessions_id_seq TO service_role;


--
-- Name: SEQUENCE hbt_readings_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.hbt_readings_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.hbt_readings_id_seq TO service_role;


--
-- Name: TABLE ingredient_categories; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.ingredient_categories TO authenticated;
GRANT ALL ON TABLE public.ingredient_categories TO service_role;
GRANT SELECT ON TABLE public.ingredient_categories TO claude_reader;


--
-- Name: SEQUENCE ingredient_categories_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.ingredient_categories_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.ingredient_categories_id_seq TO service_role;


--
-- Name: TABLE ingredient_declarations; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.ingredient_declarations TO authenticated;
GRANT ALL ON TABLE public.ingredient_declarations TO service_role;
GRANT SELECT ON TABLE public.ingredient_declarations TO claude_reader;


--
-- Name: TABLE ingredient_documents; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.ingredient_documents TO authenticated;
GRANT ALL ON TABLE public.ingredient_documents TO service_role;
GRANT SELECT ON TABLE public.ingredient_documents TO claude_reader;


--
-- Name: SEQUENCE ingredient_documents_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.ingredient_documents_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.ingredient_documents_id_seq TO service_role;


--
-- Name: TABLE ingredient_revisions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.ingredient_revisions TO authenticated;
GRANT ALL ON TABLE public.ingredient_revisions TO service_role;
GRANT SELECT ON TABLE public.ingredient_revisions TO claude_reader;


--
-- Name: SEQUENCE ingredient_revisions_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.ingredient_revisions_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.ingredient_revisions_id_seq TO service_role;


--
-- Name: TABLE recipe_ingredients; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_ingredients TO authenticated;
GRANT ALL ON TABLE public.recipe_ingredients TO service_role;
GRANT SELECT ON TABLE public.recipe_ingredients TO claude_reader;


--
-- Name: TABLE ingredient_usage_counts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.ingredient_usage_counts TO authenticated;
GRANT ALL ON TABLE public.ingredient_usage_counts TO service_role;
GRANT SELECT ON TABLE public.ingredient_usage_counts TO claude_reader;


--
-- Name: TABLE ingredients; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.ingredients TO authenticated;
GRANT ALL ON TABLE public.ingredients TO service_role;
GRANT SELECT ON TABLE public.ingredients TO claude_reader;


--
-- Name: TABLE lots; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lots TO authenticated;
GRANT ALL ON TABLE public.lots TO service_role;
GRANT SELECT ON TABLE public.lots TO claude_reader;


--
-- Name: TABLE ingredient_version_drift; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.ingredient_version_drift TO authenticated;
GRANT ALL ON TABLE public.ingredient_version_drift TO service_role;
GRANT SELECT ON TABLE public.ingredient_version_drift TO claude_reader;


--
-- Name: SEQUENCE ingredients_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.ingredients_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.ingredients_id_seq TO service_role;


--
-- Name: TABLE inventory_audit_log; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.inventory_audit_log TO service_role;
GRANT SELECT ON TABLE public.inventory_audit_log TO authenticated;


--
-- Name: SEQUENCE inventory_audit_log_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.inventory_audit_log_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.inventory_audit_log_id_seq TO service_role;


--
-- Name: TABLE lab_hbt_decisions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.lab_hbt_decisions TO authenticated;
GRANT ALL ON TABLE public.lab_hbt_decisions TO service_role;
GRANT SELECT ON TABLE public.lab_hbt_decisions TO claude_reader;


--
-- Name: SEQUENCE lab_hbt_decisions_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_hbt_decisions_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_hbt_decisions_id_seq TO service_role;


--
-- Name: TABLE lab_micro_plates; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_micro_plates TO authenticated;
GRANT ALL ON TABLE public.lab_micro_plates TO service_role;
GRANT SELECT ON TABLE public.lab_micro_plates TO claude_reader;


--
-- Name: SEQUENCE lab_micro_plates_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_micro_plates_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_micro_plates_id_seq TO service_role;


--
-- Name: TABLE lab_micro_rounds; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_micro_rounds TO authenticated;
GRANT ALL ON TABLE public.lab_micro_rounds TO service_role;
GRANT SELECT ON TABLE public.lab_micro_rounds TO claude_reader;


--
-- Name: SEQUENCE lab_micro_rounds_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_micro_rounds_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_micro_rounds_id_seq TO service_role;


--
-- Name: TABLE lab_parameters; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_parameters TO authenticated;
GRANT ALL ON TABLE public.lab_parameters TO service_role;
GRANT SELECT ON TABLE public.lab_parameters TO claude_reader;


--
-- Name: SEQUENCE lab_parameters_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_parameters_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_parameters_id_seq TO service_role;


--
-- Name: TABLE lab_request_parameters; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_request_parameters TO authenticated;
GRANT ALL ON TABLE public.lab_request_parameters TO service_role;
GRANT SELECT ON TABLE public.lab_request_parameters TO claude_reader;


--
-- Name: TABLE lab_requests; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_requests TO authenticated;
GRANT ALL ON TABLE public.lab_requests TO service_role;
GRANT SELECT ON TABLE public.lab_requests TO claude_reader;


--
-- Name: SEQUENCE lab_requests_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_requests_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_requests_id_seq TO service_role;


--
-- Name: TABLE lab_results; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_results TO authenticated;
GRANT ALL ON TABLE public.lab_results TO service_role;
GRANT SELECT ON TABLE public.lab_results TO claude_reader;


--
-- Name: SEQUENCE lab_results_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_results_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_results_id_seq TO service_role;


--
-- Name: TABLE lab_sample_type_parameters; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_sample_type_parameters TO authenticated;
GRANT ALL ON TABLE public.lab_sample_type_parameters TO service_role;
GRANT SELECT ON TABLE public.lab_sample_type_parameters TO claude_reader;


--
-- Name: TABLE lab_sample_types; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_sample_types TO authenticated;
GRANT ALL ON TABLE public.lab_sample_types TO service_role;
GRANT SELECT ON TABLE public.lab_sample_types TO claude_reader;


--
-- Name: TABLE lab_samples; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_samples TO authenticated;
GRANT ALL ON TABLE public.lab_samples TO service_role;
GRANT SELECT ON TABLE public.lab_samples TO claude_reader;


--
-- Name: SEQUENCE lab_samples_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_samples_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_samples_id_seq TO service_role;


--
-- Name: TABLE lab_spec_rules; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_spec_rules TO authenticated;
GRANT ALL ON TABLE public.lab_spec_rules TO service_role;
GRANT SELECT ON TABLE public.lab_spec_rules TO claude_reader;


--
-- Name: TABLE lab_spec_rules_history; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.lab_spec_rules_history TO authenticated;
GRANT ALL ON TABLE public.lab_spec_rules_history TO service_role;
GRANT SELECT ON TABLE public.lab_spec_rules_history TO claude_reader;


--
-- Name: SEQUENCE lab_spec_rules_history_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_spec_rules_history_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_spec_rules_history_id_seq TO service_role;


--
-- Name: SEQUENCE lab_spec_rules_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_spec_rules_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_spec_rules_id_seq TO service_role;


--
-- Name: TABLE lab_spec_versions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lab_spec_versions TO authenticated;
GRANT ALL ON TABLE public.lab_spec_versions TO service_role;


--
-- Name: SEQUENCE lab_spec_versions_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lab_spec_versions_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lab_spec_versions_id_seq TO service_role;


--
-- Name: TABLE stock_movements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.stock_movements TO authenticated;
GRANT ALL ON TABLE public.stock_movements TO service_role;
GRANT SELECT ON TABLE public.stock_movements TO claude_reader;


--
-- Name: TABLE lot_balances; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.lot_balances TO authenticated;
GRANT ALL ON TABLE public.lot_balances TO service_role;
GRANT SELECT ON TABLE public.lot_balances TO claude_reader;


--
-- Name: SEQUENCE lots_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.lots_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.lots_id_seq TO service_role;


--
-- Name: TABLE order_email_templates; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.order_email_templates TO authenticated;
GRANT ALL ON TABLE public.order_email_templates TO service_role;
GRANT SELECT ON TABLE public.order_email_templates TO claude_reader;


--
-- Name: TABLE packaging_article_materials; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.packaging_article_materials TO authenticated;
GRANT ALL ON TABLE public.packaging_article_materials TO service_role;
GRANT SELECT ON TABLE public.packaging_article_materials TO claude_reader;


--
-- Name: SEQUENCE packaging_article_materials_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.packaging_article_materials_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.packaging_article_materials_id_seq TO service_role;


--
-- Name: SEQUENCE packaging_articles_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.packaging_articles_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.packaging_articles_id_seq TO service_role;


--
-- Name: TABLE packaging_materials; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.packaging_materials TO authenticated;
GRANT ALL ON TABLE public.packaging_materials TO service_role;
GRANT SELECT ON TABLE public.packaging_materials TO claude_reader;


--
-- Name: SEQUENCE packaging_materials_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.packaging_materials_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.packaging_materials_id_seq TO service_role;


--
-- Name: TABLE permission_modules; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.permission_modules TO authenticated;
GRANT ALL ON TABLE public.permission_modules TO service_role;
GRANT SELECT ON TABLE public.permission_modules TO claude_reader;


--
-- Name: TABLE processing_comments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.processing_comments TO authenticated;
GRANT ALL ON TABLE public.processing_comments TO service_role;
GRANT SELECT ON TABLE public.processing_comments TO claude_reader;


--
-- Name: SEQUENCE processing_comments_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.processing_comments_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.processing_comments_id_seq TO service_role;


--
-- Name: SEQUENCE processing_sessions_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.processing_sessions_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.processing_sessions_id_seq TO service_role;


--
-- Name: TABLE product_articles; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.product_articles TO authenticated;
GRANT ALL ON TABLE public.product_articles TO service_role;
GRANT SELECT ON TABLE public.product_articles TO claude_reader;


--
-- Name: SEQUENCE product_articles_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.product_articles_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.product_articles_id_seq TO service_role;


--
-- Name: TABLE product_sheet_revisions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.product_sheet_revisions TO authenticated;
GRANT ALL ON TABLE public.product_sheet_revisions TO service_role;
GRANT SELECT ON TABLE public.product_sheet_revisions TO claude_reader;


--
-- Name: SEQUENCE product_sheet_revisions_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.product_sheet_revisions_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.product_sheet_revisions_id_seq TO service_role;


--
-- Name: TABLE product_sheets; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.product_sheets TO authenticated;
GRANT ALL ON TABLE public.product_sheets TO service_role;
GRANT SELECT ON TABLE public.product_sheets TO claude_reader;


--
-- Name: TABLE product_sheet_status; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.product_sheet_status TO authenticated;
GRANT ALL ON TABLE public.product_sheet_status TO service_role;
GRANT SELECT ON TABLE public.product_sheet_status TO claude_reader;


--
-- Name: SEQUENCE product_sheets_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.product_sheets_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.product_sheets_id_seq TO service_role;


--
-- Name: TABLE products; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.products TO authenticated;
GRANT ALL ON TABLE public.products TO service_role;
GRANT SELECT ON TABLE public.products TO claude_reader;


--
-- Name: SEQUENCE products_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.products_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.products_id_seq TO service_role;


--
-- Name: TABLE purchase_order_line_status; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.purchase_order_line_status TO authenticated;
GRANT ALL ON TABLE public.purchase_order_line_status TO service_role;
GRANT SELECT ON TABLE public.purchase_order_line_status TO claude_reader;


--
-- Name: TABLE purchase_order_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.purchase_order_lines TO authenticated;
GRANT ALL ON TABLE public.purchase_order_lines TO service_role;
GRANT SELECT ON TABLE public.purchase_order_lines TO claude_reader;


--
-- Name: SEQUENCE purchase_order_lines_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.purchase_order_lines_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.purchase_order_lines_id_seq TO service_role;


--
-- Name: TABLE purchase_order_status; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.purchase_order_status TO authenticated;
GRANT ALL ON TABLE public.purchase_order_status TO service_role;
GRANT SELECT ON TABLE public.purchase_order_status TO claude_reader;


--
-- Name: TABLE purchase_orders; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.purchase_orders TO authenticated;
GRANT ALL ON TABLE public.purchase_orders TO service_role;
GRANT SELECT ON TABLE public.purchase_orders TO claude_reader;


--
-- Name: SEQUENCE purchase_orders_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.purchase_orders_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.purchase_orders_id_seq TO service_role;


--
-- Name: TABLE recipe_brewing_specs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_brewing_specs TO authenticated;
GRANT ALL ON TABLE public.recipe_brewing_specs TO service_role;
GRANT SELECT ON TABLE public.recipe_brewing_specs TO claude_reader;


--
-- Name: TABLE recipe_cellar_steps; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_cellar_steps TO authenticated;
GRANT ALL ON TABLE public.recipe_cellar_steps TO service_role;
GRANT SELECT ON TABLE public.recipe_cellar_steps TO claude_reader;


--
-- Name: SEQUENCE recipe_cellar_steps_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.recipe_cellar_steps_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.recipe_cellar_steps_id_seq TO service_role;


--
-- Name: TABLE recipe_comments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_comments TO authenticated;
GRANT ALL ON TABLE public.recipe_comments TO service_role;
GRANT SELECT ON TABLE public.recipe_comments TO claude_reader;


--
-- Name: TABLE recipe_costs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_costs TO authenticated;
GRANT ALL ON TABLE public.recipe_costs TO service_role;
GRANT SELECT ON TABLE public.recipe_costs TO claude_reader;


--
-- Name: TABLE recipe_default_products; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_default_products TO authenticated;
GRANT ALL ON TABLE public.recipe_default_products TO service_role;
GRANT SELECT ON TABLE public.recipe_default_products TO claude_reader;


--
-- Name: TABLE recipe_fermentation; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_fermentation TO authenticated;
GRANT ALL ON TABLE public.recipe_fermentation TO service_role;
GRANT SELECT ON TABLE public.recipe_fermentation TO claude_reader;


--
-- Name: SEQUENCE recipe_ingredients_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.recipe_ingredients_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.recipe_ingredients_id_seq TO service_role;


--
-- Name: TABLE recipe_packaging; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_packaging TO authenticated;
GRANT ALL ON TABLE public.recipe_packaging TO service_role;
GRANT SELECT ON TABLE public.recipe_packaging TO claude_reader;


--
-- Name: TABLE recipe_process_steps; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_process_steps TO authenticated;
GRANT ALL ON TABLE public.recipe_process_steps TO service_role;
GRANT SELECT ON TABLE public.recipe_process_steps TO claude_reader;


--
-- Name: TABLE recipe_revisions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_revisions TO authenticated;
GRANT ALL ON TABLE public.recipe_revisions TO service_role;
GRANT SELECT ON TABLE public.recipe_revisions TO claude_reader;


--
-- Name: SEQUENCE recipe_revisions_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.recipe_revisions_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.recipe_revisions_id_seq TO service_role;


--
-- Name: TABLE recipe_specs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_specs TO authenticated;
GRANT ALL ON TABLE public.recipe_specs TO service_role;
GRANT SELECT ON TABLE public.recipe_specs TO claude_reader;


--
-- Name: TABLE recipe_vital_checks; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE ON TABLE public.recipe_vital_checks TO authenticated;
GRANT ALL ON TABLE public.recipe_vital_checks TO service_role;
GRANT SELECT ON TABLE public.recipe_vital_checks TO claude_reader;


--
-- Name: SEQUENCE recipe_vital_checks_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.recipe_vital_checks_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.recipe_vital_checks_id_seq TO service_role;


--
-- Name: TABLE recipe_water; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.recipe_water TO authenticated;
GRANT ALL ON TABLE public.recipe_water TO service_role;
GRANT SELECT ON TABLE public.recipe_water TO claude_reader;


--
-- Name: SEQUENCE recipes_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.recipes_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.recipes_id_seq TO service_role;


--
-- Name: TABLE role_permissions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.role_permissions TO authenticated;
GRANT ALL ON TABLE public.role_permissions TO service_role;
GRANT SELECT ON TABLE public.role_permissions TO claude_reader;


--
-- Name: TABLE roles; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.roles TO authenticated;
GRANT ALL ON TABLE public.roles TO service_role;
GRANT SELECT ON TABLE public.roles TO claude_reader;


--
-- Name: SEQUENCE roles_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.roles_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.roles_id_seq TO service_role;


--
-- Name: SEQUENCE stock_movements_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.stock_movements_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.stock_movements_id_seq TO service_role;


--
-- Name: TABLE suppliers; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.suppliers TO authenticated;
GRANT ALL ON TABLE public.suppliers TO service_role;
GRANT SELECT ON TABLE public.suppliers TO claude_reader;


--
-- Name: SEQUENCE suppliers_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.suppliers_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.suppliers_id_seq TO service_role;


--
-- Name: SEQUENCE tanks_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.tanks_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.tanks_id_seq TO service_role;


--
-- Name: TABLE units; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.units TO authenticated;
GRANT ALL ON TABLE public.units TO service_role;
GRANT SELECT ON TABLE public.units TO claude_reader;


--
-- Name: TABLE vital_reference_doses; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,UPDATE ON TABLE public.vital_reference_doses TO authenticated;
GRANT ALL ON TABLE public.vital_reference_doses TO service_role;
GRANT SELECT ON TABLE public.vital_reference_doses TO claude_reader;


--
-- Name: TABLE vital_settings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,UPDATE ON TABLE public.vital_settings TO authenticated;
GRANT ALL ON TABLE public.vital_settings TO service_role;
GRANT SELECT ON TABLE public.vital_settings TO claude_reader;


--
-- Name: TABLE vital_settings_history; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.vital_settings_history TO authenticated;
GRANT ALL ON TABLE public.vital_settings_history TO service_role;
GRANT SELECT ON TABLE public.vital_settings_history TO claude_reader;


--
-- Name: SEQUENCE vital_settings_history_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.vital_settings_history_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.vital_settings_history_id_seq TO service_role;


--
-- Name: TABLE water_settings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.water_settings TO authenticated;
GRANT ALL ON TABLE public.water_settings TO service_role;
GRANT SELECT ON TABLE public.water_settings TO claude_reader;


--
-- Name: TABLE water_settings_history; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.water_settings_history TO authenticated;
GRANT ALL ON TABLE public.water_settings_history TO service_role;
GRANT SELECT ON TABLE public.water_settings_history TO claude_reader;


--
-- Name: SEQUENCE water_settings_history_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,USAGE ON SEQUENCE public.water_settings_history_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.water_settings_history_id_seq TO service_role;


--
-- Name: TABLE aroma_links; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE sensory.aroma_links TO authenticated;
GRANT ALL ON TABLE sensory.aroma_links TO service_role;
GRANT SELECT ON TABLE sensory.aroma_links TO claude_reader;


--
-- Name: TABLE aromas; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE sensory.aromas TO authenticated;
GRANT ALL ON TABLE sensory.aromas TO service_role;
GRANT SELECT ON TABLE sensory.aromas TO claude_reader;


--
-- Name: TABLE attributes; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT ON TABLE sensory.attributes TO authenticated;
GRANT ALL ON TABLE sensory.attributes TO service_role;
GRANT SELECT ON TABLE sensory.attributes TO claude_reader;


--
-- Name: TABLE samples; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE sensory.samples TO authenticated;
GRANT ALL ON TABLE sensory.samples TO service_role;
GRANT SELECT ON TABLE sensory.samples TO claude_reader;


--
-- Name: TABLE taste_profiles; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE sensory.taste_profiles TO authenticated;
GRANT ALL ON TABLE sensory.taste_profiles TO service_role;
GRANT SELECT ON TABLE sensory.taste_profiles TO claude_reader;


--
-- Name: TABLE filled_samples; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT ON TABLE sensory.filled_samples TO authenticated;
GRANT SELECT ON TABLE sensory.filled_samples TO service_role;
GRANT SELECT ON TABLE sensory.filled_samples TO claude_reader;


--
-- Name: TABLE programs; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE sensory.programs TO authenticated;
GRANT ALL ON TABLE sensory.programs TO service_role;
GRANT SELECT ON TABLE sensory.programs TO claude_reader;


--
-- Name: TABLE rating_aromas; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT ON TABLE sensory.rating_aromas TO authenticated;
GRANT ALL ON TABLE sensory.rating_aromas TO service_role;
GRANT SELECT ON TABLE sensory.rating_aromas TO claude_reader;


--
-- Name: TABLE rating_aspects; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT ON TABLE sensory.rating_aspects TO authenticated;
GRANT ALL ON TABLE sensory.rating_aspects TO service_role;
GRANT SELECT ON TABLE sensory.rating_aspects TO claude_reader;


--
-- Name: TABLE rating_attributes; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT ON TABLE sensory.rating_attributes TO authenticated;
GRANT ALL ON TABLE sensory.rating_attributes TO service_role;
GRANT SELECT ON TABLE sensory.rating_attributes TO claude_reader;


--
-- Name: TABLE ratings; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT ON TABLE sensory.ratings TO authenticated;
GRANT ALL ON TABLE sensory.ratings TO service_role;


--
-- Name: COLUMN ratings.id; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT(id) ON TABLE sensory.ratings TO claude_reader;


--
-- Name: COLUMN ratings.sample_id; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT(sample_id) ON TABLE sensory.ratings TO claude_reader;


--
-- Name: COLUMN ratings.submitted_at; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT(submitted_at) ON TABLE sensory.ratings TO claude_reader;


--
-- Name: COLUMN ratings.is_excluded; Type: ACL; Schema: sensory; Owner: -
--

GRANT UPDATE(is_excluded) ON TABLE sensory.ratings TO authenticated;
GRANT SELECT(is_excluded) ON TABLE sensory.ratings TO claude_reader;


--
-- Name: COLUMN ratings.created_at; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT(created_at) ON TABLE sensory.ratings TO claude_reader;


--
-- Name: COLUMN ratings.updated_at; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT(updated_at) ON TABLE sensory.ratings TO claude_reader;


--
-- Name: TABLE recipe_profiles; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT ON TABLE sensory.recipe_profiles TO authenticated;
GRANT SELECT ON TABLE sensory.recipe_profiles TO service_role;
GRANT SELECT ON TABLE sensory.recipe_profiles TO claude_reader;


--
-- Name: TABLE sample_results; Type: ACL; Schema: sensory; Owner: -
--

GRANT SELECT ON TABLE sensory.sample_results TO authenticated;
GRANT SELECT ON TABLE sensory.sample_results TO service_role;
GRANT SELECT ON TABLE sensory.sample_results TO claude_reader;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT SELECT,USAGE ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT SELECT,INSERT,DELETE,UPDATE ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT SELECT ON TABLES TO claude_reader;


--
-- PostgreSQL database dump complete
--


