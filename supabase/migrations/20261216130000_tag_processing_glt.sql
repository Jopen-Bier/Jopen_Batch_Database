-- Action tag "Processing GLT" (Jaap, 16-12): the beer goes from one cellar
-- tank to another over the processing street (centrifuge, pasteuriser). In
-- the Fermentation log the tag asks the tank it went to and O2 / CO2, saved
-- as a batch_tank_moves row like Transfer. Sorted just before "Processing
-- HBT". Idempotent. Plain ASCII.

insert into public.cellar_action_tags (code, label, sort_order, is_active)
select 'processing_glt', 'Processing GLT', 145, true
where not exists (select 1 from public.cellar_action_tags where code = 'processing_glt');

-- Turbidity and PU measured when the beer comes off the processing street
-- (Jaap, 16-12); only asked for "Processing GLT". Additive: nullable columns,
-- covered by the existing RLS and audit trigger of batch_tank_moves.
alter table public.batch_tank_moves add column if not exists turbidity_ebc numeric;
alter table public.batch_tank_moves add column if not exists pu numeric;
