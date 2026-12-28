// Test for lab-import.js: the Excel Metingen sheet → lab samples. Made-up rows.
// Run: node tests/lab-import.test.js
process.env.TZ = 'Europe/Amsterdam';
const assert = require('assert');
const imp = require('../lab-import.js');
const { MET } = imp;

const day = (s) => new Date(s + 'T00:00:00Z');          // how ExcelJS gives a date cell
const clock = (s) => new Date('1899-12-30T' + s + ':00Z'); // and a time cell

function row(values) {
  const r = new Array(149).fill(null);
  for (const [k, v] of Object.entries(values)) r[k] = v;
  return r;
}
// Alcohol 6.5 ± 0.3 / 0.5 etc., written the way the sheet holds them (min / max columns).
const lims = (col, a, b, c, d) => ({ [col]: a, [col + 1]: b, [col + 2]: c, [col + 3]: d });
const base = (extra) => row({
  [MET.beer]: 'Example Tripel', [MET.brewery]: 'Jopen', [MET.batch]: 26901, [MET.sampleDate]: day('2026-03-02'), [MET.measureDate]: day('2026-03-03'),
  [MET.adf]: 80.1,
  [MET.alcohol]: 6.62, [MET.alcoholTarget]: 6.5, ...lims(MET.alcoholMinMax, 6.2, 6.8, 6.0, 7.0),
  [MET.finalExtract]: 3.4, [MET.finalExtractTarget]: 3.0, ...lims(MET.finalExtractMinMax, 2.8, 3.2, 2.7, 3.3),
  ...extra,
});
const ctx = {
  batchIdByNumber: new Map([['26901', 101], ['26902', 102]]),
  tankIdByCode: new Map([['HBT14', 2], ['GLT27', 1], ['LT55', 4]]),
  parameterIdByCode: new Map([['alcohol', 1], ['final_extract', 3], ['adf', 4], ['ph', 5], ['foam', 9], ['co2', 10],
    ['headspace_o2', 11], ['dissolved_o2', 12], ['tpo', 13], ['taste', 18]]),
  currentYear: 2026,
};
const header = [row({}), row({})];

// --- places
assert.deepStrictEqual(imp.metingenPlace('HBT 14', 'blik', null, 'Helderbiertank'), { stage: 'hbt', tank: 'HBT14', package_type: 'can' });
assert.deepStrictEqual(imp.metingenPlace('HBT14', 'vat', null, null), { stage: 'hbt', tank: 'HBT14', package_type: 'keg' });
assert.deepStrictEqual(imp.metingenPlace('Blik 0,33cl', '1e blik', 18, 'Afvullen'), { stage: 'end_product', tank: 'HBT18', package_type: 'can' });
assert.deepStrictEqual(imp.metingenPlace('Fles 0,33cl', 'mid fles', null, 'Afvullen'), { stage: 'end_product', tank: null, package_type: 'bottle' });
assert.deepStrictEqual(imp.metingenPlace('GLT 22', null, null, null), { stage: 'fermentation', tank: 'GLT22', package_type: null });
assert.deepStrictEqual(imp.metingenPlace('LT 55', null, null, 'Lagertank'), { stage: 'lagering', tank: 'LT55', package_type: null });
assert.deepStrictEqual(imp.metingenPlace('BarrelRoom', null, null, 'BarrelRoom'), { stage: 'lagering', tank: null, package_type: null });
assert.deepStrictEqual(imp.metingenPlace('NanoFlavor', null, null, 'Lagertank'), { stage: 'lagering', tank: null, package_type: null });
assert.strictEqual(imp.metingenPlace('16', null, null, null), null);

// --- times
assert.strictEqual(imp.timeText(clock('08:05')), '08:05');
assert.strictEqual(imp.timeText('9.30 uur'), '09:30');
assert.strictEqual(imp.timeText(0.5), '12:00');
assert.strictEqual(imp.timeText(null), null);
assert.strictEqual(imp.localIso('2026-03-02', '08:05'), '2026-03-02T07:05:00.000Z');   // winter time
assert.strictEqual(imp.localIso('2026-07-02', null), '2026-07-02T10:00:00.000Z');      // no time: 12:00, summer time

// --- limits: foam has a lower limit only
const foamRow = base({ [MET.foam]: 230, [MET.foamTarget]: 250, ...lims(MET.foamMinMax, 220, 250, 0, 0) });
assert.deepStrictEqual(imp.metingenLimits(foamRow, MET.foamTarget, MET.foamMinMax, true),
  { target: 250, cl_low: 220, tl_low: null, cl_high: null, tl_high: null });

// --- a whole sheet
const rows = [...header,
  // 3: HBT sample with taste Go
  base({ [MET.location]: 'HBT 14', [MET.note]: 'blik', [MET.time]: clock('09:10'), [MET.taste]: 'Go ', [MET.tasteComment]: 'No off-flavors' }),
  // 4: can with a first and a mid O2 / CO2 reading, from HBT 14
  base({ [MET.location]: 'Blik 0,33cl', [MET.note]: '1e blik', [MET.hbt]: 14, [MET.time]: clock('08:05'),
    [MET.hsoFirst]: 30, [MET.hsoMid]: 60, [MET.hsoTarget]: 50, [MET.co2First]: 5.5, [MET.co2Mid]: 5.6, [MET.co2Target]: 5.5,
    ...lims(MET.co2MinMax, 5.4, 5.6, 5.3, 5.7) }),
  // 5: a 2025 batch: not in JERP
  base({ [MET.batch]: 25366, [MET.location]: 'LT 55' }),
  // 6: no batch number
  base({ [MET.batch]: null, [MET.location]: 'LT 55' }),
  // 7: "LT 27" is GLT27 in JERP; typo year 2029
  base({ [MET.batch]: 26902, [MET.location]: 'LT 27', [MET.sampleDate]: day('2029-09-30'), [MET.measureDate]: day('2029-09-30') }),
  // 8: the same place and time as row 3 again (a second sample): its own key
  base({ [MET.location]: 'HBT 14', [MET.note]: 'blik', [MET.time]: clock('09:10') }),
  // 9: unknown location
  base({ [MET.location]: '16' }),
  // 10: taste "???": not imported, a note
  base({ [MET.location]: 'HBT 14', [MET.time]: clock('15:00'), [MET.taste]: '???' }),
  row({}),   // empty row
];
const out = imp.metingenToSamples(rows, ctx);

assert.deepStrictEqual(out.skipped.map(s => [s.rowNumber, s.reason]),
  [[5, 'Batch not in JERP'], [6, 'No batch number'], [9, 'Unknown location "16"']]);
assert.deepStrictEqual(imp.countReasons(out.skipped), [['Batch not in JERP', 1], ['No batch number', 1], ['Unknown location', 1]]);
assert.deepStrictEqual(out.samples.map(s => s.rowNumber), [3, 4, 4, 7, 8, 10]);
assert.strictEqual(new Set(out.samples.map(s => s.import_ref)).size, out.samples.length, 'every sample its own key');

const [hbt, can, canMid, lager, hbt2] = out.samples;
assert.deepStrictEqual(hbt.sample, {
  sample_type: 'beer', batch_id: 101, stage: 'hbt', tank_id: 2, package_type: 'can', location_note: 'HBT 14 · blik',
  sampled_at: '2026-03-02T08:10:00.000Z', source: 'import', import_ref: 'metingen|26901|HBT 14|blik|2026-03-02|09:10',
});
const byParam = (s) => new Map(s.results.map(r => [r.parameter_id, r]));
const h = byParam(hbt);
assert.deepStrictEqual(h.get(1), { parameter_id: 1, value_number: 6.62, value_bool: null, target: 6.5, tl_low: 6.0, cl_low: 6.2, cl_high: 6.8, tl_high: 7.0,
  comment: null, measured_at: '2026-03-03T11:00:00.000Z' });
assert.strictEqual(h.get(4).target, null);                                  // ADF: no limits
assert.deepStrictEqual([h.get(18).value_bool, h.get(18).comment], [true, 'No off-flavors']);

assert.strictEqual(can.sample.tank_id, 2);                                   // filled from HBT 14
assert.strictEqual(can.sample.package_type, 'can');
assert.strictEqual(byParam(can).get(11).value_number, 30);
assert.strictEqual(byParam(can).get(11).tl_high, 50);                        // HSO target = maximum
assert.strictEqual(canMid.import_ref, can.import_ref + '|mid');
assert.strictEqual(canMid.sample.location_note, 'Blik 0,33cl · 1e blik · mid reading');
assert.deepStrictEqual(canMid.results.map(r => [r.parameter_id, r.value_number]), [[11, 60], [10, 5.6]]);
assert.strictEqual(byParam(canMid).get(10).tl_high, 5.7);

assert.strictEqual(lager.sample.tank_id, 1);                                  // LT 27 → GLT27
assert.strictEqual(lager.sample.stage, 'lagering');
assert.strictEqual(lager.sample.sampled_at.slice(0, 10), '2026-09-30');       // 2029 → 2026
assert.strictEqual(byParam(lager).get(1).measured_at.slice(0, 10), '2026-09-30');
assert.ok(out.warnings.some(w => w.rowNumber === 7 && /2029-09-30 read as 2026-09-30/.test(w.text)));

assert.strictEqual(hbt2.import_ref, hbt.import_ref + '#2');
assert.ok(!byParam(out.samples[5]).has(18), 'taste ??? not imported');
assert.ok(out.warnings.some(w => w.rowNumber === 10 && /Taste "\?\?\?"/.test(w.text)));

// The same sheet twice gives the same keys (a second import skips what is in).
assert.deepStrictEqual(imp.metingenToSamples(rows, ctx).samples.map(s => s.import_ref), out.samples.map(s => s.import_ref));

console.log('lab-import.test.js: ok');
