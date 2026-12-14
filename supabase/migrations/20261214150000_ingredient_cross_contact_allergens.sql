-- Cross-contamination allergens per ingredient (Michelle / Jaap, 14-12-2026).
-- Supplier specifications list allergens "present by composition" and
-- "contamination possible" (e.g. coriander seed: mustard < 50 mg/kg).
-- ingredients.allergens holds the first; this column holds the second, with
-- the maximum the supplier states, for the VITAL calculation per recipe.
--   null = not assessed, [] = checked, none possible,
--   [{"allergen": "mustard", "max_mg_per_kg": 50, "basis": "food", "note": "..."}]
--   max_mg_per_kg: null when the supplier gives no limit.
--   basis: "food" = mg allergenic food per kg, "protein" = mg allergen protein per kg.
-- The ingredient version functions copy every column, so new versions carry it.
-- Existing RLS on ingredients covers the column; no new grants needed.

alter table public.ingredients add column cross_contact_allergens jsonb;

comment on column public.ingredients.cross_contact_allergens is
  'Possible cross-contamination allergens from the supplier specification. null = not assessed, [] = none possible, '
  '[{allergen, max_mg_per_kg (null = no limit given), basis: food|protein, note}]. See allergens.js.';

alter table public.ingredients add constraint ingredients_cross_contact_allergens_check check (
  cross_contact_allergens is null
  or (
    jsonb_typeof(cross_contact_allergens) = 'array'
    -- every element an object (strict: lax would unwrap a nested array)
    and not jsonb_path_exists(cross_contact_allergens, 'strict $[*] ? (@.type() != "object")')
    -- lax mode: a missing key gives an empty result, so every comparison on it is false
    and not jsonb_path_exists(cross_contact_allergens, 'lax $[*] ? (
          !(@.allergen like_regex "^(gluten|crustaceans|eggs|fish|peanuts|soybeans|milk|nuts|celery|mustard|sesame|sulphites|lupin|molluscs)$")
          || !(@.basis == "food" || @.basis == "protein")
          || (exists(@.max_mg_per_kg) && !(@.max_mg_per_kg == null || (@.max_mg_per_kg.type() == "number" && @.max_mg_per_kg >= 0)))
        )')
  )
);
