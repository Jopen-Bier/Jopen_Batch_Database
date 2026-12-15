-- Nagardo per HBT with sign-off (Jaap, 15-12): the dose is calculated on the
-- HBT's end value with the ratio of the batch line (Overview). Two people
-- check the calculation and save it (orange); the lab signs the weighing
-- (green). The volume and ratio used are kept with the check, so a later
-- change of the end value or ratio shows the check has to be redone.
-- Additive: nullable columns on batch_hbts; the existing RLS policies and the
-- audit trigger (trg_batch_hbts_audit) cover them. Plain ASCII.

alter table public.batch_hbts add column if not exists nagardo_volume_l numeric;
alter table public.batch_hbts add column if not exists nagardo_ppm numeric;
alter table public.batch_hbts add column if not exists nagardo_checked_by_1 uuid
  constraint batch_hbts_nagardo_checked_by_1_fkey references public.users(id);
alter table public.batch_hbts add column if not exists nagardo_checked_by_2 uuid
  constraint batch_hbts_nagardo_checked_by_2_fkey references public.users(id);
alter table public.batch_hbts add column if not exists nagardo_checked_at timestamptz;
alter table public.batch_hbts add column if not exists nagardo_weighed_by uuid
  constraint batch_hbts_nagardo_weighed_by_fkey references public.users(id);
alter table public.batch_hbts add column if not exists nagardo_weighed_at timestamptz;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'batch_hbts_nagardo_check') then
    alter table public.batch_hbts add constraint batch_hbts_nagardo_check check (
      -- a check needs two different people, the volume and the ratio
      (nagardo_checked_at is null or (nagardo_checked_by_1 is not null and nagardo_checked_by_2 is not null
        and nagardo_checked_by_1 <> nagardo_checked_by_2 and nagardo_volume_l is not null and nagardo_ppm is not null))
      -- the weighing only after the check
      and (nagardo_weighed_at is null or (nagardo_checked_at is not null and nagardo_weighed_by is not null))
    );
  end if;
end $$;
