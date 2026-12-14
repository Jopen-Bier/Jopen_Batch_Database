-- Products (Jaap, 1/14-12-2026): the beer as it is sold, separate from the
-- recipe. Planning owns them (not the recipe editor): name, client
-- (brewery), best-before months per package and the EAN per packaging
-- article. Planning also sets the default product per recipe (all its
-- versions, via recipe_group_id); the Filling tab proposes it.
-- Old products are kept as inactive rows so 2026 fillings keep their name.
--
-- The filling session gets product (sales name), client and best before
-- (filling date + the product's months, editable) on the Filling tab, where
-- the pallet label needs them, plus who entered the filling report and a
-- comment. All additive: existing rows stay null.

insert into public.permission_modules (module_key, name, sort_order)
values ('products', 'Products & EAN', 15)
on conflict (module_key) do nothing;

-- Planning edits products; admin can always (is_admin()). Everyone reads
-- them (open select policy, like packaging_articles and breweries).
insert into public.role_permissions (role_id, module_key, can_view, can_edit, can_delete)
select r.id, 'products', true, true, true
from public.roles r
where r.name = 'Planner'
on conflict do nothing;

-- ------------------------------------------------------------------ products
create table if not exists public.products (
  id bigint generated always as identity primary key,
  name text not null,
  brewery_id bigint not null constraint products_brewery_id_fkey references public.breweries (id),
  best_before_bottle_months integer constraint products_best_before_bottle_months_check check (best_before_bottle_months > 0),
  best_before_can_months integer constraint products_best_before_can_months_check check (best_before_can_months > 0),
  best_before_keg_months integer constraint products_best_before_keg_months_check check (best_before_keg_months > 0),
  is_active boolean not null default true,
  comment text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() constraint products_created_by_fkey references public.users (id) on delete set null,
  updated_at timestamptz not null default now(),
  updated_by uuid constraint products_updated_by_fkey references public.users (id) on delete set null,
  constraint products_name_check check (btrim(name) <> '')
);

create unique index if not exists products_name_key on public.products (lower(btrim(name)));
create index if not exists idx_products_brewery on public.products (brewery_id);

comment on table public.products is 'Beer as it is sold (sales name), kept by planning. Client, best-before months per package, EANs in product_articles.';
comment on column public.products.brewery_id is 'Client: the brewery the product is filled for (Jopen for own beer).';
comment on column public.products.best_before_keg_months is 'Best before for kegs and tank beer, in months after the filling date (18 = 1.5 years, 240 = barrel aged).';
comment on column public.products.is_active is 'false = old product: kept for history, not offered on the filling report.';

drop trigger if exists trg_products_updated_at on public.products;
create trigger trg_products_updated_at before update on public.products
  for each row execute function public.set_updated_at();

alter table public.products enable row level security;
drop policy if exists products_select on public.products;
create policy products_select on public.products for select to authenticated using (true);
drop policy if exists products_insert on public.products;
create policy products_insert on public.products for insert to authenticated with check ((select can_edit('products')));
drop policy if exists products_update on public.products;
create policy products_update on public.products for update to authenticated using ((select can_edit('products'))) with check ((select can_edit('products')));
drop policy if exists products_delete on public.products;
create policy products_delete on public.products for delete to authenticated using ((select can_delete('products')));
revoke all on public.products from anon;
grant select, insert, update, delete on public.products to authenticated;

-- --------------------------------------------------------- product_articles
-- EAN per product and packaging article (the SKU booked in on the filling
-- report). A labelled and a printed can of one size carry the same EAN, a
-- 20L keg and a 20L KeyKeg each their own. Blanco articles have none.
create table if not exists public.product_articles (
  id bigint generated always as identity primary key,
  product_id bigint not null constraint product_articles_product_id_fkey references public.products (id) on delete cascade,
  article_id bigint not null constraint product_articles_article_id_fkey references public.packaging_articles (id),
  ean text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() constraint product_articles_created_by_fkey references public.users (id) on delete set null,
  updated_at timestamptz not null default now(),
  updated_by uuid constraint product_articles_updated_by_fkey references public.users (id) on delete set null,
  constraint product_articles_product_article_key unique (product_id, article_id),
  -- EAN-8, UPC-A (12), EAN-13 or GTIN-14; check digit checked in the page
  constraint product_articles_ean_check check (ean is null or ean ~ '^([0-9]{8}|[0-9]{12,14})$')
);

create index if not exists idx_product_articles_article on public.product_articles (article_id);
create index if not exists idx_product_articles_ean on public.product_articles (ean);

comment on table public.product_articles is 'Which packaging articles a product is sold in, with the EAN of each.';

drop trigger if exists trg_product_articles_updated_at on public.product_articles;
create trigger trg_product_articles_updated_at before update on public.product_articles
  for each row execute function public.set_updated_at();

alter table public.product_articles enable row level security;
drop policy if exists product_articles_select on public.product_articles;
create policy product_articles_select on public.product_articles for select to authenticated using (true);
drop policy if exists product_articles_insert on public.product_articles;
create policy product_articles_insert on public.product_articles for insert to authenticated with check ((select can_edit('products')));
drop policy if exists product_articles_update on public.product_articles;
create policy product_articles_update on public.product_articles for update to authenticated using ((select can_edit('products'))) with check ((select can_edit('products')));
drop policy if exists product_articles_delete on public.product_articles;
create policy product_articles_delete on public.product_articles for delete to authenticated using ((select can_delete('products')));
revoke all on public.product_articles from anon;
grant select, insert, update, delete on public.product_articles to authenticated;

-- -------------------------------------------------- recipe_default_products
-- The product the Filling tab proposes for a recipe. Keyed on
-- recipe_group_id, so every version of the recipe keeps it; one row per
-- recipe group. Set by planning on the Products page (planning cannot edit
-- recipes); the filling crew can still pick another product per session.
create table if not exists public.recipe_default_products (
  recipe_group_id uuid primary key,
  product_id bigint not null constraint recipe_default_products_product_id_fkey references public.products (id) on delete cascade,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() constraint recipe_default_products_created_by_fkey references public.users (id) on delete set null,
  updated_at timestamptz not null default now(),
  updated_by uuid constraint recipe_default_products_updated_by_fkey references public.users (id) on delete set null
);

create index if not exists idx_recipe_default_products_product on public.recipe_default_products (product_id);

comment on table public.recipe_default_products is 'Default product per recipe (all versions: recipes.recipe_group_id), proposed on the Filling tab. Managed on the Products page.';

alter table public.recipe_default_products enable row level security;
drop policy if exists recipe_default_products_select on public.recipe_default_products;
create policy recipe_default_products_select on public.recipe_default_products for select to authenticated using (true);
drop policy if exists recipe_default_products_insert on public.recipe_default_products;
create policy recipe_default_products_insert on public.recipe_default_products for insert to authenticated with check ((select can_edit('products')));
drop policy if exists recipe_default_products_update on public.recipe_default_products;
create policy recipe_default_products_update on public.recipe_default_products for update to authenticated using ((select can_edit('products'))) with check ((select can_edit('products')));
drop policy if exists recipe_default_products_delete on public.recipe_default_products;
create policy recipe_default_products_delete on public.recipe_default_products for delete to authenticated using ((select can_delete('products')));
revoke all on public.recipe_default_products from anon;
grant select, insert, update, delete on public.recipe_default_products to authenticated;

drop trigger if exists trg_recipe_default_products_updated_at on public.recipe_default_products;
create trigger trg_recipe_default_products_updated_at before update on public.recipe_default_products
  for each row execute function public.set_updated_at();

-- -------------------------------------------------- filling_sessions additions
alter table public.filling_sessions
  add column if not exists product_id bigint constraint filling_sessions_product_id_fkey references public.products (id),
  add column if not exists brewery_id bigint constraint filling_sessions_brewery_id_fkey references public.breweries (id),
  add column if not exists best_before_date date,
  add column if not exists reported_by uuid constraint filling_sessions_reported_by_fkey references public.users (id) on delete set null,
  add column if not exists comment text;

alter table public.filling_sessions drop constraint if exists filling_sessions_best_before_date_check;
alter table public.filling_sessions
  add constraint filling_sessions_best_before_date_check check (best_before_date is null or filling_date is null or best_before_date > filling_date);

create index if not exists idx_filling_sessions_product on public.filling_sessions (product_id);
create index if not exists idx_filling_sessions_brewery on public.filling_sessions (brewery_id);

comment on column public.filling_sessions.product_id is 'Sales name filled in this session (default: recipe_default_products for the recipe).';
comment on column public.filling_sessions.brewery_id is 'Client of this filling (default: the product''s brewery, else the recipe''s).';
comment on column public.filling_sessions.best_before_date is 'Filling date + the product''s best-before months for this package; editable.';
comment on column public.filling_sessions.reported_by is 'Who entered the numbers in the filling report (default: the logged-in user).';
comment on column public.filling_sessions.comment is 'Free text from the filling report, shown in the Filling overview.';
