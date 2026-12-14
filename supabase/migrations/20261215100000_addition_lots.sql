-- Lots for yeast and cellar additions (Jaap, 15-12-2026), batches with lots_from_stock.
--
-- * The lot is chosen when the addition is done, and the tick is not saved
--   without it:
--   - yeast: when "Pitched on" is filled in (Brewing);
--   - cellar additions during fermentation / lagering: the action tag on the
--     Fermentation log that ticks off a plan step linked to the addition;
--   - cellar additions at processing: the tick per HBT (Processing).
--   The amount is prefilled with the calculated amount and can be changed.
-- * These book-outs are source 'addition', reason Normal addition, and need
--   accounting sign-off (only order picking skips it).
-- * Removing the tick returns the lots (a Correction per lot).
-- * "Cellar adds completed" (Processing) needs lots on every cellar addition
--   and yeast line.
-- * The functions book with Batches edit rights alone (Packaging ticks
--   processing additions but has no Inventory edit rights).

-- ------------------------------------------------------------ stock_movements
alter table public.stock_movements
  add column dosing_check_id bigint references public.batch_dosing_checks(id) on delete set null,
  add column log_entry_tag_id bigint references public.fermentation_log_entry_tags(id) on delete set null,
  drop constraint stock_movements_source_check,
  add constraint stock_movements_source_check check (source in ('manual', 'order_picking', 'addition')),
  drop constraint stock_movements_picking_line_check,
  add constraint stock_movements_picking_line_check
    check (source = 'manual' or (batch_ingredient_id is not null and batch_id is not null and lot_id is not null));

comment on column public.stock_movements.source is
  'manual = Book out material / Stock overview; order_picking = picked on the batch Overview; addition = yeast or cellar addition booked when it was added (Brewing, Fermentation log, Processing). Only normal order picking skips accounting sign-off.';
comment on column public.stock_movements.dosing_check_id is
  'The Processing tick (batch_dosing_checks) this addition book-out belongs to; removing the tick returns the lots first.';
comment on column public.stock_movements.log_entry_tag_id is
  'The Fermentation log action tag this addition book-out belongs to; removing the tag returns the lots first.';

create index stock_movements_dosing_check_idx on public.stock_movements (dosing_check_id);
create index stock_movements_log_entry_tag_idx on public.stock_movements (log_entry_tag_id);

-- ------------------------------------------------------------ booking helpers
-- Books p_lots ([{batch_ingredient_id, lot_id, quantity}], lot unit, > 0) as
-- addition book-outs on the batch. Internal: called by the functions below.
create or replace function public.book_addition_lots_internal(
  p_batch_id bigint, p_lots jsonb, p_dosing_check_id bigint, p_log_entry_tag_id bigint)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_item jsonb;
  v_line public.batch_ingredients;
  v_q numeric;
begin
  for v_item in select * from jsonb_array_elements(coalesce(p_lots, '[]'::jsonb)) loop
    select * into v_line from public.batch_ingredients where id = (v_item->>'batch_ingredient_id')::bigint;
    if v_line.id is null or v_line.batch_id <> p_batch_id then
      raise exception 'This addition line is not on this batch.';
    end if;
    if v_line.addition_type not in ('cellar_addition', 'yeast') then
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
$fn$;

-- Every given line needs at least one lot in p_lots (batches picked from stock).
create or replace function public.require_addition_lots(p_batch_id bigint, p_line_ids bigint[], p_lots jsonb)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_missing text;
begin
  if not coalesce((select lots_from_stock from public.batches where id = p_batch_id), false) then return; end if;
  select string_agg(coalesce(i.name, '?'), ', ') into v_missing
    from public.batch_ingredients bi left join public.ingredients i on i.id = bi.ingredient_id
   where bi.id = any(p_line_ids) and not coalesce(bi.is_removed, false) and coalesce(bi.quantity, 0) <> 0
     and bi.addition_type in ('cellar_addition', 'yeast')
     and not exists (select 1 from jsonb_array_elements(coalesce(p_lots, '[]'::jsonb)) x
                      where (x->>'batch_ingredient_id')::bigint = bi.id and (x->>'quantity')::numeric > 0);
  if v_missing is not null then
    raise exception 'Choose the lot used for %.', v_missing;
  end if;
end;
$fn$;

-- Returns what is booked on (dosing check | log tag | yeast lines of the batch) per lot.
create or replace function public.return_addition_lots_internal(
  p_batch_id bigint, p_dosing_check_id bigint, p_log_entry_tag_id bigint, p_yeast boolean, p_note text)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
$fn$;

-- ------------------------------------------------------------ Processing: tick per HBT
create or replace function public.tick_addition_with_lots(
  p_batch_id bigint, p_batch_ingredient_id bigint, p_batch_hbt_id bigint, p_lots jsonb)
returns public.batch_dosing_checks
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
$fn$;

create or replace function public.untick_addition_with_lots(p_check_id bigint)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_check public.batch_dosing_checks;
begin
  if not public.can_edit('batches') then raise exception 'No edit rights on batches.'; end if;
  select * into v_check from public.batch_dosing_checks where id = p_check_id;
  if v_check.id is null then raise exception 'This tick no longer exists.'; end if;
  perform public.return_addition_lots_internal(v_check.batch_id, v_check.id, null, false, 'Returned: processing tick removed');
  delete from public.batch_dosing_checks where id = v_check.id;
end;
$fn$;

-- ------------------------------------------------------------ Fermentation log: action tag
create or replace function public.tag_log_entry_with_lots(
  p_entry_id bigint, p_tag_id bigint, p_step_id bigint, p_lots jsonb)
returns public.fermentation_log_entry_tags
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
    join public.batch_ingredients bi on bi.batch_id = s.batch_id and bi.recipe_ingredient_id = any(s.recipe_ingredient_ids)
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
$fn$;

create or replace function public.untag_log_entry_with_lots(p_entry_tag_id bigint)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_tag public.fermentation_log_entry_tags;
begin
  if not public.can_delete('batches') then raise exception 'No delete rights on batches.'; end if;
  select * into v_tag from public.fermentation_log_entry_tags where id = p_entry_tag_id;
  if v_tag.id is null then raise exception 'This tag no longer exists.'; end if;
  perform public.return_addition_lots_internal(v_tag.batch_id, null, v_tag.id, false, 'Returned: fermentation log tag removed');
  delete from public.fermentation_log_entry_tags where id = v_tag.id;
end;
$fn$;

-- ------------------------------------------------------------ Brewing: yeast pitched
-- p_pitched_on set: books the yeast lots (only when no yeast is booked yet).
-- p_pitched_on null: clears the date and returns the yeast lots.
create or replace function public.set_yeast_pitched_with_lots(p_batch_id bigint, p_pitched_on date, p_lots jsonb)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
$fn$;

-- ------------------------------------------------------------ Overview: extra lots on a line
-- Lots for a yeast or cellar addition line without a tick (e.g. an addition
-- with no step or HBT tick, or a second lot afterwards).
create or replace function public.book_addition_lots(p_batch_id bigint, p_lots jsonb)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
begin
  if not public.can_edit('batches') then raise exception 'No edit rights on batches.'; end if;
  if jsonb_array_length(coalesce(p_lots, '[]'::jsonb)) = 0 then raise exception 'Choose a lot.'; end if;
  perform public.book_addition_lots_internal(p_batch_id, p_lots, null, null);
end;
$fn$;

-- ------------------------------------------------------------ guards
-- A tick or tag with lots on it can only go through the functions above
-- (they return the lots first); deleting an HBT, a log entry or an addition
-- line with booked lots fails loudly instead of leaving the stock booked.
create or replace function public.addition_lots_delete_guard()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
$fn$;

create trigger trg_batch_dosing_checks_lots_guard
  before delete on public.batch_dosing_checks
  for each row execute function public.addition_lots_delete_guard();

create trigger trg_fermentation_log_entry_tags_lots_guard
  before delete on public.fermentation_log_entry_tags
  for each row execute function public.addition_lots_delete_guard();

-- "Cellar adds completed" on a batch picked from stock: every cellar addition
-- and yeast line needs lots booked out for it.
create or replace function public.batches_cellar_additions_guard()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
$fn$;

create trigger trg_batches_cellar_additions_guard
  before update of cellar_additions_done on public.batches
  for each row execute function public.batches_cellar_additions_guard();

-- ------------------------------------------------------------ rights
revoke execute on function public.book_addition_lots_internal(bigint, jsonb, bigint, bigint) from public, anon, authenticated;
revoke execute on function public.require_addition_lots(bigint, bigint[], jsonb) from public, anon, authenticated;
revoke execute on function public.return_addition_lots_internal(bigint, bigint, bigint, boolean, text) from public, anon, authenticated;
revoke execute on function public.addition_lots_delete_guard() from public, anon;
revoke execute on function public.batches_cellar_additions_guard() from public, anon;

revoke execute on function public.tick_addition_with_lots(bigint, bigint, bigint, jsonb) from public, anon;
revoke execute on function public.untick_addition_with_lots(bigint) from public, anon;
revoke execute on function public.tag_log_entry_with_lots(bigint, bigint, bigint, jsonb) from public, anon;
revoke execute on function public.untag_log_entry_with_lots(bigint) from public, anon;
revoke execute on function public.set_yeast_pitched_with_lots(bigint, date, jsonb) from public, anon;
revoke execute on function public.book_addition_lots(bigint, jsonb) from public, anon;

grant execute on function public.tick_addition_with_lots(bigint, bigint, bigint, jsonb) to authenticated;
grant execute on function public.untick_addition_with_lots(bigint) to authenticated;
grant execute on function public.tag_log_entry_with_lots(bigint, bigint, bigint, jsonb) to authenticated;
grant execute on function public.untag_log_entry_with_lots(bigint) to authenticated;
grant execute on function public.set_yeast_pitched_with_lots(bigint, date, jsonb) to authenticated;
grant execute on function public.book_addition_lots(bigint, jsonb) to authenticated;
