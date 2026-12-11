-- Transport tank on Processing (Jaap, 11-12-2026)
--
-- Beer that goes into a transport tank is processed straight into that tank,
-- not through an HBT. On Processing it is a separate choice next to the HBTs
-- (same readings and Release). A transport tank is a `tanks` row of type 'hbt'
-- with `transport_article_id` set: that article is what the filling report
-- books for it. TT60 is our own tank (Jopenkerk); TTxx is an external tank
-- whose number is not known up front (max 240 hl).
--
-- The filling session of a transport tank is made and kept up to date by the
-- database from the Processing readings:
--   * volume       = end value (last reading with a level) on Processing
--   * filling date = processing date of the end reading's session
--   * package      = 'tank', HBT finished = true
--   * filling report article = the tank's transport article,
--     count = volume in litres / litres per unit
-- No end value (yet) or the fill deleted = no filling session.

-- ------------------------------------------------------------ tanks
alter table public.tanks
  add column transport_article_id bigint references public.packaging_articles(id);

comment on column public.tanks.transport_article_id is
  'Set = transport tank: processed into directly (not through an HBT); the filling session and its filling report line (this article) are made from Processing.';

insert into public.packaging_articles (code, name, package_format, liters_per_unit, sort_order, is_active)
values ('tank_external', 'Tank beer external (TTxx)', 'tank', 100, 191, true);

update public.tanks
   set transport_article_id = (select id from public.packaging_articles where code = 'tank_jopenkerk'),
       is_active = true
 where code = 'TT60';

insert into public.tanks (code, tank_type, number, location, volume_hl, is_active, transport_article_id)
values ('TTxx', 'hbt', 99, 'wp', 240, true,
        (select id from public.packaging_articles where code = 'tank_external'));

-- ------------------------------------------------------------ sync
create or replace function public.sync_transport_filling(p_batch_hbt_id bigint)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
$fn$;

comment on function public.sync_transport_filling(bigint) is
  'Makes / updates / removes the filling session (and filling report line) of a fill on a transport tank from its Processing readings.';

revoke execute on function public.sync_transport_filling(bigint) from public, anon;
grant execute on function public.sync_transport_filling(bigint) to authenticated;

-- readings: insert / update / delete
create or replace function public.trg_hbt_readings_transport()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
begin
  if tg_op <> 'INSERT' then perform public.sync_transport_filling(old.batch_hbt_id); end if;
  if tg_op <> 'DELETE' and (tg_op = 'INSERT' or new.batch_hbt_id <> old.batch_hbt_id) then
    perform public.sync_transport_filling(new.batch_hbt_id);
  end if;
  return null;
end;
$fn$;

create trigger trg_hbt_readings_transport
  after insert or update of level_hl, sort_order, processing_session_id, batch_hbt_id or delete on public.hbt_readings
  for each row execute function public.trg_hbt_readings_transport();

-- the fill: another tank, or deleted (the filling session would otherwise stay
-- behind without its HBT: filling_sessions_hbt_fkey is ON DELETE SET NULL)
create or replace function public.trg_batch_hbts_transport()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
begin
  if exists (select 1 from public.tanks where id = old.tank_id and transport_article_id is not null)
     and (tg_op = 'DELETE' or not exists (select 1 from public.tanks where id = new.tank_id and transport_article_id is not null)) then
    delete from public.filling_sessions where batch_hbt_id = old.id and package_format = 'tank';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  perform public.sync_transport_filling(new.id);
  return new;
end;
$fn$;

create trigger trg_batch_hbts_transport_delete
  before delete on public.batch_hbts
  for each row execute function public.trg_batch_hbts_transport();

create trigger trg_batch_hbts_transport_tank
  after update of tank_id on public.batch_hbts
  for each row when (old.tank_id is distinct from new.tank_id)
  execute function public.trg_batch_hbts_transport();

-- the processing date moves the filling date along
create or replace function public.trg_processing_sessions_transport()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
$fn$;

create trigger trg_processing_sessions_transport
  after update of processing_date on public.processing_sessions
  for each row when (old.processing_date is distinct from new.processing_date)
  execute function public.trg_processing_sessions_transport();

revoke execute on function public.trg_hbt_readings_transport() from public, anon;
revoke execute on function public.trg_batch_hbts_transport() from public, anon;
revoke execute on function public.trg_processing_sessions_transport() from public, anon;
