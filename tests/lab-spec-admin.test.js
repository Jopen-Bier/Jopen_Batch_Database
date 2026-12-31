// Spec bible in Settings (lab-spec-admin.js): limit cells, sheet order, latest version, checks.
const assert = require('assert');
const S = require('../lab-spec-admin.js');

// limit cells: ± rules with a sign and the recipe target; value rules as they are
const ph = { id: 5, name: 'pH', recipe_target: 'ph', category: 'physical', sort_order: 50 };
const wln = { id: 21, name: 'WLN', recipe_target: null, category: 'micro', sort_order: 310 };
assert.deepStrictEqual(S.specLimitCells({ limit_mode: 'deviation', tl_low: 0.2, cl_low: 0.1, cl_high: 0.1, tl_high: 0.2, target_value: null }, ph),
  { tlLow: '−0.2', clLow: '−0.1', target: 'recipe', clHigh: '+0.1', tlHigh: '+0.2' });
assert.strictEqual(S.specLimitCells({ limit_mode: 'deviation', tl_low: 0.2, cl_low: 0.1, cl_high: 0.05, tl_high: 0.1, target_value: 4.1 }, ph).target, '4.1');
assert.strictEqual(S.specLimitCells({ limit_mode: 'deviation', tl_high: 0.2, target_value: null, target_offset: 0.5 }, ph).target, 'recipe + 0.5');
assert.deepStrictEqual(S.specLimitCells({ limit_mode: 'absolute', tl_low: null, cl_low: null, cl_high: null, tl_high: 25, target_value: null }, wln),
  { tlLow: '', clLow: '', target: '', clHigh: '', tlHigh: '25' });

// sheet: sections in order, a parameter once with its bands low to high, other stages left out
const alc = { id: 1, name: 'Alcohol', recipe_target: 'alcohol', category: 'physical', sort_order: 10 };
const rules = [
  { id: 13, stage: 'hbt', parameter_id: 21 },
  { id: 12, stage: 'hbt', parameter_id: 1, band_from: 5.6, band_to: null },
  { id: 10, stage: 'hbt', parameter_id: 1, band_from: null, band_to: 0.05 },
  { id: 11, stage: 'hbt', parameter_id: 1, band_from: 1.2, band_to: 5.6 },
  { id: 14, stage: 'hbt', parameter_id: 5 },
  { id: 15, stage: 'cellar', parameter_id: 5 },
];
const sheet = S.specSheet(rules, [ph, wln, alc], 'hbt');
assert.deepStrictEqual(sheet.map(s => s.label), ['Physical-chemical', 'Microbiological']);
assert.deepStrictEqual(sheet[0].params.map(g => [g.param.name, g.rules.map(r => r.id)]), [['Alcohol', [10, 11, 12]], ['pH', [14]]]);
assert.deepStrictEqual(sheet[1].params.map(g => g.rules.map(r => r.id)), [[13]]);

// latest version of a sheet
const versions = [{ stage: 'hbt', version: 'v2', issued_on: '2026-07-30' }, { stage: 'hbt', version: 'v3', issued_on: '2026-10-09' }, { stage: 'cellar', version: 'v9', issued_on: '2026-12-01' }];
assert.strictEqual(S.specLatestVersion(versions, 'hbt').version, 'v3');
assert.strictEqual(S.specLatestVersion(versions, 'processing'), null);

// checks
const ok = { limit_mode: 'deviation', tl_low: 0.2, cl_low: 0.1, cl_high: 0.1, tl_high: 0.2, bible_version: 'HBT v3' };
assert.strictEqual(S.specCheck(ok), '');
assert.match(S.specCheck({ ...ok, cl_high: 0.3 }), /CL\+ must lie within TL\+/);
assert.match(S.specCheck({ ...ok, band_parameter_id: 1, band_from: 5.6, band_to: 1.2 }), /end above where it starts/);
assert.match(S.specCheck({ ...ok, band_parameter_id: 1, band_from: null, band_to: null }), /band from and\/or to/);
assert.match(S.specCheck({ ...ok, bible_version: ' ' }), /bible version/);
assert.strictEqual(S.specNum('0,2'), 0.2);

// fermentation sheet: a ± rule without a recipe target is "± from the set point"
const temp = { id: 30, name: 'Fermentation temperature', recipe_target: null, category: 'physical', sort_order: 55 };
assert.strictEqual(S.specLimitCells({ limit_mode: 'deviation', tl_low: 2, tl_high: 2, target_value: null }, temp).target, 'set point');
// sections in the Excel order, process and yeast included
const vol = { id: 31, name: 'Volume ex-brewhouse', category: 'process', sort_order: 1 };
const via = { id: 32, name: 'Yeast viability', category: 'yeast', sort_order: 250 };
const taste = { id: 33, name: 'Taste', category: 'sensory', sort_order: 200 };
const fr = [{ id: 1, stage: 'fermentation', parameter_id: 33 }, { id: 2, stage: 'fermentation', parameter_id: 32 }, { id: 3, stage: 'fermentation', parameter_id: 30 }, { id: 4, stage: 'fermentation', parameter_id: 31 }];
assert.deepStrictEqual(S.specSheet(fr, [temp, vol, via, taste], 'fermentation').map(s => s.label),
  ['Process', 'Physical-chemical', 'Yeast quality (if yeast is harvested)', 'Organoleptical']);
// a spec in words instead of limits
assert.strictEqual(S.specCheck({ limit_mode: 'absolute', tl_low: null, cl_low: null, cl_high: null, tl_high: null, spec_text: 'Diacetyl: negative.', bible_version: 'v1' }), '');
assert.match(S.specCheck({ limit_mode: 'absolute', tl_low: null, cl_low: null, cl_high: null, tl_high: null, spec_text: ' ', bible_version: 'v1' }), /at least one limit/);
assert.strictEqual(S.specHasLimits({ tl_low: null, cl_low: null, cl_high: null, tl_high: 0 }), true);
assert.strictEqual(S.specHasLimits({ tl_low: null, cl_low: null, cl_high: null, tl_high: null }), false);
assert.strictEqual(S.specWhen({ condition_text: 'Lag phase' }), 'Lag phase');

console.log('lab-spec-admin.test.js: ok');
