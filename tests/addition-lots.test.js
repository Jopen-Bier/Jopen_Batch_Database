// node tests/addition-lots.test.js
const assert = require('assert');
const a = require('../addition-lots.js');
const { needsSignOff } = require('../order-picking.js');
const { convertStockQuantity: conv } = require('../stock-units.js');

// lines in scope
assert.strictEqual(a.needsAdditionLot({ addition_type: 'yeast', quantity: 500 }), true);
assert.strictEqual(a.needsAdditionLot({ addition_type: 'cellar_addition', quantity: 4 }), true);
assert.strictEqual(a.needsAdditionLot({ addition_type: 'cellar_addition', quantity: null }), true);    // "as needed" (Lactic Acid): asks too, amount typed
assert.strictEqual(a.needsAdditionLot({ addition_type: 'cellar_addition', quantity: 0 }), false);      // 0 = not used
assert.strictEqual(a.requiresAdditionLot({ addition_type: 'cellar_addition', quantity: null }), false); // does not hold up Cellar adds completed
assert.strictEqual(a.requiresAdditionLot({ addition_type: 'cellar_addition', quantity: 4 }), true);
assert.strictEqual(a.needsAdditionLot({ addition_type: 'cellar_addition', quantity: 4, is_removed: true }), false);
assert.strictEqual(a.needsAdditionLot({ addition_type: 'dry_hop', quantity: 4 }), false);              // picked at order picking
// addition book-outs need accounting sign-off
assert.strictEqual(needsSignOff({ source: 'addition', reason: 'normal' }), true);

// proposal: oldest lots first, each up to what it has left
const lots = [{ lot_id: 1, unit: 'l', remaining: 2 }, { lot_id: 2, unit: 'l', remaining: 10 }];
assert.deepStrictEqual(a.proposeLots({ q: 1500, unit: 'ml' }, lots, conv), [{ lotId: 1, quantity: 1.5 }]);
assert.deepStrictEqual(a.proposeLots({ q: 5000, unit: 'ml' }, lots, conv), [{ lotId: 1, quantity: 2 }, { lotId: 2, quantity: 3 }]);
// not enough stock: the last lot takes the rest, so saving shows the shortage
assert.deepStrictEqual(a.proposeLots({ q: 15, unit: 'l' }, lots, conv), [{ lotId: 1, quantity: 2 }, { lotId: 2, quantity: 13 }]);
// no amount / units that do not convert: one row with the oldest lot, amount to fill in
assert.deepStrictEqual(a.proposeLots(null, lots, conv), [{ lotId: 1, quantity: null }]);
assert.deepStrictEqual(a.proposeLots({ q: 500, unit: 'g' }, lots, conv), [{ lotId: 1, quantity: null }]);
assert.deepStrictEqual(a.proposeLots({ q: 500, unit: 'g' }, [], conv), []);
// mg/l additions (Nagardo): mg converts to a kg lot
assert.deepStrictEqual(a.proposeLots({ q: 40500, unit: 'mg' }, [{ lot_id: 9, unit: 'kg', remaining: 1 }], conv), [{ lotId: 9, quantity: 0.041 }]);

// validation
const byId = new Map([[1, { lot_id: 1, lot_code: 'A', unit: 'l', remaining: 2 }], [2, { lot_id: 2, lot_code: 'B', unit: 'l', remaining: 10 }]]);
const lines = [{ id: 7, name: 'Super F' }, { id: 8, name: 'Tetrahop' }];
assert.strictEqual(a.lotRowsError(lines, { 7: [{ lotId: 1, quantity: 1 }], 8: [{ lotId: 2, quantity: 1 }] }, byId), null);
assert.strictEqual(a.lotRowsError(lines, { 7: [{ lotId: 1, quantity: 1 }], 8: [] }, byId), 'Choose the lot used for Tetrahop.');
assert.strictEqual(a.lotRowsError(lines, { 7: [{ lotId: 1, quantity: 0 }], 8: [{ lotId: 2, quantity: 1 }] }, byId), 'Enter an amount above 0 for every lot of Super F.');
assert.strictEqual(a.lotRowsError(lines, { 7: [{ lotId: 1, quantity: 1 }, { lotId: 1, quantity: 1 }], 8: [{ lotId: 2, quantity: 1 }] }, byId), 'Choose each lot once for Super F.');
// over all lines together
assert.strictEqual(a.lotRowsError([{ id: 7, name: 'X' }, { id: 8, name: 'Y' }], { 7: [{ lotId: 1, quantity: 1.5 }], 8: [{ lotId: 1, quantity: 1 }] }, byId), 'Lot A has only 2 l left.');

// bookings for the database functions
assert.deepStrictEqual(a.toLotBookings({ 7: [{ lotId: 1, quantity: 1.5 }, { lotId: null, quantity: 3 }], 8: [{ lotId: 2, quantity: 2 }] }),
  [{ batch_ingredient_id: 7, lot_id: 1, quantity: 1.5 }, { batch_ingredient_id: 8, lot_id: 2, quantity: 2 }]);

// booked per lot: on the line, on a tick, returns netted out
const mv = [
  { source: 'addition', batch_ingredient_id: 7, lot_id: 1, quantity: 1, dosing_check_id: 50 },
  { source: 'addition', batch_ingredient_id: 7, lot_id: 1, quantity: 2, dosing_check_id: 51 },
  { source: 'addition', batch_ingredient_id: 7, lot_id: 1, quantity: -1, dosing_check_id: 50 },
  { source: 'order_picking', batch_ingredient_id: 7, lot_id: 3, quantity: 9 },
];
assert.deepStrictEqual(a.additionLotsOf(mv, 7), [{ lotId: 1, quantity: 2 }]);
assert.deepStrictEqual(a.additionLotsOf(mv, 7, { dosingCheckId: 50 }), []);
assert.deepStrictEqual(a.additionLotsOf(mv, 7, { dosingCheckId: 51 }), [{ lotId: 1, quantity: 2 }]);

// Batches made before stock (Jaap, 28-12): empty lots of cellar additions, yeast and dry hops on an active batch
const old = { lots_from_stock: false, status: 'planned' };
const cellar = { addition_type: 'cellar_addition', quantity: 2, lot_number: null };
assert.ok(a.lateStockLine(old, true, cellar));
assert.ok(a.lateStockLine(old, true, { ...cellar, lot_number: '  ' }));
assert.ok(!a.lateStockLine(old, true, { ...cellar, lot_number: 'L123' }));   // typed lot stays typed
assert.ok(a.lateStockLine(old, true, { addition_type: 'dry_hop', lot_number: '' }));
assert.ok(a.lateStockLine(old, true, { addition_type: 'yeast' }));
assert.ok(!a.lateStockLine(old, true, { addition_type: 'malt' }));
assert.ok(!a.lateStockLine(old, true, { addition_type: 'boil_hop' }));
assert.ok(!a.lateStockLine(old, true, { ...cellar, is_removed: true }));
assert.ok(!a.lateStockLine(old, false, cellar));                              // not active
assert.ok(!a.lateStockLine({ lots_from_stock: true }, true, cellar));         // batch from stock: its own rules
assert.ok(a.batchIsActive({ batch: old, stage: 'lagering' }));
assert.ok(!a.batchIsActive({ batch: old, stage: 'closed' }));
assert.ok(!a.batchIsActive({ batch: { status: 'completed' }, stage: 'filled' }));
assert.ok(a.asksStockLot({ batch: old, stage: 'hbt' }, cellar));
assert.ok(!a.asksStockLot({ batch: old, stage: 'hbt' }, { ...cellar, lot_number: 'L1' }));
assert.ok(!a.asksStockLot({ batch: old, stage: 'hbt' }, { ...cellar, quantity: 0 }));   // 0 = not used
assert.ok(a.asksStockLot({ batch: { lots_from_stock: true }, stage: 'closed' }, { ...cellar, lot_number: 'L1' }));

// A line booked by hand on the Overview asks no lot again at the tick (26389, 28-12)
assert.ok(a.bookedByHand([{ source: 'addition', batch_ingredient_id: 7, quantity: 2500, log_entry_tag_id: null, dosing_check_id: null }], 7));
assert.ok(!a.bookedByHand([{ source: 'addition', batch_ingredient_id: 7, quantity: 2500, log_entry_tag_id: 3790 }], 7));   // booked by a tag
assert.ok(!a.bookedByHand([{ source: 'addition', batch_ingredient_id: 7, quantity: 2500, dosing_check_id: 4 }], 7));      // booked by a tick
assert.ok(!a.bookedByHand([{ source: 'addition', batch_ingredient_id: 8, quantity: 2500 }], 7));
assert.ok(!a.bookedByHand([{ source: 'order_picking', batch_ingredient_id: 7, quantity: 2500 }], 7));
assert.ok(!a.bookedByHand(null, 7));

const returned = [{ source: 'addition', batch_ingredient_id: 7, quantity: 2500 }, { source: 'addition', batch_ingredient_id: 7, quantity: -2500, reason: 'correction' }];
assert.ok(!a.bookedByHand(returned, 7));   // returned: asks again
assert.strictEqual(a.netBooked(returned, 7), 0);
assert.strictEqual(a.netBooked([{ source: 'addition', batch_ingredient_id: 7, quantity: 2500, log_entry_tag_id: 1 }], 7), 2500);

console.log('addition-lots: all tests passed');
