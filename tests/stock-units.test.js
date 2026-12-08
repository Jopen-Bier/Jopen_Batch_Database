// node tests/stock-units.test.js
const assert = require('assert');
const { physicalUnit, convertStockQuantity, defaultStockUnit, stockUnitOf } = require('../stock-units.js');

// physical part of a dosing unit
assert.strictEqual(physicalUnit('g/hl'), 'g');
assert.strictEqual(physicalUnit(' Kilo '), 'kg');
assert.strictEqual(physicalUnit(null), '');

// conversions within one kind
assert.strictEqual(convertStockQuantity(20000, 'g', 'kg'), 20);
assert.strictEqual(convertStockQuantity(2.5, 'kg', 'g'), 2500);
assert.strictEqual(convertStockQuantity(3000000, 'mg', 'kg'), 3);
assert.strictEqual(convertStockQuantity(100000, 'ml', 'l'), 100);
assert.strictEqual(convertStockQuantity(1, 'hl', 'l'), 100);
assert.strictEqual(convertStockQuantity(5, 'kg', 'kg'), 5);
assert.strictEqual(convertStockQuantity('12', 'g/hl', 'kg'), 0.012);

// different kinds or unknown units: null, never a wrong number
assert.strictEqual(convertStockQuantity(5, 'g', 'l'), null);
assert.strictEqual(convertStockQuantity(5, 'kg', 'pcs'), null);
assert.strictEqual(convertStockQuantity(5, '', 'kg'), null);
assert.strictEqual(convertStockQuantity(null, 'g', 'kg'), null);

// defaults from the dosing unit
assert.strictEqual(defaultStockUnit('g/hl'), 'kg');
assert.strictEqual(defaultStockUnit('g'), 'kg');
assert.strictEqual(defaultStockUnit('mg/l'), 'kg');
assert.strictEqual(defaultStockUnit('ml/hl'), 'l');
assert.strictEqual(defaultStockUnit('hl/batch'), 'hl');
assert.strictEqual(defaultStockUnit(null), null);

// stock unit of an ingredient: explicit first, else derived (also Dutch alias)
assert.strictEqual(stockUnitOf({ stock_unit: 'g', unit: 'g/hl' }), 'g');
assert.strictEqual(stockUnitOf({ stock_unit: null, unit: 'g' }), 'kg');
assert.strictEqual(stockUnitOf({ eenheid: 'ml/l' }), 'l');
assert.strictEqual(stockUnitOf(null), null);

console.log('stock-units: all tests passed');
