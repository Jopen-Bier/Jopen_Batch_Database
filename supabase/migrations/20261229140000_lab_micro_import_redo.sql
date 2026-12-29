-- Lab: remove the first micro import, so it can be done again (Jaap, 29-12).
--
-- The browser's Excel reader (ExcelJS) drops a formula result of 0, so the
-- first import of the micro workbook lost every zero count: 648 of 1,427
-- samples came in, with only their nonzero values. lab-import.js now works
-- such a value out again from the plate count. This removes those imported
-- micro samples (their results go with them through the foreign key); the
-- deletes are written to batch_audit_log by the audit triggers. Physical
-- imports and samples entered in JERP are not touched.

begin;

do $$
begin
  if exists (
    select 1 from public.lab_micro_plates p
    join public.lab_samples s on s.id = p.sample_id
    where s.source = 'import' and s.import_ref like 'micro|%'
  ) then
    raise exception 'An imported micro sample is on a plate: nothing removed';
  end if;
end $$;

delete from public.lab_samples
where source = 'import' and import_ref like 'micro|%';

commit;
