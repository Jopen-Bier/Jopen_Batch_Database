-- Recipes always use the current version of an ingredient; only a batch locks
-- in a version (batch_ingredients.ingredient_id is copied at batch creation).
--
-- A major revision of an ingredient (ingredienten.html) archives the old row
-- and inserts a new row with a new id in the same ingredient_group_id. Recipe
-- lines kept pointing at the archived row, so product sheets and recipes showed
-- the old declaration / allergens. This trigger moves the lines of active and
-- draft recipes to the new current version whenever a version becomes current.
-- Archived recipes keep their lines as history; batches are not touched.

create or replace function public.recipe_lines_follow_current_ingredient()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if new.version_status = 'current' and new.ingredient_group_id is not null then
    update public.recipe_ingredients ri
    set ingredient_id = new.id
    from public.ingredients prev, public.recipes r
    where ri.ingredient_id = prev.id
      and prev.ingredient_group_id = new.ingredient_group_id
      and prev.id <> new.id
      and r.id = ri.recipe_id
      and r.status in ('active', 'draft');
  end if;
  return null;
end;
$$;

revoke execute on function public.recipe_lines_follow_current_ingredient() from public, anon;
grant execute on function public.recipe_lines_follow_current_ingredient() to authenticated;

drop trigger if exists trg_recipe_lines_follow_current_ingredient on public.ingredients;
create trigger trg_recipe_lines_follow_current_ingredient
after insert or update of version_status on public.ingredients
for each row
when (new.version_status = 'current')
execute function public.recipe_lines_follow_current_ingredient();

-- One-time fix: lines of active and draft recipes that still point at an
-- archived version move to the current version of the same ingredient.
update public.recipe_ingredients ri
set ingredient_id = cur.id
from public.ingredients old, public.ingredients cur, public.recipes r
where ri.ingredient_id = old.id
  and old.version_status = 'archived'
  and cur.ingredient_group_id = old.ingredient_group_id
  and cur.version_status = 'current'
  and r.id = ri.recipe_id
  and r.status in ('active', 'draft');
