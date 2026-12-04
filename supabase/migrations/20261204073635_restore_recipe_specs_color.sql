-- Restore the specs colour (recipe_specs.color) that the recipe editor wiped
-- on every save (duplicate element id veld-kleur, fixed in #115).
-- Source: the most recent archived version of the same recipe group that still
-- has a colour. Only fills recipes (active/draft) whose colour is empty now,
-- so values entered after the fix are never overwritten.
with source as (
  select distinct on (c.id) c.id as recipe_id, ps.color
  from public.recipes c
  join public.recipe_specs cs on cs.recipe_id = c.id and cs.color is null
  join public.recipes p on p.recipe_group_id = c.recipe_group_id and p.id <> c.id and p.status = 'archived'
  join public.recipe_specs ps on ps.recipe_id = p.id and ps.color is not null
  where c.status in ('active', 'draft')
  order by c.id, p.version_major desc, p.version_minor desc, p.id desc
)
update public.recipe_specs s
set color = source.color
from source
where s.recipe_id = source.recipe_id and s.color is null;
