// node tests/order-picking.test.js
const assert = require('assert');
const p = require('../order-picking.js');
const { convertStockQuantity } = require('../stock-units.js');

// reasons and sign-off
assert.deepStrictEqual(p.BOOK_OUT_REASONS.map((r) => r.code), ['normal', 'off_recipe', 'spoilage', 'correction', 'on_loan']);
assert.ok(p.BOOK_OUT_REASONS.every((r) => p.BOOK_OUT_REASON_GROUPS.some((g) => g.key === r.group)));
assert.deepStrictEqual(p.BOOK_OUT_REASONS.filter((r) => p.reasonNeedsBatch(r.code)).map((r) => r.code), ['normal', 'off_recipe']);
assert.strictEqual(p.reasonNeedsBatch(null), false);
assert.strictEqual(p.reasonLabel('on_loan'), 'On loan');
assert.strictEqual(p.reasonLabel('spoilage'), 'Spoilage');
assert.strictEqual(p.needsSignOff({ source: 'order_picking', reason: 'normal' }), false);
assert.strictEqual(p.needsSignOff({ source: 'order_picking', reason: 'correction' }), true);
assert.strictEqual(p.needsSignOff({ source: 'manual', reason: 'normal' }), true);   // Book out material: always
// yeast goes to Mdrank with the other raw materials: no sign-off, also not for its return
assert.strictEqual(p.needsSignOff({ source: 'addition', reason: 'normal', batch_ingredients: { addition_type: 'yeast' } }), false);
assert.strictEqual(p.needsSignOff({ source: 'addition', reason: 'correction', batch_ingredients: { addition_type: 'yeast' } }), false);
assert.strictEqual(p.needsSignOff({ source: 'addition', reason: 'normal', batch_ingredients: { addition_type: 'cellar_addition' } }), true);
assert.strictEqual(p.needsSignOff({ source: 'manual', reason: 'normal', batch_ingredients: { addition_type: 'yeast' } }), true); // by hand: still signed off
// fully returned additions drop off the accounting list
const add = (id, q, extra) => Object.assign({ id, source: 'addition', batch_id: 1, batch_ingredient_id: 5, lot_id: 9, quantity: q }, extra);
assert.deepStrictEqual([...p.returnedAdditionIds([add(1, 5000), add(2, -5000, { reason: 'correction' })])], [1, 2]);
assert.deepStrictEqual([...p.returnedAdditionIds([add(1, 5000), add(2, -3000)])], []);                                   // partly returned
assert.deepStrictEqual([...p.returnedAdditionIds([add(1, 5000, { booked_in_accounting: true }), add(2, -5000)])], []);   // already signed off
assert.deepStrictEqual([...p.returnedAdditionIds([add(1, 5000, { dosing_check_id: 3 }), add(2, -5000, { dosing_check_id: 4 })])], []); // other tick
assert.deepStrictEqual([...p.returnedAdditionIds([add(1, 5000), Object.assign(add(2, -5000), { source: 'manual' })])], []); // only additions
assert.deepStrictEqual([...p.returnedAdditionIds([add(1, 2), add(2, -2), add(3, 2)])], []);                              // booked again after the return
assert.strictEqual(p.pickReason(false), 'normal');
assert.strictEqual(p.pickReason(true), 'correction');

// lines in scope
assert.strictEqual(p.isPickingLine({ addition_type: 'dry_hop' }), true);
assert.strictEqual(p.isPickingLine({ addition_type: 'yeast' }), false);
assert.strictEqual(p.isPickingLine({ addition_type: 'cellar_addition' }), false);
assert.strictEqual(p.isPickingLine({ addition_type: 'malt', is_removed: true }), false);

// picks per lot: deltas add up, other lines / manual bookings ignored, zero dropped
const mv = [
  { batch_ingredient_id: 7, source: 'order_picking', lot_id: 1, quantity: 40 },
  { batch_ingredient_id: 7, source: 'order_picking', lot_id: 2, quantity: 25 },
  { batch_ingredient_id: 7, source: 'order_picking', lot_id: 2, quantity: -5 },
  { batch_ingredient_id: 7, source: 'order_picking', lot_id: 3, quantity: 10 },
  { batch_ingredient_id: 7, source: 'order_picking', lot_id: 3, quantity: -10 },
  { batch_ingredient_id: 8, source: 'order_picking', lot_id: 1, quantity: 99 },
  { batch_ingredient_id: 7, source: 'manual', lot_id: 1, quantity: 5 },
];
const picks = p.picksByLot(mv, 7);
assert.deepStrictEqual(picks, [{ lotId: 1, quantity: 40 }, { lotId: 2, quantity: 20 }]);

// totals in the unit of the batch amount (g), lots in kg
const lots = new Map([[1, { unit: 'kg' }], [2, { unit: 'kg' }], [9, { unit: 'l' }]]);
assert.strictEqual(p.pickedTotal(picks, lots, 'g', convertStockQuantity), 60000);
assert.strictEqual(p.pickedTotal([{ lotId: 9, quantity: 1 }], lots, 'g', convertStockQuantity), null);

// state: exact only
const need = { q: 60000, unit: 'g' };
assert.strictEqual(p.lineState(need, 60000, 2), 'ok');
assert.strictEqual(p.lineState(need, 60000.00001, 2), 'ok');   // float noise
assert.strictEqual(p.lineState(need, 58000, 1), 'short');
assert.strictEqual(p.lineState(need, 61000, 1), 'over');
assert.strictEqual(p.lineState(need, 0, 0), 'open');
assert.strictEqual(p.lineState(need, null, 1), 'unit');
assert.strictEqual(p.lineState(null, 0, 0), 'no_amount');
// as needed (no amount in the recipe, e.g. zinc sulfate): any amount, optional
assert.strictEqual(p.isAsNeededLine({ addition_type: 'brewhouse_addition', quantity: null }), true);
assert.strictEqual(p.isAsNeededLine({ addition_type: 'brewhouse_addition', quantity: 0 }), false);       // 0 = not used
assert.strictEqual(p.isAsNeededLine({ addition_type: 'brewhouse_addition', quantity: null, is_removed: true }), false);
assert.strictEqual(p.lineState(null, null, 0, true), 'no_amount');
assert.strictEqual(p.lineState(null, null, 1, true), 'as_needed');
assert.strictEqual(p.lineState(null, 0, 1, false), 'over');                                              // not as needed: return it
assert.strictEqual(p.lineState({ q: 480, unit: 'ml' }, 480, 1, true), 'ok');                              // an amount wins
assert.deepStrictEqual(p.openLines([{ state: 'as_needed' }, { state: 'no_amount' }, { state: 'over' }]).map((l) => l.state), ['over']);
assert.strictEqual(p.lineState({ q: 0, unit: 'g' }, 5, 1), 'over');
const lines = [{ state: 'ok' }, { state: 'no_amount' }, { state: 'short', name: 'Magnum' }, { state: 'open', name: 'Cara' }];
assert.deepStrictEqual(p.openLines(lines).map((l) => l.name), ['Magnum', 'Cara']);

// lot choices: oldest best before first, empty / inactive lots only when already picked
const choices = p.lotChoices([
  { lot_id: 1, status: 'active', remaining: 10, best_before_date: '2028-03-01', received_date: '2026-01-01' },
  { lot_id: 2, status: 'active', remaining: 10, best_before_date: '2027-06-01', received_date: '2026-05-01' },
  { lot_id: 3, status: 'active', remaining: 0, best_before_date: '2027-01-01' },
  { lot_id: 4, status: 'empty', remaining: 0, best_before_date: '2026-12-01' },
  { lot_id: 5, status: 'active', remaining: 4, best_before_date: null, received_date: '2025-01-01' },
], [4]);
assert.deepStrictEqual(choices.map((l) => l.lot_id), [4, 2, 1, 5]);

// suggestion: what is missing, capped at the lot's stock, in the lot unit
assert.strictEqual(p.suggestedPick({ q: 60000, unit: 'g' }, 40000, { unit: 'kg', remaining: 85 }, convertStockQuantity), 20);
assert.strictEqual(p.suggestedPick({ q: 60000, unit: 'g' }, 40000, { unit: 'kg', remaining: 15 }, convertStockQuantity), 15);
assert.strictEqual(p.suggestedPick({ q: 60000, unit: 'g' }, 60000, { unit: 'kg', remaining: 15 }, convertStockQuantity), null);
assert.strictEqual(p.suggestedPick({ q: 8000, unit: 'ml' }, 0, { unit: 'kg', remaining: 15 }, convertStockQuantity), null);

// delta booked when an amount changes
assert.strictEqual(p.pickDelta(40, 42), 2);
assert.strictEqual(p.pickDelta(4, 3.6), -0.4);
assert.strictEqual(p.pickDelta(20, 20), null);
assert.strictEqual(p.pickDelta(20, 0), -20);

console.log('order-picking: all tests passed');
