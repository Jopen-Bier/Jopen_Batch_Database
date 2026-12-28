// node tests/dosed-amounts.test.js
const assert = require('assert');
const d = require('../dosed-amounts.js');

const close = (a, e) => assert.ok(Math.abs(a - e) < 1e-6, `${a} ≠ ${e}`);

assert.strictEqual(d.calculatorKind('Nagardo'), 'nagardo');
assert.strictEqual(d.calculatorKind('Alginate 2% solution'), 'alginate');
assert.strictEqual(d.calculatorKind('Super F'), null);

// Nagardo: Σ checked HBTs, end volume × ppm = mg (plan 3 × 40 hl = 12000 l × 13.5 = 162000 mg)
const nag = { id: 1, addition_type: 'cellar_addition', quantity: 13.5, unit: 'mg/l' };
const plannedNag = { q: 162000, unit: 'mg' };
let r = d.dosedAmount(nag, { kind: 'nagardo', planned: plannedNag, hbts: [
  { id: 7, nagardo_checked_at: 'x', nagardo_volume_l: 11030, nagardo_ppm: 13.5 },
  { id: 8 },   // not checked yet: does not count
] });
assert.strictEqual(r.unit, 'mg');
close(r.q, 148905);
assert.ok(d.dosedDiffers(r, plannedNag));
assert.strictEqual(d.dosedAmount(nag, { kind: 'nagardo', planned: plannedNag, hbts: [{ id: 7 }] }), null);

// PGA: Σ HBTs marked done, estimate hl × l/hl = l
const alg = { id: 2, addition_type: 'cellar_addition', quantity: 0.4, unit: 'l/hl' };
r = d.dosedAmount(alg, { kind: 'alginate', hbts: [{ id: 7, alginate_done_at: 'x', alginate_volume_hl: 60, alginate_rate: 0.4 },
  { id: 8, alginate_done_at: 'x', alginate_volume_hl: 55, alginate_rate: 0.4 }] });
assert.deepStrictEqual(r, { q: 46, unit: 'l' });

// Processing addition per HBT: ratio × end level per tick, a changed amount wins
const superF = { id: 3, addition_type: 'cellar_addition', quantity: 100, unit: 'ml/hl' };
const checks = [{ id: 21, batch_ingredient_id: 3, batch_hbt_id: 7 }, { id: 22, batch_ingredient_id: 3, batch_hbt_id: 8 }];
const levels = { 7: 60, 8: 55 };
r = d.dosedAmount(superF, { checks, levelOf: (id) => levels[id], overrides: [] });
assert.deepStrictEqual(r, { q: 11500, unit: 'ml' });
r = d.dosedAmount(superF, { checks, levelOf: (id) => levels[id], overrides: [{ batch_ingredient_id: 3, dosing_check_id: 22, quantity: 5000 }] });
assert.deepStrictEqual(r, { q: 11000, unit: 'ml' });
assert.strictEqual(d.dosedAmount(superF, { checks: [], levelOf: () => 60 }), null);   // nothing ticked

// Fermentation / lagering addition: plan once its step is ticked off, a changed amount wins
const bevasil = { id: 4, addition_type: 'cellar_addition', quantity: 50, unit: 'g/hl', recipe_ingredient_id: 99 };
const planned = { q: 6000, unit: 'g' };
assert.strictEqual(d.dosedAmount(bevasil, { planned, stepTagId: null }), null);
assert.deepStrictEqual(d.dosedAmount(bevasil, { planned, stepTagId: 501 }), { q: 6000, unit: 'g' });
r = d.dosedAmount(bevasil, { planned, stepTagId: 501, overrides: [{ batch_ingredient_id: 4, log_entry_tag_id: 501, quantity: 5800 }] });
assert.deepStrictEqual(r, { q: 5800, unit: 'g' });
assert.ok(d.dosedDiffers(r, planned));
assert.ok(!d.dosedDiffers({ q: 6010, unit: 'g' }, planned));   // within 0.5 %

// Plan step of a line, and the tag that ticked it off
const steps = [{ id: 30, recipe_ingredient_ids: [98] }, { id: 31, recipe_ingredient_ids: [99] }];
assert.strictEqual(d.stepOfLine(steps, bevasil).id, 31);
const tags = d.stepTickTags(new Map([[501, steps[1]], [502, steps[1]]]));
assert.strictEqual(tags.get(31), 501);

// A line added on the batch: its step links the line itself
const added = { id: 77, recipe_ingredient_id: null, addition_type: 'cellar_addition', unit: null, quantity: null };
assert.strictEqual(d.stepOfLine([...steps, { id: 32, recipe_ingredient_ids: [], batch_ingredient_ids: [77] }], added).id, 32);
assert.strictEqual(d.stepOfLine(steps, { id: 78, recipe_ingredient_id: null }), null);   // no step matches a missing recipe line

// No amount and no unit (dose by titration): the dose entered at the tick-off, with its unit, counts
const typed = [{ batch_ingredient_id: 77, log_entry_tag_id: 600, quantity: 450, unit: 'ml' }];
assert.deepStrictEqual(d.dosedAmount(added, { stepTagId: 600, overrides: typed }), { q: 450, unit: 'ml' });
assert.strictEqual(d.dosedAmount(added, { stepTagId: 600, overrides: [] }), null);
assert.strictEqual(d.dosedAmount(added, { stepTagId: null, overrides: typed }), null);
// a unit on the line but no amount: the entered dose counts, nothing planned
assert.deepStrictEqual(d.dosedAmount({ ...added, unit: 'g/hl' }, { stepTagId: 600, overrides: typed, planned: null }), { q: 450, unit: 'g' });
assert.strictEqual(d.dosedAmount({ ...added, unit: 'g/hl' }, { stepTagId: 600, overrides: [], planned: null }), null);
assert.ok(d.DOSE_UNITS.includes('ml'));

console.log('dosed-amounts: all tests passed');
