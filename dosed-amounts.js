// ============================================================================
// dosed-amounts.js — what was actually dosed of a cellar addition, for the
// Overview (Jaap, 16-12). The Overview's batch amount is the plan (ratio ×
// brews × brew volume); because of losses the real dose differs a little.
//
// Where the dose comes from (an amount is only stored when someone changes
// it, batch_ingredient_dosings; otherwise the calculated amount counts):
// - Nagardo: the checked calculation per HBT (end volume × ppm, batch_hbts).
// - PGA / alginate: the calculation marked done per HBT (estimate × l/hl).
// - Additions at processing, ticked per HBT (batch_dosing_checks): per tick
//   the changed amount, else ratio × the HBT's end level.
// - Additions at fermentation / lagering: once the plan step linked to the
//   line is ticked off by its tag, the changed amount, else the plan.
// Nothing ticked or calculated yet → null (the Overview shows only the plan).
//
// Browser: <script src="dosed-amounts.js">. Node: require('../dosed-amounts.js').
// Test: tests/dosed-amounts.test.js. Uses amountBasis / batchAmount / toNumber
// from batch-ingredients.js.
// ============================================================================

const dosedBi = (typeof batchAmount === 'function')
  ? { amountBasis, batchAmount, toNumber }
  : require('./batch-ingredients.js');

/** Which calculator a line belongs to: 'nagardo' | 'alginate' | null (from its ingredient name). */
function calculatorKind(name) {
  const n = String(name || '');
  if (/nagardo/i.test(n)) return 'nagardo';
  if (/pga|alginat/i.test(n)) return 'alginate';
  return null;
}

/** The stored dose row for one tick / tag of a line, or null. */
function dosingOverrideRow(overrides, lineId, ref) {
  return (overrides || []).find((o) => o.batch_ingredient_id === lineId
    && (ref.dosingCheckId ? o.dosing_check_id === ref.dosingCheckId : o.log_entry_tag_id === ref.logEntryTagId)) || null;
}

/** The changed amount stored for one tick / tag of a line, or null. */
function dosingOverride(overrides, lineId, ref) {
  const row = dosingOverrideRow(overrides, lineId, ref);
  return row ? dosedBi.toNumber(row.quantity) : null;
}

/** Units to choose from when a line has no amount and no unit (dose decided in the cellar, e.g. by titration). */
const DOSE_UNITS = ['g', 'kg', 'mg', 'ml', 'l'];

/** Planned amount for one HBT: ratio × its end level (per hl / l lines), else null. */
function plannedForHbt(line, levelHl) {
  const basis = dosedBi.amountBasis(line.addition_type, line.unit);
  if (!basis || !['hl', 'l'].includes(basis.per) || !(dosedBi.toNumber(levelHl) > 0)) return null;
  return dosedBi.batchAmount(line.addition_type, line.unit, line.quantity, { brewCount: 0, brewVolumeHl: 0, incomingHl: levelHl });
}

/**
 * Dosed amount of a cellar addition line: { q, unit } or null.
 * o = { kind ('nagardo' | 'alginate' | null), planned ({ q, unit } batch plan),
 *   hbts (batch_hbts rows), checks (batch_dosing_checks of this line, per HBT),
 *   levelOf(hbtId) (end level hl), overrides (batch_ingredient_dosings),
 *   stepTagId (the log entry tag that ticked off the line's plan step, or null) }.
 */
function dosedAmount(line, o) {
  const basis = dosedBi.amountBasis(line.addition_type, line.unit);
  if (!basis) {
    // no unit on the line: only a dose entered with its own unit at the tick-off counts
    const row = o.stepTagId ? dosingOverrideRow(o.overrides, line.id, { logEntryTagId: o.stepTagId }) : null;
    return row && row.unit ? { q: dosedBi.toNumber(row.quantity), unit: row.unit } : null;
  }
  const unit = basis.unit;
  const hbts = o.hbts || [];
  if (o.kind === 'nagardo') {
    // mg/l × l = mg
    const done = hbts.filter((h) => h.nagardo_checked_at);
    if (!done.length) return null;
    return { q: done.reduce((s, h) => s + dosedBi.toNumber(h.nagardo_volume_l) * dosedBi.toNumber(h.nagardo_ppm), 0), unit };
  }
  if (o.kind === 'alginate') {
    // l/hl × hl = l
    const done = hbts.filter((h) => h.alginate_done_at);
    if (!done.length) return null;
    return { q: done.reduce((s, h) => s + dosedBi.toNumber(h.alginate_volume_hl) * dosedBi.toNumber(h.alginate_rate), 0), unit };
  }
  const checks = (o.checks || []).filter((c) => c.batch_ingredient_id === line.id && c.batch_hbt_id);
  if (checks.length) {
    let q = 0, any = false, batchCounted = false;
    checks.forEach((c) => {
      const changed = dosingOverride(o.overrides, line.id, { dosingCheckId: c.id });
      if (changed !== null) { q += changed; any = true; return; }
      const perHbt = plannedForHbt(line, o.levelOf ? o.levelOf(c.batch_hbt_id) : null);
      if (perHbt) { q += perHbt.q; any = true; return; }
      // not per hl / l (a batch total): the plan counts once
      if (!batchCounted && o.planned) { q += o.planned.q; batchCounted = true; any = true; }
    });
    return any ? { q, unit } : null;
  }
  if (o.stepTagId) {
    const changed = dosingOverride(o.overrides, line.id, { logEntryTagId: o.stepTagId });
    if (changed !== null) return { q: changed, unit };
    return o.planned ? { q: o.planned.q, unit } : null;
  }
  return null;
}

/** true when the dose differs from the plan by more than 0.5 %. */
function dosedDiffers(dosed, planned) {
  if (!dosed || !planned || dosed.unit !== planned.unit) return false;
  return Math.abs(dosed.q - planned.q) > Math.max(Math.abs(planned.q) * 0.005, 1e-9);
}

/** The log entry tag that ticked off each plan step: Map stepId → tag id (stepOfTag from planProgress). */
function stepTickTags(stepOfTag) {
  const out = new Map();
  (stepOfTag || new Map()).forEach((step, tagId) => { if (step && !out.has(step.id)) out.set(step.id, tagId); });
  return out;
}

/** The plan step a line belongs to (its recipe line, or the line itself when added on the batch). */
function stepOfLine(steps, line) {
  return (steps || []).find((s) => (line.recipe_ingredient_id && (s.recipe_ingredient_ids || []).includes(line.recipe_ingredient_id))
    || (s.batch_ingredient_ids || []).includes(line.id)) || null;
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { calculatorKind, dosingOverride, dosingOverrideRow, DOSE_UNITS, plannedForHbt, dosedAmount, dosedDiffers, stepTickTags, stepOfLine };
}
