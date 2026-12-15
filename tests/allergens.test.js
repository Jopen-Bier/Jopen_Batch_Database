// node tests/allergens.test.js
const assert = require('assert');
const { ALLERGEN_LIST, defaultCrossContactBasis, crossContactStatus, crossContactText, crossContactError } = require('../allergens.js');

assert.strictEqual(ALLERGEN_LIST.length, 14);
assert.strictEqual(defaultCrossContactBasis('gluten'), 'protein');
assert.strictEqual(defaultCrossContactBasis('mustard'), 'food');

// Status: null = not assessed, [] = checked none, limit missing, with limits
assert.strictEqual(crossContactStatus(null), 'unknown');
assert.strictEqual(crossContactStatus([]), 'none');
assert.strictEqual(crossContactStatus('[]'), 'none');
assert.strictEqual(crossContactStatus([{ allergen: 'mustard', max_mg_per_kg: 50, basis: 'food' }]), 'possible');
assert.strictEqual(crossContactStatus([
  { allergen: 'mustard', max_mg_per_kg: 50, basis: 'food' },
  { allergen: 'celery', max_mg_per_kg: null, basis: 'food' },
]), 'no_limit');

// Text: allergen order of the EU list, protein basis named
assert.strictEqual(crossContactText(null), 'Not assessed');
assert.strictEqual(crossContactText([]), 'None');
assert.strictEqual(crossContactText([
  { allergen: 'mustard', max_mg_per_kg: 50, basis: 'food' },
  { allergen: 'gluten', max_mg_per_kg: 20, basis: 'protein' },
]), 'Cereals containing gluten (max 20 mg protein/kg), Mustard (max 50 mg/kg)');
assert.strictEqual(crossContactText([{ allergen: 'celery', max_mg_per_kg: 2.5, basis: 'food' }]), 'Celery (max 2,5 mg/kg)');
assert.strictEqual(crossContactText([{ allergen: 'celery', max_mg_per_kg: null, basis: 'food' }]), 'Celery (no limit given)');

// Validation
assert.strictEqual(crossContactError(null, null), null);
assert.strictEqual(crossContactError([], []), null);
assert.strictEqual(crossContactError([{ allergen: 'mustard', max_mg_per_kg: 50, basis: 'food' }], []), null);
assert.strictEqual(crossContactError([{ allergen: 'mustard', max_mg_per_kg: null, basis: 'food' }], null), null);
assert.match(crossContactError([{ allergen: 'mustrd', max_mg_per_kg: 50, basis: 'food' }], []), /Unknown allergen/);
assert.match(crossContactError([{ allergen: 'gluten', max_mg_per_kg: 20, basis: 'protein' }], ['gluten']), /already an ingredient/);
assert.match(crossContactError([{ allergen: 'mustard', max_mg_per_kg: -1, basis: 'food' }], []), /0 or more/);
assert.match(crossContactError([{ allergen: 'mustard', max_mg_per_kg: '50', basis: 'food' }], []), /0 or more/);
assert.match(crossContactError([{ allergen: 'mustard', max_mg_per_kg: NaN, basis: 'food' }], []), /0 or more/);
assert.match(crossContactError([{ allergen: 'mustard', max_mg_per_kg: 50, basis: 'x' }], []), /per food or per protein/);
assert.match(crossContactError([
  { allergen: 'mustard', max_mg_per_kg: 50, basis: 'food' },
  { allergen: 'mustard', max_mg_per_kg: 10, basis: 'food' },
], []), /twice/);

console.log('allergens: ok');
