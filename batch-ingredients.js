// ============================================================================
// batch-ingredients.js — the ingredient snapshot of a batch (batch_ingredients):
// batch amounts, deviations from the recipe, Δ batch and inventory effect,
// EBU / colour input. Rules: docs/batch-report/business-rules.md
// ("Ingredient snapshot and deviations"). Worked examples:
// docs/batch-report/test-scenarios.md ("Deviations"); test:
// tests/batch-ingredients.test.js.
//
// Browser: <script src="batch-ingredients.js"> after brew-calculations.js.
// Node: require('../batch-ingredients.js').
// ============================================================================

// Ingredient cards on the Overview, in page order.
const INGREDIENT_CARDS = [
  { key: 'malt', title: 'Malt & Grains', types: ['malt'] },
  { key: 'hops', title: 'Hops and Herbs', types: ['boil_hop', 'dry_hop'] },
  { key: 'brewhouse', title: 'Additions Brewing', types: ['brewhouse_addition'] },
  { key: 'yeast', title: 'Yeasts', types: ['yeast'] },
  { key: 'cellar', title: 'Additions Cellar', types: ['cellar_addition'] },
];

// Plain-language category per addition type (Changes vs recipe list).
const ADDITION_CATEGORY = {
  malt: 'malt', boil_hop: 'boil hop', dry_hop: 'dry hop',
  brewhouse_addition: 'brewing addition', cellar_addition: 'cellar addition', yeast: 'yeast',
  base_beer: 'base beer',
};

function toNumber(value) {
  if (value === null || value === undefined || value === '') return null;
  const n = Number(String(value).replace(',', '.'));
  return Number.isFinite(n) ? n : null;
}

/** Same number, ignoring float noise from typing (405 vs 405.0000001). */
function sameNumber(a, b) {
  if (a === null || b === null) return a === b;
  return Math.abs(a - b) < 1e-9;
}

/**
 * How a recipe amount scales to the whole batch, from its unit and type.
 * Returns { per: 'hl'|'l'|'brew'|'batch', unit } where unit is the unit of
 * the batch total. Malt, boil hop and dry hop amounts without a rate are per
 * brew (dry hop per brew: Jaap, 19-11, as in the Excel); other absolute
 * amounts are batch totals (decision 09-10).
 */
function amountBasis(additionType, unit) {
  const u = String(unit || '').trim().toLowerCase();
  if (u === 'ppm') return { per: 'l', unit: 'mg' };
  const rate = /^([a-z]+)\s*\/\s*(hl|l|brew)$/.exec(u);
  if (rate) return { per: rate[2], unit: rate[1] };
  if (!u) {
    if (additionType === 'malt') return { per: 'brew', unit: 'kg' };
    if (additionType === 'boil_hop' || additionType === 'dry_hop') return { per: 'brew', unit: 'g' };
    return null;   // unknown unit: no batch amount
  }
  if (additionType === 'malt' || additionType === 'boil_hop' || additionType === 'dry_hop') return { per: 'brew', unit: u };
  return { per: 'batch', unit: u };
}

/**
 * Volume a batch is dosed on, in hl: brews × brew volume + the beer that
 * came in from splits (Jaap, 20-10). ctx = { brewCount, brewVolumeHl, incomingHl }.
 */
function dosingVolumeHl(ctx) {
  return (toNumber(ctx.brewVolumeHl) || 0) * (toNumber(ctx.brewCount) || 0) + (toNumber(ctx.incomingHl) || 0);
}

/** Dosing context of a batch: batch row, its recipe, its batch_stages row. */
function amountContext(batch, recipe, stageRow) {
  return {
    brewCount: batch ? batch.brew_count : null,
    brewVolumeHl: recipe ? recipe.brew_volume_hl : null,
    incomingHl: stageRow ? stageRow.incoming_volume_hl : null,
  };
}

/**
 * Batch total of an amount: { q, unit } or null.
 * ctx = { brewCount, brewVolumeHl, incomingHl } (total volume = dosingVolumeHl).
 * Per brew amounts follow the brews only.
 */
function batchAmount(additionType, unit, amount, ctx) {
  const q = toNumber(amount);
  const basis = amountBasis(additionType, unit);
  if (q === null || !basis) return null;
  const brews = toNumber(ctx.brewCount) || 0;
  const totalHl = dosingVolumeHl(ctx);
  const factor = { brew: brews, hl: totalHl, l: totalHl * 100, batch: 1 }[basis.per];
  return { q: q * factor, unit: basis.unit };
}

/** Amount for one brew (Additions Brewing: "Weigh for this brew"). */
function brewAmount(additionType, unit, amount, ctx) {
  return batchAmount(additionType, unit, amount, { brewCount: 1, brewVolumeHl: ctx.brewVolumeHl, incomingHl: 0 });
}

/** Kind of change of a snapshot row: 'Added' | 'Removed' | 'Changed' | null. */
function deviationKind(row) {
  if (row.is_added) return row.is_removed ? null : 'Added';
  if (row.is_removed) return 'Removed';
  return sameNumber(toNumber(row.quantity), toNumber(row.recipe_quantity)) ? null : 'Changed';
}

/** Alpha / EBC differ from the recipe (amber, but not a stock deviation). */
function alphaDiffers(row) {
  return !row.is_added && !sameNumber(toNumber(row.alpha_pct), toNumber(row.recipe_alpha_pct));
}
function colorDiffers(row) {
  return !row.is_added && !sameNumber(toNumber(row.color_ebc), toNumber(row.recipe_color_ebc));
}

/** Δ batch of a row as { q, unit } (positive = more than the recipe), or null. */
function deviationDelta(row, ctx) {
  const kind = deviationKind(row);
  if (!kind) return null;
  const recipe = batchAmount(row.addition_type, row.unit, row.recipe_quantity, ctx);
  const batch = batchAmount(row.addition_type, row.unit, row.quantity, ctx);
  if (kind === 'Added') return batch;
  if (kind === 'Removed') return recipe ? { q: -recipe.q, unit: recipe.unit } : null;
  if (!recipe && !batch) return null;
  const unit = (batch || recipe).unit;
  return { q: (batch ? batch.q : 0) - (recipe ? recipe.q : 0), unit };
}

/**
 * Inventory effect text. Not picked yet: only the picking list changes.
 * Picked: positive Δ is an extra issue, negative a return to the same lot.
 */
function inventoryEffect(delta, orderPickingComplete, lotText) {
  if (!orderPickingComplete) return 'Picking list updated';
  const lot = lotText || 'lot to choose';
  if (!delta || delta.q === 0) return '—';
  return delta.q > 0 ? `Extra issue · ${lot}` : `Return to same lot · ${lot}`;
}

/**
 * 8000 g → '8.0 kg', 400 ml → '400 ml', 2.75 g → '2.75 g'. Amounts of 1000
 * or more of g / ml / mg move up a unit and show one decimal; others show up
 * to two decimals. signed: '+' / '−' in front.
 */
function formatAmount(amount, { signed = false } = {}) {
  if (!amount || amount.q === null || amount.q === undefined) return '—';
  let q = amount.q, unit = amount.unit;
  const up = { g: 'kg', ml: 'l', mg: 'g' }[unit];
  const scaled = !!up && Math.abs(q) >= 1000;
  if (scaled) { q /= 1000; unit = up; }
  const text = Math.abs(q).toLocaleString('en-GB', { minimumFractionDigits: scaled ? 1 : 0, maximumFractionDigits: scaled ? 1 : 2 });
  const sign = q < 0 ? '−' : signed && q > 0 ? '+' : '';
  return `${sign}${text} ${unit}`;
}

/**
 * Rows of the "Changes vs recipe" list, in card order. A row added in the
 * batch only counts once it has an amount (as the mockup).
 * names: { ingredientId: name }; lots: { ingredientId: 'LOT-1 + LOT-2' }.
 */
function deviationList(rows, ctx, { orderPickingComplete = false, names = {}, lots = {} } = {}) {
  const order = INGREDIENT_CARDS.flatMap((c) => c.types);
  return rows
    .map((row) => ({ row, kind: deviationKind(row) }))
    .filter((d) => d.kind && !(d.kind === 'Added' && toNumber(d.row.quantity) === null))
    .sort((a, b) => order.indexOf(a.row.addition_type) - order.indexOf(b.row.addition_type) || (a.row.sort_order ?? 0) - (b.row.sort_order ?? 0) || a.row.id - b.row.id)
    .map(({ row, kind }) => {
      const delta = deviationDelta(row, ctx);
      return {
        id: row.id,
        kind,
        name: names[row.ingredient_id] || row.note || '(no ingredient)',
        category: ADDITION_CATEGORY[row.addition_type] || row.addition_type,
        recipe: kind === 'Added' ? null : batchAmount(row.addition_type, row.unit, row.recipe_quantity, ctx),
        batch: kind === 'Removed' ? null : batchAmount(row.addition_type, row.unit, row.quantity, ctx),
        delta,
        effect: inventoryEffect(delta, orderPickingComplete, lots[row.ingredient_id]),
        reason: row.deviation_reason || '',
        needsReason: !String(row.deviation_reason || '').trim(),
      };
    });
}

/** Boil time in minutes from a boil-hop timing ('45', '45 min'), else null. */
function boilTimeMin(timing) {
  const m = /^\s*(\d+)\s*(min)?\s*$/i.exec(String(timing ?? ''));
  return m ? Number(m[1]) : null;
}

/**
 * Hop weights per hop over the whole batch: [{ name, boilG, dryG }], heaviest
 * first. Boil and dry hop amounts are per brew (× brews).
 */
function hopTotals(rows, ctx, names = {}) {
  const totals = new Map();
  rows.filter((r) => !r.is_removed && (r.addition_type === 'boil_hop' || r.addition_type === 'dry_hop')).forEach((r) => {
    const amount = batchAmount(r.addition_type, r.unit, r.quantity, ctx);
    if (!amount) return;
    const grams = amount.unit === 'kg' ? amount.q * 1000 : amount.unit === 'g' ? amount.q : null;
    if (grams === null) return;
    const name = names[r.ingredient_id] || r.note || '(no ingredient)';
    const t = totals.get(name) || { name, boilG: 0, dryG: 0 };
    if (r.addition_type === 'boil_hop') t.boilG += grams; else t.dryG += grams;
    totals.set(name, t);
  });
  return [...totals.values()].sort((a, b) => (b.boilG + b.dryG) - (a.boilG + a.dryG));
}

// --- Zinc sulphate (Jaap, 23-10) --------------------------------------------
// Calculated on brew day and added only on the first brewing day, all in one go
// in the first brew of that day: 4 ml solution × hl per brew × brews that day.
const ZINC_ML_PER_HL = 4;
// The solution is always made the same way: 0.176 g zinc sulphate per 4 ml
// (Jaap, 29-10). The grams are what will be taken off the stock later.
const ZINC_G_PER_ML = 0.176 / 4;

function isZincSulphate(name) {
  return /^\s*zin[kc]\s*sul(f|ph)a/i.test(String(name || ''));
}

/** { ml, text } for the brews of the first day, or null when an input is missing. */
function zincSulphateDose(brewVolumeHl, brewsFirstDay) {
  const hl = toNumber(brewVolumeHl), n = toNumber(brewsFirstDay);
  if (!(hl > 0) || !(n > 0) || !Number.isInteger(n)) return null;
  const ml = ZINC_ML_PER_HL * hl * n;
  return { ml, text: `Calculated on brew day: ${ZINC_ML_PER_HL} ml × ${hl} hl × ${n} ${n === 1 ? 'brew' : 'brews'} = ${ml} ml (${zincSulphateGrams(ml)} g)` };
}

/** Grams of zinc sulphate in `ml` solution (rounded to 0.01 g), null without a number. */
function zincSulphateGrams(ml) {
  const v = toNumber(ml);
  return v === null ? null : Math.round(v * ZINC_G_PER_ML * 100) / 100;
}

// --- Dry yeast (wishlist #22) -------------------------------------------------
// Pitched on the first brewing day: ratio (g/hl) × hl per brew × brews that
// day. The number of first-day brews is stored once on the batch
// (batches.first_day_brew_count) and drives the zinc sulphate dose too.
const CALCULATED_PREFIX = 'Calculated on brew day: ';

// Dry yeast comes in packs: always rounded up to the next whole 500 g
// (Jaap, 29-10: 2.1 kg → 2.5 kg).
const YEAST_ROUND_UP_G = 500;

/** { g, text } for a yeast ratio in g/hl, rounded up to 500 g; null when an input is missing. */
function yeastDose(ratioGPerHl, brewVolumeHl, brewsFirstDay) {
  const r = toNumber(ratioGPerHl), hl = toNumber(brewVolumeHl), n = toNumber(brewsFirstDay);
  if (!(r > 0) || !(hl > 0) || !(n > 0) || !Number.isInteger(n)) return null;
  const exact = Math.round(r * hl * n * 10) / 10;
  const g = Math.ceil(exact / YEAST_ROUND_UP_G - 1e-9) * YEAST_ROUND_UP_G;
  return { g, text: `${CALCULATED_PREFIX}${r} g/hl × ${hl} hl × ${n} ${n === 1 ? 'brew' : 'brews'} = ${exact} g, rounded up to ${g} g` };
}

/**
 * Ratio (g/hl) of a batch yeast line: its own amount while the unit is g/hl;
 * after the calculation (unit g) the ratio is read back from the reason text,
 * so a ratio changed on the Overview survives a recalculation. null otherwise.
 */
function yeastRatio(row) {
  if (/^\s*g\s*\/\s*hl\s*$/i.test(String(row.unit || ''))) return toNumber(row.quantity);
  const m = /^Calculated on brew day: ([\d.]+) g\/hl ×/.exec(String(row.deviation_reason || ''));
  return m ? Number(m[1]) : null;
}

/** Whether a line's amount was set by a brew-day calculator. */
function isCalculatedOnBrewDay(row) {
  return String(row.deviation_reason || '').startsWith(CALCULATED_PREFIX);
}

/** Rows with the zinc sulphate lines last (stable otherwise). */
function zincLast(rows, nameOf) {
  return rows.filter((r) => !isZincSulphate(nameOf(r))).concat(rows.filter((r) => isZincSulphate(nameOf(r))));
}

// --- Extra additions on Brewing (wishlist #29) --------------------------------
// The brewer adds an ingredient that is not in the recipe (e.g. filtrase) as
// an "Added" batch line, per brew or per batch. Per brew is stored as a /brew
// unit (amount × brews ticked), per batch as a plain unit (the total). Per
// brew lines sit with the other additions, per batch lines under the zinc.

/** Unit to store for an extra addition: 'g' + 'brew' → 'g/brew'; per batch stays 'g'. */
function extraAdditionUnit(unit, basis) {
  const u = String(unit || '').trim();
  if (!u || basis !== 'brew' || u.includes('/')) return u || null;
  return `${u}/brew`;
}

/** An added (not in recipe) line whose amount is a batch total. */
function isPerBatchAddition(row) {
  const basis = amountBasis(row.addition_type, row.unit);
  return !!row.is_added && !!basis && basis.per === 'batch';
}

/** Brewing additions in display order: the others, then zinc sulphate, then added per batch lines. */
function brewingAdditionOrder(rows, nameOf) {
  const perBatch = rows.filter((r) => isPerBatchAddition(r));
  return zincLast(rows.filter((r) => !isPerBatchAddition(r)), nameOf).concat(perBatch);
}

/** Total of an added line: per brew × ticked brews, per batch as entered. { q, unit } or null. */
function addedTotal(row, tickedBrews) {
  const q = toNumber(row.quantity);
  const basis = amountBasis(row.addition_type, row.unit);
  if (q === null || !basis) return null;
  if (basis.per === 'brew') return { q: q * (toNumber(tickedBrews) || 0), unit: basis.unit };
  if (basis.per === 'batch') return { q, unit: basis.unit };
  return null;
}

// --- Materials summary (Overview) -------------------------------------------
// All raw materials of a batch in one list, for booking out of stock: one line
// per ingredient (boil hop + dry hop of the same hop together), the batch total
// in one unit. Mass is added up in g, volume in ml; zinc sulphate solution
// counts as the grams of zinc sulphate that leave the stock.

const SUMMARY_TO_BASE = { mg: ['g', 0.001], g: ['g', 1], kg: ['g', 1000], ml: ['ml', 1], l: ['ml', 1000] };

/** Batch amount of a row for the summary, as { q, unit } in g/ml where possible, or null. */
function summaryAmount(row, ctx, name) {
  if (isZincSulphate(name) && String(row.unit || '').trim().toLowerCase() === 'ml') {
    const g = zincSulphateGrams(batchAmount(row.addition_type, row.unit, row.quantity, ctx)?.q);
    return g === null ? null : { q: g, unit: 'g' };
  }
  const amount = batchAmount(row.addition_type, row.unit, row.quantity, ctx);
  if (!amount) return null;
  const base = SUMMARY_TO_BASE[amount.unit];
  return base ? { q: amount.q * base[1], unit: base[0] } : amount;
}

/**
 * Lines of the materials summary, in card order (malt, hops, brewing, yeast,
 * cellar). keyOf(row) groups rows of the same ingredient (ingredient group);
 * nameOf(row) names it. A yeast still dosed in g/hl has no total yet
 * (pending: it is calculated on brew day). A line keeps its amounts per unit
 * if an ingredient is dosed in units that cannot be added up (g and ml).
 * Returns [{ key, name, roles: ['malt', …], rows, amounts: [{ q, unit }], pending }].
 */
function materialSummary(rows, ctx, keyOf, nameOf) {
  const order = INGREDIENT_CARDS.flatMap((c) => c.types);
  const lines = new Map();
  rows.filter((r) => !r.is_removed && order.includes(r.addition_type))
    .sort((a, b) => order.indexOf(a.addition_type) - order.indexOf(b.addition_type)
      || (a.sort_order ?? 0) - (b.sort_order ?? 0) || a.id - b.id)
    .forEach((r) => {
      const key = keyOf(r);
      const line = lines.get(key) || { key, name: nameOf(r), roles: [], rows: [], amounts: [], pending: false };
      lines.set(key, line);
      line.rows.push(r);
      if (!line.roles.includes(r.addition_type)) line.roles.push(r.addition_type);
      if (r.addition_type === 'yeast' && /\/\s*hl$/i.test(String(r.unit || '').trim())) { line.pending = true; return; }
      const amount = summaryAmount(r, ctx, line.name);
      if (!amount) return;
      const same = line.amounts.find((a) => a.unit === amount.unit);
      if (same) same.q += amount.q; else line.amounts.push({ ...amount });
    });
  return [...lines.values()];
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    INGREDIENT_CARDS, ADDITION_CATEGORY,
    toNumber, sameNumber, amountBasis, dosingVolumeHl, amountContext, batchAmount, brewAmount,
    deviationKind, alphaDiffers, colorDiffers, deviationDelta, inventoryEffect,
    formatAmount, deviationList, boilTimeMin, hopTotals,
    ZINC_ML_PER_HL, ZINC_G_PER_ML, isZincSulphate, zincSulphateDose, zincSulphateGrams, zincLast,
    YEAST_ROUND_UP_G, yeastDose, yeastRatio, isCalculatedOnBrewDay,
    extraAdditionUnit, isPerBatchAddition, brewingAdditionOrder, addedTotal,
    summaryAmount, materialSummary,
  };
}
