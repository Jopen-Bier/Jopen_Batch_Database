// ============================================================================
// products.js — products (the beer as sold) on the filling session: EAN
// checks, best-before months per package, the default product of a recipe and
// how product, client and best before follow each other on a filling session.
// Tables: products, product_articles, recipe_default_products (planning, on
// products.html) and filling_sessions.product_id / brewery_id /
// best_before_date (not used on the Filling tab yet: way of working still to
// be agreed with the team, 16-12-2026). Test: tests/products.test.js.
//
// Browser: <script src="pallet-labels.js"></script><script src="products.js">
// (uses thtDate from pallet-labels.js). Node: require('../products.js').
// ============================================================================

const productThtDate = typeof thtDate === 'function' ? thtDate : require('./pallet-labels.js').thtDate;

/** true when the last digit of a GTIN-8/12/13/14 is the right check digit. */
function gtinCheckOk(code) {
  const s = String(code || '');
  if (!/^\d{8}$|^\d{12,14}$/.test(s)) return false;
  const digits = s.split('').map(Number);
  const check = digits.pop();
  const total = digits.reverse().reduce((sum, d, i) => sum + d * (i % 2 === 0 ? 3 : 1), 0);
  return (10 - (total % 10)) % 10 === check;
}

/**
 * What is wrong with an EAN typed on the Products page: '' when fine.
 * 'error' problems block saving (the database only takes 8, 12, 13 or 14
 * digits); 'warning' ones are saved but shown.
 */
function eanProblem(code) {
  const s = String(code || '').trim();
  if (!s) return { level: '', text: '' };
  if (!/^\d+$/.test(s)) return { level: 'error', text: 'Digits only' };
  if (!/^\d{8}$|^\d{12,14}$/.test(s)) return { level: 'error', text: `${s.length} digits: an EAN has 13 (or 8, 12, 14)` };
  if (!gtinCheckOk(s)) return { level: 'error', text: 'Check digit is wrong: typing error?' };
  if (s.length === 14) return { level: 'warning', text: 'GTIN-14: a case code, not the code on the unit itself' };
  if (s.length === 12) return { level: 'warning', text: 'UPC-A: an American code' };
  return { level: '', text: '' };
}

/** Package of a filling session → the product's best-before column (tank beer = keg). */
function bestBeforeField(format) {
  return { bottle: 'best_before_bottle_months', can: 'best_before_can_months', keg: 'best_before_keg_months', tank: 'best_before_keg_months' }[format] || null;
}

/** Best-before months of a product for a package, or null. */
function bestBeforeMonths(product, format) {
  const field = bestBeforeField(format);
  const v = product && field ? Number(product[field]) : NaN;
  return Number.isFinite(v) && v > 0 ? v : null;
}

/** Filling date + the product's months for the package → 'YYYY-MM-DD', or null. */
function bestBeforeFor(product, format, fillingDate) {
  const months = bestBeforeMonths(product, format);
  return months ? productThtDate(fillingDate, months) || null : null;
}

/** Default product id of a recipe (all versions share recipe_group_id), or null. */
function defaultProductId(recipe, defaults) {
  const group = recipe && recipe.recipe_group_id;
  const row = group ? (defaults || []).find((d) => d.recipe_group_id === group) : null;
  return row ? row.product_id : null;
}

/**
 * Values of a new filling session: the recipe's default product, its client
 * and best before (when the package and date are known). products: Map(id → row).
 */
function newSessionProductValues(recipe, defaults, products, format, fillingDate) {
  const id = defaultProductId(recipe, defaults);
  const product = id ? products.get(id) : null;
  if (!product || !product.is_active) return { product_id: null, brewery_id: null, best_before_date: null };
  return { product_id: product.id, brewery_id: product.brewery_id, best_before_date: bestBeforeFor(product, format, fillingDate) };
}

/**
 * A change on a filling session (patch of product_id, package_format or
 * filling_date) plus what follows from it: the client follows the product
 * and best before is recalculated, unless the user changed them by hand
 * (they no longer match what the old product would give). Returns the
 * patch with the follow-up fields added.
 */
function followProductPatch(session, patch, products) {
  const out = { ...patch };
  const before = session;
  const after = { ...session, ...patch };
  const oldProduct = before.product_id ? products.get(before.product_id) : null;
  const newProduct = after.product_id ? products.get(after.product_id) : null;
  if ('product_id' in patch && newProduct) {
    const clientWasDefault = !before.brewery_id || (oldProduct && before.brewery_id === oldProduct.brewery_id);
    if (clientWasDefault) out.brewery_id = newProduct.brewery_id;
  }
  const touches = ['product_id', 'package_format', 'filling_date'].some((k) => k in patch);
  if (touches) {
    const oldCalc = bestBeforeFor(oldProduct, before.package_format, before.filling_date);
    const wasDefault = !before.best_before_date || before.best_before_date === oldCalc;
    const next = bestBeforeFor(newProduct, after.package_format, after.filling_date);
    if (wasDefault && next && next !== before.best_before_date) out.best_before_date = next;
  }
  return out;
}

/**
 * Product name of a session for lists and the pallet label: the session's
 * product, else the recipe's default product, else null.
 */
function sessionProduct(session, recipe, defaults, products) {
  if (session && session.product_id && products.get(session.product_id)) return products.get(session.product_id);
  const id = defaultProductId(recipe, defaults);
  return id ? products.get(id) || null : null;
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    gtinCheckOk, eanProblem, bestBeforeField, bestBeforeMonths, bestBeforeFor, defaultProductId,
    newSessionProductValues, followProductPatch, sessionProduct,
  };
}
