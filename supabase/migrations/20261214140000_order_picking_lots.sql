-- Order picking with lots from stock (Jaap, 14-12-2026)
--
-- * Every book-out has exactly one reason: normal addition, off-recipe,
--   spoilage or correction (`stock_movements.reason`, required). It replaces
--   the three flags off_recipe / is_spoilage / is_correction.
-- * A book-out from order picking (`source = 'order_picking'`) is linked to
--   the exact batch line (`batch_ingredient_id`): the same hop can be a boil
--   hop and a dry hop with different lots. Normal additions from order
--   picking skip accounting sign-off; everything else needs it.
-- * The lot balance (received - booked out) is one view, `lot_balances`, and
--   a lot can never go below zero.
-- * Batches made from now on pick malt, boil hops, brewing additions and dry
--   hops from stock (`batches.lots_from_stock`); older batches keep their
--   typed lot numbers. "Order picking complete" needs a lot on every such line
--   (the exact amounts are checked on the page).
-- * The 68 book-outs made while testing are removed (Jaap, 14-12).

-- ------------------------------------------------------------ test data
delete from public.stock_movements;

-- ------------------------------------------------------------ reason
alter table public.stock_movements
  add column reason text check (reason in ('normal', 'off_recipe', 'spoilage', 'correction')),
  add column source text not null default 'manual' check (source in ('manual', 'order_picking')),
  add column batch_ingredient_id bigint references public.batch_ingredients(id);

alter table public.stock_movements alter column reason set not null;

alter table public.stock_movements
  drop column off_recipe,
  drop column is_spoilage,
  drop column is_correction,
  add constraint stock_movements_picking_line_check
    check (source <> 'order_picking' or (batch_ingredient_id is not null and batch_id is not null and lot_id is not null));

comment on column public.stock_movements.reason is
  'Why it is booked out: normal (addition as planned), off_recipe, spoilage, correction. Exactly one, required.';
comment on column public.stock_movements.source is
  'manual = Book out material / Stock overview; order_picking = picked on the batch Overview (linked to the batch line). Normal additions from order picking need no accounting sign-off.';
comment on column public.stock_movements.batch_ingredient_id is
  'The batch line (batch_ingredients) a picked lot is for. Quantities are in the lot unit; a negative quantity returns stock to the lot.';

create index stock_movements_batch_ingredient_idx on public.stock_movements (batch_ingredient_id);
create index stock_movements_lot_idx on public.stock_movements (lot_id);

-- ------------------------------------------------------------ batches
alter table public.batches
  add column lots_from_stock boolean not null default true;

comment on column public.batches.lots_from_stock is
  'Malt, boil hops, brewing additions and dry hops are picked from stock lots (order picking) instead of typed lot numbers. False for batches brewed before 14-12-2026.';

update public.batches b
   set lots_from_stock = false
 where not exists (select 1 from public.batch_stages s where s.batch_id = b.id and s.stage = 'raw');

-- ------------------------------------------------------------ lot balance
create view public.lot_balances
with (security_invoker = true) as
select l.id as lot_id, l.ingredient_id, i.ingredient_group_id, l.lot_code, l.unit, l.status,
       l.received_date, l.best_before_date, l.quantity_received,
       coalesce(m.booked_out, 0) as booked_out,
       l.quantity_received - coalesce(m.booked_out, 0) as remaining
  from public.lots l
  join public.ingredients i on i.id = l.ingredient_id
  left join (select lot_id, sum(quantity) as booked_out from public.stock_movements
              where movement_type = 'consumption' group by lot_id) m on m.lot_id = l.id;

comment on view public.lot_balances is
  'Per lot: received, booked out (consumption, negative = returned) and remaining, in the lot unit.';

grant select on public.lot_balances to authenticated;

-- ------------------------------------------------------------ guards
create or replace function public.stock_movements_guard()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
$fn$;

revoke execute on function public.stock_movements_guard() from public, anon;

create trigger trg_stock_movements_guard
  after insert or update on public.stock_movements
  for each row execute function public.stock_movements_guard();

-- "Order picking complete" on a batch picked from stock: every malt, boil hop,
-- brewing addition and dry hop line needs lots booked out for it.
create or replace function public.batches_order_picking_guard()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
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
$fn$;

revoke execute on function public.batches_order_picking_guard() from public, anon;

create trigger trg_batches_order_picking_guard
  before update of order_picking_completed_at on public.batches
  for each row execute function public.batches_order_picking_guard();
