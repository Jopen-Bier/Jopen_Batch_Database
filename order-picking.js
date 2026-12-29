// ============================================================================
// order-picking.js — order picking with lots from stock (Jaap, 14-12-2026).
//
// Malt, boil hops, brewing additions and dry hops of a batch are picked from
// stock lots on the batch Overview. Every pick is a stock_movements row
// (consumption, source 'order_picking', linked to the batch line); quantities
// are in the lot unit, a negative one returns stock to the lot. A line is
// complete when its lots add up to exactly the batch amount; "Order picking
// complete" needs every line complete. A line without an amount in the recipe
// ("as needed", e.g. zinc sulfate) takes any amount and does not hold it up. After completion a change is a
// correction (accounting sign-off). Book-out reasons are shared with Book out
// material.
//
// Browser: <script src="order-picking.js"> after stock-units.js and
// batch-ingredients.js. Node: require('../order-picking.js') (test:
// tests/order-picking.test.js).
// ============================================================================

const PICKING_TYPES = ['malt', 'boil_hop', 'brewhouse_addition', 'dry_hop'];
const PICKING_GROUPS = [
  { key: 'malt', title: 'Malt', types: ['malt'] },
  { key: 'boil_hop', title: 'Boil hops', types: ['boil_hop'] },
  { key: 'brewhouse_addition', title: 'Brewing additions', types: ['brewhouse_addition'] },
  { key: 'dry_hop', title: 'Dry hops', types: ['dry_hop'] },
];

// Book-out reasons (stock_movements.reason): exactly one per booking, in two
// groups (29-12-2026). A batch addition needs a beer batch; an administrative
// booking does not (the database enforces this too).
const BOOK_OUT_REASON_GROUPS = [
  { key: 'batch', title: 'Batch addition' },
  { key: 'admin', title: 'Administrative' },
];
const BOOK_OUT_REASONS = [
  { code: 'normal', group: 'batch', label: 'Normal addition', hint: 'On the recipe / batch, added as planned (e.g. a cellar addition or yeast)' },
  { code: 'off_recipe', group: 'batch', label: 'Off-recipe addition', hint: 'Added to a batch, but not on the recipe' },
  { code: 'spoilage', group: 'admin', label: 'Spoilage', hint: 'Lost, damaged or thrown away' },
  { code: 'correction', group: 'admin', label: 'Correction', hint: 'Fixes an earlier booking or a count difference' },
  { code: 'on_loan', group: 'admin', label: 'On loan', hint: 'Lent to another brewery or party' },
];

const PICK_EPS = 1e-6;

function reasonLabel(code) {
  return (BOOK_OUT_REASONS.find((r) => r.code === code) || {}).label || code || '—';
}

/** Whether a book-out with this reason must be linked to a beer batch. */
function reasonNeedsBatch(code) {
  const r = BOOK_OUT_REASONS.find((x) => x.code === code);
  return !!r && r.group === 'batch';
}

/**
 * Whether a book-out goes to accounting for sign-off. Skipped for:
 *   - normal additions from order picking;
 *   - yeast (source 'addition' on a yeast line, incl. its returns): Mdrank
 *     books it with the other raw materials after brewing (Jaap, 16-12).
 * The yeast rule needs the line type: embed batch_ingredients(addition_type).
 * Everything else needs sign-off.
 */
function needsSignOff(movement) {
  if (!movement) return true;
  if (movement.source === 'order_picking' && movement.reason === 'normal') return false;
  const line = movement.batch_ingredients;
  if (movement.source === 'addition' && line && line.addition_type === 'yeast') return false;
  return true;
}

/**
 * Addition bookings that were fully returned before anyone signed them off:
 * a booking and its return add up to zero, so accounting does not need to
 * see them. Grouped per batch line, lot and tick/tag; returns the ids to hide.
 * A partial return, or a group with a signed-off booking, stays visible.
 */
function returnedAdditionIds(movements) {
  const groups = new Map();
  (movements || []).forEach((m) => {
    if (!m || m.source !== 'addition') return;
    const key = [m.batch_id, m.batch_ingredient_id, m.lot_id, m.dosing_check_id ?? '', m.log_entry_tag_id ?? ''].join('|');
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(m);
  });
  const hide = new Set();
  groups.forEach((list) => {
    if (list.length < 2 || list.some((m) => m.booked_in_accounting)) return;
    const net = list.reduce((s, m) => s + Number(m.quantity || 0), 0);
    if (Math.abs(net) < PICK_EPS) list.forEach((m) => hide.add(m.id));
  });
  return hide;
}

/** Reason of a pick: normal while picking, a correction once picking is complete. */
function pickReason(orderPickingComplete) {
  return orderPickingComplete ? 'correction' : 'normal';
}

/** Whether a batch line is picked from stock: one of the four types, not removed. */
function isPickingLine(row) {
  return !!row && PICKING_TYPES.includes(row.addition_type) && !row.is_removed;
}

/**
 * Picked per lot of one batch line: [{ lotId, quantity }] in the lot unit,
 * movements of that line added up, lots with nothing left on the line dropped.
 */
function picksByLot(movements, lineId) {
  const per = new Map();
  (movements || []).filter((m) => m.batch_ingredient_id === lineId && m.source === 'order_picking')
    .forEach((m) => per.set(m.lot_id, (per.get(m.lot_id) || 0) + Number(m.quantity || 0)));
  return [...per].map(([lotId, quantity]) => ({ lotId, quantity: Math.round(quantity * 1e6) / 1e6 }))
    .filter((p) => Math.abs(p.quantity) > PICK_EPS);
}

/**
 * Total picked for a line in the unit of its batch amount (needUnit), from
 * picks [{ lotId, quantity }] and lots by id ({ unit }). null when a lot unit
 * does not convert (g vs l): the line then cannot be complete.
 */
function pickedTotal(picks, lotsById, needUnit, convert) {
  let total = 0;
  for (const p of picks) {
    const lot = lotsById.get ? lotsById.get(p.lotId) : lotsById[p.lotId];
    const q = convert(p.quantity, lot ? lot.unit : null, needUnit);
    if (q === null) return null;
    total += q;
  }
  return total;
}

/**
 * "As needed" line: no amount in the recipe (quantity empty, e.g. zinc
 * sulfate), not removed. Any amount may be picked; picking is optional.
 * Amount 0 means "not used" and is not as needed.
 */
function isAsNeededLine(row) {
  return !!row && !row.is_removed && (row.quantity === null || row.quantity === undefined || row.quantity === '');
}

/**
 * State of a line: 'no_amount' (no batch amount to pick), 'open' (nothing
 * picked), 'short', 'over', 'ok', 'unit' (a picked lot is in a unit that
 * does not convert) or 'as_needed' (as-needed line with lots picked: complete).
 * need = { q, unit } or null; picked = number or null.
 */
function lineState(need, picked, pickCount, asNeeded = false) {
  if (asNeeded && !(need && need.q > 0)) return pickCount ? 'as_needed' : 'no_amount';
  if (!need || !(need.q > 0)) return pickCount ? 'over' : 'no_amount';
  if (!pickCount) return 'open';
  if (picked === null) return 'unit';
  const tol = Math.max(PICK_EPS, need.q * 1e-6);
  if (Math.abs(picked - need.q) <= tol) return 'ok';
  return picked > need.q ? 'over' : 'short';
}

/** Lines that stop "Order picking complete": every state but 'ok', 'as_needed' and 'no_amount'. */
function openLines(lines) {
  return lines.filter((l) => l.state !== 'ok' && l.state !== 'as_needed' && l.state !== 'no_amount');
}

/**
 * Lots to offer for a line, oldest first: earliest best before date, then
 * earliest received, then id. Only active lots with stock left, plus lots
 * already picked on the line (so they stay visible when empty).
 */
function lotChoices(lots, pickedLotIds = []) {
  const keep = new Set(pickedLotIds);
  const key = (d) => (d ? String(d) : '9999-99-99');
  return lots.filter((l) => keep.has(l.lot_id) || (l.status === 'active' && Number(l.remaining) > PICK_EPS))
    .sort((a, b) => key(a.best_before_date).localeCompare(key(b.best_before_date))
      || key(a.received_date).localeCompare(key(b.received_date)) || a.lot_id - b.lot_id);
}

/**
 * Amount to suggest for a new lot on a line, in the lot unit: what is still
 * missing, capped at what the lot has left. null when units do not convert.
 */
function suggestedPick(need, picked, lot, convert) {
  if (!need || !(need.q > 0)) return null;
  const missing = need.q - (picked || 0);
  if (missing <= PICK_EPS) return null;
  const inLot = convert(missing, need.unit, lot.unit);
  if (inLot === null) return null;
  const q = Math.min(inLot, Math.max(0, Number(lot.remaining) || 0));
  return Math.round(q * 1000) / 1000;
}

/**
 * Movement to book when a lot's amount on a line is set from `current` to
 * `target` (lot unit): the difference, or null when nothing changes.
 */
function pickDelta(current, target) {
  const d = Math.round(((Number(target) || 0) - (Number(current) || 0)) * 1e6) / 1e6;
  return Math.abs(d) > PICK_EPS ? d : null;
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    PICKING_TYPES, PICKING_GROUPS, BOOK_OUT_REASON_GROUPS, BOOK_OUT_REASONS, reasonLabel, reasonNeedsBatch, needsSignOff, returnedAdditionIds, pickReason,
    isPickingLine, isAsNeededLine, picksByLot, pickedTotal, lineState, openLines, lotChoices, suggestedPick, pickDelta,
  };
}
