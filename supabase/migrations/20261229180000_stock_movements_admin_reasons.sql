-- Book-out reasons split in two groups (Jaap, 29-12-2026):
--   Batch addition: normal, off_recipe   -> a beer batch is required
--   Administrative: spoilage, correction, on_loan -> no batch needed
-- Adds 'on_loan' and enforces the batch for batch additions.
-- Every existing row has a batch_id, so the new check cannot fail on old data.
alter table public.stock_movements drop constraint stock_movements_reason_check;
alter table public.stock_movements add constraint stock_movements_reason_check
  check (reason = any (array['normal', 'off_recipe', 'spoilage', 'correction', 'on_loan']));
alter table public.stock_movements add constraint stock_movements_batch_reason_check
  check (reason not in ('normal', 'off_recipe') or batch_id is not null);
