-- Lots for cellar additions without an amount (Jaap, 15-12-2026).
--
-- An "as needed" cellar addition (no amount in the recipe, e.g. Lactic Acid)
-- also asks for its lot when it is ticked; the amount is typed in the popup.
-- An amount of 0 still means "not used". "Cellar adds completed" keeps
-- waiting only for lines with an amount (batches_cellar_additions_guard is
-- unchanged): an "as needed" addition is not always used.

create or replace function public.require_addition_lots(p_batch_id bigint, p_line_ids bigint[], p_lots jsonb)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_missing text;
begin
  if not coalesce((select lots_from_stock from public.batches where id = p_batch_id), false) then return; end if;
  select string_agg(coalesce(i.name, '?'), ', ') into v_missing
    from public.batch_ingredients bi left join public.ingredients i on i.id = bi.ingredient_id
   where bi.id = any(p_line_ids) and not coalesce(bi.is_removed, false) and (bi.quantity is null or bi.quantity <> 0)
     and bi.addition_type in ('cellar_addition', 'yeast')
     and not exists (select 1 from jsonb_array_elements(coalesce(p_lots, '[]'::jsonb)) x
                      where (x->>'batch_ingredient_id')::bigint = bi.id and (x->>'quantity')::numeric > 0);
  if v_missing is not null then
    raise exception 'Choose the lot used for %.', v_missing;
  end if;
end;
$fn$;

revoke execute on function public.require_addition_lots(bigint, bigint[], jsonb) from public, anon, authenticated;
