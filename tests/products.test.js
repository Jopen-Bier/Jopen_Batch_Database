// node tests/products.test.js
const assert = require('assert');
const p = require('../products.js');

// EAN check digits (codes from the EAN sheet)
assert.ok(p.gtinCheckOk('8714799302031'));
assert.ok(!p.gtinCheckOk('8714799504728'));        // wrong check digit in the sheet
assert.ok(p.gtinCheckOk('68720256741659'));       // GTIN-14
assert.ok(p.gtinCheckOk('860001932393'));         // UPC-A
assert.ok(!p.gtinCheckOk('12345'));
assert.strictEqual(p.eanProblem('').level, '');
assert.strictEqual(p.eanProblem('8714799302031').level, '');
assert.strictEqual(p.eanProblem('8714799504728').level, 'error');
assert.strictEqual(p.eanProblem('87147993020').level, 'error');
assert.strictEqual(p.eanProblem('8714 799').level, 'error');
assert.strictEqual(p.eanProblem('68720256741659').level, 'warning');
assert.strictEqual(p.eanProblem('860001932393').level, 'warning');

// Best before per package; tank beer uses the keg months
const pils = { id: 1, name: 'Jopen Pils', brewery_id: 1, is_active: true, best_before_bottle_months: 24, best_before_can_months: 18, best_before_keg_months: 12 };
const collab = { id: 2, name: 'Collab', brewery_id: 7, is_active: true, best_before_can_months: 24, best_before_keg_months: 18 };
const old = { id: 3, name: 'Old', brewery_id: 1, is_active: false, best_before_keg_months: 18 };
const products = new Map([[1, pils], [2, collab], [3, old]]);
assert.strictEqual(p.bestBeforeMonths(pils, 'tank'), 12);
assert.strictEqual(p.bestBeforeMonths(collab, 'bottle'), null);
assert.strictEqual(p.bestBeforeFor(pils, 'can', '2026-01-31'), '2027-07-31');
assert.strictEqual(p.bestBeforeFor(pils, 'keg', '2027-01-31'), '2028-01-31');
assert.strictEqual(p.bestBeforeFor(pils, null, '2026-01-31'), null);
assert.strictEqual(p.bestBeforeFor(null, 'can', '2026-01-31'), null);

// Default product of a recipe (any version of the group)
const defaults = [{ recipe_group_id: 'g-pils', product_id: 1 }, { recipe_group_id: 'g-old', product_id: 3 }];
assert.strictEqual(p.defaultProductId({ recipe_group_id: 'g-pils' }, defaults), 1);
assert.strictEqual(p.defaultProductId({ recipe_group_id: 'g-x' }, defaults), null);
assert.strictEqual(p.defaultProductId({}, defaults), null);
assert.deepStrictEqual(p.newSessionProductValues({ recipe_group_id: 'g-pils' }, defaults, products, 'bottle', '2026-12-14'),
  { product_id: 1, brewery_id: 1, best_before_date: '2028-12-14' });
assert.deepStrictEqual(p.newSessionProductValues({ recipe_group_id: 'g-pils' }, defaults, products, null, '2026-12-14'),
  { product_id: 1, brewery_id: 1, best_before_date: null });
// an archived default is not proposed
assert.strictEqual(p.newSessionProductValues({ recipe_group_id: 'g-old' }, defaults, products, 'keg', '2026-12-14').product_id, null);

// Following: client and best before follow the product, package and date ...
const s = { product_id: 1, brewery_id: 1, package_format: 'can', filling_date: '2026-12-14', best_before_date: '2028-06-14' };
assert.deepStrictEqual(p.followProductPatch(s, { product_id: 2 }, products),
  { product_id: 2, brewery_id: 7, best_before_date: '2028-12-14' });
assert.deepStrictEqual(p.followProductPatch(s, { package_format: 'keg' }, products),
  { package_format: 'keg', best_before_date: '2027-12-14' });
assert.deepStrictEqual(p.followProductPatch(s, { filling_date: '2026-12-15' }, products),
  { filling_date: '2026-12-15', best_before_date: '2028-06-15' });
// ... but not over a value changed by hand
const manual = { ...s, brewery_id: 9, best_before_date: '2027-01-01' };
assert.deepStrictEqual(p.followProductPatch(manual, { product_id: 2 }, products), { product_id: 2 });
// empty fields are filled
const empty = { product_id: null, brewery_id: null, package_format: 'bottle', filling_date: '2026-12-14', best_before_date: null };
assert.deepStrictEqual(p.followProductPatch(empty, { product_id: 1 }, products),
  { product_id: 1, brewery_id: 1, best_before_date: '2028-12-14' });
// clearing the product keeps client and best before
assert.deepStrictEqual(p.followProductPatch(s, { product_id: null }, products), { product_id: null });

// Product of a session: own choice, else the recipe default
assert.strictEqual(p.sessionProduct({ product_id: 2 }, { recipe_group_id: 'g-pils' }, defaults, products).name, 'Collab');
assert.strictEqual(p.sessionProduct({ product_id: null }, { recipe_group_id: 'g-pils' }, defaults, products).name, 'Jopen Pils');
assert.strictEqual(p.sessionProduct({}, {}, defaults, products), null);

console.log('products.test.js: ok');
