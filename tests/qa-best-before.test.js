// Analytics › QA › THT (qa-best-before.js): which lots are listed, states, texts, checks.
const assert = require('assert');
const B = require('../qa-best-before.js');

assert.strictEqual(B.addDays('2026-12-31', 7), '2027-01-07');
assert.strictEqual(B.daysBetween('2026-12-31', '2026-12-01'), -30);

const today = '2026-12-31';
const bal = (id, bbd, remaining, status = 'active') => ({ lot_id: id, lot_code: 'L' + id, unit: 'kg', status, best_before_date: bbd, remaining });
const balances = [
  bal(1, '2026-12-01', 10), bal(2, '2027-01-05', 3), bal(3, '2027-01-07', 1), bal(4, '2027-01-08', 5),
  bal(5, '2026-12-20', 0), bal(6, '2026-12-20', 5, 'closed'), bal(7, null, 5), bal(8, '2026-12-15', 2),
];
const lots = [1, 2, 3, 4, 5, 6, 7, 8].map(id => ({ id, supplier: 'S', location: 'A1', ingredients: { name: id === 2 ? 'Aroma' : 'Malt' } }));
const reviews = [
  { id: 1, lot_id: 8, decision: 'not_extended', old_best_before: '2026-12-15', reason: 'Off smell', reviewed_at: '2026-12-30T10:00:00Z' },
  { id: 2, lot_id: 1, decision: 'not_extended', old_best_before: '2026-11-01', reason: 'old', reviewed_at: '2026-11-01T10:00:00Z' },
  { id: 3, lot_id: 1, decision: 'extended', old_best_before: '2026-11-01', new_best_before: '2026-12-01', reason: 'ok', reviewed_at: '2026-11-02T10:00:00Z' },
];
const rows = B.bestBeforeRows(balances, lots, reviews, today);
// listed: expired 1 and 8, soon 2 and 3 (day 7 included); not 4 (day 8), 5 (no stock), 6 (closed), 7 (no THT)
assert.deepStrictEqual(rows.map(r => r.id), [1, 8, 2, 3]);
assert.deepStrictEqual(rows.map(r => r.state), ['expired', 'do_not_use', 'soon', 'soon']);
assert.strictEqual(rows[0].daysLeft, -30);
assert.deepStrictEqual(rows[0].history.map(h => h.id), [3, 2]);   // newest first
assert.strictEqual(rows[0].open, true);    // the "not extended" was for an older date
assert.strictEqual(rows[1].open, false);
assert.deepStrictEqual(B.bestBeforeCounts(rows), { expired: 1, soon: 2, do_not_use: 1 });

assert.strictEqual(B.daysLeftText(-30), 'Expired 30 days ago');
assert.strictEqual(B.daysLeftText(0), 'Expires today');
assert.strictEqual(B.daysLeftText(5), 'In 5 days');

const row = rows[2];   // THT 2027-01-05
assert.match(B.extensionError(row, '', 'x', today), /new best-before date/);
assert.match(B.extensionError(row, '2026-12-31', 'x', today), /after today/);
assert.match(B.extensionError(row, '2027-01-04', 'x', today), /later than the current/);
assert.match(B.extensionError(row, '2027-06-30', ' ', today), /reason/);
assert.strictEqual(B.extensionError(row, '2027-06-30', 'Supplier confirmed', today), '');

console.log('qa-best-before.test.js: ok');
