// node tests/recipe-vital.test.js
const assert = require('assert');
const {
  vitalAmountBasis, vitalKgPerLitre, vitalCanonical, vitalAnalyse, vitalInputs, vitalSummary,
  vitalRecipeStatus, vitalCheckState, vitalResultSnapshot, vitalFormat, vitalAmountText,
  vitalMayContain, vitalAllergenText, vitalSheetWarning,
} = require('../recipe-vital.js');

const near = (a, b, msg) => assert.ok(Math.abs(a - b) < 1e-9, `${msg}: ${a} != ${b}`);

// Units: same rules as amountBasis() in batch-ingredients.js
assert.deepStrictEqual(vitalAmountBasis('malt', 'kg'), { per: 'brew', unit: 'kg' });
assert.deepStrictEqual(vitalAmountBasis('malt', null), { per: 'brew', unit: 'kg' });
assert.deepStrictEqual(vitalAmountBasis('boil_hop', ''), { per: 'brew', unit: 'g' });
assert.deepStrictEqual(vitalAmountBasis('brewhouse_addition', 'g/hl'), { per: 'hl', unit: 'g' });
assert.deepStrictEqual(vitalAmountBasis('cellar_addition', 'ppm'), { per: 'l', unit: 'mg' });
assert.deepStrictEqual(vitalAmountBasis('cellar_addition', 'g'), { per: 'batch', unit: 'g' });
assert.strictEqual(vitalAmountBasis('cellar_addition', null), null);

// kg per litre
near(vitalKgPerLitre('malt', 160, 'kg', 30).kgPerL, 160 / 3000, 'kg per brew');
near(vitalKgPerLitre('boil_hop', 1100, 'g', 40).kgPerL, 1.1 / 4000, 'g per brew');
near(vitalKgPerLitre('brewhouse_addition', 50, 'g/hl', 40).kgPerL, 0.05 / 100, 'g/hl');
near(vitalKgPerLitre('brewhouse_addition', 2, 'kg/hl', null).kgPerL, 0.02, 'kg/hl needs no brew volume');
near(vitalKgPerLitre('cellar_addition', 40, 'mg/l', null).kgPerL, 40e-6, 'mg/l');
near(vitalKgPerLitre('cellar_addition', 100, 'ml/hl', null, 1.2).kgPerL, 0.1 * 1.2 / 100, 'ml/hl with density');
assert.strictEqual(vitalKgPerLitre('cellar_addition', 100, 'ml/hl', null, null).densityAssumed, true);
assert.match(vitalKgPerLitre('cellar_addition', 5, 'kg', 30).problem, /whole batch/);
assert.match(vitalKgPerLitre('malt', 100, 'kg', null).problem, /brew volume/);
assert.match(vitalKgPerLitre('malt', null, 'kg', 30).problem, /no amount/);
assert.match(vitalKgPerLitre('brewhouse_addition', 1, 'pcs/hl', 30).problem, /cannot be converted/);

// Canonical JSON ignores key order
assert.strictEqual(vitalCanonical({ b: 1, a: [1, { d: 2, c: 3 }] }), vitalCanonical({ a: [1, { c: 3, d: 2 }], b: 1 }));

// QR1146: maize flakes (soy max 720 ppm), soy 10 mg / 0.33 kg = 30.3 mg/kg
const maize = { id: 345, name: 'Flaked Maize', allergens: [], cross_contact_allergens: [{ allergen: 'soybeans', max_mg_per_kg: 720, unit: 'ppm' }] };
const malt = { id: 1, name: 'Pilsner malt', allergens: ['gluten'], cross_contact_allergens: [] };
const coriander = { id: 292, name: 'Koriander', allergens: [], cross_contact_allergens: [
  { allergen: 'gluten', max_mg_per_kg: 20, unit: 'ppm' }, { allergen: 'mustard', max_mg_per_kg: 50, unit: 'mg/kg' }] };
const doses = { soybeans: { reference_dose_mg: 10 }, gluten: { reference_dose_mg: 5 }, mustard: { reference_dose_mg: null } };

const crisp = { id: 10, groupId: 'g-crisp', name: 'Crisp Mexican Lager', brewVolumeHl: 30, lines: [
  { additionType: 'malt', quantity: 400, unit: 'kg', ingredient: malt },
  { additionType: 'malt', quantity: 160, unit: 'kg', ingredient: maize },
] };
const blond = { id: 11, groupId: 'g-blond', name: 'Jopen Blond', brewVolumeHl: 40, lines: [
  { additionType: 'malt', quantity: 100, unit: 'kg', ingredient: maize },
] };
const koyt = { id: 12, groupId: 'g-koyt', name: 'Koyt', brewVolumeHl: 30, lines: [] };
const blend = { id: 13, groupId: 'g-noord', name: 'Smaak van het Noorden', brewVolumeHl: null, lines: [
  { additionType: 'base_beer', quantity: 80, unit: '%', sourceGroupId: 'g-blond' },
  { additionType: 'base_beer', quantity: 20, unit: '%', sourceGroupId: 'g-koyt' },
] };
const groups = { 'g-crisp': crisp, 'g-blond': blond, 'g-koyt': koyt, 'g-noord': blend };
const resolve = (g) => groups[g] || null;

let a = vitalAnalyse(crisp, resolve);
assert.deepStrictEqual(a.contains, ['gluten']);
near(a.contributions[0].mgPerKg, 160 / 3000 * 720, 'QR1146 Crisp 38.4');
let s = vitalSummary(a, doses, 0.33);
assert.strictEqual(s[0].status, 'above');
near(s[0].limit, 10 / 0.33, 'action limit');
assert.strictEqual(vitalRecipeStatus(s, a), 'above');

a = vitalAnalyse(blond, resolve);
s = vitalSummary(a, doses, 0.33);
near(s[0].mgPerKg, 18, 'QR1146 Jopen Blond 18');
assert.strictEqual(vitalRecipeStatus(s, a), 'below');

// Blend: 80 % Jopen Blond (QR1146 uses 34.4 / 43 = 80 %)
a = vitalAnalyse(blend, resolve);
s = vitalSummary(a, doses, 0.33);
near(s[0].mgPerKg, 18 * 0.8, 'blend 14.4');
assert.deepStrictEqual(s[0].contributions[0].via, ['Jopen Blond (80 %)']);
near(s[0].contributions[0].kgPerL, 100 / 4000, 'kg per litre stays that of the base beer');
near(s[0].contributions[0].factor, 0.8, 'share as factor');
assert.strictEqual(vitalRecipeStatus(s, a), 'below');
assert.strictEqual(vitalInputs(a).b.length, 1, 'only the base beer with cross-contamination is an input');

// Coriander: gluten contained via malt; mustard has no reference dose -> cannot calculate
const witbier = { id: 14, groupId: 'g-wit', name: 'Wit', brewVolumeHl: 40, lines: [
  { additionType: 'malt', quantity: 500, unit: 'kg', ingredient: malt },
  { additionType: 'boil_hop', quantity: 1100, unit: 'g', ingredient: coriander },
] };
a = vitalAnalyse(witbier, resolve);
s = vitalSummary(a, doses, 0.33);
assert.deepStrictEqual(s.map((x) => [x.allergen, x.status]), [['mustard', 'incomplete'], ['gluten', 'contained']]);
assert.match(s[0].reasons.join(), /no reference dose/);
assert.strictEqual(s[0].complete, true);

// No supplier maximum: amount unknown, shown as "?" and no ratio
const oats = { id: 13, name: 'Oats', allergens: [], cross_contact_allergens: [{ allergen: 'milk', max_mg_per_kg: null, unit: 'mg/kg' }] };
const porridge = { id: 15, groupId: 'g-oat', name: 'Oat', brewVolumeHl: 30, lines: [
  { additionType: 'malt', quantity: 50, unit: 'kg', ingredient: oats },
  { additionType: 'malt', quantity: 160, unit: 'kg', ingredient: maize }] };
const ps = vitalSummary(vitalAnalyse(porridge, resolve), { milk: { reference_dose_mg: 2 }, soybeans: { reference_dose_mg: 10 } }, 0.33);
const milk = ps.find((x) => x.allergen === 'milk');
assert.strictEqual(milk.status, 'incomplete');
assert.strictEqual(milk.complete, false);
assert.strictEqual(milk.ratio, null);
assert.strictEqual(vitalAmountText(milk), '? mg/kg');
assert.strictEqual(vitalAmountText({ complete: false, mgPerKg: 14.4 }), '≥ 14.4 mg/kg');
assert.strictEqual(vitalRecipeStatus(s, a), 'incomplete');

// Nothing to check
a = vitalAnalyse(koyt, resolve);
assert.strictEqual(vitalInputs(a), null);
assert.strictEqual(vitalRecipeStatus(vitalSummary(a, doses, 0.33), a), null);

// Base beer cycle does not loop
const loopA = { id: 20, groupId: 'la', name: 'A', lines: [{ additionType: 'base_beer', quantity: 100, sourceGroupId: 'lb' }] };
const loopB = { id: 21, groupId: 'lb', name: 'B', lines: [{ additionType: 'base_beer', quantity: 100, sourceGroupId: 'la' }] };
a = vitalAnalyse(loopA, (g) => ({ la: loopA, lb: loopB }[g]));
assert.match(a.problems.join(), /refers back/);

// QA check: same inputs on another version stays checked; changed amount = re-check
const inputs = vitalInputs(vitalAnalyse(crisp, resolve));
const checks = [{ id: 1, recipe_group_id: 'g-crisp', recipe_id: 9, inputs: JSON.parse(JSON.stringify(inputs)), checked_at: '2026-12-15T10:00:00Z' }];
assert.strictEqual(vitalCheckState(checks, 'g-crisp', inputs, 'above').state, 'checked');
const more = { ...crisp, lines: [crisp.lines[0], { ...crisp.lines[1], quantity: 170 }] };
assert.strictEqual(vitalCheckState(checks, 'g-crisp', vitalInputs(vitalAnalyse(more, resolve)), 'above').state, 'recheck');
const newMax = { ...crisp, lines: [crisp.lines[0], { ...crisp.lines[1], ingredient: { ...maize, cross_contact_allergens: [{ allergen: 'soybeans', max_mg_per_kg: 500, unit: 'ppm' }] } }] };
assert.strictEqual(vitalCheckState(checks, 'g-crisp', vitalInputs(vitalAnalyse(newMax, resolve)), 'above').state, 'recheck', 'new supplier limit');
const otherHops = { ...crisp, lines: [...crisp.lines, { additionType: 'boil_hop', quantity: 300, unit: 'g', ingredient: { id: 2, name: 'Saaz', allergens: [] } }] };
assert.strictEqual(vitalCheckState(checks, 'g-crisp', vitalInputs(vitalAnalyse(otherHops, resolve)), 'above').state, 'checked', 'other lines do not matter');
assert.strictEqual(vitalCheckState(checks, 'g-other', inputs, 'above').state, 'open');
assert.strictEqual(vitalCheckState([], 'g-wit', {}, 'contained').state, 'not_needed');

// Snapshot and format
const snap = vitalResultSnapshot(vitalSummary(vitalAnalyse(blend, resolve), doses, 0.33), 0.33);
assert.deepStrictEqual(snap.allergens[0].materials, ['Jopen Blond (80 %) › Flaked Maize']);
assert.strictEqual(vitalFormat(38.4), '38.4');
assert.strictEqual(vitalFormat(0.27499), '0.275');
assert.strictEqual(vitalFormat(null), '—');

// Product sheet outcome
const crispSummary = vitalSummary(vitalAnalyse(crisp, resolve), doses, 0.33);
assert.deepStrictEqual(vitalMayContain(crispSummary), ['soybeans']);
assert.deepStrictEqual(vitalMayContain(vitalSummary(vitalAnalyse(blond, resolve), doses, 0.33)), []);
assert.strictEqual(vitalAllergenText('Gluten (Barley malt)', ['soybeans']), 'Gluten (Barley malt). May contain: Soybeans');
assert.strictEqual(vitalAllergenText('', ['soybeans', 'milk']), 'May contain: Soybeans, Milk');
assert.strictEqual(vitalAllergenText('Gluten (Barley malt)', []), 'Gluten (Barley malt)');
assert.strictEqual(vitalSheetWarning(null), null);
assert.strictEqual(vitalSheetWarning({ status: null, qa: null }), null);
assert.strictEqual(vitalSheetWarning({ status: 'above', qa: { state: 'checked' } }), null);
assert.match(vitalSheetWarning({ status: 'below', qa: { state: 'open' } }), /not checked/);
assert.match(vitalSheetWarning({ status: 'above', qa: { state: 'recheck' } }), /changed since/);
assert.match(vitalSheetWarning({ status: 'incomplete', qa: { state: 'open' } }), /not complete/);
assert.match(vitalSheetWarning({ error: 'timeout' }), /could not be calculated: timeout/);

console.log('recipe-vital: ok');
