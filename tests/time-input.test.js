// parseTimeInput (batch-report-shell.js): what is typed into a time field → 'HH:MM'.
const assert = require('assert');
const { parseTimeInput } = require('../batch-report-shell.js');

const cases = [
  ['14:00', '14:00'], ['1400', '14:00'], ['14', '14:00'], ['9', '09:00'], ['930', '09:30'],
  ['0930', '09:30'], ['14.30', '14:30'], ['14h30', '14:30'], ['0', '00:00'], ['2359', '23:59'],
  [' 7 ', '07:00'], ['9:05', '09:05'],
  ['', null], ['   ', null], [null, null],
  ['2400', undefined], ['25:00', undefined], ['12:60', undefined], ['14:3', undefined],
  ['abc', undefined], ['12345', undefined], ['14:', undefined], ['-1', undefined],
];
for (const [input, expected] of cases) {
  assert.strictEqual(parseTimeInput(input), expected, `parseTimeInput(${JSON.stringify(input)})`);
}
console.log(`time-input: ${cases.length} cases ok`);
