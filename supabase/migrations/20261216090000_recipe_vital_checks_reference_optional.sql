-- QA check of the VITAL calculation is a confirmation (Jaap, 16-12-2026): the
-- supplier specifications are already filed, so no reference is required.
-- "Mark as checked" asks only for an optional comment (stored in note); the
-- reference column stays for later use.
alter table public.recipe_vital_checks drop constraint recipe_vital_checks_reference_check;
alter table public.recipe_vital_checks alter column reference drop not null;
