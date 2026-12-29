// node tests/purchase-orders.test.js
const assert = require('assert');
const po = require('../purchase-orders.js');

// Initials and the suggested order number (yymmdd + initials + order of the day)
assert.strictEqual(po.initialsOf('Jaap Litjens'), 'JL');
assert.strictEqual(po.initialsOf('  athanasios  van der kapakoglou '), 'AK');
assert.strictEqual(po.initialsOf('Jaap'), 'J');
assert.strictEqual(po.initialsOf(''), '');
assert.strictEqual(po.orderDatePrefix('2026-12-11'), '261211');
assert.strictEqual(po.suggestOrderNumber('2026-12-11', 'JL', []), '261211JL01');
assert.strictEqual(po.suggestOrderNumber('2026-12-11', 'jl', ['261211JL01', '261211TB05', '261210JL07']), '261211JL02');
assert.strictEqual(po.suggestOrderNumber('2026-12-11', 'JL', ['261211JL03', '261211JL01', '261211JLx']), '261211JL04');
assert.strictEqual(po.suggestOrderNumber('', 'JL', []), 'JL01');
assert.strictEqual(po.suggestOrderNumber('', '', []), '');

// Order email, Dutch and English
const order = { orderNumber: '261211JL01', expectedDeliveryDate: '2026-12-15',
  lines: [{ name: 'Pilsner Malt', quantity: 5000, unit: 'kg' }, { name: 'Citra T90', quantity: 12.5, unit: 'kg' }] };
const nl = po.orderEmail('nl', order, 'Order desk', 'Jaap Litjens');
assert.strictEqual(nl.subject, 'Bestelling 261211JL01 – Jopen');
assert.ok(nl.body.startsWith('Beste Order desk,\n\nGraag bestellen wij het volgende:\n\n- 5.000 kg  Pilsner Malt\n- 12,5 kg  Citra T90\n'));
assert.ok(nl.body.includes('Ordernummer: 261211JL01\nGewenste leverdatum: 15-12-2026\n'));
assert.ok(nl.body.endsWith('Met vriendelijke groet,\nJaap Litjens\nJopen Bier'));
const en = po.orderEmail('en', Object.assign({}, order, { expectedDeliveryDate: null }), null, 'Jaap Litjens');
assert.strictEqual(en.subject, 'Order 261211JL01 – Jopen');
assert.ok(en.body.startsWith('Dear,\n\nWe would like to order the following:\n\n- 5,000 kg  Pilsner Malt\n- 12.5 kg  Citra T90\n'));
assert.ok(!en.body.includes('Requested delivery date'));
assert.ok(en.body.includes('Please mention the order number on the delivery note and invoice.'));

// Edited template: placeholders filled, empty delivery line dropped, unknown text kept
const tpl = { subject: 'PO {order_number}', body: 'Hoi {contact},\n{lines}\nLevering: {delivery_date}\nRef {order_number} / {sender} {other}' };
const custom = po.orderEmail('nl', Object.assign({}, order, { expectedDeliveryDate: null }), null, 'Jaap', tpl);
assert.strictEqual(custom.subject, 'PO 261211JL01');
assert.strictEqual(custom.body, 'Hoi,\n- 5.000 kg  Pilsner Malt\n- 12,5 kg  Citra T90\nRef 261211JL01 / Jaap {other}');
assert.ok(po.orderEmail('nl', order, 'Piet', 'Jaap', tpl).body.includes('Levering: 15-12-2026'));
assert.strictEqual(po.orderEmailTemplateProblem({ subject: 'x', body: 'no lines' }), 'The text must contain {lines}: that is where the materials go.');
assert.strictEqual(po.orderEmailTemplateProblem({ subject: ' ', body: '{lines}' }), 'The subject is empty.');
assert.strictEqual(po.orderEmailTemplateProblem(po.DEFAULT_ORDER_EMAILS.en), '');
// the defaults give exactly the earlier text
assert.strictEqual(po.orderEmail('en', order, 'Order desk', 'Jaap Litjens').body,
  'Dear Order desk,\n\nWe would like to order the following:\n\n- 5,000 kg  Pilsner Malt\n- 12.5 kg  Citra T90\n\nOrder number: 261211JL01\nRequested delivery date: 15-12-2026\nPlease mention the order number on the delivery note and invoice.\n\n\nKind regards,\nJaap Litjens\nJopen Bier');

// mailto link: address kept readable, text encoded, CRLF line breaks
const url = po.mailtoUrl('orders@example.com', 'Order 1 – Jopen', 'a\nb & c');
assert.strictEqual(url, 'mailto:orders@example.com?subject=Order%201%20%E2%80%93%20Jopen&body=a%0D%0Ab%20%26%20c');

// Open quantity
assert.strictEqual(po.openQuantity({ quantity: 5000, booked: 2500, state: 'partial' }), 2500);
assert.strictEqual(po.openQuantity({ quantity: 5000, booked: 6000, state: 'done' }), 0);
assert.strictEqual(po.openQuantity({ quantity: 5000, booked: 1000, state: 'done' }), 0); // closed by hand

// Filter, sort, late
const o = (x) => Object.assign({ id: 1, order_number: 'N', supplier: 'Weyermann', order_date: '2026-12-01', expected_delivery_date: null, status: 'in_order', note: null, lines: [] }, x);
const orders = [
  o({ id: 1, order_number: '261201JL01', status: 'delivered', lines: [{ ingredient_name: 'Wheat Malt' }] }),
  o({ id: 2, order_number: '261201JL01', supplier: 'Crosby', status: 'partly_delivered', expected_delivery_date: '2026-12-03', lines: [{ ingredient_name: 'Cascade T90' }] }),
  o({ id: 3, order_number: '261208JL01', order_date: '2026-12-08', status: 'in_order', expected_delivery_date: '2026-12-20' }),
  o({ id: 4, order_number: '261127TB02', order_date: '2026-11-27', supplier: 'Fermentis', status: 'cancelled', cancel_reason: 'via distributor' }),
];
const ids = (rows) => rows.map((r) => r.id);
assert.deepStrictEqual(ids(po.filterOrders(orders, { status: 'open' })), [2, 3]);
assert.deepStrictEqual(ids(po.filterOrders(orders, { status: 'cancelled' })), [4]);
assert.deepStrictEqual(ids(po.filterOrders(orders, { status: '' })), [1, 2, 3, 4]);
assert.deepStrictEqual(ids(po.filterOrders(orders, { q: 'cascade' })), [2]);
assert.deepStrictEqual(ids(po.filterOrders(orders, { q: '261201jl01' })), [1, 2]); // order numbers need not be unique
assert.deepStrictEqual(ids(po.filterOrders(orders, { q: 'distributor' })), [4]);
// search and sort by who placed the order
const people = orders.map((x, i) => Object.assign({}, x, { ordered_by: ['Tom', 'Anna', '', 'Bram'][i] }));
assert.deepStrictEqual(ids(po.filterOrders(people, { q: 'anna' })), [2]);
assert.deepStrictEqual(ids(po.sortOrders(people, 'ordered_by', 1)), [3, 2, 4, 1]);
assert.deepStrictEqual(ids(po.filterOrders(orders, { supplier: 'Weyermann' })), [1, 3]);
assert.deepStrictEqual(ids(po.sortOrders(orders, 'order_date', -1)), [3, 2, 1, 4]);
assert.deepStrictEqual(ids(po.sortOrders(orders, 'status', 1)), [3, 2, 1, 4]);
assert.deepStrictEqual(ids(po.sortOrders(orders, 'expected_delivery_date', 1)), [2, 3, 4, 1]);
assert.deepStrictEqual(ids(po.sortOrders(orders, 'supplier', 1)), [2, 4, 3, 1]);
assert.strictEqual(po.isLate(orders[1], '2026-12-11'), true);
assert.strictEqual(po.isLate(orders[2], '2026-12-11'), false);
assert.strictEqual(po.isLate(o({ status: 'delivered', expected_delivery_date: '2026-12-01' }), '2026-12-11'), false);
assert.strictEqual(po.poStatusLabel('partly_delivered'), 'Partly delivered');

console.log('purchase-orders OK');
