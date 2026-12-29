-- Lab: imported micro values as whole numbers (Jaap, 29-12).
--
-- The micro import worked a cfu value out again from its plate count without
-- rounding it (7 / 50 × 100 × 3 gave 42.00000000000001), and took two values
-- with a fraction over from Excel (2.8, 5.2). cfu is a whole number in JERP
-- (lab-micro.js cfuPer100ml rounds a count); lab-import.js now rounds too.
-- This rounds the 40 such values in place. The triggers judge them again
-- (no verdict changes: checked on production) and the audit log records it.

update public.lab_results r
set value_number = round(r.value_number)
from public.lab_samples s, public.lab_parameters p
where s.id = r.sample_id
  and p.id = r.parameter_id
  and p.category = 'micro'
  and s.source = 'import'
  and s.import_ref like 'micro|%'
  and r.value_number <> round(r.value_number);
