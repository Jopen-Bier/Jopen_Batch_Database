// stock-units.js
// The stock unit of an ingredient (ingredients.stock_unit): the unit its stock
// is counted in and its minimum stock is given in. Lots can be booked in
// another unit of the same kind (g vs kg, ml vs l); this module converts
// quantities to the stock unit so one ingredient is one stock line.
// Used by voorraad-overzicht.html, ingredienten.html and voorraad-inboeken.html.

const STOCK_UNITS = ['kg', 'g', 'l', 'ml', 'hl', 'pcs'];

// Factor to the base unit of each kind (mass: g, volume: ml, count: pcs).
const STOCK_UNIT_FACTORS = {
  mg: ['mass', 0.001], g: ['mass', 1], kg: ['mass', 1000],
  ml: ['volume', 1], l: ['volume', 1000], hl: ['volume', 100000],
  pcs: ['count', 1],
};

const STOCK_UNIT_SYNONYMS = {
  gr: 'g', gram: 'g', grams: 'g', kilo: 'kg', kilogram: 'kg',
  liter: 'l', litre: 'l', milliliter: 'ml', millilitre: 'ml',
  st: 'pcs', stuks: 'pcs', pc: 'pcs',
};

/** Physical part of a unit, lower case: 'g/hl' -> 'g', 'Kilo' -> 'kg'. */
function physicalUnit(unit) {
  const u = String(unit || '').split('/')[0].trim().toLowerCase();
  return STOCK_UNIT_SYNONYMS[u] || u;
}

/**
 * Converts quantity from unit `from` to unit `to`. Returns null when either
 * unit is unknown or they are of a different kind (g -> l): the caller then
 * keeps the quantity apart instead of adding apples and pears.
 */
function convertStockQuantity(quantity, from, to) {
  if (quantity === null || quantity === undefined || quantity === '') return null;
  const a = STOCK_UNIT_FACTORS[physicalUnit(from)];
  const b = STOCK_UNIT_FACTORS[physicalUnit(to)];
  if (!a || !b || a[0] !== b[0]) return null;
  return Number(quantity) * a[1] / b[1];
}

/**
 * Default stock unit for an ingredient without one: mass -> kg, volume -> l,
 * hl stays hl, pieces stay pcs. Null when the dosing unit says nothing.
 */
function defaultStockUnit(dosingUnit) {
  const u = physicalUnit(dosingUnit);
  if (u === 'hl' || u === 'pcs') return u;
  const f = STOCK_UNIT_FACTORS[u];
  if (!f) return null;
  return f[0] === 'mass' ? 'kg' : 'l';
}

/** The unit stock of this ingredient is counted in: its stock_unit, else the default. */
function stockUnitOf(ingredient) {
  if (!ingredient) return null;
  return ingredient.stock_unit || defaultStockUnit(ingredient.unit ?? ingredient.eenheid);
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { STOCK_UNITS, physicalUnit, convertStockQuantity, defaultStockUnit, stockUnitOf };
}
