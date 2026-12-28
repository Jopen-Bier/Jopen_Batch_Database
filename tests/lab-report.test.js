// node tests/lab-report.test.js
const assert = require('assert');
const rep = require('../lab-report.js');
const { isoWeek } = require('../jopen-utils.js');

const R = (code, verdict) => ({ code, verdict });

// Sample FTR: a warning still counts as right; no_spec / no_value are left out
assert.strictEqual(rep.sampleFtr([R('alcohol', 'in_spec'), R('ph', 'warning'), R('co2', 'out_of_spec'), R('foam', 'no_spec')]), 2 / 3);
assert.strictEqual(rep.sampleFtr([R('foam', 'no_spec'), R('ph', 'no_value')]), null);
assert.strictEqual(rep.sampleFtr([]), null);
// Taste is left out (as the workbook): a No Go does not lower the FTR
assert.strictEqual(rep.sampleFtr([R('alcohol', 'in_spec'), R('taste', 'out_of_spec')]), 1);
assert.strictEqual(rep.sampleFtr([R('taste', 'in_spec')]), null);

// Oxygen sets
const filled = [R('alcohol', 'in_spec'), R('tpo', 'out_of_spec'), R('dissolved_o2', 'in_spec')];
assert.strictEqual(rep.sampleFtr(rep.pickResults(filled, 'no_oxygen')), 1);
assert.strictEqual(rep.sampleFtr(rep.pickResults(filled, 'oxygen')), 0.5);

// Weekly FTR: the average of the sample shares (as the workbook)
const samples = [
  { sampled_at: '2026-12-14', stage: 'hbt', results: [R('alcohol', 'in_spec'), R('ph', 'in_spec')] },            // 1
  { sampled_at: '2026-12-15', stage: 'end_product', results: [R('alcohol', 'in_spec'), R('tpo', 'out_of_spec')] }, // 0.5
  { sampled_at: '2026-12-16', stage: 'end_product', results: [R('co2', 'out_of_spec')] },                         // 0
  { sampled_at: '2026-12-17', stage: 'cellar', results: [R('ph', 'warning')] },                                   // 1
  { sampled_at: '2026-12-21', stage: 'hbt', results: [R('foam', 'no_spec')] },                                    // not judged
  { sampled_at: '2026-12-07', stage: 'hbt', results: [R('ph', 'out_of_spec'), R('alcohol', 'in_spec')] },         // 0.5
];
const weeks = rep.weeklyFtr(samples, isoWeek);
assert.deepStrictEqual(weeks.map(w => w.key), ['2026-W50', '2026-W51']);   // week 52 has no judged sample
const w51 = weeks[1];
assert.deepStrictEqual(w51.total, { ftr: 62.5, n: 4 });
assert.deepStrictEqual(w51.hbt, { ftr: 100, n: 1 });
assert.deepStrictEqual(w51.filling, { ftr: 25, n: 2 });
assert.deepStrictEqual(rep.weeklyFtr(samples, isoWeek, 'no_oxygen')[1].filling, { ftr: 50, n: 2 });
assert.deepStrictEqual(rep.weeklyFtr([], isoWeek), []);

// Verdict counts (batch Quality tab tiles)
assert.deepStrictEqual(rep.verdictCounts([
  { verdict: 'in_spec', value_number: 5 }, { verdict: 'warning', value_number: 5 }, { verdict: 'out_of_spec', value_bool: false },
  { verdict: 'no_value', value_number: null, value_bool: null }, { verdict: 'no_spec', value_number: 3 },
]), { in_spec: 1, warning: 1, out_of_spec: 1, no_spec: 1, pending: 1, judged: 3 });

// Off-spec list
assert.deepStrictEqual(rep.offSpec(samples).map(x => [x.sample.sampled_at, x.results.map(r => r.code)]),
  [['2026-12-15', ['tpo']], ['2026-12-16', ['co2']], ['2026-12-07', ['ph']]]);
assert.strictEqual(rep.offSpec(samples, 'no_oxygen').length, 2);

// Control chart figures
const pts = [6.4, 6.5, 6.6, 6.5].map(v => ({ value: v, verdict: 'in_spec', tl_low: 5.6, tl_high: 7.45 }));
pts.push({ value: 7.5, verdict: 'out_of_spec', tl_low: 5.6, tl_high: 7.45 });
const st = rep.controlStats(pts);
assert.strictEqual(st.n, 5);
assert.strictEqual(st.out, 1);
assert.strictEqual(st.inSpecPct, 80);
assert.ok(Math.abs(st.mean - 6.7) < 1e-9);
assert.ok(Math.abs(st.sd - Math.sqrt(0.82 / 4)) < 1e-9);
assert.ok(Math.abs(st.cpk - (7.45 - 6.7) / (3 * st.sd)) < 1e-9);   // the nearer limit
// one-sided limit (TPO: TL+ only)
assert.ok(Math.abs(rep.controlStats([{ value: 50, tl_high: 150 }, { value: 70, tl_high: 150 }]).cpk - (150 - 60) / (3 * Math.SQRT2 * 10)) < 1e-9);
assert.strictEqual(rep.controlStats([{ value: 1, tl_high: 2 }]).cpk, null);   // one point: no spread
assert.strictEqual(rep.controlStats([]).mean, null);

// Axis ticks
assert.deepStrictEqual(rep.niceTicks(5.5, 7.5, 4), [5.5, 6, 6.5, 7, 7.5]);
assert.deepStrictEqual(rep.niceTicks(0, 100, 5), [0, 20, 40, 60, 80, 100]);
assert.deepStrictEqual(rep.niceTicks(3, 3, 2), [2, 3, 4]);

// Line-end labels: pushed 14 px apart, kept inside the plot
assert.deepStrictEqual(rep.spreadLabels([100, 105, 300], 14, 0, 400), [100, 114, 300]);
assert.deepStrictEqual(rep.spreadLabels([395, 398], 14, 0, 400), [386, 400]);
assert.deepStrictEqual(rep.spreadLabels([2, 1], 14, 0, 400), [15, 1]);
assert.deepStrictEqual(rep.spreadLabels([-5, 0], 14, 0, 400), [0, 14]);   // pushed down into the plot
assert.strictEqual(rep.localDay('2026-12-23'), '2026-12-23');

console.log('lab-report.test.js: ok');
