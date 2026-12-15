-- QA check of the VITAL cross-contamination calculation per recipe version
-- (Jaap / Michelle, 15-12-2026). Shown in Analytics > Quality Assurance >
-- Allergens; written by roles with edit rights on "qa_signoff".
--
-- A check stores the inputs of the calculation (raw materials with a possible
-- cross-contamination, their amounts and supplier limits, the brew volume,
-- base beers, allergens the recipe contains anyway) as the page computed them
-- (recipe-vital.js). A later version of the same recipe group with the same
-- inputs counts as checked; a change of raw material or volume asks for a new
-- check. The result is kept as it was at the time of the check.

create table public.recipe_vital_checks (
  id bigint generated always as identity primary key,
  recipe_id bigint not null references public.recipes(id) on delete cascade,
  recipe_group_id uuid not null,
  inputs jsonb not null,
  result jsonb not null,
  reference text not null check (btrim(reference) <> ''),
  note text,
  checked_by uuid references public.users(id) default auth.uid(),
  checked_at timestamptz not null default now()
);
create index recipe_vital_checks_group_idx on public.recipe_vital_checks (recipe_group_id);
create index recipe_vital_checks_recipe_idx on public.recipe_vital_checks (recipe_id);
comment on table public.recipe_vital_checks is
  'QA check of the VITAL cross-contamination calculation of a recipe version; valid for later versions with the same inputs.';

-- The group always follows the recipe; who and when cannot be set by the client.
create or replace function public.recipe_vital_checks_stamp()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  select r.recipe_group_id into new.recipe_group_id from public.recipes r where r.id = new.recipe_id;
  new.checked_by := auth.uid();
  new.checked_at := now();
  return new;
end;
$$;
revoke execute on function public.recipe_vital_checks_stamp() from public, anon;
grant execute on function public.recipe_vital_checks_stamp() to authenticated;

create trigger trg_recipe_vital_checks_stamp before insert on public.recipe_vital_checks
  for each row execute function public.recipe_vital_checks_stamp();

-- RLS: read with recipes view rights; sign off and undo with qa_signoff edit
-- rights (as Undo on Intake control).
-- No update: a changed check is a new check.
alter table public.recipe_vital_checks enable row level security;

create policy recipe_vital_checks_select on public.recipe_vital_checks for select to authenticated
  using ((select public.can_view('recipes')) or (select public.can_edit('qa_signoff')));
create policy recipe_vital_checks_insert on public.recipe_vital_checks for insert to authenticated
  with check ((select public.can_edit('qa_signoff')));
create policy recipe_vital_checks_delete on public.recipe_vital_checks for delete to authenticated
  using ((select public.can_edit('qa_signoff')));

revoke all on public.recipe_vital_checks from anon;
revoke update, truncate on public.recipe_vital_checks from authenticated;
