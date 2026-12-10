// node tests/lot-coa.test.js
const assert = require('assert');
const c = require('../lot-coa.js');

// Storage key: ingredient folder, coa-lot-<lot> (the storage policy matches on it), safe name
assert.strictEqual(c.coaStoragePath(12, 140, 'CoA Weyermann (lot 5).pdf', 1000), '12/coa-lot-140-1000_CoA_Weyermann__lot_5_.pdf');
assert.ok(/\/coa-lot-/.test(c.coaStoragePath(1, 2, 'x.pdf')));

// File checks
assert.strictEqual(c.coaFileProblem(null), 'Choose a file.');
assert.strictEqual(c.coaFileProblem({ name: 'a.pdf', size: 21 * 1024 * 1024 }), 'The file is larger than 20 MB.');
assert.strictEqual(c.coaFileProblem({ name: 'a.docx', size: 10, type: 'application/msword' }), 'Use a PDF or a photo (PNG / JPG).');
assert.strictEqual(c.coaFileProblem({ name: 'a.PDF', size: 10 }), null);
assert.strictEqual(c.coaFileProblem({ name: 'photo', size: 10, type: 'image/jpeg' }), null);

// uploadLotCoa against a fake client: replaces the old CoA, then uploads + inserts
function fakeClient({ existing = [], failInsert = false } = {}) {
  const log = [];
  const table = (name) => {
    const q = { _f: [] };
    q.select = () => q;
    q.eq = (col, val) => {
      if (q._op === 'delete') { log.push(['delete', name, val]); return Promise.resolve({ error: null }); }
      q._f.push([col, val]); return q;
    };
    q.single = () => {
      if (name === 'document_types') return Promise.resolve({ data: { id: 'coa-type' }, error: null });
      if (q._op === 'insert') return Promise.resolve(failInsert ? { data: null, error: { message: 'denied' } } : { data: { id: 9, ...q._v }, error: null });
      return Promise.resolve({ data: null, error: null });
    };
    q.delete = () => { q._op = 'delete'; return q; };
    q.insert = (v) => { q._op = 'insert'; q._v = v; log.push(['insert', name, v]); return q; };
    q.then = (res) => res(name === 'ingredient_documents' ? { data: existing, error: null } : { data: [], error: null });
    return q;
  };
  return {
    log,
    from: table,
    storage: { from: () => ({
      upload: async (p) => { log.push(['upload', p]); return { error: null }; },
      remove: async (ps) => { log.push(['remove', ps[0]]); return { error: null }; },
    }) },
  };
}

(async () => {
  const lot = { id: 140, ingredient_id: 12, received_date: '2026-12-08' };
  const file = { name: 'coa.pdf', size: 1000, type: 'application/pdf' };

  const fresh = fakeClient();
  const r1 = await c.uploadLotCoa(fresh, lot, file, 'u1');
  assert.ok(r1.doc && !r1.error);
  const ins = fresh.log.find((x) => x[0] === 'insert')[2];
  assert.strictEqual(ins.lot_id, 140);
  assert.strictEqual(ins.ingredient_id, 12);
  assert.strictEqual(ins.document_type_id, 'coa-type');
  assert.strictEqual(ins.revision_date, '2026-12-08', 'revision date = received date');
  assert.ok(/^12\/coa-lot-140-\d+_coa\.pdf$/.test(ins.storage_path));
  assert.ok(!fresh.log.some((x) => x[0] === 'delete'), 'nothing to replace');

  const replace = fakeClient({ existing: [{ id: 5, storage_path: '12/coa-lot-140-1_old.pdf' }] });
  await c.uploadLotCoa(replace, lot, file, 'u1');
  const order = replace.log.map((x) => x[0]);
  assert.deepStrictEqual(order.slice(0, 3), ['delete', 'remove', 'upload'], 'old CoA removed before the new upload');

  const failing = fakeClient({ failInsert: true });
  const r3 = await c.uploadLotCoa(failing, lot, file, 'u1');
  assert.ok(/Could not save the CoA: denied/.test(r3.error));
  assert.strictEqual(failing.log[failing.log.length - 1][0], 'remove', 'orphan file removed');

  const bad = await c.uploadLotCoa(fakeClient(), lot, { name: 'a.docx', size: 1 }, 'u1');
  assert.strictEqual(bad.error, 'Use a PDF or a photo (PNG / JPG).');

  console.log('lot-coa: all tests passed');
})().catch((e) => { console.error(e); process.exit(1); });
