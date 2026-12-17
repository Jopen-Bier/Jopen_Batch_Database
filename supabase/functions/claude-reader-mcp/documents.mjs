// Pure helpers for the read_document tool of claude-reader-mcp.
// Plain ES module (no Deno or Node APIs) so the Edge Function imports it and
// tests/claude-reader-documents.test.js can test it with Node.

// Which table lists the files of a source, and in which Storage bucket they live.
// A file is only readable when its row is in the table (checked as claude_reader).
export const DOCUMENT_SOURCES = {
  ingredient: { table: "ingredient_documents", bucket: "ingredient-documents" },
  batch: { table: "batch_documents", bucket: "batch-documents" },
};

export const MAX_DOCUMENT_BYTES = 10 * 1024 * 1024;   // largest file now is 4.3 MB
export const MAX_IMAGE_BYTES = 4 * 1024 * 1024;       // stays under the image limit of Claude
export const DEFAULT_MAX_CHARS = 40_000;
export const MAX_CHARS = 100_000;
// A page with fewer characters than this is treated as having no text layer.
const SCANNED_PAGE_CHARS = 20;

const IMAGE_TYPES = { png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", gif: "image/gif", webp: "image/webp" };

// "pdf", an image MIME type, or null when the file type cannot be read.
export function documentKind(fileName) {
  const m = String(fileName ?? "").toLowerCase().match(/\.([a-z0-9]+)$/);
  if (!m) return null;
  if (m[1] === "pdf") return "pdf";
  return IMAGE_TYPES[m[1]] ?? null;
}

// Validates and normalises the tool arguments; throws with a message for Claude.
export function parseReadDocumentArgs(args) {
  const source = String(args?.source ?? "");
  if (!Object.hasOwn(DOCUMENT_SOURCES, source)) {
    throw new Error(`source must be one of: ${Object.keys(DOCUMENT_SOURCES).join(", ")}`);
  }
  const id = Number(args?.id);
  if (!Number.isSafeInteger(id) || id < 1) throw new Error("id must be a positive integer (the id column of the documents table)");
  const firstPage = args?.first_page === undefined ? 1 : Number(args.first_page);
  if (!Number.isSafeInteger(firstPage) || firstPage < 1) throw new Error("first_page must be a positive integer");
  const maxChars = args?.max_chars === undefined ? DEFAULT_MAX_CHARS : Number(args.max_chars);
  if (!Number.isSafeInteger(maxChars) || maxChars < 1000 || maxChars > MAX_CHARS) {
    throw new Error(`max_chars must be between 1000 and ${MAX_CHARS}`);
  }
  return { source, id, firstPage, maxChars };
}

// Storage download URL; every path segment is encoded, "/" between segments kept.
export function storageObjectUrl(supabaseUrl, bucket, storagePath) {
  const path = String(storagePath).split("/").filter((s) => s !== "" && s !== "." && s !== "..");
  if (!path.length) throw new Error("Document has no storage path");
  return `${String(supabaseUrl).replace(/\/+$/, "")}/storage/v1/object/${encodeURIComponent(bucket)}/${path.map(encodeURIComponent).join("/")}`;
}

// True when no page has a text layer (a scan or a photo).
export function isScanned(pages) {
  return pages.length > 0 && pages.every((p) => String(p ?? "").trim().length < SCANNED_PAGE_CHARS);
}

// Page texts from firstPage on, as "--- Page n of N ---" blocks, until maxChars.
// Always returns at least one page (cut at maxChars) so a call never returns nothing.
export function formatPdfPages(pages, firstPage, maxChars) {
  const total = pages.length;
  if (firstPage > total) throw new Error(`first_page ${firstPage} is beyond the last page (${total})`);
  let text = "";
  let lastPage = firstPage - 1;
  for (let n = firstPage; n <= total; n++) {
    const block = `--- Page ${n} of ${total} ---\n${String(pages[n - 1] ?? "").trim()}\n\n`;
    if (text && text.length + block.length > maxChars) break;
    text += block.length > maxChars ? block.slice(0, maxChars) + "\n[page cut at max_chars]\n" : block;
    lastPage = n;
  }
  return { text: text.trimEnd(), lastPage, nextPage: lastPage < total ? lastPage + 1 : null };
}
