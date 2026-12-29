// Micro trends (lab-micro-trends.js): failure per sample, rates per period, the recent trend.
const assert = require('assert');
const T = require('../lab-micro-trends.js');

// place
assert.strictEqual(T.placeOf({ stage: 'end_product', package_type: 'can' }), 'can');
assert.strictEqual(T.placeOf({ stage: 'end_product', package_type: null }), 'other');
assert.strictEqual(T.placeOf({ stage: 'hbt' }), 'hbt');
assert.strictEqual(T.placeOf({ stage: 'brewhouse' }), 'other');

// failure per sample: any value of the score out of spec; no judged value = left out
const r = (code, verdict) => ({ code, verdict });
assert.strictEqual(T.sampleFailure([r('nbb_a_bacteria', 'in_spec'), r('rr_bacteria', 'out_of_spec')], 'spoilers'), 1);
assert.strictEqual(T.sampleFailure([r('nbb_a_bacteria', 'in_spec'), r('wln_bacteria', 'out_of_spec')], 'spoilers'), 0);
assert.strictEqual(T.sampleFailure([r('wln_bacteria', 'out_of_spec')], 'hygiene'), 1);
assert.strictEqual(T.sampleFailure([r('wln_bacteria', 'no_spec'), r('nbb_a_yeast', 'out_of_spec')], 'hygiene'), null);
assert.strictEqual(T.sampleFailure([], 'hygiene'), null);

// rates per week with a 2-period rolling rate
const sample = (at, verdict) => ({ sampled_at: at, results: [r('wln_bacteria', verdict)] });
const weekOf = (at) => { const d = new Date(at); const w = Math.floor((d - new Date('2026-01-05')) / (7 * 86400000)) + 2; return { key: 'w' + w, label: 'Week ' + w, order: w }; };
const samples = [
  sample('2026-01-06T09:00:00Z', 'out_of_spec'), sample('2026-01-07T09:00:00Z', 'in_spec'),   // week 2: 1 of 2
  sample('2026-01-13T09:00:00Z', 'in_spec'), sample('2026-01-14T09:00:00Z', 'in_spec'),        // week 3: 0 of 3
  sample('2026-01-15T09:00:00Z', 'warning'),
  sample('2026-01-27T09:00:00Z', 'out_of_spec'),                                               // week 5: 1 of 1
  sample('2026-01-28T09:00:00Z', 'no_spec'),                                                   // left out
];
const rows = T.periodRates(samples, weekOf, 'hygiene', 2);
assert.deepStrictEqual(rows.map(x => [x.label, x.n, x.failed, x.rate, x.rolling]),
  [['Week 2', 2, 1, 50, 50], ['Week 3', 3, 0, 0, 20], ['Week 5', 1, 1, 100, 25]]);

// recent trend: the last 4 weeks against the 4 before
const trend = T.recentTrend([
  sample('2026-12-20T09:00:00Z', 'out_of_spec'), sample('2026-12-21T09:00:00Z', 'in_spec'),      // now: 1 of 2
  sample('2026-11-20T09:00:00Z', 'in_spec'), sample('2026-11-10T09:00:00Z', 'in_spec'),          // before: 0 of 2
  sample('2026-10-01T09:00:00Z', 'out_of_spec'),                                                 // too old
], 'hygiene', '2026-12-29');
assert.deepStrictEqual([trend.now.rate, trend.now.n, trend.before.rate, trend.before.n, trend.rising], [50, 2, 0, 2, true]);
const none = T.recentTrend([], 'hygiene', '2026-12-29');
assert.deepStrictEqual([none.now.rate, none.rising], [null, false]);

console.log('lab-micro-trends.test.js: ok');
