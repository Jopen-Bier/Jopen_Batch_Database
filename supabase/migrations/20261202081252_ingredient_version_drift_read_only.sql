-- The drift check view is read-only: default privileges also granted
-- insert/update/delete to authenticated. Keep select only.
revoke insert, update, delete, truncate, references, trigger on public.ingredient_version_drift from authenticated;
grant select on public.ingredient_version_drift to authenticated;
