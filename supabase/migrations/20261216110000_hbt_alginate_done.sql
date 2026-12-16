-- PGA / alginate per HBT marked as done (Jaap, 15-12): the operator enters the
-- estimated volume (planning), the ratio comes from the batch line on the
-- Overview; "Done" stores what was dosed, by whom and when, and the HBT's
-- button turns green. No sign-off (unlike Nagardo).
-- Additive: nullable columns on batch_hbts; the existing RLS policies and the
-- audit trigger (trg_batch_hbts_audit) cover them. Plain ASCII.

alter table public.batch_hbts add column if not exists alginate_volume_hl numeric;
alter table public.batch_hbts add column if not exists alginate_rate numeric;
alter table public.batch_hbts add column if not exists alginate_done_by uuid
  constraint batch_hbts_alginate_done_by_fkey references public.users(id);
alter table public.batch_hbts add column if not exists alginate_done_at timestamptz;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'batch_hbts_alginate_done_check') then
    alter table public.batch_hbts add constraint batch_hbts_alginate_done_check check (
      alginate_done_at is null
      or (alginate_done_by is not null and alginate_volume_hl > 0 and alginate_rate > 0)
    );
  end if;
end $$;
