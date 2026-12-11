-- Ordering materials (Jaap, 11-12). Plain ASCII.
--
-- 1. Suppliers get an order contact: contacts.is_order_contact (at most one
--    per supplier, needs an email). Order emails go there, or to the main
--    contact (the first by sort order with an email) when none is chosen.
--    supplier_order_contact() gives that address to inventory editors, who
--    may not have the suppliers right (contacts are people data).
-- 2. purchase_orders + purchase_order_lines: an order at one supplier with
--    its materials. Order numbers are typed (yymmdd + initials + order of
--    the day) and need not be unique. An order can be cancelled (with a
--    reason) while nothing is booked in; reopening clears it.
-- 3. lots.purchase_order_line_id links a book-in to its order line. A line
--    is done when the booked amount reaches the ordered amount, or when it is
--    closed by hand (the rest will not come).
-- 4. Views purchase_order_line_status and purchase_order_status work out
--    booked amounts and the status: in_order / partly_delivered /
--    delivered / cancelled. Nothing stores a status by hand.
-- Rights: the existing inventory module. Audit: log_inventory_change().

begin;

-- 1. Order contact ----------------------------------------------------------

alter table public.contacts
  add column if not exists is_order_contact boolean not null default false;
alter table public.contacts drop constraint if exists contacts_order_contact_check;
alter table public.contacts add constraint contacts_order_contact_check
  check (not is_order_contact or (supplier_id is not null and coalesce(btrim(email), '') <> ''));
create unique index if not exists contacts_one_order_contact
  on public.contacts (supplier_id) where is_order_contact;
comment on column public.contacts.is_order_contact is
  'This contact receives order emails from Order materials. At most one per supplier.';

create or replace function public.supplier_order_contact(p_supplier text)
returns table (name text, email text, is_order_contact boolean)
language sql
stable
security definer
set search_path = public, pg_temp
as $fn$
  select c.name, btrim(c.email), c.is_order_contact
  from contacts c
  join suppliers s on s.id = c.supplier_id
  where s.name = p_supplier
    and coalesce(btrim(c.email), '') <> ''
    and can_edit('inventory')
  order by c.is_order_contact desc, c.sort_order, c.id
  limit 1;
$fn$;
revoke execute on function public.supplier_order_contact(text) from public, anon;
grant execute on function public.supplier_order_contact(text) to authenticated;

-- 2. Orders -----------------------------------------------------------------

create table if not exists public.purchase_orders (
  id bigint generated always as identity primary key,
  supplier text not null references public.suppliers (name) on update cascade,
  order_number text not null check (btrim(order_number) <> ''),
  order_date date not null default current_date,
  expected_delivery_date date,
  note text,
  email_language text check (email_language in ('nl', 'en')),
  cancelled_at timestamptz,
  cancelled_by uuid references public.users (id),
  cancel_reason text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references public.users (id)
);
create index if not exists purchase_orders_order_date on public.purchase_orders (order_date desc);
create index if not exists purchase_orders_order_number on public.purchase_orders (order_number);
comment on table public.purchase_orders is
  'Orders placed at a supplier on Order materials. Status comes from purchase_order_status.';

create table if not exists public.purchase_order_lines (
  id bigint generated always as identity primary key,
  purchase_order_id bigint not null references public.purchase_orders (id),
  ingredient_id bigint not null references public.ingredients (id),
  quantity numeric not null check (quantity > 0),
  unit text not null check (unit in ('g', 'kg', 'ml', 'l', 'pcs')),
  sort_order integer not null default 0,
  closed_at timestamptz,
  closed_by uuid references public.users (id),
  created_at timestamptz not null default now()
);
create index if not exists purchase_order_lines_order on public.purchase_order_lines (purchase_order_id);
comment on column public.purchase_order_lines.closed_at is
  'Set when a partly delivered line is closed by hand: the rest will not come.';

alter table public.lots
  add column if not exists purchase_order_line_id bigint references public.purchase_order_lines (id);
create index if not exists lots_purchase_order_line on public.lots (purchase_order_line_id)
  where purchase_order_line_id is not null;
comment on column public.lots.purchase_order_line_id is
  'Order line this book-in delivers (Book in from Ordered materials).';

-- An order with book-ins cannot be cancelled (close its open lines instead).
create or replace function public.purchase_orders_guard_cancel()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $fn$
begin
  if new.cancelled_at is not null and old.cancelled_at is null and exists (
    select 1 from lots l join purchase_order_lines pl on pl.id = l.purchase_order_line_id
    where pl.purchase_order_id = new.id
  ) then
    raise exception 'Order % already has book-ins: close the open lines instead of cancelling', new.order_number;
  end if;
  return new;
end;
$fn$;
revoke execute on function public.purchase_orders_guard_cancel() from public, anon;
drop trigger if exists trg_purchase_orders_guard_cancel on public.purchase_orders;
create trigger trg_purchase_orders_guard_cancel before update on public.purchase_orders
  for each row execute function public.purchase_orders_guard_cancel();

-- RLS: the inventory module, as contracts.
alter table public.purchase_orders enable row level security;
alter table public.purchase_order_lines enable row level security;

drop policy if exists purchase_orders_select on public.purchase_orders;
create policy purchase_orders_select on public.purchase_orders for select to authenticated
  using ((select can_view('inventory')));
drop policy if exists purchase_orders_insert on public.purchase_orders;
create policy purchase_orders_insert on public.purchase_orders for insert to authenticated
  with check ((select can_edit('inventory')));
drop policy if exists purchase_orders_update on public.purchase_orders;
create policy purchase_orders_update on public.purchase_orders for update to authenticated
  using ((select can_edit('inventory'))) with check ((select can_edit('inventory')));
drop policy if exists purchase_orders_delete on public.purchase_orders;
create policy purchase_orders_delete on public.purchase_orders for delete to authenticated
  using ((select can_delete('inventory')));

drop policy if exists purchase_order_lines_select on public.purchase_order_lines;
create policy purchase_order_lines_select on public.purchase_order_lines for select to authenticated
  using ((select can_view('inventory')));
drop policy if exists purchase_order_lines_insert on public.purchase_order_lines;
create policy purchase_order_lines_insert on public.purchase_order_lines for insert to authenticated
  with check ((select can_edit('inventory')));
drop policy if exists purchase_order_lines_update on public.purchase_order_lines;
create policy purchase_order_lines_update on public.purchase_order_lines for update to authenticated
  using ((select can_edit('inventory'))) with check ((select can_edit('inventory')));
drop policy if exists purchase_order_lines_delete on public.purchase_order_lines;
create policy purchase_order_lines_delete on public.purchase_order_lines for delete to authenticated
  using ((select can_delete('inventory')));

revoke all on public.purchase_orders, public.purchase_order_lines from anon;
grant select, insert, update, delete on public.purchase_orders, public.purchase_order_lines to authenticated;

-- Audit, as lots and stock_movements.
drop trigger if exists trg_purchase_orders_audit on public.purchase_orders;
create trigger trg_purchase_orders_audit after insert or update or delete on public.purchase_orders
  for each row execute function public.log_inventory_change();
drop trigger if exists trg_purchase_order_lines_audit on public.purchase_order_lines;
create trigger trg_purchase_order_lines_audit after insert or update or delete on public.purchase_order_lines
  for each row execute function public.log_inventory_change();

-- 3/4. Status views ---------------------------------------------------------

create or replace view public.purchase_order_line_status with (security_invoker = true) as
select pl.id,
  pl.purchase_order_id,
  pl.ingredient_id,
  pl.quantity,
  pl.unit,
  pl.sort_order,
  pl.closed_at,
  coalesce(sum(coalesce(convert_quantity(l.quantity_received, coalesce(l.unit, pl.unit), pl.unit), l.quantity_received)), 0) as booked,
  count(l.id) as book_ins,
  case
    when pl.closed_at is not null then 'done'
    when coalesce(sum(coalesce(convert_quantity(l.quantity_received, coalesce(l.unit, pl.unit), pl.unit), l.quantity_received)), 0) >= pl.quantity then 'done'
    when count(l.id) > 0 then 'partial'
    else 'open'
  end as state
from purchase_order_lines pl
left join lots l on l.purchase_order_line_id = pl.id
group by pl.id;

create or replace view public.purchase_order_status with (security_invoker = true) as
select po.id,
  po.supplier,
  po.order_number,
  po.order_date,
  po.expected_delivery_date,
  po.note,
  po.email_language,
  po.cancelled_at,
  po.cancel_reason,
  po.created_at,
  count(ls.id) as line_count,
  count(ls.id) filter (where ls.state = 'done') as lines_done,
  coalesce(sum(ls.book_ins), 0) as book_ins,
  case
    when po.cancelled_at is not null then 'cancelled'
    when count(ls.id) > 0 and count(ls.id) filter (where ls.state = 'done') = count(ls.id) then 'delivered'
    when count(ls.id) filter (where ls.state <> 'open') > 0 then 'partly_delivered'
    else 'in_order'
  end as status
from purchase_orders po
left join purchase_order_line_status ls on ls.purchase_order_id = po.id
group by po.id;

grant select on public.purchase_order_line_status, public.purchase_order_status to authenticated;
revoke all on public.purchase_order_line_status, public.purchase_order_status from anon;

commit;
