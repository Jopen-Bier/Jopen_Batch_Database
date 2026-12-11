// node tests/batch-ingredients.test.js
const assert = require('assert');
const b = require('../batch-ingredients.js');

// Cards cover every addition type of recipe_ingredients exactly once.
assert.deepStrictEqual(b.INGREDIENT_CARDS.flatMap((c) => c.types).sort(),
  ['boil_hop', 'brewhouse_addition', 'cellar_addition', 'dry_hop', 'malt', 'yeast']);

assert.strictEqual(b.toNumber('2,75'), 2.75);
assert.strictEqual(b.toNumber(''), null);
assert.strictEqual(b.toNumber('abc'), null);

// Basis per unit (units found in recipe_ingredients, 19-10-2026)
assert.deepStrictEqual(b.amountBasis('malt', 'kg'), { per: 'brew', unit: 'kg' });
assert.deepStrictEqual(b.amountBasis('malt', null), { per: 'brew', unit: 'kg' });
assert.deepStrictEqual(b.amountBasis('boil_hop', 'g'), { per: 'brew', unit: 'g' });
assert.deepStrictEqual(b.amountBasis('dry_hop', 'g'), { per: 'brew', unit: 'g' });   // per brew, as in the Excel (19-11)
assert.deepStrictEqual(b.amountBasis('dry_hop', null), { per: 'brew', unit: 'g' });
// Excel check: Citra T45 dry hop 7500 g × 8 brews = 60 kg
assert.deepStrictEqual(b.batchAmount('dry_hop', 'g', 7500, { brewCount: 8, brewVolumeHl: 44.5 }), { q: 60000, unit: 'g' });
assert.deepStrictEqual(b.amountBasis('brewhouse_addition', 'g/hl'), { per: 'hl', unit: 'g' });
assert.deepStrictEqual(b.amountBasis('cellar_addition', 'ml / hl'), { per: 'hl', unit: 'ml' });
assert.deepStrictEqual(b.amountBasis('cellar_addition', 'mg/l'), { per: 'l', unit: 'mg' });
assert.deepStrictEqual(b.amountBasis('cellar_addition', 'ppm'), { per: 'l', unit: 'mg' });
assert.deepStrictEqual(b.amountBasis('brewhouse_addition', 'g/brew'), { per: 'brew', unit: 'g' });
assert.deepStrictEqual(b.amountBasis('cellar_addition', 'hl'), { per: 'batch', unit: 'hl' });
assert.strictEqual(b.amountBasis('cellar_addition', null), null);

// Dosing volume = brews × brew volume + incoming from splits (Jaap, 20-10)
assert.strictEqual(b.dosingVolumeHl({ brewCount: 2, brewVolumeHl: 40 }), 80);
assert.strictEqual(b.dosingVolumeHl({ brewCount: 0, brewVolumeHl: 40, incomingHl: 25.5 }), 25.5);
assert.strictEqual(b.dosingVolumeHl({ brewCount: 2, brewVolumeHl: 40, incomingHl: '20' }), 100);
assert.strictEqual(b.dosingVolumeHl({ brewCount: 3.33, brewVolumeHl: 40 }).toFixed(1), '133.2');   // fractional workaround still works
assert.deepStrictEqual(b.batchAmount('cellar_addition', 'g/hl', 10, { brewCount: 0, brewVolumeHl: 40, incomingHl: 20 }), { q: 200, unit: 'g' });
assert.deepStrictEqual(b.batchAmount('malt', 'kg', 400, { brewCount: 0, brewVolumeHl: 40, incomingHl: 20 }), { q: 0, unit: 'kg' });   // per brew
assert.deepStrictEqual(b.brewAmount('brewhouse_addition', 'g/hl', 2, { brewCount: 2, brewVolumeHl: 40, incomingHl: 20 }), { q: 80, unit: 'g' });
assert.deepStrictEqual(b.amountContext({ brew_count: 0 }, { brew_volume_hl: 40 }, { incoming_volume_hl: 20 }), { brewCount: 0, brewVolumeHl: 40, incomingHl: 20 });
assert.deepStrictEqual(b.amountContext({ brew_count: 2 }, {}, null), { brewCount: 2, brewVolumeHl: undefined, incomingHl: null });

// Worked examples, test-scenarios.md "Deviations": 2 brews × 40 hl
const ctx = { brewCount: 2, brewVolumeHl: 40 };
const row = (o) => Object.assign({ id: o.id || 1, is_added: false, is_removed: false, sort_order: 0 }, o);
const cas90 = row({ id: 1, addition_type: 'dry_hop', unit: 'g', recipe_quantity: 10000, quantity: 8000, ingredient_id: 11 });
const cas45 = row({ id: 2, addition_type: 'dry_hop', unit: 'g', recipe_quantity: 2500, quantity: 3500, ingredient_id: 12 });
const pale = row({ id: 3, addition_type: 'malt', unit: 'kg', recipe_quantity: 405, quantity: 415, ingredient_id: 13 });
const bevasil = row({ id: 4, addition_type: 'cellar_addition', unit: 'ml/hl', recipe_quantity: 40, quantity: 45, ingredient_id: 14 });
const protafloc = row({ id: 5, addition_type: 'brewhouse_addition', unit: 'g/hl', recipe_quantity: 2.75, quantity: 2.75, is_removed: true, ingredient_id: 15 });
const same = row({ id: 6, addition_type: 'malt', unit: 'kg', recipe_quantity: 380, quantity: 380, ingredient_id: 16 });

assert.deepStrictEqual(b.deviationDelta(cas90, ctx), { q: -4000, unit: 'g' });   // (8000 − 10000) × 2 brews
assert.strictEqual(b.formatAmount(b.deviationDelta(cas90, ctx), { signed: true }), '−4.0 kg');
assert.strictEqual(b.formatAmount(b.deviationDelta(cas45, ctx), { signed: true }), '+2.0 kg');
assert.deepStrictEqual(b.deviationDelta(pale, ctx), { q: 20, unit: 'kg' });
assert.strictEqual(b.formatAmount(b.deviationDelta(pale, ctx), { signed: true }), '+20 kg');
assert.strictEqual(b.formatAmount(b.deviationDelta(bevasil, ctx), { signed: true }), '+400 ml');
assert.strictEqual(b.deviationKind(protafloc), 'Removed');
assert.strictEqual(b.formatAmount(b.deviationDelta(protafloc, ctx), { signed: true }), '−220 g');
assert.strictEqual(b.deviationKind(same), null);
assert.strictEqual(b.deviationDelta(same, ctx), null);

// Inventory effect
assert.strictEqual(b.inventoryEffect({ q: -2000, unit: 'g' }, true, 'CAS90-2025-088'), 'Return to same lot · CAS90-2025-088');
assert.strictEqual(b.inventoryEffect({ q: 1000, unit: 'g' }, true, null), 'Extra issue · lot to choose');
assert.strictEqual(b.inventoryEffect({ q: 1000, unit: 'g' }, false, 'X'), 'Picking list updated');

// Added and removed rows
const added = row({ id: 7, addition_type: 'yeast', unit: 'g/hl', recipe_quantity: null, quantity: 50, is_added: true, ingredient_id: 17 });
assert.strictEqual(b.deviationKind(added), 'Added');
assert.strictEqual(b.formatAmount(b.deviationDelta(added, ctx)), '4.0 kg');            // 50 g/hl × 80 hl
assert.strictEqual(b.deviationKind({ ...added, is_removed: true }), null);           // added then removed: no change left
// a removed recipe line without amount has no Δ but is still listed
assert.strictEqual(b.deviationDelta(row({ addition_type: 'cellar_addition', unit: null, recipe_quantity: null, quantity: null, is_removed: true }), ctx), null);

// Alpha / EBC differences are flagged, but are not stock deviations
const hop = row({ addition_type: 'boil_hop', unit: 'g', recipe_quantity: 2500, quantity: 2500, recipe_alpha_pct: 13.4, alpha_pct: 12.9 });
assert.strictEqual(b.alphaDiffers(hop), true);
assert.strictEqual(b.deviationKind(hop), null);
assert.strictEqual(b.colorDiffers(row({ recipe_color_ebc: 9, color_ebc: 9 })), false);
assert.strictEqual(b.alphaDiffers({ ...hop, is_added: true }), false);

// Brew amount (one brew)
assert.deepStrictEqual(b.brewAmount('brewhouse_addition', 'g/hl', 11, ctx), { q: 440, unit: 'g' });

// Deviation list: card order, names, lots, reasons
const list = b.deviationList([bevasil, cas90, same, pale, protafloc, added], ctx, {
  orderPickingComplete: true, names: { 11: 'Cascade T90', 13: 'Pale Ale Malt', 14: 'Bevasil', 15: 'Protafloc', 17: 'US-05' },
  lots: { 11: 'CAS90-2025-088' } });
assert.deepStrictEqual(list.map((d) => [d.kind, d.name]),
  [['Changed', 'Pale Ale Malt'], ['Changed', 'Cascade T90'], ['Removed', 'Protafloc'], ['Added', 'US-05'], ['Changed', 'Bevasil']]);
assert.strictEqual(list[1].effect, 'Return to same lot · CAS90-2025-088');
assert.strictEqual(list[0].effect, 'Extra issue · lot to choose');
assert.strictEqual(list[2].batch, null);
assert.strictEqual(list[3].recipe, null);
assert.ok(list.every((d) => d.needsReason));
assert.strictEqual(b.deviationList([{ ...added, quantity: null }], ctx).length, 0);      // added, no amount yet
assert.strictEqual(b.deviationList([{ ...pale, deviation_reason: '  ' }], ctx)[0].needsReason, true);
assert.strictEqual(b.deviationList([{ ...pale, deviation_reason: 'Short in stock' }], ctx)[0].needsReason, false);
assert.strictEqual(b.deviationList([{ ...pale, ingredient_id: null, note: 'Blend with Adriaan' }], ctx)[0].name, 'Blend with Adriaan');

// Boil time from timing text
assert.strictEqual(b.boilTimeMin('45'), 45);
assert.strictEqual(b.boilTimeMin('0 min'), 0);
assert.strictEqual(b.boilTimeMin('warm'), null);

// Hop totals over the batch: boil and dry hop per brew × brews, removed rows left out
const totals = b.hopTotals([
  row({ addition_type: 'boil_hop', unit: 'g', quantity: 2500, ingredient_id: 21 }),
  row({ addition_type: 'dry_hop', unit: 'g', quantity: 7500, ingredient_id: 21 }),
  row({ addition_type: 'boil_hop', unit: 'g', quantity: 250, ingredient_id: 22 }),
  row({ addition_type: 'dry_hop', unit: 'g', quantity: 1000, ingredient_id: 23, is_removed: true }),
], ctx, { 21: 'Citra T45', 22: 'Flex hop', 23: 'Cascade' });
assert.deepStrictEqual(totals, [{ name: 'Citra T45', boilG: 5000, dryG: 15000 }, { name: 'Flex hop', boilG: 500, dryG: 0 }]);

// Formatting
assert.strictEqual(b.formatAmount({ q: 2.75, unit: 'g' }), '2.75 g');
assert.strictEqual(b.formatAmount({ q: 1500, unit: 'ml' }), '1.5 l');
assert.strictEqual(b.formatAmount(null), '—');

// Zinc sulphate: 4 ml × hl per brew × brews on the first day, all in brew 1
assert.ok(b.isZincSulphate('Zinksulfaat') && b.isZincSulphate('Zinksulfaat (g/brew)') && b.isZincSulphate('zinc sulphate'));
assert.ok(!b.isZincSulphate('Calciumchloride') && !b.isZincSulphate(''));
assert.deepStrictEqual(b.zincSulphateDose(40, 4), { ml: 640, text: 'Calculated on brew day: 4 ml × 40 hl × 4 brews = 640 ml (28.16 g)' });
// 0.176 g zinc sulphate per 4 ml solution (wishlist #23)
assert.strictEqual(b.zincSulphateGrams(4), 0.18);
assert.strictEqual(b.zincSulphateGrams(640), 28.16);
assert.strictEqual(b.zincSulphateGrams('240'), 10.56);
assert.strictEqual(b.zincSulphateGrams(null), null);
// Yeast: ratio × hl per brew × brews on the first day (wishlist #22)
assert.deepStrictEqual(b.yeastDose(50, 40, 3), { g: 6000, text: 'Calculated on brew day: 50 g/hl × 40 hl × 3 brews = 6000 g, rounded up to 6000 g' });
assert.strictEqual(b.yeastDose('62,5', 40, 1).g, 2500);
// always rounded up to the next whole 500 g: 2.1 kg → 2.5 kg
assert.strictEqual(b.yeastDose(52.5, 40, 1).g, 2500);   // 2100 g
assert.strictEqual(b.yeastDose(50, 41, 1).g, 2500);     // 2050 g
assert.strictEqual(b.yeastDose(50, 30, 1).g, 1500);     // exactly 1500 g stays
assert.ok(b.yeastDose(52.5, 40, 1).text.endsWith('= 2100 g, rounded up to 2500 g'));
assert.strictEqual(b.yeastDose(50, 40, 0), null);
assert.strictEqual(b.yeastDose(50, 40, 2.5), null);
assert.strictEqual(b.yeastDose(null, 40, 2), null);
assert.strictEqual(b.yeastRatio({ unit: 'g/hl', quantity: 50 }), 50);
assert.strictEqual(b.yeastRatio({ unit: 'g', quantity: 6500, deviation_reason: b.yeastDose(55, 40, 3).text }), 55);
assert.strictEqual(b.yeastRatio({ unit: 'g', quantity: 500, deviation_reason: 'typed by hand' }), null);
assert.ok(b.isCalculatedOnBrewDay({ deviation_reason: b.zincSulphateDose(40, 2).text }));
assert.ok(!b.isCalculatedOnBrewDay({ deviation_reason: null }));
// Extra additions on Brewing (wishlist #29)
assert.strictEqual(b.extraAdditionUnit('g', 'brew'), 'g/brew');
assert.strictEqual(b.extraAdditionUnit('ml', 'batch'), 'ml');
assert.strictEqual(b.extraAdditionUnit('g/hl', 'brew'), 'g/hl');
assert.strictEqual(b.extraAdditionUnit('', 'brew'), null);
{
  const salt = { id: 1, addition_type: 'brewhouse_addition', unit: 'g/hl', ingredient_id: 10 };
  const zinc = { id: 2, addition_type: 'brewhouse_addition', unit: 'ml', ingredient_id: 561 };
  const filtrasePerBatch = { id: 3, addition_type: 'brewhouse_addition', unit: 'ml', quantity: 150, is_added: true, ingredient_id: 20 };
  const extraPerBrew = { id: 4, addition_type: 'brewhouse_addition', unit: 'g/brew', quantity: 200, is_added: true, ingredient_id: 30 };
  const names = { 10: 'Calcium chloride', 561: 'Zinksulfaat', 20: 'Filtrase', 30: 'Gypsum' };
  const order = b.brewingAdditionOrder([filtrasePerBatch, zinc, salt, extraPerBrew], (r) => names[r.ingredient_id]).map((r) => r.id);
  assert.deepStrictEqual(order, [1, 4, 2, 3]);
  assert.ok(b.isPerBatchAddition(filtrasePerBatch) && !b.isPerBatchAddition(extraPerBrew) && !b.isPerBatchAddition(zinc));
  assert.deepStrictEqual(b.addedTotal(extraPerBrew, 3), { q: 600, unit: 'g' });
  assert.deepStrictEqual(b.addedTotal(filtrasePerBatch, 2), { q: 150, unit: 'ml' });
  assert.strictEqual(b.addedTotal({ ...extraPerBrew, quantity: null }, 3), null);
}
assert.strictEqual(b.zincSulphateDose('40', '1').ml, 160);
assert.strictEqual(b.zincSulphateDose(40, ''), null);
assert.strictEqual(b.zincSulphateDose(40, 1.5), null);
assert.strictEqual(b.zincSulphateDose(null, 4), null);
const zl = b.zincLast([{ n: 'Zinksulfaat' }, { n: 'CaCl2' }, { n: 'Gips' }], (r) => r.n).map((r) => r.n);
assert.deepStrictEqual(zl, ['CaCl2', 'Gips', 'Zinksulfaat']);
// stored as a batch total in ml, brew 1 only: Brewing and Overview show 640 ml
assert.deepStrictEqual(b.batchAmount('brewhouse_addition', 'ml', 640, { brewCount: 8, brewVolumeHl: 40 }), { q: 640, unit: 'ml' });

console.log('batch-ingredients: all tests passed');

// Materials summary (Overview): one line per ingredient, batch totals in g / ml
{
  const ctx = { brewCount: 2, brewVolumeHl: 40 };
  const rows = [
    { id: 1, addition_type: 'malt', ingredient_id: 10, unit: 'kg', quantity: 500 },
    { id: 2, addition_type: 'boil_hop', ingredient_id: 20, unit: 'g', quantity: 1000 },
    { id: 3, addition_type: 'dry_hop', ingredient_id: 21, unit: 'g', quantity: 2500 },     // same hop, newer version
    { id: 4, addition_type: 'brewhouse_addition', ingredient_id: 30, unit: 'ml', quantity: 640 },   // zinc solution, batch total
    { id: 5, addition_type: 'yeast', ingredient_id: 40, unit: 'g/hl', quantity: 50 },
    { id: 6, addition_type: 'cellar_addition', ingredient_id: 50, unit: 'ml/hl', quantity: 10 },
    { id: 7, addition_type: 'cellar_addition', ingredient_id: 50, unit: 'l', quantity: 1 },
    { id: 8, addition_type: 'malt', ingredient_id: 11, unit: 'kg', quantity: 100, is_removed: true },
    { id: 9, addition_type: 'cellar_addition', ingredient_id: 60, unit: 'g', quantity: 5 },
    { id: 10, addition_type: 'cellar_addition', ingredient_id: 60, unit: 'ml', quantity: 7 },
  ];
  const group = { 10: 'pils', 11: 'cara', 20: 'citra', 21: 'citra', 30: 'zinc', 40: 'yeast', 50: 'aroma', 60: 'mixed' };
  const names = { pils: 'Pils Malt', cara: 'Cara', citra: 'Citra T90', zinc: 'Zinc sulphate', yeast: 'US-05', aroma: 'Lime Aroma', mixed: 'Mixed' };
  const lines = b.materialSummary(rows, ctx, (r) => group[r.ingredient_id], (r) => names[group[r.ingredient_id]]);
  const by = Object.fromEntries(lines.map((l) => [l.key, l]));
  assert.deepStrictEqual(lines.map((l) => l.key), ['pils', 'citra', 'zinc', 'yeast', 'aroma', 'mixed']);   // card order, removed row left out
  assert.deepStrictEqual(by.pils.amounts, [{ q: 1000000, unit: 'g' }]);                 // 500 kg × 2 brews
  assert.deepStrictEqual(by.citra.roles, ['boil_hop', 'dry_hop']);
  assert.deepStrictEqual(by.citra.amounts, [{ q: 7000, unit: 'g' }]);                   // (1000 + 2500) g × 2 brews
  assert.deepStrictEqual(by.zinc.amounts, [{ q: b.zincSulphateGrams(640), unit: 'g' }]); // grams of zinc sulphate, not ml solution
  assert.strictEqual(by.yeast.pending, true);
  assert.deepStrictEqual(by.yeast.amounts, []);
  assert.deepStrictEqual(by.aroma.amounts, [{ q: 1800, unit: 'ml' }]);                  // 10 ml/hl × 80 hl + 1 l
  assert.deepStrictEqual(by.mixed.amounts, [{ q: 5, unit: 'g' }, { q: 7, unit: 'ml' }]); // g and ml are not added up
  assert.strictEqual(b.formatAmount(by.pils.amounts[0]), '1,000.0 kg');
}
