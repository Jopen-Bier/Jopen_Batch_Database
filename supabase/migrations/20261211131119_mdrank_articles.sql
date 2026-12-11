-- MDrank raw-material articles (stock list of 11-12-2026) for pairing with
-- the database ingredients. Superseded the same day by ingredients.mdrank_code
-- (20261211132148_ingredients_mdrank_code.sql), which drops this table.
create table if not exists public.mdrank_articles (
  id bigint generated always as identity primary key,
  article_code text not null constraint mdrank_articles_article_code_key unique,
  description text not null,
  location text,
  mdrank_stock numeric,
  stock_imported_at timestamptz,
  ingredient_group_id uuid,
  status text not null default 'to_check'
    constraint mdrank_articles_status_check check (status in ('linked', 'to_check', 'no_match', 'not_ingredient')),
  note text,
  reviewed_by uuid constraint mdrank_articles_reviewed_by_fkey references public.users (id) on delete set null,
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid constraint mdrank_articles_updated_by_fkey references public.users (id) on delete set null,
  constraint mdrank_articles_link_check check (status <> 'linked' or ingredient_group_id is not null)
);

comment on table public.mdrank_articles is 'MDrank raw-material articles (stock list) and the ingredient (group) each one is; for the stock check.';
comment on column public.mdrank_articles.ingredient_group_id is 'ingredients.ingredient_group_id: the link holds for every version of the ingredient.';
comment on column public.mdrank_articles.mdrank_stock is 'Stock according to MDrank at stock_imported_at (a snapshot, MDrank stays leading).';

create index if not exists idx_mdrank_articles_ingredient_group on public.mdrank_articles (ingredient_group_id);

drop trigger if exists trg_mdrank_articles_updated_at on public.mdrank_articles;
create trigger trg_mdrank_articles_updated_at before update on public.mdrank_articles
  for each row execute function public.set_updated_at();

alter table public.mdrank_articles enable row level security;

drop policy if exists mdrank_articles_select on public.mdrank_articles;
create policy mdrank_articles_select on public.mdrank_articles for select to authenticated using (public.can_view('inventory'));
drop policy if exists mdrank_articles_insert on public.mdrank_articles;
create policy mdrank_articles_insert on public.mdrank_articles for insert to authenticated with check (public.can_edit('inventory'));
drop policy if exists mdrank_articles_update on public.mdrank_articles;
create policy mdrank_articles_update on public.mdrank_articles for update to authenticated using (public.can_edit('inventory')) with check (public.can_edit('inventory'));
drop policy if exists mdrank_articles_delete on public.mdrank_articles;
create policy mdrank_articles_delete on public.mdrank_articles for delete to authenticated using (public.can_delete('inventory'));

revoke all on public.mdrank_articles from anon;
