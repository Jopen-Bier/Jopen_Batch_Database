-- Dosed amounts that differ from the calculation (Jaap, 16-12). A ticked
-- addition counts as dosed at its calculated amount; only when the operator
-- changes that amount a row is stored here, for the tick per HBT
-- (batch_dosing_checks) or for the log entry tag that ticked off the plan
-- step (fermentation_log_entry_tags). The Overview shows the dosed total next
-- to the plan (dosed-amounts.js). Removing the tick removes the row.
-- quantity is in the line's batch unit (g, mg, ml, l: amountBasis).
-- RLS as batch_dosing_checks; audit via log_batch_change(). Plain ASCII.

create table if not exists public.batch_ingredient_dosings (
  id bigint generated always as identity primary key,
  batch_id bigint not null references public.batches(id) on delete cascade,
  batch_ingredient_id bigint not null references public.batch_ingredients(id) on delete cascade,
  dosing_check_id bigint references public.batch_dosing_checks(id) on delete cascade,
  log_entry_tag_id bigint references public.fermentation_log_entry_tags(id) on delete cascade,
  quantity numeric not null check (quantity >= 0),
  unit text not null,
  created_at timestamptz not null default now(),
  created_by uuid references public.users(id),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id),
  constraint batch_ingredient_dosings_one_source check ((dosing_check_id is null) <> (log_entry_tag_id is null))
);
create unique index if not exists batch_ingredient_dosings_check_key
  on public.batch_ingredient_dosings (batch_ingredient_id, dosing_check_id) where dosing_check_id is not null;
create unique index if not exists batch_ingredient_dosings_tag_key
  on public.batch_ingredient_dosings (batch_ingredient_id, log_entry_tag_id) where log_entry_tag_id is not null;
create index if not exists idx_batch_ingredient_dosings_batch on public.batch_ingredient_dosings (batch_id);

alter table public.batch_ingredient_dosings enable row level security;
drop policy if exists batch_ingredient_dosings_select on public.batch_ingredient_dosings;
create policy batch_ingredient_dosings_select on public.batch_ingredient_dosings for select to authenticated using ((select can_view('batches')));
drop policy if exists batch_ingredient_dosings_insert on public.batch_ingredient_dosings;
create policy batch_ingredient_dosings_insert on public.batch_ingredient_dosings for insert to authenticated with check ((select can_edit('batches')));
drop policy if exists batch_ingredient_dosings_update on public.batch_ingredient_dosings;
create policy batch_ingredient_dosings_update on public.batch_ingredient_dosings for update to authenticated using ((select can_edit('batches'))) with check ((select can_edit('batches')));
drop policy if exists batch_ingredient_dosings_delete on public.batch_ingredient_dosings;
create policy batch_ingredient_dosings_delete on public.batch_ingredient_dosings for delete to authenticated using ((select can_edit('batches')));

revoke all on public.batch_ingredient_dosings from anon;
grant select, insert, update, delete on public.batch_ingredient_dosings to authenticated;

drop trigger if exists trg_batch_ingredient_dosings_audit on public.batch_ingredient_dosings;
create trigger trg_batch_ingredient_dosings_audit after insert or update or delete on public.batch_ingredient_dosings
  for each row execute function public.log_batch_change();
drop trigger if exists trg_batch_ingredient_dosings_updated_at on public.batch_ingredient_dosings;
create trigger trg_batch_ingredient_dosings_updated_at before update on public.batch_ingredient_dosings
  for each row execute function public.set_updated_at();
