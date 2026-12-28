-- Lab module step 9: Lab releases or blocks an HBT (Jaap, 28-12-2026).
--
-- * lab_hbt_decisions: every release, block and withdrawal of an HBT, append
--   only. The newest row is the HBT's state: released / blocked; withdrawn or
--   no row = waiting for Lab. Written only through lab_hbt_decide().
-- * Lab takes over "Mark as released" on Processing: batch_hbts.released_at /
--   released_by follow Lab's release (so batch_stages.hbts_released and the
--   batch tiles keep working) and can no longer be set by hand.
-- * A blocked HBT cannot start a filling session: filling_sessions refuses a
--   new session on it, or a session moved to it. Filling does not wait for a
--   release (most HBTs are filled before Lab is done).
-- * A micro result out of spec only warns (shown in the app); Lab decides.
-- Additive: one new table, three functions, two triggers.

create table public.lab_hbt_decisions (
  id bigint generated always as identity primary key,
  batch_id bigint not null,
  batch_hbt_id bigint not null,
  decision text not null check (decision in ('released', 'blocked', 'withdrawn')),
  reason text,
  decided_at timestamptz not null default now(),
  decided_by uuid not null default auth.uid() references public.users(id),
  foreign key (batch_hbt_id, batch_id) references public.batch_hbts(id, batch_id) on delete cascade,
  check (decision = 'released' or nullif(btrim(reason), '') is not null)
);
create index lab_hbt_decisions_hbt_idx on public.lab_hbt_decisions (batch_hbt_id, id);
create index lab_hbt_decisions_batch_idx on public.lab_hbt_decisions (batch_id);

comment on table public.lab_hbt_decisions is
  'Lab release / block of an HBT, append only; the newest row per HBT is its state (withdrawn = waiting). Written by lab_hbt_decide().';

-- The HBT's state: released, blocked or waiting.
create or replace function public.lab_hbt_state(p_batch_hbt_id bigint)
returns text
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce((
    select case when d.decision = 'withdrawn' then 'waiting' else d.decision end
    from public.lab_hbt_decisions d
    where d.batch_hbt_id = p_batch_hbt_id
    order by d.id desc
    limit 1), 'waiting');
$$;
revoke execute on function public.lab_hbt_state(bigint) from public, anon;
grant execute on function public.lab_hbt_state(bigint) to authenticated;

-- Release, block or withdraw (back to waiting). A block and a withdrawal need
-- a reason, and so does a release of a blocked HBT. Returns the decision id.
create or replace function public.lab_hbt_decide(p_batch_hbt_id bigint, p_decision text, p_reason text default null)
returns bigint
language plpgsql
security definer
set search_path = public, pg_temp
as $$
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
revoke execute on function public.lab_hbt_decide(bigint, text, text) from public, anon;
grant execute on function public.lab_hbt_decide(bigint, text, text) to authenticated;

-- batch_hbts: released_at / released_by only through lab_hbt_decide(). A new
-- HBT row starts unreleased (an undone delete comes back without its
-- decisions, which the delete removed).
create or replace function public.batch_hbts_release_guard()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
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
revoke execute on function public.batch_hbts_release_guard() from public, anon;
grant execute on function public.batch_hbts_release_guard() to authenticated;

create trigger trg_batch_hbts_release_guard
  before insert or update of released_at, released_by on public.batch_hbts
  for each row execute function public.batch_hbts_release_guard();

-- filling_sessions: no new session on a blocked HBT, and no session moved to one.
create or replace function public.filling_sessions_block_check()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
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
revoke execute on function public.filling_sessions_block_check() from public, anon;
grant execute on function public.filling_sessions_block_check() to authenticated;

create trigger trg_filling_sessions_block_check
  before insert or update of batch_hbt_id on public.filling_sessions
  for each row execute function public.filling_sessions_block_check();

-- Audit and access
create trigger trg_lab_hbt_decisions_audit
  after insert or update or delete on public.lab_hbt_decisions
  for each row execute function public.log_batch_change();

alter table public.lab_hbt_decisions enable row level security;
create policy lab_hbt_decisions_select on public.lab_hbt_decisions for select to authenticated
  using ((select public.can_view('lab')) or (select public.can_view('batches')));
-- no insert / update / delete policies: written by lab_hbt_decide() only, never changed
revoke all on public.lab_hbt_decisions from anon;
revoke insert, update, delete, truncate on public.lab_hbt_decisions from authenticated;
