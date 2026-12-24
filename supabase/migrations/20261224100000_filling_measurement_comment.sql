-- Comment per filling measurement (request from filling, Jaap, 24-12), shown
-- as the last column of the measurement table on the Filling tab. Additive:
-- nullable column, covered by the existing RLS and audit trigger of
-- filling_measurements. Idempotent. Plain ASCII.

alter table public.filling_measurements add column if not exists comment text;
