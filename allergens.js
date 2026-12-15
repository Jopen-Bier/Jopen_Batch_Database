// allergens.js — the 14 EU allergens and the cross-contamination field of an
// ingredient (ingredients.cross_contact_allergens). Shared by ingredienten.html
// and analytics.html; Node test: tests/allergens.test.js.
//
// ingredients.allergens: what the ingredient contains by composition.
//   null = not assessed, [] = checked, none, ['mustard', ...] = contains.
// ingredients.cross_contact_allergens: what may be present through
// cross-contamination at the supplier ("contamination possible" on the
// supplier's specification), with the maximum the supplier states.
//   null = not assessed, [] = checked, none possible,
//   [{ allergen: 'mustard', max_mg_per_kg: 50, unit: 'mg/kg', note: '...' }, ...]
//   max_mg_per_kg: the supplier's upper limit, null when the supplier gives
//     none. unit: 'ppm' or 'mg/kg', as the specification states it; the
//     number is the same (1 ppm = 1 mg/kg). VITAL treats it as allergen
//     protein, the cautious reading (as in QR1146).
// The VITAL calculation per recipe (step 2) uses these limits.

const ALLERGEN_LIST = [
  ['gluten', 'Cereals containing gluten'],
  ['crustaceans', 'Crustaceans'],
  ['eggs', 'Eggs'],
  ['fish', 'Fish'],
  ['peanuts', 'Peanuts'],
  ['soybeans', 'Soybeans'],
  ['milk', 'Milk (incl. lactose)'],
  ['nuts', 'Tree nuts'],
  ['celery', 'Celery'],
  ['mustard', 'Mustard'],
  ['sesame', 'Sesame seeds'],
  ['sulphites', 'Sulphur dioxide & sulphites'],
  ['lupin', 'Lupin'],
  ['molluscs', 'Molluscs'],
];

const ALLERGEN_LABELS = Object.fromEntries(ALLERGEN_LIST);

const CROSS_CONTACT_UNITS = ['mg/kg', 'ppm'];

/** Unit a newly ticked allergen starts with: gluten limits are usually given in ppm. */
function defaultCrossContactUnit(allergen) {
  return allergen === 'gluten' ? 'ppm' : 'mg/kg';
}

function allergenLabel(key) {
  return ALLERGEN_LABELS[key] || key;
}

function parseJsonArray(value) {
  if (typeof value === 'string') {
    try { value = JSON.parse(value); } catch (e) { return null; }
  }
  return Array.isArray(value) ? value : null;
}

/** 'unknown' (not assessed) | 'none' (checked, none possible) | 'no_limit' | 'possible'. */
function crossContactStatus(entries) {
  const list = parseJsonArray(entries);
  if (!list) return 'unknown';
  if (list.length === 0) return 'none';
  return list.some((e) => e.max_mg_per_kg == null) ? 'no_limit' : 'possible';
}

function formatLimit(entry) {
  if (entry.max_mg_per_kg == null) return 'no limit given';
  const n = Number(entry.max_mg_per_kg);
  const shown = Number.isInteger(n) ? String(n) : String(n).replace('.', ',');
  return `max ${shown} ${entry.unit === 'ppm' ? 'ppm' : 'mg/kg'}`;
}

/** "Mustard (max 50 mg/kg), Cereals containing gluten (max 20 mg protein/kg)". */
function crossContactText(entries) {
  const list = parseJsonArray(entries);
  if (!list) return 'Not assessed';
  if (list.length === 0) return 'None';
  return sortByAllergen(list).map((e) => `${allergenLabel(e.allergen)} (${formatLimit(e)})`).join(', ');
}

function sortByAllergen(list) {
  const order = (k) => { const i = ALLERGEN_LIST.findIndex(([key]) => key === k); return i < 0 ? 99 : i; };
  return [...list].sort((a, b) => order(a.allergen) - order(b.allergen));
}

/**
 * Checks a cross-contamination list against the contains-list of the same
 * ingredient. Returns an error text, or null when valid. Mirrors the check
 * constraint on ingredients.cross_contact_allergens (plus the cross-field rule).
 */
function crossContactError(entries, containsKeys) {
  if (entries == null) return null;
  if (!Array.isArray(entries)) return 'Cross-contamination must be a list.';
  const seen = new Set();
  const contains = new Set(Array.isArray(containsKeys) ? containsKeys : []);
  for (const e of entries) {
    if (!e || !ALLERGEN_LABELS[e.allergen]) return `Unknown allergen: ${e && e.allergen}`;
    const label = allergenLabel(e.allergen);
    if (seen.has(e.allergen)) return `${label} is listed twice.`;
    seen.add(e.allergen);
    if (contains.has(e.allergen)) return `${label} is already an ingredient of the product; cross-contamination does not apply.`;
    if (e.max_mg_per_kg != null && !(typeof e.max_mg_per_kg === 'number' && e.max_mg_per_kg >= 0 && isFinite(e.max_mg_per_kg))) {
      return `${label}: the maximum must be a number of 0 or more.`;
    }
    if (!CROSS_CONTACT_UNITS.includes(e.unit)) return `${label}: choose the unit (ppm or mg/kg).`;
  }
  return null;
}

/**
 * VITAL action limit in mg per kg beer for one allergen (settings:
 * vital_reference_doses + vital_settings.consumption_size_kg).
 * Reference dose (mg protein) / consumption size (kg); a fixed limit
 * (sulphites, legal 10 mg/kg) is used as it is. null when not set.
 */
function vitalActionLimit(dose, consumptionKg) {
  if (!dose) return null;
  if (dose.fixed_limit_mg_per_kg != null) return Number(dose.fixed_limit_mg_per_kg);
  if (dose.reference_dose_mg == null || !(Number(consumptionKg) > 0)) return null;
  return Number(dose.reference_dose_mg) / Number(consumptionKg);
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    ALLERGEN_LIST, ALLERGEN_LABELS, CROSS_CONTACT_UNITS,
    allergenLabel, defaultCrossContactUnit, crossContactStatus, crossContactText, crossContactError, vitalActionLimit,
  };
}
