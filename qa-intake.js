// ============================================================================
// qa-intake.js — Analytics › Quality Assurance › Intake control (Jaap, 09-12).
// One row per book-in (lot) from INTAKE_FROM on: its CoA and the QA review
// (approved / rejected with name and time). Rows are grouped per ISO week of
// the receiving date, newest week first; search and sort like the other
// lists. Browser (<script src="qa-intake.js">, after jopen-utils.js) and Node
// (tests/qa-intake.test.js).
// ============================================================================

if (typeof module !== 'undefined' && module.exports && typeof isoWeek === 'undefined') {
  var { isoWeek } = require('./jopen-utils.js');   // eslint-disable-line no-var
}

// Intake control starts with the book-ins of the last two weeks before going
// live (Jaap, 09-12: "we start with this next year").
const INTAKE_FROM = '2026-11-25';

// Row states, in the order of the status filter.
const INTAKE_STATES = [
  { key: 'coa_missing', label: 'CoA missing' },
  { key: 'to_review',   label: 'To review' },
  { key: 'approved',    label: 'Approved' },
  { key: 'rejected',    label: 'Rejected' },
];

function intakeState(lot, coa) {
  if (lot.qa_status === 'approved') return 'approved';
  if (lot.qa_status === 'rejected') return 'rejected';
  return coa ? 'to_review' : 'coa_missing';
}

/**
 * Rows from lots ({ id, ingredient_id, received_date, lot_code, supplier,
 * quantity_received, unit, order_number, qa_status, qa_reviewed_at, qa_note,
 * ingredients: { name }, reviewer: { name } }) and their CoAs
 * (ingredient_documents with lot_id).
 */
function intakeRows(lots, coas) {
  const coaByLot = new Map((coas || []).filter((d) => d.lot_id != null).map((d) => [d.lot_id, d]));
  return (lots || []).map((l) => {
    const coa = coaByLot.get(l.id) || null;
    return {
      id: l.id,
      ingredientId: l.ingredient_id,
      received: l.received_date || null,
      ingredient: (l.ingredients && l.ingredients.name) || `#${l.ingredient_id}`,
      supplier: l.supplier || '',
      lotCode: l.lot_code || '',
      quantity: l.quantity_received == null ? null : Number(l.quantity_received),
      unit: l.unit || '',
      orderNumber: l.order_number || '',
      coa: coa ? { id: coa.id, path: coa.storage_path, name: coa.file_name, uploadedAt: coa.uploaded_at || null } : null,
      state: intakeState(l, coa),
      reviewedBy: (l.reviewer && l.reviewer.name) || null,
      reviewedAt: l.qa_reviewed_at || null,
      note: l.qa_note || '',
    };
  });
}

/** Search (ingredient, supplier, lot code, order number) and status ('' = all). */
function filterIntake(rows, { q = '', state = '' } = {}) {
  const needle = String(q || '').trim().toLowerCase();
  return rows.filter((r) => (!state || r.state === state)
    && (!needle || [r.ingredient, r.supplier, r.lotCode, r.orderNumber].join(' ').toLowerCase().includes(needle)));
}

const INTAKE_SORT = {
  received: (r) => r.received || '',
  ingredient: (r) => r.ingredient.toLowerCase(),
  supplier: (r) => r.supplier.toLowerCase(),
  lotCode: (r) => r.lotCode.toLowerCase(),
  state: (r) => INTAKE_STATES.findIndex((s) => s.key === r.state),
};

/** Sorted copy within the weeks; dir 1 ascending, -1 descending; ties by id (newest first). */
function sortIntake(rows, key = 'received', dir = -1) {
  const k = INTAKE_SORT[key] || INTAKE_SORT.received;
  return rows.slice().sort((a, b) => {
    const x = k(a), y = k(b);
    return (x < y ? -1 : x > y ? 1 : 0) * dir || b.id - a.id;
  });
}

/**
 * Groups (already sorted) rows per ISO week of the receiving date, newest
 * week first: [{ key: '2026-W49', label: 'Week 49 · 2026', rows, open }]
 * where open = rows still without an approval or rejection.
 */
function groupByWeek(rows) {
  const weeks = new Map();
  rows.forEach((r) => {
    const w = r.received ? isoWeek(r.received) : { year: 0, week: 0, key: 'none' };
    if (!weeks.has(w.key)) weeks.set(w.key, { key: w.key, label: w.key === 'none' ? 'No receiving date' : `Week ${w.week} · ${w.year}`, rows: [] });
    weeks.get(w.key).rows.push(r);
  });
  return [...weeks.values()]
    .sort((a, b) => (a.key === 'none') - (b.key === 'none') || (a.key < b.key ? 1 : a.key > b.key ? -1 : 0))
    .map((w) => ({ ...w, open: w.rows.filter((r) => r.state === 'coa_missing' || r.state === 'to_review').length }));
}

/** Counts per state, for the status filter chips. */
function intakeCounts(rows) {
  return Object.fromEntries(INTAKE_STATES.map((s) => [s.key, rows.filter((r) => r.state === s.key).length]));
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { INTAKE_FROM, INTAKE_STATES, intakeState, intakeRows, filterIntake, sortIntake, groupByWeek, intakeCounts };
}
