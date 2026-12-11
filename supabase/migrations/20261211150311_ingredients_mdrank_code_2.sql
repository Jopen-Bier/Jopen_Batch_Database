-- A second MDrank article code for an ingredient that MDrank holds under two
-- articles (e.g. a yeast per pack and per gram). A code belongs to at most one
-- current ingredient, in either column; the trigger checks across both.
alter table public.ingredients
  add column if not exists mdrank_code_2 text
  constraint ingredients_mdrank_code_2_check check (
    mdrank_code_2 is null
    or (mdrank_code_2 = btrim(mdrank_code_2) and mdrank_code_2 <> ''
        and mdrank_code is not null and mdrank_code_2 <> mdrank_code));

comment on column public.ingredients.mdrank_code_2 is 'Second MDrank article code, when MDrank holds this ingredient under two articles.';

create or replace function public.check_ingredient_mdrank_codes()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_code text;
  v_other text;
begin
  if new.version_status <> 'current' then
    return new;
  end if;
  foreach v_code in array array_remove(array[new.mdrank_code, new.mdrank_code_2], null) loop
    select i.name into v_other
    from public.ingredients i
    where i.version_status = 'current'
      and i.ingredient_group_id is distinct from new.ingredient_group_id
      and i.id <> new.id
      and v_code in (i.mdrank_code, i.mdrank_code_2)
    limit 1;
    if found then
      raise exception 'MDrank code % is already on another ingredient (%).', v_code, v_other
        using errcode = 'unique_violation';
    end if;
  end loop;
  return new;
end;
$$;

revoke execute on function public.check_ingredient_mdrank_codes() from public, anon;
grant execute on function public.check_ingredient_mdrank_codes() to authenticated;

drop trigger if exists trg_ingredients_mdrank_codes on public.ingredients;
create trigger trg_ingredients_mdrank_codes
  before insert or update of mdrank_code, mdrank_code_2, version_status on public.ingredients
  for each row execute function public.check_ingredient_mdrank_codes();
