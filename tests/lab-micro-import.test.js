// Test for lab-import.js: the micro workbook's Metingen sheet → lab samples. Made-up rows.
// Run: node tests/lab-micro-import.test.js
process.env.TZ = 'Europe/Amsterdam';
const assert = require('assert');
const imp = require('../lab-import.js');
const { MIC } = imp;

const day = (s) => new Date(s + 'T00:00:00Z');
const clock = (s) => new Date('1899-12-30T' + s + ':00Z');
function row(values) {
  const r = new Array(59).fill(null);
  for (const [k, v] of Object.entries(values)) r[k] = v;
  return r;
}
const header = row({ [MIC.nbbA]: 'NBBA', [MIC.rr]: 'RR', [MIC.wln]: 'WLN', [MIC.nbbAYeast]: 'NBBA ', [MIC.wlnYeast]: 'WLN ' });
const base = (extra) => row({
  [MIC.beer]: 'Example Tripel', [MIC.batch]: 26901, [MIC.location]: 'HBT 14', [MIC.hbt]: 14, [MIC.time]: clock('09:15'),
  [MIC.sampleDate]: day('2026-03-02'), [MIC.platedDate]: day('2026-03-03'), [MIC.readDate]: day('2026-03-08'),
  [MIC.nbbA]: 0, [MIC.wln]: 4, [MIC.nbbAYeast]: 0, [MIC.wlnYeast]: 2, [MIC.category]: 'Helderbiertank',
  ...extra,
});
const ctx = {
  batchIdByNumber: new Map([['26901', 101]]),
  tankIdByCode: new Map([['HBT14', 2], ['GLT27', 1]]),
  parameterIdByCode: new Map([['nbb_a_bacteria', 30], ['nbb_a_yeast', 31], ['wln_bacteria', 32], ['wln_yeast', 33], ['rr_bacteria', 34], ['wld_bacteria', 35]]),
  currentYear: 2026,
};
const rows = [
  row({ [MIC.nbbA]: 'Micro data bacteriën' }), header,
  base({}),                                                                                  // 3: HBT sample
  base({ [MIC.location]: 'Blik 0,33cl', [MIC.category]: 'Blik afvul', [MIC.time]: '14:09-15:51',
    [MIC.nbbA]: 4, [MIC.nbbANote]: '1 duplococci, KO', [MIC.bacteriaCategory]: 'See bacteria ', [MIC.bacteriaConclusion]: 'Result innosieve: negative',
    [MIC.wln]: 100, [MIC.wlnNote]: '100 huisflora', [MIC.mould]: 2, [MIC.rr]: 0 }),         // 4: can, notes
  base({ [MIC.location]: 'Vatenvuller', [MIC.category]: 'Fust afvul', [MIC.hbt]: null }),  // 5: keg filler
  base({ [MIC.location]: 'LT 27', [MIC.category]: null, [MIC.readDate]: null }),           // 6: cellar, LT 27 = GLT27
  base({ [MIC.batch]: 25001 }),                                                            // 7: not in JERP
  base({ [MIC.nbbA]: null, [MIC.wln]: null, [MIC.nbbAYeast]: null, [MIC.wlnYeast]: null }), // 8: no values
  base({}),                                                                                  // 9: a second HBT sample, same moment
];

assert.ok(imp.isMicroSheet(rows), 'micro sheet seen');
assert.ok(!imp.isMicroSheet([[], new Array(20).fill('Alcohol')]), 'other sheet not micro');

const out = imp.microToSamples(rows, ctx);
assert.strictEqual(out.samples.length, 5);
assert.deepStrictEqual(out.skipped.map(s => [s.rowNumber, s.reason]), [[7, 'Batch not in JERP'], [8, 'No values']]);

const [hbt, can, keg, cellar, hbt2] = out.samples;
const byParam = (s) => new Map(s.results.map(r => [r.parameter_id, r]));

// HBT: stage, tank, time; result date at 12:00; no limits (the database takes the spec bible).
assert.deepStrictEqual([hbt.sample.stage, hbt.sample.tank_id, hbt.sample.package_type], ['hbt', 2, null]);
assert.strictEqual(hbt.sample.sampled_at, new Date(2026, 2, 2, 9, 15).toISOString());
assert.strictEqual(hbt.sample.source, 'import');
assert.ok(hbt.import_ref.startsWith('micro|26901|HBT 14|'));
assert.deepStrictEqual(hbt.results.map(r => r.parameter_id), [30, 32, 31, 33]);
for (const r of hbt.results) {
  assert.strictEqual(r.measured_at, new Date(2026, 2, 8, 12, 0).toISOString());
  assert.deepStrictEqual([r.target, r.tl_low, r.cl_low, r.cl_high, r.tl_high], [null, null, null, null, null]);
}
assert.strictEqual(byParam(hbt).get(32).value_number, 4);

// Can: package, first time of "14:09-15:51", notes and conclusion in the comments, RR 0 kept, mould with WLN.
assert.deepStrictEqual([can.sample.stage, can.sample.package_type, can.sample.tank_id], ['end_product', 'can', 2]);
assert.strictEqual(can.sample.sampled_at, new Date(2026, 2, 2, 14, 9).toISOString());
assert.strictEqual(byParam(can).get(30).comment, '1 duplococci, KO · Conclusion: See bacteria · Result innosieve: negative');
assert.strictEqual(byParam(can).get(32).comment, '100 huisflora · Mould 2');
assert.strictEqual(byParam(can).get(34).value_number, 0);
assert.strictEqual(byParam(hbt).get(30).comment, null, '"Clean" alone is no comment');

// Keg filler: keg, no tank. Cellar "LT 27" is GLT27; no result date: the plating date.
assert.deepStrictEqual([keg.sample.stage, keg.sample.package_type, keg.sample.tank_id], ['end_product', 'keg', null]);
assert.deepStrictEqual([cellar.sample.stage, cellar.sample.tank_id], ['cellar', 1]);
assert.strictEqual(cellar.results[0].measured_at, new Date(2026, 2, 3, 12, 0).toISOString());

// Two samples at the same moment get their own keys; a second run gives the same keys.
assert.strictEqual(hbt2.import_ref, hbt.import_ref + '#2');
assert.deepStrictEqual(imp.microToSamples(rows, ctx).samples.map(s => s.import_ref), out.samples.map(s => s.import_ref));

// Micro keys never meet the physical import's keys.
assert.ok(out.samples.every(s => !s.import_ref.startsWith('metingen|')));

// ExcelJS drops a formula result of 0: a cfu cell without a value is worked out
// from its plate count (count / volume × 100 × filter part, at most 100).
const lost = imp.microToSamples([rows[0], header, base({
  [MIC.nbbA]: null, [MIC.nbbACount]: 0, [MIC.wln]: null, [MIC.wlnCount]: 3, [MIC.nbbAYeast]: null, [MIC.nbbAYeastCount]: 80,
  [MIC.wlnYeast]: null, [MIC.wlnYeastCount]: null, [MIC.volume]: 50, [MIC.filterPart]: 2,
})], ctx).samples[0];
assert.deepStrictEqual(lost.results.map(r => [r.parameter_id, r.value_number]), [[30, 0], [32, 12], [31, 100]]);
// cfu is a whole number: a recomputed value and a value with a fraction from Excel are rounded
const whole = imp.microToSamples([rows[0], header, base({
  [MIC.nbbA]: null, [MIC.nbbACount]: null, [MIC.wln]: null, [MIC.wlnCount]: 7, [MIC.nbbAYeast]: 2.8, [MIC.wlnYeast]: null, [MIC.wlnYeastCount]: null,
  [MIC.volume]: 50, [MIC.filterPart]: 3,
})], ctx).samples[0];
assert.deepStrictEqual(whole.results.map(r => [r.parameter_id, r.value_number]), [[32, 42], [31, 3]]);
// a value typed over the formula wins over the count
const typed = imp.microToSamples([rows[0], header, base({ [MIC.wln]: 25, [MIC.wlnCount]: 0, [MIC.volume]: 50, [MIC.filterPart]: 2 })], ctx).samples[0];
assert.strictEqual(typed.results.find(r => r.parameter_id === 32).value_number, 25);

console.log('lab-micro-import.test.js: ok');
