-- Salt additions in the recipes rounded to whole grams (Jaap, 08-12). Plain ASCII.
-- The water salts calculator wrote them with up to 6 decimals (e.g. 4.494382
-- g/hl); it now writes whole grams per hl. This rounds the existing lines of
-- the active and draft recipes the same way (normal rounding: 6.875 -> 7). A
-- dose that would round to 0 keeps 1 decimal (0.33 -> 0.3), so no salt
-- disappears. Archived versions are left as they are: they are the history
-- the past batches were brewed with. Batches keep their own copy
-- (batch_ingredients).

begin;

update public.recipe_ingredients ri
set quantity = case when round(ri.quantity, 0) > 0 then round(ri.quantity, 0) else round(ri.quantity, 1) end
from public.ingredients i, public.recipes r
where i.id = ri.ingredient_id
  and r.id = ri.recipe_id
  and i.name in ('Calcium Chloride', 'Calcium Sulfaat', 'Magnesium Sulfaat', 'Natrium Chloride')
  and r.status in ('active', 'draft')
  and ri.quantity is not null
  and ri.quantity <> case when round(ri.quantity, 0) > 0 then round(ri.quantity, 0) else round(ri.quantity, 1) end;

commit;
