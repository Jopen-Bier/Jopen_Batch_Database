// product-sheets.js: validity light and which document decides it.
const assert = require('assert');
const ps = require('../product-sheets.js');

const at = (iso) => new Date(iso + 'T12:00:00');

// Expiry and warning dates
assert.strictEqual(ps.productSheetExpiryDate('2026-01-02').toISOString().slice(0, 10), new Date('2029-01-02').toISOString().slice(0, 10));
assert.strictEqual(ps.productSheetWarningDate('2026-01-02').getMonth(), 9); // October 2028

// Light
assert.strictEqual(ps.productSheetLight(null), null);
assert.strictEqual(ps.productSheetLight('2026-01-02', at('2026-12-01')), 'green');
assert.strictEqual(ps.productSheetLight('2026-01-02', at('2028-11-15')), 'orange');
assert.strictEqual(ps.productSheetLight('2026-01-02', at('2029-01-03')), 'red');

// The oldest ACTIVE product sheet decides (Crosby: spec, allergen statement, SQF certificate)
const PS = 'ps', COA = 'coa';
const docs = [
  { id: 1, document_type_id: PS, status: 'active', revision_date: '2026-07-01' },  // specification
  { id: 2, document_type_id: PS, status: 'active', revision_date: '2026-03-20' },  // allergen statement
  { id: 3, document_type_id: PS, status: 'active', revision_date: '2026-01-02' },  // SQF certificate
  { id: 4, document_type_id: PS, status: 'archived', revision_date: '2020-01-01' }, // archived: ignored
  { id: 5, document_type_id: COA, status: 'active', revision_date: '2019-05-05' },  // CoA: ignored
];
assert.strictEqual(ps.governingProductSheet(docs, PS).id, 3);
assert.strictEqual(ps.governingProductSheet(docs.filter((d) => d.id !== 3), PS).id, 2);
assert.strictEqual(ps.governingProductSheet([docs[4]], PS), null);
assert.strictEqual(ps.governingProductSheet([], PS), null);
// Page field name (Dutch alias in ingredienten.html)
assert.strictEqual(ps.governingProductSheet([{ id: 9, document_type_id: PS, status: 'active', revisiedatum: '2025-01-01' }], PS, 'revisiedatum').id, 9);

// Per ingredient (overview / QA overview query: active product sheets only)
assert.deepStrictEqual(ps.oldestRevisionDatePerIngredient([
  { ingredient_id: 10, revision_date: '2026-07-01' }, { ingredient_id: 10, revision_date: '2026-01-02' },
  { ingredient_id: 10, revision_date: '2026-03-20' }, { ingredient_id: 11, revision_date: '2025-05-05' },
  { ingredient_id: 12, revision_date: null }, { ingredient_id: null, revision_date: '2020-01-01' },
]), { 10: '2026-01-02', 11: '2025-05-05' });

console.log('product-sheets: ok');
