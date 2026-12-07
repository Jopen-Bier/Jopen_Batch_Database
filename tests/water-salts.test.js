// node tests/water-salts.test.js
const assert = require('assert');
const { calculateWaterSalts } = require('../water-salts.js');
const source = { ca: 21.3, mg: 3.3, na: 24.5, cl: 28.7, so4: 17.7, alkalinity: 65.3 };
const caps = { ca: 300, mg: 30, cl: 400, so4: 600 };
const g = (r, k) => r.salts.find((z) => z.key === k);
const p = (r, k) => r.profile.find((x) => x.key === k);

// 1. Braubeviale Barth Haas (40 hl), split: same as the mockup
let r = calculateWaterSalts({ source, caps, hl: 40, split: true, target: { ca: 60, mg: 7, na: 24, cl: 60, so4: 84, ratio: 0.7 } });
assert.deepStrictEqual([g(r, 'cacl').mash, g(r, 'cacl').boil], [170, 90]);
assert.deepStrictEqual([g(r, 'gips').mash, g(r, 'gips').boil], [240, 120]);
assert.deepStrictEqual([g(r, 'epsom').mash, g(r, 'epsom').boil], [110, 60]);
assert.strictEqual(g(r, 'nacl').perBrew, 0);
['cl', 'so4', 'ca', 'mg', 'na'].forEach((k) => assert.strictEqual(p(r, k).status, 'ok', k));
assert.strictEqual(p(r, 'ratio').status, 'ok');

// 2. Not split: one amount, rounded to 10 g
r = calculateWaterSalts({ source, caps, hl: 40, split: false, target: { ca: 60, mg: 7, na: 24, cl: 60, so4: 84 } });
assert.deepStrictEqual(r.salts.map((z) => z.perBrew), [260, 360, 170, 0]);
r.salts.forEach((z) => assert.strictEqual(z.perBrew % 10, 0));

// 3. Nonnetje IPA (60 hl, Na 60): NaCl brings the sodium, calcium stays below target
r = calculateWaterSalts({ source, caps, hl: 60, split: false, target: { ca: 118, mg: 7, na: 60, cl: 167, so4: 84, ratio: 2 } });
assert.deepStrictEqual(r.salts.map((z) => z.perBrew), [1050, 710, 0, 540]);
assert.strictEqual(p(r, 'ca').status, 'below');
assert.ok(r.messages.some((m) => m.startsWith('Calcium ends')));

// 4. Mg cap: Hop to be square
r = calculateWaterSalts({ source, caps, hl: 40, split: false, target: { ca: 96.5, mg: 7, na: 60, cl: 74, so4: 293, ratio: 0.25 } });
assert.ok(p(r, 'mg').result <= 30.5);
assert.strictEqual(p(r, 'so4').status, 'ok');
assert.strictEqual(p(r, 'na').status, 'below');

// 5. Caps: targets above the cap
r = calculateWaterSalts({ source, caps, hl: 40, split: false, target: { ca: 350, mg: 7, na: 60, cl: 450, so4: 700 } });
assert.strictEqual(p(r, 'cl').status, 'cap');
assert.strictEqual(p(r, 'ca').status, 'cap');
assert.ok(p(r, 'ca').result <= 302 && p(r, 'cl').result <= 402);

// 6. Empty target and brew size 0 give no errors
r = calculateWaterSalts({ source, caps, hl: 0, split: true, target: {} });
r.salts.forEach((z) => assert.strictEqual(z.perBrew, 0));
assert.strictEqual(p(r, 'cl').status, 'none');

console.log('water-salts tests passed');
