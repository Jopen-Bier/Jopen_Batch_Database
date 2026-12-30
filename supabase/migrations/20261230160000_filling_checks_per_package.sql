-- Operator checks per package type, as on the filling forms (Jaap, 30-12-2026):
-- can, bottle and keg each have their own list (filling-checks.js).
-- Additive only: new empty columns on filling_sessions. The first package,
-- fill tube and burst bottle columns stay and are used for the same checks.
-- Existing RLS policies and grants of the table cover the new columns.

alter table public.filling_sessions
  add column if not exists cleaning_start_by uuid
    constraint filling_sessions_cleaning_start_by_fkey references public.users(id),
  add column if not exists is_cleaning_start_na boolean not null default false,
  add column if not exists cleaning_end_by uuid
    constraint filling_sessions_cleaning_end_by_fkey references public.users(id),
  add column if not exists is_cleaning_end_na boolean not null default false,
  add column if not exists seamer_checked_by uuid
    constraint filling_sessions_seamer_checked_by_fkey references public.users(id),
  add column if not exists air_blower_checked_by uuid
    constraint filling_sessions_air_blower_checked_by_fkey references public.users(id),
  add column if not exists can_pallets_checked integer
    constraint filling_sessions_can_pallets_checked_check check (can_pallets_checked >= 0),
  add column if not exists can_pallets_checked_by uuid
    constraint filling_sessions_can_pallets_checked_by_fkey references public.users(id),
  add column if not exists cork_width_checked_by uuid
    constraint filling_sessions_cork_width_checked_by_fkey references public.users(id),
  add column if not exists rinser_checked_by uuid
    constraint filling_sessions_rinser_checked_by_fkey references public.users(id),
  add column if not exists line_clean_checked_by uuid
    constraint filling_sessions_line_clean_checked_by_fkey references public.users(id);

comment on column public.filling_sessions.is_cleaning_start_na is 'Cleaning at the start: not applicable (N.A. on the form).';
comment on column public.filling_sessions.is_cleaning_end_na is 'Cleaning at the end: not applicable (N.A. on the form).';
comment on column public.filling_sessions.can_pallets_checked is 'Empty can pallets of which the 1st layer was checked for foreign materials.';
