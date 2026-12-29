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

// The standard order email per language. Editable on Order materials (Edit
// email, table order_email_templates); this is the text when nothing is saved.
// Placeholders: {contact} {lines} {order_number} {delivery_date} {sender}.
// A line with {delivery_date} is left out when no delivery date is filled in;
// without a contact name, " {contact}" is left out ("Beste," / "Dear,").
const ORDER_EMAIL_PLACEHOLDERS = [
  { key: '{contact}', label: 'name of the contact the email goes to' },
  { key: '{lines}', label: 'the ordered materials, one per line (required)' },
  { key: '{order_number}', label: 'the order number' },
  { key: '{delivery_date}', label: 'requested delivery date (the whole line is left out when empty)' },
  { key: '{sender}', label: 'your name' },
];
const DEFAULT_ORDER_EMAILS = {
  nl: {
    subject: 'Bestelling {order_number} – Jopen',
    body: 'Beste {contact},\n\nGraag bestellen wij het volgende:\n\n{lines}\n\nOrdernummer: {order_number}\n'
      + 'Gewenste leverdatum: {delivery_date}\nGraag het ordernummer vermelden op de pakbon en factuur.\n\n\n'
      + 'Met vriendelijke groet,\n{sender}\nJopen Bier',
  },
  en: {
    subject: 'Order {order_number} – Jopen',
    body: 'Dear {contact},\n\nWe would like to order the following:\n\n{lines}\n\nOrder number: {order_number}\n'
      + 'Requested delivery date: {delivery_date}\nPlease mention the order number on the delivery note and invoice.\n\n\n'
      + 'Kind regards,\n{sender}\nJopen Bier',
  },
};

/** Problem with an edited template (text), or '' when it can be saved. */
function orderEmailTemplateProblem(template) {
  if (!template || !String(template.subject || '').trim()) return 'The subject is empty.';
  if (!String(template.body || '').includes('{lines}')) return 'The text must contain {lines}: that is where the materials go.';
  return '';
}

/** Fill in a template text. values: { contact, lines, order_number, delivery_date, sender }. */
function fillOrderEmailText(text, values) {
  let t = String(text || '').replace(/\r\n/g, '\n');
  if (!values.delivery_date) t = t.split('\n').filter((line) => !line.includes('{delivery_date}')).join('\n');
  if (!values.contact) t = t.replace(/[ \t]?\{contact\}/g, '');
  return t.replace(/\{(contact|lines|order_number|delivery_date|sender)\}/g, (m, k) => (values[k] == null ? '' : String(values[k])));
}

/**
 * The order email. order: { orderNumber, expectedDeliveryDate, lines: [{ name, quantity, unit }] },
 * contactName: who it goes to (optional), senderName: the user, template: { subject, body }
 * (optional; default DEFAULT_ORDER_EMAILS[lang]). Returns { subject, body } as plain text.
 */
function orderEmail(lang, order, contactName, senderName, template) {
  const tpl = template || DEFAULT_ORDER_EMAILS[lang === 'en' ? 'en' : 'nl'];
  const values = {
    contact: contactName || '',
    lines: (order.lines || []).map((l) => `- ${poFormatQuantity(l.quantity, lang)} ${l.unit}  ${l.name}`).join('\n'),
    order_number: order.orderNumber,
    delivery_date: order.expectedDeliveryDate ? poDmy(order.expectedDeliveryDate) : '',
    sender: senderName || '',
  };
  return { subject: fillOrderEmailText(tpl.subject, values), body: fillOrderEmailText(tpl.body, values) };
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
    const hay = [o.order_number, o.supplier, o.ordered_by, o.note, o.cancel_reason, ...(o.lines || []).map((l) => l.ingredient_name)]
      .filter(Boolean).join(' ').toLowerCase();
    return hay.includes(q);
  });
}

const PO_STATUS_ORDER = { in_order: 0, partly_delivered: 1, delivered: 2, cancelled: 3 };

/** Sort by key (order_date, order_number, supplier, ordered_by, expected_delivery_date, status); dir 1 / -1. Newest id breaks ties. */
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
    suggestOrderNumber, poFormatQuantity, poDmy, orderEmail, ORDER_EMAIL_PLACEHOLDERS, DEFAULT_ORDER_EMAILS, orderEmailTemplateProblem, fillOrderEmailText, mailtoUrl, openQuantity, filterOrders, sortOrders, isLate,
  };
}
