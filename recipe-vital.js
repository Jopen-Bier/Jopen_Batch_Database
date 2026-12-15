// ============================================================================
// recipe-vital.js — VITAL cross-contamination calculation per recipe
// (Jaap / Michelle, 15-12-2026; replaces QR1146 "VITAL berekening").
//
//   kg raw material per litre beer = recipe amount converted (per brew: ÷ brew
//                                    volume; g/hl, kg/hl, ml/hl, …: per litre)
//   mg allergen per kg beer        = kg raw material per litre × supplier max
//                                    (mg/kg = ppm; beer ≈ 1 kg per litre)
//   action limit (mg/kg)           = reference dose ÷ consumption size
//                                    (Settings › VITAL calculation, allergens.js)
//
// Summed per allergen over all raw materials, base beers included (share %).
// An allergen the recipe contains anyway is declared already: no VITAL needed.
// The QA check (table recipe_vital_checks, right qa_signoff) stores the inputs;
// a later version with the same inputs stays checked (only a change of raw
// material, amount, supplier limit or volume asks for a new check).
//
// Browser: <script src="recipe-vital.js"> after allergens.js (+ jopen-utils.js
// for vitalLoad). Node: require('../recipe-vital.js'); test:
// tests/recipe-vital.test.js.
// ============================================================================

const VITAL_MASS_KG = { kg: 1, g: 1e-3, mg: 1e-6 };
const VITAL_VOLUME_L = { hl: 100, l: 1, ml: 1e-3 };
const VITAL_MAX_DEPTH = 5;   // base beer of a base beer of …

function vitalNum(v) {
  if (v === null || v === undefined || v === '') return null;
  const n = Number(String(v).replace(',', '.'));
  return Number.isFinite(n) ? n : null;
}

/**
 * How a recipe amount relates to the beer: { per: 'hl'|'l'|'brew'|'batch', unit }
 * or null (unit unknown). Same rules as amountBasis() in batch-ingredients.js:
 * malt and hops without a rate are per brew; other absolute amounts are for
 * the whole batch, which a recipe does not know.
 */
function vitalAmountBasis(additionType, unit) {
  const u = String(unit || '').trim().toLowerCase();
  if (u === 'ppm') return { per: 'l', unit: 'mg' };
  const rate = /^([a-z]+)\s*\/\s*(hl|l|brew)$/.exec(u);
  if (rate) return { per: rate[2], unit: rate[1] };
  const perBrew = additionType === 'malt' || additionType === 'boil_hop' || additionType === 'dry_hop';
  if (!u) {
    if (additionType === 'malt') return { per: 'brew', unit: 'kg' };
    if (additionType === 'boil_hop' || additionType === 'dry_hop') return { per: 'brew', unit: 'g' };
    return null;
  }
  return { per: perBrew ? 'brew' : 'batch', unit: u };
}

/**
 * kg raw material per litre beer for one recipe line.
 * Returns { kgPerL, densityAssumed } or { problem }.
 */
function vitalKgPerLitre(additionType, quantity, unit, brewVolumeHl, density) {
  const q = vitalNum(quantity);
  if (q === null) return { problem: 'no amount in the recipe' };
  const basis = vitalAmountBasis(additionType, unit);
  if (!basis) return { problem: `unit "${unit || '—'}" cannot be converted` };
  if (basis.per === 'batch') return { problem: `amount in ${unit} for the whole batch: not known per litre in the recipe` };
  let kg;
  let densityAssumed = false;
  if (VITAL_MASS_KG[basis.unit] !== undefined) {
    kg = q * VITAL_MASS_KG[basis.unit];
  } else if (VITAL_VOLUME_L[basis.unit] !== undefined) {
    const d = vitalNum(density);
    densityAssumed = !(d > 0);
    kg = q * VITAL_VOLUME_L[basis.unit] * (densityAssumed ? 1 : d);
  } else {
    return { problem: `unit "${unit}" cannot be converted to kg` };
  }
  let litres;
  if (basis.per === 'l') litres = 1;
  else if (basis.per === 'hl') litres = 100;
  else {
    const v = vitalNum(brewVolumeHl);
    if (!(v > 0)) return { problem: 'the recipe has no brew volume' };
    litres = v * 100;
  }
  return { kgPerL: kg / litres, densityAssumed };
}

function vitalCrossEntries(ingredient) {
  const cc = ingredient && ingredient.cross_contact_allergens;
  return Array.isArray(cc) ? cc.filter((e) => e && e.allergen) : [];
}

function vitalContains(ingredient) {
  let a = ingredient && ingredient.allergens;
  if (typeof a === 'string') { try { a = JSON.parse(a); } catch (e) { a = []; } }
  return Array.isArray(a) ? a.map((x) => String(x).trim()).filter(Boolean) : [];
}

/** JSON with sorted object keys: the same inputs always give the same text. */
function vitalCanonical(value) {
  if (Array.isArray(value)) return `[${value.map(vitalCanonical).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value).sort().map((k) => `${JSON.stringify(k)}:${vitalCanonical(value[k])}`).join(',')}}`;
  }
  return JSON.stringify(value === undefined ? null : value);
}

/**
 * Analysis of one recipe.
 * recipe = { id, groupId, name, version, brewVolumeHl, lines: [{ additionType,
 *   quantity, unit, sourceGroupId, ingredient: { id, name, allergens,
 *   cross_contact_allergens, density } }] }
 * resolveGroup(groupId) -> recipe (newest version of that group) or null.
 * Returns { contains: [allergen], contributions: [...], problems: [text], inputs }.
 */
function vitalAnalyse(recipe, resolveGroup, seen, depth) {
  const visited = new Set(seen || []);
  visited.add(recipe.groupId);
  const contains = new Set();
  const contributions = [];
  const problems = [];
  const inputLines = [];
  const inputBase = [];

  for (const line of recipe.lines || []) {
    if (line.additionType === 'base_beer') {
      const share = vitalNum(line.quantity);
      const src = line.sourceGroupId && resolveGroup ? resolveGroup(line.sourceGroupId) : null;
      if (!src) { problems.push('a base beer could not be found'); continue; }
      if (visited.has(src.groupId) || (depth || 0) >= VITAL_MAX_DEPTH) { problems.push(`base beer ${src.name} refers back to itself`); continue; }
      if (!(share > 0)) { problems.push(`base beer ${src.name} has no share`); continue; }
      const sub = vitalAnalyse(src, resolveGroup, visited, (depth || 0) + 1);
      sub.contains.forEach((a) => contains.add(a));
      sub.problems.forEach((p) => problems.push(`${src.name}: ${p}`));
      for (const c of sub.contributions) {
        contributions.push({
          ...c,
          via: [`${src.name} (${share} %)`, ...c.via],
          factor: c.factor * share / 100,
          mgPerKg: c.mgPerKg === null ? null : c.mgPerKg * share / 100,
        });
      }
      if (sub.inputs.l.length || sub.inputs.b.length) inputBase.push([src.groupId, share, sub.inputs]);
      continue;
    }
    const ing = line.ingredient;
    if (!ing) continue;
    vitalContains(ing).forEach((a) => contains.add(a));
    const cc = vitalCrossEntries(ing);
    if (!cc.length) continue;
    const amount = vitalKgPerLitre(line.additionType, line.quantity, line.unit, recipe.brewVolumeHl, ing.density);
    for (const e of cc) {
      const max = vitalNum(e.max_mg_per_kg);
      const problem = amount.problem || (max === null ? 'no maximum from the supplier' : null);
      contributions.push({
        allergen: e.allergen,
        ingredientId: ing.id,
        ingredientName: ing.name,
        via: [],
        quantity: vitalNum(line.quantity),
        unit: line.unit || '',
        max,
        maxUnit: e.unit || 'mg/kg',
        kgPerL: amount.problem ? null : amount.kgPerL,   // in the recipe that uses it
        factor: 1,                                        // share of that recipe in this beer
        mgPerKg: problem ? null : amount.kgPerL * max,
        densityAssumed: !!amount.densityAssumed,
        problem,
      });
    }
    inputLines.push([ing.id, line.additionType || null, vitalNum(line.quantity), line.unit || null, vitalNum(ing.density),
      cc.map((e) => [e.allergen, vitalNum(e.max_mg_per_kg), e.unit || null]).sort((a, b) => vitalCanonical(a).localeCompare(vitalCanonical(b)))]);
  }

  const byText = (a, b) => vitalCanonical(a).localeCompare(vitalCanonical(b));
  const inputs = {
    v: vitalNum(recipe.brewVolumeHl),
    l: inputLines.sort(byText),
    b: inputBase.sort(byText),
  };
  return { contains: [...contains].sort(), contributions, problems, inputs };
}

/**
 * Fingerprint for the QA check: the analysis inputs plus the allergens the
 * recipe contains anyway (those decide which cross-contamination counts).
 * null when the recipe has nothing to check.
 */
function vitalInputs(analysis) {
  if (!analysis.contributions.length) return null;
  return { ...analysis.inputs, c: analysis.contains };
}

/**
 * Result per allergen. doses = { allergen: { reference_dose_mg, fixed_limit_mg_per_kg } },
 * consumptionKg from vital_settings. status: contained | above | incomplete | below.
 */
function vitalSummary(analysis, doses, consumptionKg) {
  const limitOf = typeof vitalActionLimit === 'function' ? vitalActionLimit
    : require('./allergens.js').vitalActionLimit;
  const groups = new Map();
  for (const c of analysis.contributions) {
    if (!groups.has(c.allergen)) groups.set(c.allergen, []);
    groups.get(c.allergen).push(c);
  }
  return [...groups.entries()].map(([allergen, list]) => {
    const limit = limitOf((doses || {})[allergen], consumptionKg);
    const mgPerKg = list.reduce((s, c) => s + (c.mgPerKg || 0), 0);
    const complete = list.every((c) => c.mgPerKg !== null);   // false: mgPerKg is a lower bound
    const reasons = [...new Set(list.filter((c) => c.problem).map((c) => `${c.ingredientName}: ${c.problem}`))];
    if (limit === null) reasons.push('no reference dose in Settings › VITAL calculation');
    let status;
    if (analysis.contains.includes(allergen)) status = 'contained';
    else if (limit !== null && mgPerKg > limit) status = 'above';
    else if (reasons.length) status = 'incomplete';
    else status = 'below';
    return { allergen, contributions: list, mgPerKg, complete, limit, ratio: limit && complete ? mgPerKg / limit : null, status, reasons };
  }).sort((a, b) => VITAL_STATUS_ORDER.indexOf(a.status) - VITAL_STATUS_ORDER.indexOf(b.status) || a.allergen.localeCompare(b.allergen));
}

const VITAL_STATUS_ORDER = ['above', 'incomplete', 'below', 'contained'];
const VITAL_STATUS_LABELS = {
  above: 'Above action limit',
  incomplete: 'Cannot calculate',
  below: 'Below action limit',
  contained: 'Contains it anyway',
};

/** Worst status of a recipe (order above), or null with nothing to check. */
function vitalRecipeStatus(summary, analysis) {
  if (!summary.length) return null;
  if (analysis && analysis.problems && analysis.problems.length && !summary.some((s) => s.status === 'above')) return 'incomplete';
  for (const st of VITAL_STATUS_ORDER) if (summary.some((s) => s.status === st)) return st;
  return null;
}

/**
 * QA state of a recipe from the checks of its group (newest first or not):
 * { state: 'checked'|'recheck'|'open'|'not_needed', check }.
 * checked = a check with the same inputs (this or another version of the group).
 */
function vitalCheckState(checks, groupId, inputs, recipeStatus) {
  const ofGroup = (checks || []).filter((c) => c.recipe_group_id === groupId)
    .sort((a, b) => String(b.checked_at).localeCompare(String(a.checked_at)));
  const key = vitalCanonical(inputs);
  const same = ofGroup.find((c) => vitalCanonical(c.inputs) === key);
  if (same) return { state: 'checked', check: same };
  if (recipeStatus === 'contained') return { state: 'not_needed', check: null };
  if (ofGroup.length) return { state: 'recheck', check: ofGroup[0] };
  return { state: 'open', check: null };
}

/** Result snapshot stored with a QA check. */
function vitalResultSnapshot(summary, consumptionKg) {
  return {
    consumption_kg: vitalNum(consumptionKg),
    allergens: summary.map((s) => ({
      allergen: s.allergen,
      status: s.status,
      mg_per_kg: s.complete ? s.mgPerKg : null,
      limit_mg_per_kg: s.limit,
      materials: s.contributions.map((c) => [...c.via, c.ingredientName].join(' › ')),
    })),
  };
}

/** Amount in the beer for display: "14.4", "≥ 14.4" (part unknown) or "?". */
function vitalAmountText(s) {
  if (s.complete) return `${vitalFormat(s.mgPerKg)} mg/kg`;
  return s.mgPerKg > 0 ? `≥ ${vitalFormat(s.mgPerKg)} mg/kg` : '? mg/kg';
}

/** "1.23" style number for mg/kg, with a few significant digits. */
function vitalFormat(n) {
  if (n === null || n === undefined || !Number.isFinite(n)) return '—';
  const digits = n >= 100 ? 0 : n >= 10 ? 1 : n >= 1 ? 2 : 3;
  return n.toLocaleString('en-GB', { maximumFractionDigits: digits, minimumFractionDigits: 0 });
}

// ---------------------------------------------------------------------------
// Product sheet (step 3): only the outcome. Allergens above the action limit
// are added to the allergen text as "May contain: …"; the page warns when the
// QA check is missing or out of date, or the calculation is incomplete.
// ---------------------------------------------------------------------------

/** Allergen keys above the action limit, sorted. */
function vitalMayContain(summary) {
  return (summary || []).filter((s) => s.status === 'above').map((s) => s.allergen).sort();
}

/** Allergen text of the product sheet with "May contain: …" added. */
function vitalAllergenText(baseText, mayContainKeys) {
  const base = baseText || '';
  if (!mayContainKeys || !mayContainKeys.length) return base;
  const label = (k) => k.charAt(0).toUpperCase() + k.slice(1);   // same style as psBerekenAllergenen
  const text = `May contain: ${mayContainKeys.map(label).join(', ')}`;
  return base ? `${base}. ${text}` : text;
}

/**
 * Warning for the product sheet, or null. vital = { status, qa, summary } or { error }.
 * The QA check covers an incomplete calculation too (QA accepted it).
 */
function vitalSheetWarning(vital) {
  if (!vital) return null;
  if (vital.error) return `The cross-contamination (VITAL) could not be calculated: ${vital.error}`;
  if (!vital.status || !vital.qa) return null;
  if (vital.qa.state === 'checked' || vital.qa.state === 'not_needed') return null;
  const what = vital.qa.state === 'recheck'
    ? 'A raw material, amount, supplier maximum or brew volume changed since the QA check of the cross-contamination (VITAL).'
    : 'QA has not checked the cross-contamination (VITAL) of this recipe yet.';
  const incomplete = vital.status === 'incomplete' ? ' The calculation is not complete, so "may contain" may be missing.' : '';
  return `${what}${incomplete}`;
}

// ---------------------------------------------------------------------------
// Loading (browser): recipes, their lines with the allergen data of the
// ingredients, base beers followed to the newest version of their group.
// recipeIds = null: the newest version of every recipe group that is not
// archived (the QA list); else just those recipes (the recipe page).
// ---------------------------------------------------------------------------
async function vitalLoad(client, recipeIds) {
  const all = await fetchAllRows(client.from('recipes')
    .select('id, name, recipe_group_id, version_major, version_minor, status, brew_volume_hl').order('id'));
  if (all.error) throw all.error;
  const newest = new Map();
  for (const r of all.data) {
    const cur = newest.get(r.recipe_group_id);
    if (!cur || r.version_major > cur.version_major || (r.version_major === cur.version_major && r.version_minor > cur.version_minor)) newest.set(r.recipe_group_id, r);
  }
  const byId = new Map(all.data.map((r) => [r.id, r]));

  const ingRes = await fetchAllRows(client.from('ingredients')
    .select('id, name, allergens, cross_contact_allergens, density').order('id'));
  if (ingRes.error) throw ingRes.error;
  const ingredients = new Map(ingRes.data.map((i) => [i.id, i]));

  const start = recipeIds ? recipeIds.filter((id) => byId.has(id))
    : [...newest.values()].filter((r) => r.status !== 'archived').map((r) => r.id);
  const lines = new Map();   // recipe id -> lines
  let pending = [...new Set(start)];
  while (pending.length) {
    for (let i = 0; i < pending.length; i += 150) {
      const ids = pending.slice(i, i + 150);
      const res = await fetchAllRows(client.from('recipe_ingredients')
        .select('id, recipe_id, ingredient_id, addition_type, quantity, unit, source_recipe_group_id')
        .in('recipe_id', ids).order('id'));
      if (res.error) throw res.error;
      ids.forEach((id) => lines.set(id, []));
      res.data.forEach((l) => lines.get(l.recipe_id).push(l));
    }
    const next = new Set();
    for (const id of pending) {
      for (const l of lines.get(id)) {
        const src = l.addition_type === 'base_beer' ? newest.get(l.source_recipe_group_id) : null;
        if (src && !lines.has(src.id)) next.add(src.id);
      }
    }
    pending = [...next];
  }

  const model = (r) => ({
    id: r.id,
    groupId: r.recipe_group_id,
    name: r.name,
    version: `${r.version_major ?? 1}.${r.version_minor ?? 0}`,
    status: r.status,
    brewVolumeHl: r.brew_volume_hl,
    lines: (lines.get(r.id) || []).map((l) => ({
      additionType: l.addition_type,
      quantity: l.quantity,
      unit: l.unit,
      sourceGroupId: l.source_recipe_group_id,
      ingredient: l.ingredient_id ? ingredients.get(l.ingredient_id) || null : null,
    })),
  });
  const models = new Map();
  const modelOf = (r) => { if (!models.has(r.id)) models.set(r.id, model(r)); return models.get(r.id); };
  const resolveGroup = (groupId) => { const r = newest.get(groupId); return r ? modelOf(r) : null; };

  const [settings, doses] = await Promise.all([
    client.from('vital_settings').select('consumption_size_kg').maybeSingle(),
    client.from('vital_reference_doses').select('allergen, reference_dose_mg, fixed_limit_mg_per_kg'),
  ]);
  if (settings.error) throw settings.error;
  if (doses.error) throw doses.error;
  const doseMap = {};
  (doses.data || []).forEach((d) => { doseMap[d.allergen] = d; });

  return {
    recipes: start.map((id) => modelOf(byId.get(id))),
    recipeById: byId,
    resolveGroup,
    doses: doseMap,
    consumptionKg: settings.data ? settings.data.consumption_size_kg : null,
  };
}

/** Full result for one loaded recipe: analysis, summary, status, inputs. */
function vitalEvaluate(recipe, data) {
  const analysis = vitalAnalyse(recipe, data.resolveGroup);
  const summary = vitalSummary(analysis, data.doses, data.consumptionKg);
  return { recipe, analysis, summary, status: vitalRecipeStatus(summary, analysis), inputs: vitalInputs(analysis) };
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    VITAL_STATUS_ORDER, VITAL_STATUS_LABELS,
    vitalAmountBasis, vitalKgPerLitre, vitalCanonical, vitalAnalyse, vitalInputs, vitalSummary,
    vitalRecipeStatus, vitalCheckState, vitalResultSnapshot, vitalFormat, vitalAmountText, vitalEvaluate,
    vitalMayContain, vitalAllergenText, vitalSheetWarning,
  };
}
