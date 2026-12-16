-- Action tag "Processing GLT" (Jaap, 16-12): the beer goes from one cellar
-- tank to another over the processing street (centrifuge, pasteuriser). In
-- the Fermentation log the tag asks the tank it went to and O2 / CO2, saved
-- as a batch_tank_moves row like Transfer. Sorted just before "Processing
-- HBT". Data only, idempotent. Plain ASCII.

insert into public.cellar_action_tags (code, label, sort_order, is_active)
select 'processing_glt', 'Processing GLT', 145, true
where not exists (select 1 from public.cellar_action_tags where code = 'processing_glt');
