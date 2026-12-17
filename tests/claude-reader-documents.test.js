// Tests for supabase/functions/claude-reader-mcp/documents.mjs (read_document helpers).
const assert = require('assert');
const path = require('path');
const { pathToFileURL } = require('url');

const modUrl = pathToFileURL(path.join(__dirname, '..', 'supabase', 'functions', 'claude-reader-mcp', 'documents.mjs')).href;

import(modUrl).then((m) => {
  // Sources map to the documents tables and their buckets only.
  assert.deepStrictEqual(Object.keys(m.DOCUMENT_SOURCES), ['ingredient', 'batch']);
  assert.strictEqual(m.DOCUMENT_SOURCES.ingredient.bucket, 'ingredient-documents');
  assert.strictEqual(m.DOCUMENT_SOURCES.batch.table, 'batch_documents');

  // File kinds
  assert.strictEqual(m.documentKind('Spec.PDF'), 'pdf');
  assert.strictEqual(m.documentKind('Quinine_Food Allergen Statement.PNG'), 'image/png');
  assert.strictEqual(m.documentKind('photo.jpeg'), 'image/jpeg');
  assert.strictEqual(m.documentKind('sheet.xlsx'), null);
  assert.strictEqual(m.documentKind('no-extension'), null);
  assert.strictEqual(m.documentKind(null), null);

  // Arguments
  assert.deepStrictEqual(m.parseReadDocumentArgs({ source: 'ingredient', id: 5 }),
    { source: 'ingredient', id: 5, firstPage: 1, maxChars: m.DEFAULT_MAX_CHARS });
  assert.deepStrictEqual(m.parseReadDocumentArgs({ source: 'batch', id: '12', first_page: 3, max_chars: 2000 }),
    { source: 'batch', id: 12, firstPage: 3, maxChars: 2000 });
  assert.throws(() => m.parseReadDocumentArgs({ source: 'users', id: 1 }), /source must be/);
  assert.throws(() => m.parseReadDocumentArgs({ source: 'toString', id: 1 }), /source must be/);
  assert.throws(() => m.parseReadDocumentArgs({ source: 'ingredient' }), /id must be/);
  assert.throws(() => m.parseReadDocumentArgs({ source: 'ingredient', id: 1.5 }), /id must be/);
  assert.throws(() => m.parseReadDocumentArgs({ source: 'ingredient', id: 1, first_page: 0 }), /first_page/);
  assert.throws(() => m.parseReadDocumentArgs({ source: 'ingredient', id: 1, max_chars: 10 }), /max_chars/);
  assert.throws(() => m.parseReadDocumentArgs({ source: 'ingredient', id: 1, max_chars: m.MAX_CHARS + 1 }), /max_chars/);

  // Storage URL: segments encoded, no way out of the bucket
  assert.strictEqual(
    m.storageObjectUrl('https://x.supabase.co/', 'ingredient-documents', '282/17_Quinine Statement#1.PNG'),
    'https://x.supabase.co/storage/v1/object/ingredient-documents/282/17_Quinine%20Statement%231.PNG');
  assert.strictEqual(
    m.storageObjectUrl('https://x.supabase.co', 'batch-documents', '../../other-bucket/a.pdf'),
    'https://x.supabase.co/storage/v1/object/batch-documents/other-bucket/a.pdf');
  assert.throws(() => m.storageObjectUrl('https://x', 'b', '/'), /no storage path/);

  // Scanned detection
  assert.strictEqual(m.isScanned(['', '  \n ']), true);
  assert.strictEqual(m.isScanned(['', 'Allergen statement: contains gluten']), false);
  assert.strictEqual(m.isScanned([]), false);

  // Page formatting and continuation
  const pages = ['a'.repeat(600), 'b'.repeat(600), 'c'.repeat(600)];
  let r = m.formatPdfPages(pages, 1, 1400);
  assert.strictEqual(r.lastPage, 2);
  assert.strictEqual(r.nextPage, 3);
  assert.ok(r.text.startsWith('--- Page 1 of 3 ---\n'));
  assert.ok(r.text.includes('--- Page 2 of 3 ---'));
  r = m.formatPdfPages(pages, 3, 1400);
  assert.strictEqual(r.lastPage, 3);
  assert.strictEqual(r.nextPage, null);
  // One page longer than max_chars is cut, never skipped
  r = m.formatPdfPages(['x'.repeat(5000), 'y'], 1, 1000);
  assert.strictEqual(r.lastPage, 1);
  assert.strictEqual(r.nextPage, 2);
  assert.ok(r.text.includes('[page cut at max_chars]'));
  assert.throws(() => m.formatPdfPages(pages, 4, 1000), /beyond the last page/);

  console.log('claude-reader-documents tests passed');
}).catch((e) => { console.error(e); process.exit(1); });
