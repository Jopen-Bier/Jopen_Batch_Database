-- Order email text editable (Jaap, 11-12). Plain ASCII.
--
-- The standard order email of Order materials, per language (nl / en), can
-- be changed on that page ("Edit email") by anyone with inventory edit
-- rights. Placeholders: {contact} {lines} {order_number} {delivery_date}
-- {sender} (see purchase-orders.js). No row = the built-in text.

begin;

create table if not exists public.order_email_templates (
  language text primary key check (language in ('nl', 'en')),
  subject text not null check (btrim(subject) <> ''),
  body text not null check (position('{lines}' in body) > 0),
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid() references public.users (id)
);
comment on table public.order_email_templates is
  'Standard order email per language for Order materials; placeholders {contact} {lines} {order_number} {delivery_date} {sender}.';

drop trigger if exists trg_order_email_templates_updated_at on public.order_email_templates;
create trigger trg_order_email_templates_updated_at before update on public.order_email_templates
  for each row execute function public.set_updated_at();

alter table public.order_email_templates enable row level security;
drop policy if exists order_email_templates_select on public.order_email_templates;
create policy order_email_templates_select on public.order_email_templates for select to authenticated
  using ((select can_view('inventory')));
drop policy if exists order_email_templates_insert on public.order_email_templates;
create policy order_email_templates_insert on public.order_email_templates for insert to authenticated
  with check ((select can_edit('inventory')));
drop policy if exists order_email_templates_update on public.order_email_templates;
create policy order_email_templates_update on public.order_email_templates for update to authenticated
  using ((select can_edit('inventory'))) with check ((select can_edit('inventory')));
drop policy if exists order_email_templates_delete on public.order_email_templates;
create policy order_email_templates_delete on public.order_email_templates for delete to authenticated
  using ((select can_delete('inventory')));

revoke all on public.order_email_templates from anon;
grant select, insert, update, delete on public.order_email_templates to authenticated;

comment on column public.purchase_orders.email_language is
  'Language of the order email (nl / en); null = ordered without an email (e.g. in a webshop).';

commit;
