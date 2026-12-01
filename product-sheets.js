// Product-sheet validity (the traffic light), shared by ingredienten.html
// (ingredient card + overview) and analytics.html (QA overview), so they
// never disagree. Node test: tests/product-sheets.test.js.
//
// - A product sheet is valid for 3 years from its revision date; orange
//   from 3 months before that, red once expired.
// - An ingredient's product sheet can be several documents that belong
//   together (e.g. specification, allergen statement, certificate). The
//   OLDEST active document of type product_sheet decides: it expires first
//   (Jaap, 01-12). Archived documents do not count.

const PRODUCT_SHEET_VALID_YEARS = 3;
const PRODUCT_SHEET_WARNING_MONTHS = 3;

/** Date the product sheet expires: revision date + 3 years. */
function productSheetExpiryDate(revisionDate) {
  const d = new Date(revisionDate);
  d.setFullYear(d.getFullYear() + PRODUCT_SHEET_VALID_YEARS);
  return d;
}

/** From this date the light is orange: 3 months before expiry. */
function productSheetWarningDate(revisionDate) {
  const d = productSheetExpiryDate(revisionDate);
  d.setMonth(d.getMonth() - PRODUCT_SHEET_WARNING_MONTHS);
  return d;
}

/** 'green' | 'orange' | 'red' for a revision date; null without a date. */
function productSheetLight(revisionDate, now = new Date()) {
  if (!revisionDate) return null;
  if (now >= productSheetExpiryDate(revisionDate)) return 'red';
  if (now >= productSheetWarningDate(revisionDate)) return 'orange';
  return 'green';
}

/**
 * The document that decides the light: the active product sheet with the
 * oldest revision date (ties: the first). `docs` are one ingredient's
 * documents; `dateKey` the field with the revision date. null when none.
 */
function governingProductSheet(docs, productSheetTypeId, dateKey = 'revision_date') {
  const sheets = (docs || []).filter((d) => String(d.document_type_id) === String(productSheetTypeId)
    && d.status === 'active' && d[dateKey]);
  if (!sheets.length) return null;
  return sheets.reduce((oldest, d) => (d[dateKey] < oldest[dateKey] ? d : oldest));
}

/**
 * Oldest revision date per ingredient, from rows of active product sheets
 * ({ ingredient_id, <dateKey> }). Returns { [ingredient_id]: 'YYYY-MM-DD' }.
 */
function oldestRevisionDatePerIngredient(rows, dateKey = 'revision_date') {
  const out = {};
  (rows || []).forEach((r) => {
    const date = r[dateKey];
    if (r.ingredient_id == null || !date) return;
    if (!out[r.ingredient_id] || date < out[r.ingredient_id]) out[r.ingredient_id] = date;
  });
  return out;
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    PRODUCT_SHEET_VALID_YEARS, PRODUCT_SHEET_WARNING_MONTHS,
    productSheetExpiryDate, productSheetWarningDate, productSheetLight,
    governingProductSheet, oldestRevisionDatePerIngredient,
  };
}
