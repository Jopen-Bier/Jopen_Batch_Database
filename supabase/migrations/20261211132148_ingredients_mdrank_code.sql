-- The MDrank article code lives on the ingredient itself: the link between
-- the database ingredient and the MDrank article. Versions of one
-- ingredient share the code (the version functions copy every column),
-- so it is unique among current versions only.
alter table public.ingredients
  add column if not exists mdrank_code text
  constraint ingredients_mdrank_code_check check (mdrank_code is null or (mdrank_code = btrim(mdrank_code) and mdrank_code <> ''));

comment on column public.ingredients.mdrank_code is 'MDrank article code of this ingredient (e.g. 010690): the link to the same material in MDrank.';

create unique index if not exists ingredients_mdrank_code_current_key
  on public.ingredients (mdrank_code)
  where version_status = 'current' and mdrank_code is not null;

-- Replaced by ingredients.mdrank_code: the separate review table is no longer used.
drop table if exists public.mdrank_articles;
