-- Cross-contamination limit: the unit as the specification states it (Jaap, 15-12-2026).
-- The choice "per allergenic food / per protein" was unclear; suppliers state
-- the limit in ppm or mg/kg (the same number: 1 ppm = 1 mg/kg). Each entry of
-- ingredients.cross_contact_allergens now has "unit": "ppm" | "mg/kg" instead of
-- "basis". The VITAL calculation treats the value as allergen protein, the
-- cautious reading (as in QR1146).
-- Existing entries: basis "protein" -> unit "ppm", "food" -> "mg/kg". Only the
-- key changes, so no new ingredient version; updated_at is left alone.

alter table public.ingredients drop constraint ingredients_cross_contact_allergens_check;

alter table public.ingredients disable trigger trg_ingredients_updated_at;
update public.ingredients i
set cross_contact_allergens = (
  select jsonb_agg(
           (e - 'basis') || jsonb_build_object('unit', case when e->>'basis' = 'protein' then 'ppm' else 'mg/kg' end)
           order by ord)
  from jsonb_array_elements(i.cross_contact_allergens) with ordinality as x(e, ord))
where jsonb_typeof(i.cross_contact_allergens) = 'array'
  and jsonb_array_length(i.cross_contact_allergens) > 0;
alter table public.ingredients enable trigger trg_ingredients_updated_at;

comment on column public.ingredients.cross_contact_allergens is
  'Possible cross-contamination allergens from the supplier specification. null = not assessed, [] = none possible, '
  '[{allergen, max_mg_per_kg (null = no limit given), unit: ppm|mg/kg (as stated; same value), note}]. See allergens.js.';

alter table public.ingredients add constraint ingredients_cross_contact_allergens_check check (
  cross_contact_allergens is null
  or (
    jsonb_typeof(cross_contact_allergens) = 'array'
    -- every element an object (strict: lax would unwrap a nested array)
    and not jsonb_path_exists(cross_contact_allergens, 'strict $[*] ? (@.type() != "object")')
    -- lax mode: a missing key gives an empty result, so every comparison on it is false
    and not jsonb_path_exists(cross_contact_allergens, 'lax $[*] ? (
          !(@.allergen like_regex "^(gluten|crustaceans|eggs|fish|peanuts|soybeans|milk|nuts|celery|mustard|sesame|sulphites|lupin|molluscs)$")
          || !(@.unit == "ppm" || @.unit == "mg/kg")
          || (exists(@.max_mg_per_kg) && !(@.max_mg_per_kg == null || (@.max_mg_per_kg.type() == "number" && @.max_mg_per_kg >= 0)))
        )')
  )
);
