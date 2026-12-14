// node tests/stock-bookings.test.js
const assert = require('assert');
const s = require('../stock-bookings.js');
const { needsSignOff } = require('../order-picking.js');

assert.strictEqual(s.bookingSourceLabel('order_picking'), 'Order picking');
assert.strictEqual(s.bookingSourceLabel('manual'), 'Manual');

// book-ins: flattened, newest first
const ins = s.bookInRows([
  { id: 1, created_at: '2026-12-01T09:00:00Z', received_date: '2026-12-01', lot_code: 'A1', quantity_received: '500', unit: 'kg', supplier: 'Maltster', order_number: '261201JL01', ingredients: { name: 'Pilsner Malt' }, users: { name: 'Anna' } },
  { id: 2, created_at: '2026-12-05T09:00:00Z', lot_code: 'B2', quantity_received: 20, unit: 'kg', ingredients: { name: 'Saaz' }, users: null },
]);
assert.deepStrictEqual(ins.map((r) => r.id), [2, 1]);
assert.strictEqual(ins[1].quantity, 500);
assert.strictEqual(ins[1].ingredient, 'Pilsner Malt');
assert.strictEqual(ins[0].by, '');

// book-outs: sign-off state follows the accounting rule
const outs = s.bookOutRows([
  { id: 10, created_at: '2026-12-10T08:00:00Z', quantity: '600', source: 'order_picking', reason: 'normal', batch_id: 7, batches: { batch_number: '26990', name: 'Example Pils' }, lots: { lot_code: 'A1', unit: 'kg', ingredients: { name: 'Pilsner Malt' } }, users: { name: 'Bob' } },
  { id: 11, created_at: '2026-12-10T08:00:00Z', quantity: '-50', source: 'order_picking', reason: 'correction', booked_in_accounting: false, lots: {} },
  { id: 12, created_at: '2026-12-11T08:00:00Z', quantity: 5, source: 'manual', reason: 'spoilage', booked_in_accounting: true },
], needsSignOff);
assert.deepStrictEqual(outs.map((r) => r.id), [12, 11, 10]);   // same time: higher id first
assert.deepStrictEqual(outs.map((r) => r.signOff), ['signed_off', 'pending', 'not_needed']);
assert.strictEqual(outs[2].batch, '26990');
assert.strictEqual(outs[2].beer, 'Example Pils');
assert.strictEqual(outs[1].quantity, -50);
assert.strictEqual(outs[0].ingredient, '—');

// search: every word must match; period inclusive
assert.deepStrictEqual(s.filterBookings(outs, { q: 'pils bob' }).map((r) => r.id), [10]);
assert.deepStrictEqual(s.filterBookings(outs, { q: 'order picking' }).map((r) => r.id), [11, 10]);
assert.deepStrictEqual(s.filterBookings(outs, { q: '26990' }).map((r) => r.id), [10]);
assert.deepStrictEqual(s.filterBookings(outs, { from: '2026-12-11' }).map((r) => r.id), [12]);
assert.deepStrictEqual(s.filterBookings(outs, { to: '2026-12-10' }).map((r) => r.id), [11, 10]);
assert.deepStrictEqual(s.filterBookings(ins, { q: 'maltster' }).map((r) => r.id), [1]);
assert.deepStrictEqual(s.filterBookings(ins, { q: '261201jl01' }).map((r) => r.id), [1]);

console.log('stock-bookings OK');
