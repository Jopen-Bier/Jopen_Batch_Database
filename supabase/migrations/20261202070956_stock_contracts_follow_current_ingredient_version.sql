-- Stock and contracts follow the current version of an ingredient, like
-- recipes (20261202070556). After a major revision the stock pages
-- (voorraad-overzicht, voorraad-uitboeken) look lots up by the new current
-- ingredient id, so lots booked on the archived version would drop out of
-- picking and history. Contract matching already works per
-- ingredient_group_id; contract lines follow too so they show the current
-- version. Lot changes are logged by trg_lots_audit (inventory_audit_log).
-- Batches (batch_ingredients) and stock movements are not touched: a batch
-- locks in its version.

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

    update public.lots l
    set ingredient_id = new.id
    from public.ingredients prev
    where l.ingredient_id = prev.id
      and prev.ingredient_group_id = new.ingredient_group_id
      and prev.id <> new.id;

    update public.contract_lines cl
    set ingredient_id = new.id
    from public.ingredients prev
    where cl.ingredient_id = prev.id
      and prev.ingredient_group_id = new.ingredient_group_id
      and prev.id <> new.id;
  end if;
  return null;
end;
$$;

revoke execute on function public.recipe_lines_follow_current_ingredient() from public, anon;
grant execute on function public.recipe_lines_follow_current_ingredient() to authenticated;

-- One-time fix (currently nothing to move; kept so the file is complete).
update public.lots l
set ingredient_id = cur.id
from public.ingredients old, public.ingredients cur
where l.ingredient_id = old.id
  and old.version_status = 'archived'
  and cur.ingredient_group_id = old.ingredient_group_id
  and cur.version_status = 'current';

update public.contract_lines cl
set ingredient_id = cur.id
from public.ingredients old, public.ingredients cur
where cl.ingredient_id = old.id
  and old.version_status = 'archived'
  and cur.ingredient_group_id = old.ingredient_group_id
  and cur.version_status = 'current';
