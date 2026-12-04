-- Edit locks: one person edits a recipe or ingredient at a time.
--
-- A lock is held per recipe_group_id / ingredient_group_id (so it survives a
-- major save that creates a new version id). The editor claims it on open,
-- renews it every minute while open and releases it on leave; a lock that is
-- not renewed for 10 minutes expires (closed tab, laptop asleep). Others see
-- the Edit button disabled with "<name> is editing since <time>". An admin can
-- take a lock over. save_recipe()'s version check stays as the backstop.
--
-- People data (who is editing): no access for claude_reader. All writes go
-- through the functions below (security definer); the table itself has no
-- write policies.

create table if not exists public.edit_locks (
  entity_type text not null check (entity_type in ('recipe', 'ingredient')),
  entity_key uuid not null,
  user_id uuid not null references public.users(id) on delete cascade,
  locked_at timestamptz not null default now(),
  heartbeat_at timestamptz not null default now(),
  primary key (entity_type, entity_key)
);

alter table public.edit_locks enable row level security;

drop policy if exists edit_locks_select on public.edit_locks;
create policy edit_locks_select on public.edit_locks for select to authenticated
  using ((select can_view(case entity_type when 'recipe' then 'recipes' else 'ingredients' end)));

revoke all on public.edit_locks from public, anon, authenticated;
grant select on public.edit_locks to authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'claude_reader') then
    execute 'revoke all on public.edit_locks from claude_reader';
  end if;
end $$;

-- Lock lifetime without a renewal.
create or replace function public.edit_lock_ttl()
returns interval language sql immutable as $$ select interval '10 minutes' $$;

revoke execute on function public.edit_lock_ttl() from public, anon;
grant execute on function public.edit_lock_ttl() to authenticated;

create or replace function public.edit_lock_module(p_type text)
returns text language sql immutable as $$
  select case p_type when 'recipe' then 'recipes' when 'ingredient' then 'ingredients' end
$$;

revoke execute on function public.edit_lock_module(text) from public, anon;
grant execute on function public.edit_lock_module(text) to authenticated;

-- Claim (or re-claim) the lock. Returns
--   { acquired: true }                                     the caller holds it now
--   { acquired: true, took_over_from: name }               admin take-over
--   { acquired: false, holder: name, since: timestamptz, can_take_over: bool }
create or replace function public.acquire_edit_lock(p_type text, p_key uuid, p_take_over boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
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

-- Renew while editing. false = the caller no longer holds the lock (taken over).
create or replace function public.renew_edit_lock(p_type text, p_key uuid)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  update public.edit_locks set heartbeat_at = now()
  where entity_type = p_type and entity_key = p_key and user_id = auth.uid();
  return found;
end;
$$;

-- Release on leaving the editor (only the caller's own lock).
create or replace function public.release_edit_lock(p_type text, p_key uuid)
returns void
language sql
security definer
set search_path = public, pg_temp
as $$
  delete from public.edit_locks
  where entity_type = p_type and entity_key = p_key and user_id = auth.uid();
$$;

-- Current (not expired) locks of one type, with the holder's name, for the
-- overview pages. Only for users who may view that module.
create or replace function public.list_edit_locks(p_type text)
returns table (entity_key uuid, holder text, since timestamptz, is_mine boolean)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select l.entity_key, u.name, l.locked_at, l.user_id = auth.uid()
  from public.edit_locks l
  join public.users u on u.id = l.user_id
  where l.entity_type = p_type
    and l.heartbeat_at >= now() - edit_lock_ttl()
    and can_view(edit_lock_module(p_type));
$$;

revoke execute on function public.acquire_edit_lock(text, uuid, boolean) from public, anon;
revoke execute on function public.renew_edit_lock(text, uuid) from public, anon;
revoke execute on function public.release_edit_lock(text, uuid) from public, anon;
revoke execute on function public.list_edit_locks(text) from public, anon;
grant execute on function public.acquire_edit_lock(text, uuid, boolean) to authenticated;
grant execute on function public.renew_edit_lock(text, uuid) to authenticated;
grant execute on function public.release_edit_lock(text, uuid) to authenticated;
grant execute on function public.list_edit_locks(text) to authenticated;
