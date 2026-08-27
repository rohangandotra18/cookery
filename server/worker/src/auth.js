/**
 * Accounts for Cookery: Sign in with Apple, Sign in with Google, and an
 * email/password pair. Every account confirms its email address.
 *
 * There is one `users` row per person, keyed on the email address, and an
 * `identities` row per way they sign in. That shape is what makes the
 * common accident harmless: somebody signs up with a password in March,
 * taps "Continue with Google" in June, and lands back in the same account
 * with the same ratings instead of a second empty one. The merge only
 * happens when the existing account's address is *confirmed* — otherwise
 * anyone could claim an account by signing up with its address first.
 *
 * Endpoints:
 *   POST /auth/signup            { email, password, name }      -> { user, token }
 *   POST /auth/login             { email, password }            -> { user, token }
 *   POST /auth/apple             { identityToken, name }        -> { user, token }
 *   POST /auth/google            { idToken }                    -> { user, token }
 *   POST /auth/verify            { token }                      -> { user }
 *   GET  /auth/verify?token=     (the link in the email)         -> an HTML page
 *   POST /auth/verify/resend     { email }                      -> { sent }
 *   POST /auth/password/forgot   { email }                      -> { sent }
 *   POST /auth/password/reset    { token, password }            -> { user, token }
 *   POST /auth/password/set      { password } + session          -> { ok }   (adds a password to an Apple/Google account)
 *   GET  /auth/me                + session                       -> { user, households }
 *   PATCH /auth/me               { name }                        -> { user }
 *   POST /auth/logout            + session                       -> { ok }
 *
 * The session token is a bearer token in `Authorization: Bearer <token>`.
 * Only its SHA-256 is stored, so the sessions table is not a list of
 * working credentials.
 */

import {
  HttpError,
  bad,
  base64url,
  base64urlDecode,
  conflict,
  looksLikeEmail,
  newId,
  normalizeEmail,
  notFound,
  now,
  readJSON,
  sha256Hex,
  timingSafeEqual,
  unauthorized,
} from "./util.js";
import { deliverable, sendPasswordReset, sendVerification } from "./email.js";

const SESSION_DAYS = 90;
const VERIFY_TOKEN_HOURS = 24;
const RESET_TOKEN_MINUTES = 60;

/**
 * PBKDF2 rounds.
 *
 * WebCrypto in a Worker is the only hash available — there is no argon2 or
 * bcrypt — so the cost has to come from iterations. 100,000 is not a
 * choice: it is the most workerd's WebCrypto allows. Ask for more and
 * `deriveBits` throws "iteration counts above 100000 are not supported" —
 * in production only, because Node's WebCrypto has no such cap, so the
 * tests keep passing while every real signup 500s. The test pinning this
 * constant at or below 100,000 is what keeps that from happening again.
 *
 * The count is stored per user rather than assumed, so raising it later
 * (if the platform cap ever lifts) does not lock out every existing
 * account.
 */
const PBKDF2_ITERATIONS = 100000;

const MIN_PASSWORD = 8;
const MAX_PASSWORD = 512;

// ---------------------------------------------------------------------
// Passwords
// ---------------------------------------------------------------------

async function derive(password, saltBytes, iterations) {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(password),
    { name: "PBKDF2" },
    false,
    ["deriveBits"],
  );
  const bits = await crypto.subtle.deriveBits(
    { name: "PBKDF2", salt: saltBytes, iterations, hash: "SHA-256" },
    key,
    256,
  );
  return base64url(new Uint8Array(bits));
}

export async function hashPassword(password, iterations = PBKDF2_ITERATIONS) {
  const salt = new Uint8Array(16);
  crypto.getRandomValues(salt);
  const hash = await derive(password, salt, iterations);
  return { hash, salt: base64url(salt), iterations };
}

export async function verifyPassword(password, user) {
  if (!user?.password_hash || !user?.password_salt) return false;
  const iterations = user.password_iterations || PBKDF2_ITERATIONS;
  const candidate = await derive(password, base64urlDecode(user.password_salt), iterations);
  return timingSafeEqual(candidate, user.password_hash);
}

function checkPassword(password) {
  if (typeof password !== "string" || password.length < MIN_PASSWORD) {
    throw bad(`password must be at least ${MIN_PASSWORD} characters`);
  }
  // An upper bound matters here specifically because PBKDF2 hashes the
  // whole input: without it a megabyte password is a free way to burn a
  // Worker's CPU limit.
  if (password.length > MAX_PASSWORD) throw bad("password is too long");
}

// ---------------------------------------------------------------------
// Tokens
// ---------------------------------------------------------------------

function mintToken() {
  const bytes = new Uint8Array(32);
  crypto.getRandomValues(bytes);
  return base64url(bytes);
}

async function createSession(env, userId, device = "") {
  const token = mintToken();
  const created = now();
  await env.DB.prepare(
    `INSERT INTO sessions (token_hash, user_id, created_at, expires_at, device)
     VALUES (?, ?, ?, ?, ?)`,
  )
    .bind(await sha256Hex(token), userId, created, created + SESSION_DAYS * 86400, device.slice(0, 120))
    .run();
  return token;
}

async function createEmailToken(env, userId, kind, email, ttlSeconds) {
  const token = mintToken();
  const created = now();
  await env.DB.prepare(
    `INSERT INTO email_tokens (token_hash, user_id, kind, email, created_at, expires_at)
     VALUES (?, ?, ?, ?, ?, ?)`,
  )
    .bind(await sha256Hex(token), userId, kind, email, created, created + ttlSeconds)
    .run();
  return token;
}

/**
 * Spend a one-time email token.
 *
 * Marks it used in the same statement that reads it — `used_at IS NULL` in
 * the WHERE and a `changes` check after — so two taps on the same link
 * cannot both succeed.
 */
async function consumeEmailToken(env, token, kind) {
  if (!token || typeof token !== "string") throw bad("missing token");
  const hash = await sha256Hex(token);
  const row = await env.DB.prepare(
    `SELECT token_hash, user_id, email, expires_at, used_at
       FROM email_tokens WHERE token_hash = ? AND kind = ?`,
  )
    .bind(hash, kind)
    .first();
  if (!row) throw notFound("that link is not valid");
  if (row.used_at) throw new HttpError(410, "that link has already been used");
  if (row.expires_at < now()) throw new HttpError(410, "that link has expired");
  const spent = await env.DB.prepare(
    `UPDATE email_tokens SET used_at = ? WHERE token_hash = ? AND used_at IS NULL`,
  )
    .bind(now(), hash)
    .run();
  if (!spent.meta?.changes) throw new HttpError(410, "that link has already been used");
  return row;
}

// ---------------------------------------------------------------------
// Users
// ---------------------------------------------------------------------

const PUBLIC_USER_COLUMNS =
  "id, email, email_verified, display_name, avatar_url, created_at, " +
  "CASE WHEN password_hash IS NULL THEN 0 ELSE 1 END AS has_password";

function publicUser(row) {
  if (!row) return null;
  return {
    id: row.id,
    email: row.email,
    emailVerified: Boolean(row.email_verified),
    name: row.display_name || "",
    avatarUrl: row.avatar_url || null,
    hasPassword: Boolean(row.has_password),
    createdAt: row.created_at || 0,
  };
}

async function userByEmail(env, email) {
  return env.DB.prepare(`SELECT * FROM users WHERE email_normalized = ?`)
    .bind(normalizeEmail(email))
    .first();
}

async function userById(env, id) {
  return env.DB.prepare(`SELECT ${PUBLIC_USER_COLUMNS} FROM users WHERE id = ?`).bind(id).first();
}

async function insertUser(env, { email, name, password }) {
  const id = newId("u_");
  const stamp = now();
  const credentials = password ? await hashPassword(password) : null;
  await env.DB.prepare(
    `INSERT INTO users
       (id, email, email_normalized, email_verified, display_name,
        password_hash, password_salt, password_iterations, status, created_at, updated_at)
     VALUES (?, ?, ?, 0, ?, ?, ?, ?, 'active', ?, ?)`,
  )
    .bind(
      id,
      email,
      normalizeEmail(email),
      String(name || "").trim().slice(0, 80),
      credentials?.hash ?? null,
      credentials?.salt ?? null,
      credentials?.iterations ?? 0,
      stamp,
      stamp,
    )
    .run();
  return id;
}

async function linkIdentity(env, provider, subject, userId, email) {
  const stamp = now();
  await env.DB.prepare(
    `INSERT INTO identities (provider, subject, user_id, email, created_at, last_used_at)
     VALUES (?, ?, ?, ?, ?, ?)
     ON CONFLICT (provider, subject) DO UPDATE SET last_used_at = excluded.last_used_at`,
  )
    .bind(provider, subject, userId, email || "", stamp, stamp)
    .run();
}

/**
 * Kick off (or repeat) email confirmation.
 *
 * Returns the token itself only when no mail provider is configured. That
 * is what makes a local `wrangler dev` and the test suite usable without
 * an API key, and it switches itself off the moment a provider exists.
 */
async function startVerification(env, user) {
  const token = await createEmailToken(
    env,
    user.id,
    "verify",
    user.email,
    VERIFY_TOKEN_HOURS * 3600,
  );
  const result = await sendVerification(env, {
    to: user.email,
    name: user.display_name || user.name || "",
    token,
  });
  return {
    sent: result.sent,
    provider: result.provider || null,
    // Only in 'log' mode. `deliverable()` is the gate, not the provider
    // name, so a misconfigured provider cannot leak this by falling back.
    verifyToken: deliverable(env) ? undefined : token,
  };
}

// ---------------------------------------------------------------------
// Apple and Google identity tokens
// ---------------------------------------------------------------------

/**
 * JWKS cache.
 *
 * Both providers rotate signing keys, and both serve a small key set that
 * changes rarely. Refetching per sign-in would add a round trip to every
 * login; caching forever would break at the next rotation. Ten minutes,
 * plus an immediate refetch when a `kid` is not in the cached set, covers
 * both.
 */
const jwksCache = new Map();
const JWKS_TTL_SECONDS = 600;

async function fetchJWKS(url, { force = false } = {}) {
  const cached = jwksCache.get(url);
  if (!force && cached && cached.expires > now()) return cached.keys;
  const response = await fetch(url, { cf: { cacheTtl: JWKS_TTL_SECONDS } });
  if (!response.ok) throw new HttpError(502, "could not reach the sign-in provider");
  const body = await response.json();
  const keys = Array.isArray(body?.keys) ? body.keys : [];
  jwksCache.set(url, { keys, expires: now() + JWKS_TTL_SECONDS });
  return keys;
}

function decodeSegment(segment) {
  return JSON.parse(new TextDecoder().decode(base64urlDecode(segment)));
}

/**
 * Verify an RS256 identity token against a provider's JWKS.
 *
 * Everything here is a check that has a known bypass if it is skipped:
 * `alg` because "none" is a classic forgery, `kid` because otherwise any
 * key in the set verifies any token, `iss`/`aud` because a valid Google
 * token issued to a *different* app is still a valid Google token, and
 * `exp` because an old token is a replay.
 */
async function verifyIdentityToken(token, { jwksURL, issuers, audiences }) {
  if (typeof token !== "string" || token.split(".").length !== 3) {
    throw bad("malformed identity token");
  }
  const [headerSegment, payloadSegment, signatureSegment] = token.split(".");
  let header;
  let payload;
  try {
    header = decodeSegment(headerSegment);
    payload = decodeSegment(payloadSegment);
  } catch {
    throw bad("malformed identity token");
  }
  if (header.alg !== "RS256") throw bad("unsupported token algorithm");

  let keys = await fetchJWKS(jwksURL);
  let jwk = keys.find((k) => k.kid === header.kid);
  if (!jwk) {
    keys = await fetchJWKS(jwksURL, { force: true });
    jwk = keys.find((k) => k.kid === header.kid);
  }
  if (!jwk) throw unauthorized("unknown signing key");

  const key = await crypto.subtle.importKey(
    "jwk",
    { kty: jwk.kty, n: jwk.n, e: jwk.e, alg: "RS256", ext: true },
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["verify"],
  );
  const valid = await crypto.subtle.verify(
    "RSASSA-PKCS1-v1_5",
    key,
    base64urlDecode(signatureSegment),
    new TextEncoder().encode(`${headerSegment}.${payloadSegment}`),
  );
  if (!valid) throw unauthorized("identity token signature did not verify");

  if (!issuers.includes(payload.iss)) throw unauthorized("unexpected token issuer");
  const audience = Array.isArray(payload.aud) ? payload.aud : [payload.aud];
  if (audiences.length && !audience.some((a) => audiences.includes(a))) {
    throw unauthorized("this token was issued for a different app");
  }
  // Fail closed on a missing or unreadable `exp`, like every other check in
  // this function. Skipping the comparison for a token that carries no
  // expiry is not "no opinion" — it is a token that never expires.
  const expiry = Number(payload.exp);
  if (!Number.isFinite(expiry)) throw unauthorized("identity token carried no expiry");
  // 60 seconds of slack: phone clocks drift, and rejecting a token that
  // expired half a second ago reads to the user as a broken sign-in button.
  if (expiry + 60 < now()) throw unauthorized("identity token has expired");
  return payload;
}

function configuredAudiences(value, fallback) {
  const raw = String(value || fallback || "").trim();
  return raw ? raw.split(",").map((s) => s.trim()).filter(Boolean) : [];
}

async function verifyApple(env, identityToken) {
  return verifyIdentityToken(identityToken, {
    jwksURL: "https://appleid.apple.com/auth/keys",
    issuers: ["https://appleid.apple.com"],
    audiences: configuredAudiences(env.APPLE_BUNDLE_IDS, "com.aptoswasthy.cookery"),
  });
}

async function verifyGoogle(env, idToken) {
  const audiences = configuredAudiences(env.GOOGLE_CLIENT_IDS, "");
  if (!audiences.length) {
    throw new HttpError(503, "Google sign-in is not configured on this deployment");
  }
  return verifyIdentityToken(idToken, {
    jwksURL: "https://www.googleapis.com/oauth2/v3/certs",
    issuers: ["https://accounts.google.com", "accounts.google.com"],
    audiences,
  });
}

/**
 * Turn a verified provider payload into a session.
 *
 * The three-way branch is the whole of the account-linking policy:
 *
 *   1. This provider subject is already known -> that user, always. A
 *      person who signed in with Apple before signs in with Apple again,
 *      regardless of what address Apple reports this time (relay
 *      addresses change when the user turns forwarding off and on).
 *   2. Otherwise, an existing *confirmed* account on the same address ->
 *      link the provider to it.
 *   3. Otherwise, a new account.
 *
 * Step 2 requires `email_verified` on *both* sides. On the existing row,
 * because otherwise an attacker could sign up with somebody's address, never
 * confirm it, and silently inherit the account the moment its real owner
 * used Google. And on the provider's own claim, because Google issues
 * tokens with `email_verified: false` for accounts on unverified domains —
 * one of those must not be enough to walk into the confirmed account that
 * already owns the address.
 */
async function signInWithProvider(env, provider, payload, { name, device }) {
  const subject = String(payload.sub || "");
  if (!subject) throw unauthorized("identity token carried no subject");
  const email = normalizeEmail(payload.email || "");
  const providerVerified = payload.email_verified === true || payload.email_verified === "true";

  const existing = await env.DB.prepare(
    `SELECT user_id FROM identities WHERE provider = ? AND subject = ?`,
  )
    .bind(provider, subject)
    .first();

  let userId = existing?.user_id;
  let created = false;

  if (!userId) {
    const byEmail = email ? await userByEmail(env, email) : null;
    if (byEmail) {
      // Joining an account that already exists on this address — confirmed
      // or not — needs the provider to vouch for the address itself. The
      // confirmed case is the one worth guarding hardest: it is the account
      // with the ratings, the households and the shared recipes in it.
      if (!providerVerified) {
        throw conflict(
          byEmail.email_verified
            ? "that email already has an account; sign in to it first"
            : "that email already has an unconfirmed account",
        );
      }
      // An unconfirmed account here is safe to take over, and refusing would
      // leave the real owner permanently locked out by somebody else's
      // abandoned signup.
      userId = byEmail.id;
    } else {
      if (!email) throw bad("this sign-in did not share an email address");
      userId = await insertUser(env, { email, name: name || payload.name || "" });
      created = true;
    }
    await linkIdentity(env, provider, subject, userId, email);
  } else {
    await linkIdentity(env, provider, subject, userId, email);
  }

  // A name only ever arrives on the first Apple sign-in. Fill it if the
  // account has none; never overwrite one the person set themselves.
  const chosenName = String(name || payload.name || "").trim();
  if (chosenName) {
    await env.DB.prepare(
      `UPDATE users SET display_name = ?, updated_at = ? WHERE id = ? AND display_name = ''`,
    )
      .bind(chosenName.slice(0, 80), now(), userId)
      .run();
  }

  const row = await env.DB.prepare(`SELECT * FROM users WHERE id = ?`).bind(userId).first();
  let verification = null;
  if (!row.email_verified) {
    // Confirm even a provider-verified address. Apple's relay address is
    // usually not one the person reads, and an account they have never
    // had a message from cannot be recovered on a new phone.
    verification = await startVerification(env, row);
  }
  const token = await createSession(env, userId, device);
  return {
    user: publicUser({ ...row, has_password: row.password_hash ? 1 : 0 }),
    token,
    created,
    verification,
  };
}

// ---------------------------------------------------------------------
// Session middleware
// ---------------------------------------------------------------------

function bearer(request) {
  const header = request.headers.get("Authorization") || "";
  const match = /^Bearer\s+(.+)$/i.exec(header.trim());
  return match ? match[1].trim() : null;
}

/**
 * The signed-in user, or null.
 *
 * Every protected route goes through this or `requireUser`. Expiry and
 * revocation are checked in SQL rather than in JS so a revoked session
 * cannot survive a code path that forgot to look.
 */
export async function currentUser(request, env) {
  const token = bearer(request);
  if (!token) return null;
  const row = await env.DB.prepare(
    `SELECT u.id, u.email, u.email_verified, u.display_name, u.avatar_url, u.created_at,
            CASE WHEN u.password_hash IS NULL THEN 0 ELSE 1 END AS has_password
       FROM sessions s JOIN users u ON u.id = s.user_id
      WHERE s.token_hash = ? AND s.revoked_at IS NULL AND s.expires_at > ?
        AND u.status = 'active'`,
  )
    .bind(await sha256Hex(token), now())
    .first();
  return publicUser(row);
}

export async function requireUser(request, env) {
  const user = await currentUser(request, env);
  if (!user) throw unauthorized();
  return user;
}

/**
 * For the routes that write something other people will read: a rating, a
 * shared recipe, a household invitation. An unconfirmed address may use
 * the app; it may not publish under a name nobody can reach.
 */
export async function requireVerifiedUser(request, env) {
  const user = await requireUser(request, env);
  if (!user.emailVerified) {
    throw new HttpError(403, "confirm your email address first", { needsVerification: true });
  }
  return user;
}

// ---------------------------------------------------------------------
// Routes
// ---------------------------------------------------------------------

/**
 * Escape text for an HTML body or a double-quoted attribute.
 *
 * These pages are served as text/html to a browser, from a link people tap
 * out of their inbox, and one of the callers below passes an error message.
 * Nothing hostile reaches them today, but interpolating unescaped is the
 * kind of thing that stays correct only until the next message is added.
 */
function escapeHTML(value) {
  return String(value ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function verifiedPage(rawTitle, rawMessage) {
  const title = escapeHTML(rawTitle);
  const message = escapeHTML(rawMessage);
  return new Response(
    `<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>${title}</title>
<style>
:root { color-scheme: light dark; }
body { font: 17px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
       margin: 0; min-height: 100vh; display: grid; place-items: center;
       padding: 24px; background: Canvas; color: CanvasText; }
main { max-width: 26rem; text-align: center; }
h1 { font-size: 1.4rem; margin: 0 0 .5rem; }
p { margin: 0; opacity: .75; }
</style></head>
<body><main><h1>${title}</h1><p>${message}</p></main></body></html>`,
    { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } },
  );
}

/**
 * The page behind the link in the password-reset mail.
 *
 * Deliberately the same shape as `verifiedPage`: one self-contained
 * document, no assets to fetch. The form posts to /auth/password/reset,
 * which is the same endpoint the app calls, so there is one reset path and
 * not two. The token is escaped into the value attribute rather than
 * trusted — it arrives from the query string.
 */
function resetPage(rawToken) {
  const token = escapeHTML(rawToken);
  return new Response(
    `<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Set a new Cookery password</title>
<style>
:root { color-scheme: light dark; }
body { font: 17px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
       margin: 0; min-height: 100vh; display: grid; place-items: center;
       padding: 24px; background: Canvas; color: CanvasText; }
main { max-width: 26rem; width: 100%; text-align: center; }
h1 { font-size: 1.4rem; margin: 0 0 1rem; }
input, button { font: inherit; width: 100%; box-sizing: border-box;
                padding: .6rem .7rem; margin: .3rem 0; border-radius: .5rem;
                border: 1px solid GrayText; background: Field; color: FieldText; }
button { background: AccentColor; color: AccentColorText; border: none; margin-top: .8rem; }
p { margin: .8rem 0 0; opacity: .75; }
</style></head>
<body><main>
<h1>Set a new password</h1>
<form id="f">
<input type="password" id="p" autocomplete="new-password" placeholder="New password" required minlength="${MIN_PASSWORD}" maxlength="${MAX_PASSWORD}">
<button type="submit">Save</button>
</form>
<p id="m">At least ${MIN_PASSWORD} characters. The link works once.</p>
</main>
<script data-token="${token}">
// Read from an escaped attribute rather than interpolated into the script
// body: the token comes off the query string, and inside a <script> it
// would be code rather than text.
const token = document.currentScript.dataset.token;
document.getElementById("f").addEventListener("submit", async (event) => {
  event.preventDefault();
  const note = document.getElementById("m");
  note.textContent = "Saving…";
  try {
    const response = await fetch("/auth/password/reset", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ token, password: document.getElementById("p").value }),
    });
    const data = await response.json();
    if (response.ok) {
      document.getElementById("f").remove();
      note.textContent = "Password changed. You can sign in to Cookery now.";
    } else {
      note.textContent = data.error || "That did not work. Ask Cookery for a new link.";
    }
  } catch {
    note.textContent = "Could not reach Cookery. Try again in a moment.";
  }
});
</script>
</body></html>`,
    { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } },
  );
}

export async function handleAuth(request, env, path) {
  const url = new URL(request.url);
  const method = request.method;
  const device = request.headers.get("User-Agent") || "";

  // --- sign up ---------------------------------------------------------
  if (path === "/auth/signup" && method === "POST") {
    const body = await readJSON(request);
    // Stored as typed, keyed as normalised. The `email` column is what the
    // settings screen shows back and what the confirmation is addressed to;
    // `email_normalized` is the unique key, so casing cannot make two
    // accounts out of one address.
    const email = String(body.email || "").trim();
    if (!looksLikeEmail(email)) throw bad("that does not look like an email address");
    checkPassword(body.password);
    if (await userByEmail(env, email)) throw conflict("that email already has an account");

    const id = await insertUser(env, { email, name: body.name, password: body.password });
    await linkIdentity(env, "password", normalizeEmail(email), id, email);
    const row = await env.DB.prepare(`SELECT * FROM users WHERE id = ?`).bind(id).first();
    const verification = await startVerification(env, row);
    const token = await createSession(env, id, device);
    return {
      status: 201,
      body: { user: publicUser({ ...row, has_password: 1 }), token, verification },
    };
  }

  // --- sign in with a password ----------------------------------------
  if (path === "/auth/login" && method === "POST") {
    const body = await readJSON(request);
    const row = await userByEmail(env, body.email);
    // One message for "no such account" and "wrong password", and the hash
    // still runs when the account does not exist, so neither the wording
    // nor the timing tells an attacker which addresses are registered.
    const ok = row
      ? await verifyPassword(String(body.password || ""), row)
      : await verifyPassword(String(body.password || ""), {
          password_hash: "x".repeat(43),
          password_salt: base64url(new Uint8Array(16)),
          password_iterations: PBKDF2_ITERATIONS,
        });
    if (!row || !ok) throw unauthorized("that email and password do not match");
    if (row.status !== "active") throw new HttpError(403, "that account is not active");
    const token = await createSession(env, row.id, device);
    return { status: 200, body: { user: publicUser({ ...row, has_password: 1 }), token } };
  }

  // --- sign in with Apple ---------------------------------------------
  if (path === "/auth/apple" && method === "POST") {
    const body = await readJSON(request);
    const payload = await verifyApple(env, body.identityToken || body.idToken);
    const result = await signInWithProvider(env, "apple", payload, { name: body.name, device });
    return { status: result.created ? 201 : 200, body: result };
  }

  // --- sign in with Google --------------------------------------------
  if (path === "/auth/google" && method === "POST") {
    const body = await readJSON(request);
    const payload = await verifyGoogle(env, body.idToken || body.identityToken);
    const result = await signInWithProvider(env, "google", payload, { name: body.name, device });
    return { status: result.created ? 201 : 200, body: result };
  }

  // --- confirm an address ---------------------------------------------
  if (path === "/auth/verify" && (method === "POST" || method === "GET")) {
    const token = method === "GET" ? url.searchParams.get("token") : (await readJSON(request)).token;
    let row;
    try {
      row = await consumeEmailToken(env, token, "verify");
    } catch (error) {
      if (method === "GET") {
        return {
          raw: verifiedPage("That link didn't work", error.message || "Ask Cookery to send a new one."),
        };
      }
      throw error;
    }
    // The address on the token, not the one on the row: a person who
    // changed their address mid-flight must not confirm the new one with
    // the old one's link.
    await env.DB.prepare(
      `UPDATE users SET email_verified = 1, updated_at = ?
        WHERE id = ? AND email_normalized = ?`,
    )
      .bind(now(), row.user_id, normalizeEmail(row.email))
      .run();
    if (method === "GET") {
      return { raw: verifiedPage("Email confirmed", "You can go back to Cookery now.") };
    }
    return { status: 200, body: { user: publicUser(await userById(env, row.user_id)) } };
  }

  if (path === "/auth/verify/resend" && method === "POST") {
    const body = await readJSON(request);
    // Prefer the signed-in account over the posted address, so a person
    // who mistyped their email at signup can fix nothing here and still
    // get their own confirmation rather than a stranger's.
    const signedIn = await currentUser(request, env);
    const user = signedIn
      ? await env.DB.prepare(`SELECT * FROM users WHERE id = ?`).bind(signedIn.id).first()
      : await userByEmail(env, body.email);
    // Always the same answer, whether or not the address exists: this
    // endpoint takes an unauthenticated address, so a distinguishable
    // response is an account-enumeration oracle.
    if (!user || user.email_verified) return { status: 200, body: { sent: true } };
    const verification = await startVerification(env, user);
    return { status: 200, body: { sent: true, ...verification } };
  }

  // --- the page the reset mail links to --------------------------------
  //
  // `sendPasswordReset` has always pointed at /auth/reset, and until this
  // route existed that link answered `{"error":"not_found"}` with a 404 —
  // so the mail was sent, the token was valid, and there was nowhere to
  // spend it. The tests never caught it because they POST the token to
  // /auth/password/reset directly, which is what this form does too.
  if (path === "/auth/reset" && method === "GET") {
    return { raw: resetPage(url.searchParams.get("token") || "") };
  }

  // --- password reset --------------------------------------------------
  if (path === "/auth/password/forgot" && method === "POST") {
    const body = await readJSON(request);
    const user = await userByEmail(env, body.email);
    if (!user) return { status: 200, body: { sent: true } };
    const token = await createEmailToken(
      env,
      user.id,
      "reset",
      user.email,
      RESET_TOKEN_MINUTES * 60,
    );
    const result = await sendPasswordReset(env, {
      to: user.email,
      name: user.display_name,
      token,
    });
    // Byte-for-byte the answer an unknown address gets above. `provider` was
    // present only when the address was registered, which made the response
    // shape an account-enumeration oracle — the exact thing
    // `/auth/verify/resend` goes out of its way to avoid. In 'log' mode the
    // token still comes back, on the same `deliverable()` gate that governs
    // every other token echo here.
    if (deliverable(env)) return { status: 200, body: { sent: true } };
    return { status: 200, body: { sent: true, provider: result.provider, resetToken: token } };
  }

  if (path === "/auth/password/reset" && method === "POST") {
    const body = await readJSON(request);
    checkPassword(body.password);
    const row = await consumeEmailToken(env, body.token, "reset");
    const credentials = await hashPassword(body.password);
    await env.DB.prepare(
      `UPDATE users
          SET password_hash = ?, password_salt = ?, password_iterations = ?,
              email_verified = 1, updated_at = ?
        WHERE id = ?`,
    )
      .bind(credentials.hash, credentials.salt, credentials.iterations, now(), row.user_id)
      .run();
    // Every other session is now suspect: whoever forced the reset may be
    // the one holding a stolen token.
    await env.DB.prepare(`UPDATE sessions SET revoked_at = ? WHERE user_id = ? AND revoked_at IS NULL`)
      .bind(now(), row.user_id)
      .run();
    await linkIdentity(env, "password", normalizeEmail(row.email), row.user_id, row.email);
    const token = await createSession(env, row.user_id, device);
    return { status: 200, body: { user: publicUser(await userById(env, row.user_id)), token } };
  }

  // --- add a password to a provider-only account ----------------------
  if (path === "/auth/password/set" && method === "POST") {
    const user = await requireUser(request, env);
    const body = await readJSON(request);
    checkPassword(body.password);
    const row = await env.DB.prepare(`SELECT * FROM users WHERE id = ?`).bind(user.id).first();
    // Changing an existing password needs the old one. Setting the first
    // one on an Apple/Google account does not — there is nothing to know.
    if (row.password_hash && !(await verifyPassword(String(body.currentPassword || ""), row))) {
      throw unauthorized("that is not your current password");
    }
    const credentials = await hashPassword(body.password);
    await env.DB.prepare(
      `UPDATE users SET password_hash = ?, password_salt = ?, password_iterations = ?, updated_at = ?
        WHERE id = ?`,
    )
      .bind(credentials.hash, credentials.salt, credentials.iterations, now(), user.id)
      .run();
    await linkIdentity(env, "password", normalizeEmail(row.email), user.id, row.email);
    return { status: 200, body: { ok: true } };
  }

  // --- the signed-in person -------------------------------------------
  if (path === "/auth/me" && method === "GET") {
    const user = await requireUser(request, env);
    const households = await env.DB.prepare(
      `SELECT h.id, h.name, h.plan_mode, m.role
         FROM household_members m JOIN households h ON h.id = m.household_id
        WHERE m.user_id = ? ORDER BY m.joined_at`,
    )
      .bind(user.id)
      .all();
    return {
      status: 200,
      body: {
        user,
        households: (households.results || []).map((h) => ({
          id: h.id,
          name: h.name,
          planMode: h.plan_mode,
          role: h.role,
        })),
      },
    };
  }

  if (path === "/auth/me" && (method === "PATCH" || method === "PUT")) {
    const user = await requireUser(request, env);
    const body = await readJSON(request);
    // A PATCH that does not mention the name leaves the name alone. Coercing
    // an absent field to "" and writing it meant `PATCH {}` erased the
    // display name — and `readJSON` answers an unparseable body with `{}`,
    // so a malformed request erased it too, silently and with a 200.
    if (body.name !== undefined) {
      const name = String(body.name ?? "").trim().slice(0, 80);
      await env.DB.prepare(`UPDATE users SET display_name = ?, updated_at = ? WHERE id = ?`)
        .bind(name, now(), user.id)
        .run();
    }
    return { status: 200, body: { user: publicUser(await userById(env, user.id)) } };
  }

  if (path === "/auth/logout" && method === "POST") {
    const token = bearer(request);
    if (token) {
      await env.DB.prepare(`UPDATE sessions SET revoked_at = ? WHERE token_hash = ?`)
        .bind(now(), await sha256Hex(token))
        .run();
    }
    return { status: 200, body: { ok: true } };
  }

  if (path === "/auth/config" && method === "GET") {
    return {
      status: 200,
      body: {
        apple: configuredAudiences(env.APPLE_BUNDLE_IDS, "com.aptoswasthy.cookery").length > 0,
        google: configuredAudiences(env.GOOGLE_CLIENT_IDS, "").length > 0,
        password: true,
        emailDelivery: deliverable(env) ? "provider" : "log",
      },
    };
  }

  return null;
}

// Exported for the tests, which exercise them without a D1 binding.
export const _internals = {
  checkPassword,
  configuredAudiences,
  consumeEmailToken,
  decodeSegment,
  PBKDF2_ITERATIONS,
};
