-- Lots from stock on batches made before stock (Jaap, 28-12-2026).
--
-- On an active batch made before 14-12 (lots_from_stock false) an empty lot
-- of a cellar addition, yeast or dry hop is now chosen from stock on the
-- batch Overview (the page decides which lines; typed lot numbers stay).
-- Dry hops of those batches are booked like an addition (source 'addition',
-- accounting sign-off), because their order picking was done before stock.
-- Only the line-type check of book_addition_lots_internal changes: dry_hop
-- is accepted on a batch that is not from stock. Batches from stock keep
-- picking their dry hops in order picking.

create or replace function public.book_addition_lots_internal(p_batch_id bigint, p_lots jsonb, p_dosing_check_id bigint, p_log_entry_tag_id bigint)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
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
