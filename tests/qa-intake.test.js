// node tests/qa-intake.test.js
const assert = require('assert');
const q = require('../qa-intake.js');

const lot = (o) => Object.assign({ id: 1, ingredient_id: 10, received_date: '2026-12-08', lot_code: 'L1', supplier: 'Weyermann',
  quantity_received: 500, unit: 'kg', order_number: 'PO-1', qa_status: null, qa_reviewed_at: null, qa_note: null,
  ingredients: { name: 'Pilsner Malt' }, reviewer: null }, o);
const lots = [
  lot({ id: 1 }),                                                                      // no CoA
  lot({ id: 2, lot_code: 'L2', ingredients: { name: 'Citra T90' }, supplier: 'Crosby' }),  // CoA, to review
  lot({ id: 3, received_date: '2026-11-26', qa_status: 'approved', qa_reviewed_at: '2026-12-01T10:00:00Z', reviewer: { name: 'Jaap' } }),
  lot({ id: 4, received_date: '2026-11-27', qa_status: 'rejected', qa_note: 'Moisture 5.2 % > 4.5 %', reviewer: { name: 'Jaap' } }),
];
const coas = [{ id: 90, lot_id: 2, storage_path: '10/coa-lot-2-1_a.pdf', file_name: 'a.pdf' }, { id: 91, lot_id: 3, storage_path: 'x', file_name: 'b.pdf' }, { id: 92, lot_id: null, storage_path: 'y' }];
const rows = q.intakeRows(lots, coas);

// States: CoA missing / to review / approved / rejected (reason kept)
assert.deepStrictEqual(rows.map((r) => r.state), ['coa_missing', 'to_review', 'approved', 'rejected']);
assert.strictEqual(rows[1].coa.path, '10/coa-lot-2-1_a.pdf');
assert.strictEqual(rows[0].coa, null);
assert.strictEqual(rows[2].reviewedBy, 'Jaap');
assert.strictEqual(rows[3].note, 'Moisture 5.2 % > 4.5 %');
assert.deepStrictEqual(q.intakeCounts(rows), { coa_missing: 1, to_review: 1, approved: 1, rejected: 1 });

// Search on ingredient, supplier, lot code, order number; status filter
assert.deepStrictEqual(q.filterIntake(rows, { q: 'citra' }).map((r) => r.id), [2]);
assert.deepStrictEqual(q.filterIntake(rows, { q: 'crosby' }).map((r) => r.id), [2]);
assert.deepStrictEqual(q.filterIntake(rows, { q: 'L2' }).map((r) => r.id), [2]);
assert.deepStrictEqual(q.filterIntake(rows, { state: 'rejected' }).map((r) => r.id), [4]);
assert.strictEqual(q.filterIntake(rows, {}).length, 4);

// Sort: received newest first by default; by ingredient ascending
assert.deepStrictEqual(q.sortIntake(rows).map((r) => r.id), [2, 1, 4, 3]);
assert.deepStrictEqual(q.sortIntake(rows, 'ingredient', 1).map((r) => r.ingredient)[0], 'Citra T90');

// Weeks: ISO week of the receiving date, newest first, with open count
const weeks = q.groupByWeek(q.sortIntake(rows));
assert.deepStrictEqual(weeks.map((w) => w.label), ['Week 50 · 2026', 'Week 48 · 2026']);
assert.deepStrictEqual(weeks[0].rows.map((r) => r.id), [2, 1]);
assert.strictEqual(weeks[0].open, 2);
assert.strictEqual(weeks[1].open, 0);

assert.strictEqual(q.INTAKE_FROM, '2026-11-25');
console.log('qa-intake: all tests passed');
