// ============================================================================
// qa-best-before.js — Analytics › Quality Assurance › THT (Jaap, 31-12).
// Raw-material lots with stock whose best-before date (THT) has passed or
// falls within the next BB_DAYS days, with QA's decisions
// (lot_best_before_reviews): extended to a new date, or not extended (do not
// use). Browser (<script src="qa-best-before.js">) and Node
// (tests/qa-best-before.test.js).
// ============================================================================

const BB_DAYS = 7;

// Row states, in the order of the filter chips.
const BB_STATES = [
  { key: 'expired', label: 'Expired' },
  { key: 'soon', label: `Within ${BB_DAYS} days` },
  { key: 'do_not_use', label: 'Not extended' },
];

/** 'YYYY-MM-DD' plus n days (calendar days, no time zone shift). */
function addDays(ymd, n) {
  const [y, m, d] = ymd.split('-').map(Number);
  const t = new Date(Date.UTC(y, m - 1, d + n));
  return t.toISOString().slice(0, 10);
}
/** Whole days from a to b ('YYYY-MM-DD'). */
function daysBetween(a, b) {
  const t = (s) => { const [y, m, d] = s.split('-').map(Number); return Date.UTC(y, m - 1, d); };
  return Math.round((t(b) - t(a)) / 86400000);
}

/**
 * The list. balances: lot_balances rows; lots: { id, supplier, location,
 * received_date, ingredients: { name } }; reviews: lot_best_before_reviews
 * rows (any order) with reviewer: { name }. today: 'YYYY-MM-DD'.
 * A lot is listed when it is active, has stock left and its THT is on or
 * before today + days. Sorted by THT, then ingredient.
 */
function bestBeforeRows(balances, lots, reviews, today, days = BB_DAYS) {
  const lotById = new Map((lots || []).map(l => [l.id, l]));
  const until = addDays(today, days);
  const byLot = new Map();
  for (const r of reviews || []) {
    if (!byLot.has(r.lot_id)) byLot.set(r.lot_id, []);
    byLot.get(r.lot_id).push(r);
  }
  return (balances || [])
    .filter(b => b.status === 'active' && b.best_before_date && b.best_before_date <= until && Number(b.remaining) > 0)
    .map(b => {
      const lot = lotById.get(b.lot_id) || {};
      const history = (byLot.get(b.lot_id) || []).slice()
        .sort((x, y) => String(y.reviewed_at).localeCompare(String(x.reviewed_at)) || y.id - x.id);
      const last = history[0] || null;
      const daysLeft = daysBetween(today, b.best_before_date);
      // "Not extended" counts for the date it was decided on; an extension
      // or a corrected date in Inventory opens the lot again.
      const doNotUse = !!last && last.decision === 'not_extended' && last.old_best_before === b.best_before_date;
      return {
        id: b.lot_id, ingredient: (lot.ingredients && lot.ingredients.name) || '?', lotCode: b.lot_code,
        supplier: lot.supplier || null, location: lot.location || null, received: lot.received_date || null,
        bestBefore: b.best_before_date, daysLeft, remaining: Number(b.remaining), unit: b.unit,
        state: doNotUse ? 'do_not_use' : daysLeft < 0 ? 'expired' : 'soon',
        open: !doNotUse, history,
      };
    })
    .sort((a, b) => a.bestBefore.localeCompare(b.bestBefore) || a.ingredient.localeCompare(b.ingredient) || a.id - b.id);
}

function bestBeforeCounts(rows) {
  const out = Object.fromEntries(BB_STATES.map(s => [s.key, 0]));
  for (const r of rows) out[r.state] += 1;
  return out;
}

/** "Expired 30 days ago" / "Expires today" / "In 5 days". */
function daysLeftText(n) {
  if (n < -1) return `Expired ${-n} days ago`;
  if (n === -1) return 'Expired yesterday';
  if (n === 0) return 'Expires today';
  if (n === 1) return 'Expires tomorrow';
  return `In ${n} days`;
}

/** Checks before saving an extension; returns an error text or ''. */
function extensionError(row, newDate, reason, today) {
  if (!newDate) return 'Give the new best-before date.';
  if (newDate <= today) return 'The new best-before date must be after today.';
  if (row.bestBefore && newDate <= row.bestBefore) return 'The new best-before date must be later than the current one.';
  if (!String(reason || '').trim()) return 'Give the reason (e.g. supplier confirmation, sensory check).';
  return '';
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { BB_DAYS, BB_STATES, addDays, daysBetween, bestBeforeRows, bestBeforeCounts, daysLeftText, extensionError };
}
