// node tests/allergens.test.js
const assert = require('assert');
const { ALLERGEN_LIST, defaultCrossContactUnit, crossContactStatus, crossContactText, crossContactError, vitalActionLimit } = require('../allergens.js');

assert.strictEqual(ALLERGEN_LIST.length, 14);
assert.strictEqual(defaultCrossContactUnit('gluten'), 'ppm');
assert.strictEqual(defaultCrossContactUnit('mustard'), 'mg/kg');

// Status: null = not assessed, [] = checked none, limit missing, with limits
assert.strictEqual(crossContactStatus(null), 'unknown');
assert.strictEqual(crossContactStatus([]), 'none');
assert.strictEqual(crossContactStatus('[]'), 'none');
assert.strictEqual(crossContactStatus([{ allergen: 'mustard', max_mg_per_kg: 50, unit: 'mg/kg' }]), 'possible');
assert.strictEqual(crossContactStatus([
  { allergen: 'mustard', max_mg_per_kg: 50, unit: 'mg/kg' },
  { allergen: 'celery', max_mg_per_kg: null, unit: 'mg/kg' },
]), 'no_limit');

// Text: allergen order of the EU list, unit as stated
assert.strictEqual(crossContactText(null), 'Not assessed');
assert.strictEqual(crossContactText([]), 'None');
assert.strictEqual(crossContactText([
  { allergen: 'mustard', max_mg_per_kg: 50, unit: 'mg/kg' },
  { allergen: 'gluten', max_mg_per_kg: 20, unit: 'ppm' },
]), 'Cereals containing gluten (max 20 ppm), Mustard (max 50 mg/kg)');
assert.strictEqual(crossContactText([{ allergen: 'celery', max_mg_per_kg: 2.5, unit: 'mg/kg' }]), 'Celery (max 2,5 mg/kg)');
assert.strictEqual(crossContactText([{ allergen: 'celery', max_mg_per_kg: null, unit: 'mg/kg' }]), 'Celery (no limit given)');

// Validation
assert.strictEqual(crossContactError(null, null), null);
assert.strictEqual(crossContactError([], []), null);
assert.strictEqual(crossContactError([{ allergen: 'mustard', max_mg_per_kg: 50, unit: 'mg/kg' }], []), null);
assert.strictEqual(crossContactError([{ allergen: 'mustard', max_mg_per_kg: null, unit: 'mg/kg' }], null), null);
assert.match(crossContactError([{ allergen: 'mustrd', max_mg_per_kg: 50, unit: 'mg/kg' }], []), /Unknown allergen/);
assert.match(crossContactError([{ allergen: 'gluten', max_mg_per_kg: 20, unit: 'ppm' }], ['gluten']), /already an ingredient/);
assert.match(crossContactError([{ allergen: 'mustard', max_mg_per_kg: -1, unit: 'mg/kg' }], []), /0 or more/);
assert.match(crossContactError([{ allergen: 'mustard', max_mg_per_kg: '50', unit: 'mg/kg' }], []), /0 or more/);
assert.match(crossContactError([{ allergen: 'mustard', max_mg_per_kg: NaN, unit: 'mg/kg' }], []), /0 or more/);
assert.match(crossContactError([{ allergen: 'mustard', max_mg_per_kg: 50, unit: 'g/kg' }], []), /choose the unit/);
assert.match(crossContactError([
  { allergen: 'mustard', max_mg_per_kg: 50, unit: 'mg/kg' },
  { allergen: 'mustard', max_mg_per_kg: 10, unit: 'mg/kg' },
], []), /twice/);

// VITAL action limit: QR1146 soy, 10 mg / 0.33 kg = 30.3 mg/kg
assert.strictEqual(Math.round(vitalActionLimit({ reference_dose_mg: 10 }, 0.33) * 10) / 10, 30.3);
assert.strictEqual(vitalActionLimit({ reference_dose_mg: 2 }, 0.5), 4);
assert.strictEqual(vitalActionLimit({ fixed_limit_mg_per_kg: 10 }, 0.33), 10);   // sulphites
assert.strictEqual(vitalActionLimit({ reference_dose_mg: null }, 0.33), null);
assert.strictEqual(vitalActionLimit({ reference_dose_mg: 10 }, 0), null);
assert.strictEqual(vitalActionLimit(null, 0.33), null);

console.log('allergens: ok');
