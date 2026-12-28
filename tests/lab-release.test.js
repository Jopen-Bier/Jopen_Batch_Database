// node tests/lab-release.test.js
const assert = require('assert');
const lab = require('../lab-release.js');

const hbt11 = { id: 11, released_at: null };
assert.deepStrictEqual(lab.hbtReleaseState(hbt11, []), { state: 'waiting', last: null, legacy: false });
assert.deepStrictEqual(lab.hbtReleaseState({ id: 11, released_at: '2026-12-03T07:00:00Z' }, []), { state: 'released', last: null, legacy: true });
const decs = [{ id: 3, batch_hbt_id: 11, decision: 'released' }, { id: 1, batch_hbt_id: 11, decision: 'blocked' }, { id: 2, batch_hbt_id: 12, decision: 'blocked' }];
assert.strictEqual(lab.hbtReleaseState(hbt11, decs).state, 'released');          // newest by id
assert.strictEqual(lab.hbtReleaseState({ id: 12 }, decs).state, 'blocked');
assert.strictEqual(lab.hbtReleaseState(hbt11, [...decs, { id: 4, batch_hbt_id: 11, decision: 'withdrawn' }]).state, 'waiting');
// issues per HBT: physical and micro out of spec apart, pending
const iss = lab.hbtLabIssues(11, [
  { batch_hbt_id: 11, results: [{ verdict: 'out_of_spec', param: { category: 'physical' } }, { verdict: 'no_value', param: { category: 'physical' } }] },
  { batch_hbt_id: 11, results: [{ verdict: 'out_of_spec', param: { category: 'micro' } }, { verdict: 'in_spec', param: { category: 'micro' } }] },
  { batch_hbt_id: 12, results: [{ verdict: 'out_of_spec', param: { category: 'physical' } }] },
]);
assert.deepStrictEqual(iss, { samples: 2, physicalOut: 1, microOut: 1, pending: 1 });

// labels
const ini = (id) => ({ u1: 'MK' })[id] || '';
assert.strictEqual(lab.hbtReleaseLabel({ state: 'blocked', last: { reason: 'CO2 high' } }), 'Blocked by Lab: CO2 high');
assert.strictEqual(lab.hbtReleaseLabel({ state: 'released', last: { decided_by: 'u1' }, legacy: false }, ini), 'Released by Lab · MK');
assert.strictEqual(lab.hbtReleaseLabel({ state: 'released', last: null, legacy: true }), 'Released (on Processing)');
assert.strictEqual(lab.hbtReleaseLabel({ state: 'waiting', last: null }), 'Waiting for Lab');

console.log('lab-release.test.js: ok');
