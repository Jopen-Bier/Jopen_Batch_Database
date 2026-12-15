// Stock bookings: the rows of the Stock bookings page (stock-bookings.html),
// one list of book-ins (table lots) and one of book-outs (stock_movements),
// newest first. Pure functions; tested in tests/stock-bookings.test.js.

/** Where a book-out came from, for display. */
function bookingSourceLabel(source) {
  return { order_picking: 'Order picking', addition: 'Addition', manual: 'Manual' }[source] || source || '—';
}

/** Book-in rows from lots with ingredients(name) and users!lots_created_by_fkey(name). */
function bookInRows(lots) {
  return (lots || []).map((l) => ({
    id: l.id,
    at: l.created_at || null,
    received: l.received_date || null,
    ingredient: (l.ingredients && l.ingredients.name) || '—',
    lot: l.lot_code || '',
    quantity: l.quantity_received == null ? null : Number(l.quantity_received),
    unit: l.unit || '',
    supplier: l.supplier || '',
    order: l.order_number || '',
    by: (l.users && l.users.name) || '',
    status: l.status || '',
  })).sort(newestFirst);
}

/** Book-out rows from stock_movements with batches, lots(ingredients) and the creator. */
function bookOutRows(movements, needsSignOff) {
  return (movements || []).map((m) => {
    const lot = m.lots || {};
    const signOff = needsSignOff && !needsSignOff(m) ? 'not_needed' : m.booked_in_accounting ? 'signed_off' : 'pending';
    return {
      id: m.id,
      at: m.created_at || null,
      batchId: m.batch_id || null,
      batch: (m.batches && m.batches.batch_number) || '',
      beer: (m.batches && m.batches.name) || '',
      ingredient: (lot.ingredients && lot.ingredients.name) || '—',
      lot: lot.lot_code || '',
      quantity: m.quantity == null ? null : Number(m.quantity),
      unit: lot.unit || '',
      source: m.source || '',
      reason: m.reason || '',
      note: m.note || '',
      by: (m.users && m.users.name) || '',
      signOff,
    };
  }).sort(newestFirst);
}

function newestFirst(a, b) {
  return String(b.at || '').localeCompare(String(a.at || '')) || (b.id || 0) - (a.id || 0);
}

/**
 * Filter rows on a search text (every word must match one of the text fields)
 * and an optional period (from / to as YYYY-MM-DD, both inclusive, on `at`).
 */
function filterBookings(rows, { q = '', from = '', to = '' } = {}) {
  const words = String(q).toLowerCase().split(/\s+/).filter(Boolean);
  return (rows || []).filter((r) => {
    const day = String(r.at || '').slice(0, 10);
    if (from && (!day || day < from)) return false;
    if (to && (!day || day > to)) return false;
    if (!words.length) return true;
    const hay = [r.ingredient, r.lot, r.batch, r.beer, r.supplier, r.order, r.by, r.note, bookingSourceLabel(r.source)]
      .filter(Boolean).join(' ').toLowerCase();
    return words.every((w) => hay.includes(w));
  });
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { bookingSourceLabel, bookInRows, bookOutRows, filterBookings };
}
