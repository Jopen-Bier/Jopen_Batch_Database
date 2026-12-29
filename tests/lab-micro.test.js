// node tests/lab-micro.test.js
const assert = require('assert');
const m = require('../lab-micro.js');

// Plate numbers: round 2 is plates 7–12 with "FC 2" (as the paper day sheet)
assert.strictEqual(m.plateNumber(1, 0), 'FC 1');
assert.strictEqual(m.plateNumber(1, 1), '1');
assert.strictEqual(m.plateNumber(1, 6), '6');
assert.strictEqual(m.plateNumber(2, 2), '8');
assert.strictEqual(m.plateNumber(4, 6), '24');
assert.strictEqual(m.plateCode(2, 2), 'R2-8');
assert.strictEqual(m.plateCode(3, 0), 'R3-FC');

// cfu/100 ml: the same cases as the database trigger lab_results_colony_count()
assert.strictEqual(m.microCfu(6, 50), 12);
assert.strictEqual(m.microCfu(30, 100), 30);
assert.strictEqual(m.microCfu(80, 50), 100);      // capped at 100
assert.strictEqual(m.microCfu(1, 30), 3);         // 3.33 → 3
assert.strictEqual(m.microCfu(1, null), 1);       // flow cabinet: the count
assert.strictEqual(m.microCfu('', 50), null);
assert.strictEqual(m.microCfu(null, 50), null);
assert.strictEqual(m.microCfu(0, 50), 0);

// Agars in the order of their first parameter
const params = [
  { id: 3, code: 'wln_bacteria', category: 'micro', agar: 'wln', organism: 'bacteria', sort_order: 310 },
  { id: 1, code: 'nbb_a_bacteria', category: 'micro', agar: 'nbb_a', organism: 'bacteria', sort_order: 300 },
  { id: 2, code: 'nbb_a_yeast', category: 'micro', agar: 'nbb_a', organism: 'yeast', sort_order: 305 },
  { id: 4, code: 'wln_yeast', category: 'micro', agar: 'wln', organism: 'yeast', sort_order: 315 },
  { id: 9, code: 'ph', category: 'physical', agar: null, sort_order: 40 },
];
assert.deepStrictEqual(m.microAgars(params).map(a => [a.label, a.params.map(p => p.id)]), [['NBB-A', [1, 2]], ['WLN', [3, 4]]]);

// Days
assert.strictEqual(m.waitingDays('2026-12-21T09:00:00Z', '2026-12-23'), 2);
assert.strictEqual(m.waitingDays('2026-12-24T09:00:00Z', '2026-12-23'), 0);
assert.strictEqual(m.addDays('2026-12-23', 5), '2026-12-28');
assert.strictEqual(m.addDays('2026-12-30', 5), '2027-01-04');

assert.strictEqual(m.shortDay('2026-12-23'), '23 Dec');
assert.strictEqual(m.sheetDate('2026-01-05'), '05-01-2026');
assert.strictEqual(m.shortDay(''), '');

// Queue: micro results and no plate, oldest first
const q = m.microQueue([
  { id: 1, sampled_at: '2026-12-22T10:00:00Z', micro: [{}], plate: null },
  { id: 2, sampled_at: '2026-12-21T10:00:00Z', micro: [{}], plate: null },
  { id: 3, sampled_at: '2026-12-20T10:00:00Z', micro: [{}], plate: { round_id: 1 } },
  { id: 4, sampled_at: '2026-12-20T10:00:00Z', micro: [], plate: null },
]);
assert.deepStrictEqual(q.map(s => s.id), [2, 1]);

// Rounds of a day: the lowest free number, at most 4
assert.strictEqual(m.nextRoundNo([]), 1);
assert.strictEqual(m.nextRoundNo([{ round_no: 1 }, { round_no: 3 }]), 2);
assert.strictEqual(m.nextRoundNo([1, 2, 3, 4].map(n => ({ round_no: n }))), null);
const ok = { sample_id: 1, volume_ml: 50, parameter_ids: [3] };
assert.strictEqual(m.roundProblem([ok], []), null);
assert.match(m.roundProblem([], []), /Tick the samples/);
assert.match(m.roundProblem(Array(6).fill(ok), []), /at most 5/);
assert.match(m.roundProblem([ok], [1, 2, 3, 4].map(n => ({ round_no: n }))), /4 rounds/);
assert.match(m.roundProblem([{ ...ok, parameter_ids: [] }], []), /at least one agar/);
assert.match(m.roundProblem([{ ...ok, volume_ml: 0 }], []), /volume/);

// Round state
const round = { read_on: '2026-12-28' };
assert.strictEqual(m.roundState(round, [{ colony_count: null }], '2026-12-27'), 'incubating');
assert.strictEqual(m.roundState(round, [{ colony_count: null }], '2026-12-28'), 'to_read');
assert.strictEqual(m.roundState(round, [{ colony_count: 0 }, { value_bool: false }], '2026-12-27'), 'complete');
assert.strictEqual(m.roundState(round, [{ colony_count: 0 }, { value_bool: null }], '2026-12-29'), 'to_read');

// Day sheet: 7 rows a round, empty sample places kept
const rows = m.daySheetRows([{ id: 11, round_no: 2 }, { id: 10, round_no: 1 }],
  [{ round_id: 10, position: 0 }, { round_id: 10, position: 1 }, { round_id: 10, position: 6 }, { round_id: 11, position: 1 }]);
assert.strictEqual(rows.length, 14);
assert.deepStrictEqual(rows.slice(0, 7).map(r => [r.number, !!r.plate]),
  [['FC 1', true], ['1', true], ['2', false], ['3', false], ['4', false], ['5', false], ['6', true]]);
assert.strictEqual(rows[8].number, '7');

// An imported sample (read in Excel) is never in the queue.
assert.deepStrictEqual(m.microQueue([
  { id: 1, sampled_at: '2026-03-02T08:00:00Z', plate: null, imported: true, micro: [{}] },
  { id: 2, sampled_at: '2026-03-02T08:00:00Z', plate: null, imported: false, micro: [{}] },
]).map(s => s.id), [2]);

console.log('lab-micro.test.js: ok');
