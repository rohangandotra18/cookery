/**
 * Small shared helpers for the Cookery Worker.
 *
 * Nothing here talks to D1 or to a model. It is the layer every other
 * module needs and none of them should own a private copy of: ids, time,
 * hashing, the constant-time compare, and the text normaliser that the
 * grocery matcher and the recipe importer must agree on exactly.
 */

/** Seconds since the epoch. Every `*_at` column in the schema is this. */
export function now() {
  return Math.floor(Date.now() / 1000);
}

/**
 * A random id, url-safe and 22 characters.
 *
 * `crypto.randomUUID()` would do, but these ids appear in URLs the app
 * builds by hand and the dashes make a copy-paste from a log ambiguous
 * against a hyphenated slug.
 */
export function newId(prefix = "") {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  return prefix + base64url(bytes);
}

export function base64url(bytes) {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function base64urlDecode(value) {
  const padded = value.replace(/-/g, "+").replace(/_/g, "/");
  const binary = atob(padded + "=".repeat((4 - (padded.length % 4)) % 4));
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

export async function sha256Hex(value) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/**
 * Compare two strings without leaking where they first differ.
 *
 * Used on token and hash comparisons. `a === b` on a secret is a timing
 * oracle: it returns as soon as a byte differs, so an attacker who can
 * measure the response can find a token a character at a time.
 */
export function timingSafeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

/**
 * The one text normaliser.
 *
 * Lowercases, strips diacritics, turns every run of non-alphanumerics into
 * a single space, and trims. Label text read off a jar, an Open Food Facts
 * product name and a user's typed search all go through this before they
 * are compared, so "Ben & Jerry's" and "ben and jerrys" cannot miss each
 * other over an apostrophe.
 *
 * `&` becomes " and " before the strip rather than a space, because
 * "mac & cheese" and "mac and cheese" are the same dish and "mac cheese"
 * matches neither well.
 */
export function normalizeText(value) {
  if (typeof value !== "string") return "";
  return value
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .toLowerCase()
    .replace(/&/g, " and ")
    .replace(/[^a-z0-9]+/g, " ")
    .trim();
}

/** Normalised text as a token array, with one-character noise dropped. */
export function tokens(value) {
  return normalizeText(value)
    .split(" ")
    .filter((t) => t.length > 1);
}

/**
 * A url-safe slug. Same normaliser, hyphens instead of spaces, so a slug
 * and a normalised string are always derivable from each other.
 */
export function slugify(value) {
  return normalizeText(value).replace(/ /g, "-").slice(0, 80);
}

/** An email as an account key: trimmed, lowercased, nothing cleverer. */
export function normalizeEmail(value) {
  return String(value || "").trim().toLowerCase();
}

/**
 * Whether a string is plausibly an email address.
 *
 * Deliberately loose. The confirmation mail is the real check — an address
 * that does not exist never gets verified, whatever a regex thought of it —
 * so this only has to reject the obviously-not-an-address.
 */
export function looksLikeEmail(value) {
  const email = normalizeEmail(value);
  return /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email) && email.length <= 254;
}

/** Clamp a query-string integer into a range, with a default. */
export function intParam(params, key, fallback, min, max) {
  const raw = parseInt(params.get(key) ?? "", 10);
  if (!Number.isFinite(raw)) return fallback;
  return Math.min(max, Math.max(min, raw));
}

/**
 * Float32 array <-> BLOB.
 *
 * D1 has no array type, and a row per dimension would turn one 384-float
 * vector into 384 rows. The BLOB is the array's own little-endian bytes,
 * which is also what numpy writes, so the offline embedding script can
 * hand its arrays straight over.
 */
export function vectorToBlob(values) {
  return new Float32Array(values).buffer;
}

export function blobToVector(blob) {
  if (!blob) return null;
  const buffer =
    blob instanceof ArrayBuffer
      ? blob
      : ArrayBuffer.isView(blob)
        ? blob.buffer.slice(blob.byteOffset, blob.byteOffset + blob.byteLength)
        : null;
  if (!buffer || buffer.byteLength % 4 !== 0) return null;
  return new Float32Array(buffer);
}

/**
 * Cosine similarity of two float vectors, -1 to 1.
 *
 * Not normalised in advance on purpose: the offline script and the
 * request-path embedding come from different code, and a silent
 * disagreement about whether vectors arrive unit-length would show up as
 * subtly wrong rankings rather than an error.
 */
export function cosine(a, b) {
  if (!a || !b || a.length !== b.length) return 0;
  let dot = 0;
  let na = 0;
  let nb = 0;
  for (let i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  if (na === 0 || nb === 0) return 0;
  return dot / (Math.sqrt(na) * Math.sqrt(nb));
}

/**
 * Wilson lower bound at 95% confidence, mapped onto a 1-5 star scale.
 *
 * This is the sort key for every "best" listing. An average cannot rank a
 * single five-star rating against two hundred four-star ones; this can,
 * because it asks what the score would be if the sample were unlucky.
 *
 * The stars are folded to a 0-1 proportion first ((avg - 1) / 4), the
 * bound is computed there, and the result is mapped back, so the number
 * stays readable as stars in a debugging session.
 */
export function wilsonScore(sum, count) {
  if (count <= 0) return 0;
  const average = sum / count;
  const p = Math.min(1, Math.max(0, (average - 1) / 4));
  const z = 1.96;
  const z2 = z * z;
  const denominator = 1 + z2 / count;
  const centre = p + z2 / (2 * count);
  const margin = z * Math.sqrt((p * (1 - p) + z2 / (4 * count)) / count);
  const lower = (centre - margin) / denominator;
  return Math.max(0, 1 + 4 * lower);
}

/**
 * Escape a string for an FTS5 MATCH.
 *
 * FTS5 reads bare punctuation as query syntax — `-` negates, `*` is a
 * prefix, `"` opens a phrase, `NEAR`/`AND`/`OR` are operators — so an
 * unescaped user string either throws or silently means something else.
 * Every token is quoted individually and internal quotes doubled, which
 * makes the whole thing a literal AND of literal words.
 */
export function ftsQuery(value, { prefix = false, mode = "and", limit = 12 } = {}) {
  const parts = tokens(value).slice(0, limit);
  if (!parts.length) return "";
  const quoted = parts.map((t) => `"${t.replace(/"/g, '""')}"${prefix ? "*" : ""}`);
  // FTS5's default is an implicit AND, which is right when a person typed
  // the words on purpose and wrong when the words were *read off a
  // package*: a label carries a size and a descriptor the catalogue's
  // product name does not, and one such word makes the whole query return
  // nothing. `mode: "or"` retrieves broadly and lets the caller's own
  // scorer rank — retrieval and ranking being separate jobs.
  return mode === "or" ? [...new Set(quoted)].join(" OR ") : quoted.join(" ");
}

/**
 * One barcode written the one way, so two sources can be joined on it.
 *
 * The same tin of beans is an 11-digit UPC in a USDA export, a 12-digit UPC
 * on the package, and a zero-padded 13-digit EAN in Open Food Facts. All
 * three are the same GTIN and a string compare between any two of them
 * finds nothing, so everything is widened to 13 digits — or left at 14,
 * which is GS1's own container form and genuinely longer.
 *
 * `canonical_gtin` in scripts/load_usda_branded.py is this function. The
 * two write and read the same column, so they have to agree exactly.
 */
export function canonicalGTIN(value) {
  const digits = String(value || "").replace(/[^0-9]/g, "");
  if (!digits) return "";
  const trimmed = digits.replace(/^0+/, "") || "0";
  if (trimmed.length > 13) return trimmed.slice(0, 14);
  return trimmed.padStart(13, "0");
}

/** Read a JSON body, returning `{}` rather than throwing on junk. */
export async function readJSON(request) {
  try {
    const value = await request.json();
    return value && typeof value === "object" ? value : {};
  } catch {
    return {};
  }
}

/** Chunk an array, for D1's bound-parameter and statement-count limits. */
export function chunk(values, size) {
  const out = [];
  for (let i = 0; i < values.length; i += size) out.push(values.slice(i, i + size));
  return out;
}

/**
 * An error the router should turn into a status code rather than a 500.
 * Thrown by every handler for the "user asked for something impossible"
 * case, so the handlers themselves stay free of response plumbing.
 */
export class HttpError extends Error {
  constructor(status, message, extra = {}) {
    super(message);
    this.status = status;
    this.extra = extra;
  }
}

export const bad = (message, extra) => new HttpError(400, message, extra);
export const unauthorized = (message = "sign in required") => new HttpError(401, message);
export const forbidden = (message = "not allowed") => new HttpError(403, message);
export const notFound = (message = "not found") => new HttpError(404, message);
export const conflict = (message) => new HttpError(409, message);
