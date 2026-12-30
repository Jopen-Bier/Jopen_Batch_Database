// node tests/filling-checks.test.js
const assert = require('assert');
const f = require('../filling-checks.js');

const NEW = { filling_date: '2026-12-31' };
const OLD = { filling_date: '2026-12-29' };
const titles = (s, format) => f.fillingChecks(s, format).map((c) => c.title);

// Each package type has its own list, in the order of the form
assert.strictEqual(titles(NEW, 'can').length, 5);
assert.strictEqual(titles(NEW, 'bottle').length, 6);
assert.deepStrictEqual(titles(NEW, 'keg'), ['Pallet letter & stickers check', 'Line clean']);
assert.deepStrictEqual(titles(NEW, 'tank'), []);
assert.deepStrictEqual(titles(NEW, null), []);
assert.strictEqual(titles({ filling_date: null }, 'can').length, 5);   // no date yet = new session
assert.strictEqual(titles({ filling_date: f.FILLING_CHECKS_FROM }, 'can').length, 5);

// Older sessions keep the earlier list: burst bottles only for bottles
const allOk = { ...OLD, is_first_package_checked: true, is_fill_tube_checked_first: true, is_fill_tube_checked_end: true, are_burst_bottles_controlled: null };
assert.deepStrictEqual(f.missingChecks(allOk, 'can'), []);
assert.deepStrictEqual(f.missingChecks(allOk, 'bottle'), ['Burst bottles under control']);
assert.strictEqual(f.missingChecks(OLD, 'keg').length, 3);

// A field belongs to one check per package type
Object.values(f.FILLING_CHECKS).forEach((list) => {
  const fields = list.flatMap((c) => c.signs.map((s) => s.field));
  assert.strictEqual(new Set(fields).size, fields.length);
});

// N.A. counts as signed; a name takes N.A. away and the other way round
const cleaning = f.FILLING_CHECKS.can[0];
assert.deepStrictEqual(f.signPatch(NEW, cleaning, 'cleaning_start_by', 'na'), { cleaning_start_by: null, is_cleaning_start_na: true });
assert.deepStrictEqual(f.signPatch(NEW, cleaning, 'cleaning_start_by', 'u1'), { cleaning_start_by: 'u1', is_cleaning_start_na: false });
assert.strictEqual(f.isCheckDone({ is_cleaning_start_na: true }, cleaning), false);
assert.strictEqual(f.isCheckDone({ is_cleaning_start_na: true, cleaning_end_by: 'u1' }, cleaning), true);

// The older boolean follows the signatures: only true with both operators
const trace = f.FILLING_CHECKS.can[1];
assert.deepStrictEqual(f.signPatch(NEW, trace, 'first_package_checked_by', 'u1'), { first_package_checked_by: 'u1', is_first_package_checked: false });
assert.strictEqual(f.signPatch({ first_package_checked_by: 'u1' }, trace, 'first_package_checked_by_2', 'u2').is_first_package_checked, true);
assert.strictEqual(f.signPatch({ first_package_checked_by: 'u1', first_package_checked_by_2: 'u2', is_first_package_checked: true }, trace, 'first_package_checked_by', '').is_first_package_checked, false);

// Pallets: amount and name; 0 is an amount
const pallets = f.FILLING_CHECKS.can[4];
assert.strictEqual(f.isCheckDone({ can_pallets_checked_by: 'u1', can_pallets_checked: null }, pallets), false);
assert.strictEqual(f.isCheckDone({ can_pallets_checked_by: 'u1', can_pallets_checked: 0 }, pallets), true);

// Earlier checks that were filled in stay visible when the form does not have them
assert.deepStrictEqual(f.otherFilledChecks({ ...NEW, is_fill_tube_checked_end: true, is_first_package_checked: true }, 'can').map((c) => c.title), ['Fill tube detection · end of batch']);
assert.deepStrictEqual(f.otherFilledChecks(NEW, 'bottle'), []);

console.log('filling-checks: ok');
