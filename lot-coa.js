// ============================================================================
// lot-coa.js — the CoA of a book-in (lot), shared by Book in material and
// Analytics › Quality Assurance › Intake control (Jaap, 09-12).
//
// A CoA is an ingredient document of type 'coa' with lot_id set, so it also
// shows on the ingredient card. One per lot: uploading again replaces it
// (the database then resets the QA review). Files live in the bucket
// ingredient-documents as <ingredient>/coa-lot-<lot>-<time>_<name>; that
// name pattern lets inventory editors upload and remove them.
// Browser (<script src="lot-coa.js">) and Node (tests/lot-coa.test.js).
// ============================================================================

const COA_BUCKET = 'ingredient-documents';
const COA_ACCEPT = '.pdf,.png,.jpg,.jpeg,application/pdf,image/*';
const COA_MAX_BYTES = 20 * 1024 * 1024;

/** Storage key of a lot's CoA: '12/coa-lot-140-1733750000000_CoA_Weyermann.pdf'. */
function coaStoragePath(ingredientId, lotId, fileName, now = Date.now()) {
  const safe = String(fileName || 'coa').replace(/[^a-zA-Z0-9._-]/g, '_');
  return `${ingredientId}/coa-lot-${lotId}-${now}_${safe}`;
}

/** null when the file can be uploaded, else the reason. */
function coaFileProblem(file) {
  if (!file) return 'Choose a file.';
  if (file.size > COA_MAX_BYTES) return 'The file is larger than 20 MB.';
  if (!/\.(pdf|png|jpe?g)$/i.test(file.name || '') && !/^(application\/pdf|image\/)/.test(file.type || '')) return 'Use a PDF or a photo (PNG / JPG).';
  return null;
}

/**
 * Uploads `file` as the CoA of `lot` ({ id, ingredient_id, received_date }).
 * An existing CoA of the lot is removed first (one per lot). Returns
 * { doc } or { error } (a message).
 */
async function uploadLotCoa(client, lot, file, userId) {
  const problem = coaFileProblem(file);
  if (problem) return { error: problem };
  const { data: type, error: typeError } = await client.from('document_types').select('id').eq('code', 'coa').single();
  if (typeError || !type) return { error: 'Document type CoA not found (Settings › Document types).' };

  const { data: old } = await client.from('ingredient_documents').select('id, storage_path').eq('lot_id', lot.id);
  for (const d of old || []) {
    const { error } = await client.from('ingredient_documents').delete().eq('id', d.id);
    if (error) return { error: 'Could not replace the old CoA: ' + error.message };
    await client.storage.from(COA_BUCKET).remove([d.storage_path]);
  }

  const path = coaStoragePath(lot.ingredient_id, lot.id, file.name);
  const { error: upError } = await client.storage.from(COA_BUCKET).upload(path, file);
  if (upError) return { error: 'Upload failed: ' + upError.message };
  const { data: doc, error: insError } = await client.from('ingredient_documents').insert({
    ingredient_id: lot.ingredient_id, lot_id: lot.id, file_name: file.name, storage_path: path,
    size_bytes: file.size, revision_date: lot.received_date || new Date().toISOString().slice(0, 10),
    document_type_id: type.id, uploaded_by: userId || null,
  }).select('id, file_name, storage_path, uploaded_at').single();
  if (insError) {
    await client.storage.from(COA_BUCKET).remove([path]);   // no orphan file
    return { error: 'Could not save the CoA: ' + insError.message };
  }
  return { doc };
}

/** Opens a CoA in a new tab (signed link, valid 60 s). Returns an error message or null. */
async function openLotCoa(client, storagePath) {
  const win = typeof window !== 'undefined' ? window.open('', '_blank') : null;
  const { data, error } = await client.storage.from(COA_BUCKET).createSignedUrl(storagePath, 60);
  if (error || !data) {
    if (win) win.close();
    return 'Could not open the CoA: ' + (error ? error.message : 'no link');
  }
  if (win) win.location.href = data.signedUrl; else if (typeof window !== 'undefined') window.open(data.signedUrl, '_blank');
  return null;
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { COA_BUCKET, COA_ACCEPT, COA_MAX_BYTES, coaStoragePath, coaFileProblem, uploadLotCoa, openLotCoa };
}
