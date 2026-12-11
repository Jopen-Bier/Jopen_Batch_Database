// purchase-orders.js — ordering materials: order number suggestion, the order
// email (Dutch / English), status labels and the filters of Ordered materials.
// Used by order-materials.html and ordered-materials.html; tested in
// tests/purchase-orders.test.js. Status itself comes from the database views
// purchase_order_status / purchase_order_line_status.

const PO_UNITS = ['kg', 'g', 'l', 'ml', 'pcs'];

const PO_STATUSES = [
  { key: 'in_order', label: 'In order' },
  { key: 'partly_delivered', label: 'Partly delivered' },
  { key: 'delivered', label: 'Delivered' },
  { key: 'cancelled', label: 'Cancelled' },
];
const PO_OPEN_STATUSES = ['in_order', 'partly_delivered'];

// Line marks on Ordered materials: ✓ done, ~ partly delivered, ○ nothing yet.
const PO_LINE_MARKS = {
  done: { mark: '✓', label: 'Booked in' },
  partial: { mark: '~', label: 'Partly delivered, still open' },
  open: { mark: '○', label: 'Not yet delivered' },
};

function poStatusLabel(key) {
  const s = PO_STATUSES.find((x) => x.key === key);
  return s ? s.label : key;
}

/** "Jaap Litjens" -> "JL"; "jaap" -> "J"; first letter of the first and last word. */
function initialsOf(name) {
  const words = String(name || '').trim().split(/\s+/).filter((w) => /[A-Za-zÀ-ÿ]/.test(w));
  if (!words.length) return '';
  const first = words[0].match(/[A-Za-zÀ-ÿ]/)[0];
  const last = words.length > 1 ? words[words.length - 1].match(/[A-Za-zÀ-ÿ]/)[0] : '';
  return (first + last).toUpperCase();
}

/** yymmdd of an ISO date (2026-12-11 -> 261211). */
function orderDatePrefix(dateText) {
  const m = /^(\d{2})(\d{2})-(\d{2})-(\d{2})/.exec(String(dateText || ''));
  return m ? m[2] + m[3] + m[4] : '';
}

/**
 * Suggested order number: yymmdd + initials + order of the day (two digits),
 * one higher than the highest number already used with that prefix.
 * existingNumbers: order numbers of that day (any, others are ignored).
 */
function suggestOrderNumber(dateText, initials, existingNumbers) {
  const prefix = orderDatePrefix(dateText) + String(initials || '').toUpperCase();
  if (!prefix) return '';
  let max = 0;
  for (const n of existingNumbers || []) {
    const t = String(n || '').trim().toUpperCase();
    if (!t.startsWith(prefix)) continue;
    const rest = t.slice(prefix.length);
    if (/^\d+$/.test(rest)) max = Math.max(max, Number(rest));
  }
  return prefix + String(max + 1).padStart(2, '0');
}

function poFormatQuantity(value, lang) {
  return Number(value).toLocaleString(lang === 'nl' ? 'nl-NL' : 'en-GB', { maximumFractionDigits: 3 });
}

function poDmy(iso) {
  return iso ? String(iso).slice(0, 10).split('-').reverse().join('-') : '';
}

/**
 * The order email. order: { orderNumber, expectedDeliveryDate, lines: [{ name, quantity, unit }] },
 * contactName: who it goes to (optional), senderName: the user.
 * Returns { subject, body } as plain text.
 */
function orderEmail(lang, order, contactName, senderName) {
  const nl = lang === 'nl';
  const list = (order.lines || [])
    .map((l) => `- ${poFormatQuantity(l.quantity, lang)} ${l.unit}  ${l.name}`).join('\n');
  const greeting = contactName ? (nl ? `Beste ${contactName},` : `Dear ${contactName},`) : (nl ? 'Beste,' : 'Hello,');
  const lines = nl
    ? [greeting, '', 'Graag bestellen wij het volgende:', '', list, '', `Ordernummer: ${order.orderNumber}`]
    : [greeting, '', 'We would like to order the following:', '', list, '', `Order number: ${order.orderNumber}`];
  if (order.expectedDeliveryDate) {
    lines.push(nl ? `Gewenste leverdatum: ${poDmy(order.expectedDeliveryDate)}` : `Requested delivery date: ${poDmy(order.expectedDeliveryDate)}`);
  }
  lines.push(nl ? 'Graag het ordernummer vermelden op de pakbon en factuur.' : 'Please mention the order number on the delivery note and invoice.');
  lines.push('', '', nl ? 'Met vriendelijke groet,' : 'Kind regards,', senderName || '', 'Jopen Bier');
  return {
    subject: nl ? `Bestelling ${order.orderNumber} – Jopen` : `Order ${order.orderNumber} – Jopen`,
    body: lines.join('\n'),
  };
}

/** mailto: link that opens a new email in the user's mail program (Outlook). */
function mailtoUrl(to, subject, body) {
  const address = encodeURIComponent(String(to || '').trim()).replace(/%40/g, '@');
  return `mailto:${address}?subject=${encodeURIComponent(subject)}&body=${encodeURIComponent(String(body).replace(/\r?\n/g, '\r\n'))}`;
}

/** Still to come on a line (never below zero). */
function openQuantity(line) {
  if (line.state === 'done') return 0;
  return Math.max(0, Number(line.quantity) - Number(line.booked || 0));
}

/**
 * Filter for Ordered materials. orders: rows of purchase_order_status with
 * `lines` (each with ingredient_name). opts: { q, supplier, status } where
 * status '' = all, 'open' = in order + partly delivered.
 */
function filterOrders(orders, opts) {
  const q = String((opts && opts.q) || '').trim().toLowerCase();
  const supplier = (opts && opts.supplier) || '';
  const status = (opts && opts.status) || '';
  return orders.filter((o) => {
    if (supplier && o.supplier !== supplier) return false;
    if (status === 'open' ? !PO_OPEN_STATUSES.includes(o.status) : (status && o.status !== status)) return false;
    if (!q) return true;
    const hay = [o.order_number, o.supplier, o.note, o.cancel_reason, ...(o.lines || []).map((l) => l.ingredient_name)]
      .filter(Boolean).join(' ').toLowerCase();
    return hay.includes(q);
  });
}

const PO_STATUS_ORDER = { in_order: 0, partly_delivered: 1, delivered: 2, cancelled: 3 };

/** Sort by key (order_date, order_number, supplier, expected_delivery_date, status); dir 1 / -1. Newest id breaks ties. */
function sortOrders(orders, key, dir) {
  const val = (o) => (key === 'status' ? PO_STATUS_ORDER[o.status] : (o[key] == null ? '' : String(o[key]).toLowerCase()));
  return orders.slice().sort((a, b) => {
    const va = val(a), vb = val(b);
    if (key === 'expected_delivery_date' && (va === '') !== (vb === '')) return va === '' ? 1 : -1; // unknown last
    if (va < vb) return -dir;
    if (va > vb) return dir;
    return b.id - a.id;
  });
}

/** Open order whose expected delivery date has passed. */
function isLate(order, todayText) {
  return !!order.expected_delivery_date && PO_OPEN_STATUSES.includes(order.status)
    && String(order.expected_delivery_date) < String(todayText);
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    PO_UNITS, PO_STATUSES, PO_OPEN_STATUSES, PO_LINE_MARKS, poStatusLabel, initialsOf, orderDatePrefix,
    suggestOrderNumber, poFormatQuantity, poDmy, orderEmail, mailtoUrl, openQuantity, filterOrders, sortOrders, isLate,
  };
}
