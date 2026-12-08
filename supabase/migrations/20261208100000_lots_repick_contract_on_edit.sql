-- Editing a book-in (Stock overview > lot > Edit booking, Jaap 08-12): the
-- contract line is picked again when what decides it changes. Plain ASCII.
--
-- On insert nothing changes (pick when none is given). On update the line is
-- picked again when the supplier, the ingredient or the date that counts
-- (order date, else received date) changes, or when the new unit cannot be
-- converted to the unit of the current line (g/kg, ml/l). A change of
-- quantity alone keeps the line: contract_line_status recomputes booked and
-- open from the lot. Book-ins from before contracts existed (created before
-- 10-11, never linked) stay unlinked, as agreed on 10-11.

begin;

create or replace function public.lots_pick_contract_line()
returns trigger language plpgsql set search_path to 'public' as $$
declare
  line_unit text;
begin
  if tg_op = 'INSERT' then
    if new.contract_line_id is null and new.supplier is not null then
      new.contract_line_id := pick_contract_line(new.supplier, new.ingredient_id,
        coalesce(new.order_date, new.received_date), new.unit);
    end if;
    return new;
  end if;

  -- UPDATE
  if old.contract_line_id is null and old.created_at < timestamptz '2026-11-10' then
    return new;
  end if;
  if new.contract_line_id is not null then
    select unit into line_unit from contract_lines where id = new.contract_line_id;
  end if;
  if new.supplier is distinct from old.supplier
     or new.ingredient_id is distinct from old.ingredient_id
     or coalesce(new.order_date, new.received_date) is distinct from coalesce(old.order_date, old.received_date)
     or (line_unit is not null and convert_quantity(1, coalesce(new.unit, line_unit), line_unit) is null) then
    new.contract_line_id := case when new.supplier is null then null
      else pick_contract_line(new.supplier, new.ingredient_id, coalesce(new.order_date, new.received_date), new.unit) end;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_lots_pick_contract_line on public.lots;
create trigger trg_lots_pick_contract_line before insert or update on public.lots
  for each row execute function public.lots_pick_contract_line();

commit;
