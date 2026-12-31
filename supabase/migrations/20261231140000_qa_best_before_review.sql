-- QA › THT (best before): QA's decision on raw-material lots whose
-- best-before date has passed or falls within the next week (Jaap, 31-12):
-- extend the THT to a new date, or "not extended" (do not use).
--
-- No special access: the list reads lots / lot_balances under their normal
-- RLS (QA needs the Inventory view right), and an extension changes
-- lots.best_before_date under its normal RLS (Inventory edit right). The
-- trigger below runs with the caller's own rights (not security definer).
--
-- lot_best_before_reviews: one row per decision, with the reason; append
-- only (insert with the QA sign-off right, no update or delete). It holds who
-- decided, so no claude_reader access. The date change itself is also logged
-- in inventory_audit_log by the existing lots trigger.

begin;

create table public.lot_best_before_reviews (
  id bigint generated always as identity primary key,
  lot_id bigint not null references public.lots (id) on delete cascade,
  decision text not null check (decision in ('extended', 'not_extended')),
  old_best_before date,
  new_best_before date,
  reason text not null check (btrim(reason) <> ''),
  reviewed_by uuid references public.users (id) default auth.uid(),
  reviewed_at timestamptz not null default now(),
  check ((decision = 'extended') = (new_best_before is not null))
);
create index lot_best_before_reviews_lot_id_idx on public.lot_best_before_reviews (lot_id);
comment on table public.lot_best_before_reviews is
  'QA decisions on the best-before (THT) date of a lot: extended (old -> new date) or not extended (do not use), with the reason. Append only; an extension also sets lots.best_before_date.';

alter table public.lot_best_before_reviews enable row level security;
create policy lot_best_before_reviews_select on public.lot_best_before_reviews
  for select to authenticated
  using ((select public.can_view('inventory')) or (select public.can_view('qa_signoff')));
create policy lot_best_before_reviews_insert on public.lot_best_before_reviews
  for insert to authenticated
  with check ((select public.can_edit('qa_signoff')));
revoke all on public.lot_best_before_reviews from anon, claude_reader, authenticated;
grant select, insert on public.lot_best_before_reviews to authenticated;   -- append only

-- Before insert: who / when and the old date are filled in here (not by the
-- client), the new date is checked, and an extension updates the lot. Runs
-- with the caller's rights: the lot update needs the Inventory edit right.
create function public.lot_best_before_review_apply()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_old date;
begin
  -- no "for update": that needs the Inventory edit right, and "not extended"
  -- must work with the QA sign-off right alone
  select best_before_date into v_old from public.lots where id = new.lot_id;
  if not found then
    raise exception 'Lot % not found', new.lot_id;
  end if;
  new.old_best_before := v_old;
  new.reviewed_by := auth.uid();
  new.reviewed_at := now();
  new.reason := btrim(new.reason);
  if new.decision = 'extended' then
    if new.new_best_before <= current_date then
      raise exception 'The new best-before date must be after today';
    end if;
    if v_old is not null and new.new_best_before <= v_old then
      raise exception 'The new best-before date must be later than the current one';
    end if;
    update public.lots set best_before_date = new.new_best_before where id = new.lot_id;
    if not found then
      raise exception 'You do not have the right to change this lot (Inventory edit)';
    end if;
  end if;
  return new;
end;
$$;
revoke execute on function public.lot_best_before_review_apply() from public, anon;

create trigger trg_lot_best_before_review_apply
  before insert on public.lot_best_before_reviews
  for each row execute function public.lot_best_before_review_apply();

commit;
