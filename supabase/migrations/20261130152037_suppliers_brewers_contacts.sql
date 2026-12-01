-- Suppliers & brewers page (Databases), step 1 (Jaap, 30-11). Additive.
-- Plain ASCII.
--
-- 1. A new rights row "Suppliers & brewers" (module 'suppliers') on User
--    Roles; every role starts with the same view / edit / delete rights it
--    has for Inventory.
-- 2. suppliers.product: what the supplier delivers ("Hops", "Malt").
-- 3. contacts: the contact people of a supplier or of a (contract) brewery,
--    any number per company (sort_order 0 = main contact). People data:
--    readable only with view rights on 'suppliers', and kept away from the
--    company-Claude connector (claude_reader), like users.
-- 4. Supplier and brewery names / product can also be edited with
--    'suppliers' rights (the page that will manage them); 'settings' rights
--    keep working, so nobody loses a right.

begin;

-- 1. Rights ----------------------------------------------------------------

insert into public.permission_modules (module_key, name, sort_order)
values ('suppliers', 'Suppliers & brewers', 13)
on conflict (module_key) do nothing;

insert into public.role_permissions (role_id, module_key, can_view, can_edit, can_delete)
select role_id, 'suppliers', can_view, can_edit, can_delete
from public.role_permissions
where module_key = 'inventory'
on conflict (role_id, module_key) do nothing;

-- 2. Product ---------------------------------------------------------------

alter table public.suppliers add column if not exists product text;
comment on column public.suppliers.product is 'What the supplier delivers, e.g. Hops, Malt (free text).';

-- 3. Contacts --------------------------------------------------------------

create table if not exists public.contacts (
  id bigint generated always as identity primary key,
  supplier_id bigint constraint contacts_supplier_id_fkey references public.suppliers (id) on delete cascade,
  brewery_id bigint constraint contacts_brewery_id_fkey references public.breweries (id) on delete cascade,
  name text not null constraint contacts_name_check check (btrim(name) <> ''),
  email text,
  phone text,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() constraint contacts_created_by_fkey references public.users (id) on delete set null,
  updated_at timestamptz not null default now(),
  updated_by uuid constraint contacts_updated_by_fkey references public.users (id) on delete set null,
  constraint contacts_company_check check (num_nonnulls(supplier_id, brewery_id) = 1)
);
comment on table public.contacts is 'Contact people of a supplier or a (contract) brewery; exactly one of supplier_id / brewery_id. People data.';
create index if not exists idx_contacts_supplier_id on public.contacts (supplier_id);
create index if not exists idx_contacts_brewery_id on public.contacts (brewery_id);

drop trigger if exists trg_contacts_updated_at on public.contacts;
create trigger trg_contacts_updated_at before update on public.contacts
  for each row execute function public.set_updated_at();

alter table public.contacts enable row level security;
drop policy if exists contacts_select on public.contacts;
create policy contacts_select on public.contacts for select to authenticated
  using ((select can_view('suppliers')));
drop policy if exists contacts_insert on public.contacts;
create policy contacts_insert on public.contacts for insert to authenticated
  with check ((select can_edit('suppliers')));
drop policy if exists contacts_update on public.contacts;
create policy contacts_update on public.contacts for update to authenticated
  using ((select can_edit('suppliers'))) with check ((select can_edit('suppliers')));
drop policy if exists contacts_delete on public.contacts;
create policy contacts_delete on public.contacts for delete to authenticated
  using ((select can_delete('suppliers')));

-- People data: not for the company-Claude connector (security phase 4).
revoke all on public.contacts from claude_reader;
revoke all on public.contacts from anon;

-- 4. Who edits supplier / brewery names ------------------------------------

do $$
declare t text;
begin
  foreach t in array array['suppliers', 'breweries'] loop
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check ((select can_edit(''settings'')) or (select can_edit(''suppliers'')))', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated using ((select can_edit(''settings'')) or (select can_edit(''suppliers''))) with check ((select can_edit(''settings'')) or (select can_edit(''suppliers'')))', t || '_update', t);
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for delete to authenticated using ((select can_delete(''settings'')) or (select can_delete(''suppliers'')))', t || '_delete', t);
  end loop;
end $$;

commit;
