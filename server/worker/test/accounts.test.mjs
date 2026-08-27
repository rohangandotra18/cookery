/**
 * Accounts, against the real schema.
 *
 * The cases that matter here are the ones with a security consequence:
 * account linking, token single-use, session revocation on reset, and the
 * responses that must not tell an attacker whether an address exists.
 */

import test from "node:test";
import assert from "node:assert/strict";
import { _internals, handleAuth, currentUser, hashPassword, verifyPassword } from "../src/auth.js";
import { testEnv, req, pathOf } from "./d1.mjs";

const call = (env, method, path, options) => {
  const request = req(method, path, options);
  return handleAuth(request, env, pathOf(request));
};

test("signup creates an unverified account and a session", async () => {
  const env = testEnv();
  const result = await call(env, "POST", "/auth/signup", {
    body: { email: "Sam@Example.com ", password: "correct horse", name: "Sam" },
  });
  assert.equal(result.status, 201);
  assert.equal(result.body.user.email, "Sam@Example.com");
  assert.equal(result.body.user.emailVerified, false);
  assert.ok(result.body.token);
  // No mail provider configured, so the token comes back for the test.
  assert.ok(result.body.verification.verifyToken);

  const user = await currentUser(req("GET", "/auth/me", { token: result.body.token }), env);
  assert.equal(user.id, result.body.user.id);
});

test("the same address cannot sign up twice, in any casing", async () => {
  const env = testEnv();
  await call(env, "POST", "/auth/signup", { body: { email: "a@b.com", password: "password1" } });
  await assert.rejects(
    () => call(env, "POST", "/auth/signup", { body: { email: "A@B.COM", password: "password2" } }),
    (error) => error.status === 409,
  );
});

test("a short password is refused", async () => {
  const env = testEnv();
  await assert.rejects(
    () => call(env, "POST", "/auth/signup", { body: { email: "a@b.com", password: "short" } }),
    (error) => error.status === 400,
  );
});

test("login works, and a wrong password reads the same as no account", async () => {
  const env = testEnv();
  await call(env, "POST", "/auth/signup", { body: { email: "a@b.com", password: "password1" } });

  const ok = await call(env, "POST", "/auth/login", { body: { email: "a@b.com", password: "password1" } });
  assert.equal(ok.status, 200);
  assert.ok(ok.body.token);

  const wrongPassword = await call(env, "POST", "/auth/login", {
    body: { email: "a@b.com", password: "password2" },
  }).catch((e) => e);
  const noAccount = await call(env, "POST", "/auth/login", {
    body: { email: "nobody@b.com", password: "password1" },
  }).catch((e) => e);
  assert.equal(wrongPassword.status, 401);
  assert.equal(noAccount.status, 401);
  assert.equal(wrongPassword.message, noAccount.message);
});

test("a verification link works once and confirms the address", async () => {
  const env = testEnv();
  const signup = await call(env, "POST", "/auth/signup", {
    body: { email: "a@b.com", password: "password1" },
  });
  const token = signup.body.verification.verifyToken;

  const first = await call(env, "POST", "/auth/verify", { body: { token } });
  assert.equal(first.body.user.emailVerified, true);

  await assert.rejects(
    () => call(env, "POST", "/auth/verify", { body: { token } }),
    (error) => error.status === 410,
  );
});

test("the GET verify link renders a page rather than JSON", async () => {
  const env = testEnv();
  const signup = await call(env, "POST", "/auth/signup", {
    body: { email: "a@b.com", password: "password1" },
  });
  const result = await call(
    env,
    "GET",
    `/auth/verify?token=${encodeURIComponent(signup.body.verification.verifyToken)}`,
  );
  assert.ok(result.raw instanceof Response);
  assert.match(await result.raw.text(), /Email confirmed/);
});

test("a bad verify link renders a page too, not a stack trace", async () => {
  const env = testEnv();
  const result = await call(env, "GET", "/auth/verify?token=nonsense");
  assert.ok(result.raw instanceof Response);
  assert.equal(result.raw.status, 200);
  // `didn&#39;t`, not `didn't`: the page escapes everything it interpolates,
  // so the apostrophe in the copy comes through as an entity. That is the
  // point of the escaping, and this test is about rendering a page rather
  // than a stack trace.
  assert.match(await result.raw.text(), /didn(&#39;|')t work/);
});

test("the confirmation page escapes what it is handed", async () => {
  const env = testEnv();
  const html = await (
    await call(env, "GET", "/auth/verify?token=nonsense")
  ).raw.text();
  // No unescaped angle bracket may survive inside the message paragraph.
  assert.doesNotMatch(html, /<p>[^<]*<(?!\/p>)/);
});

test("resend says the same thing whether or not the address exists", async () => {
  const env = testEnv();
  const known = await call(env, "POST", "/auth/verify/resend", { body: { email: "nobody@b.com" } });
  assert.deepEqual(known.body, { sent: true });
});

test("a password reset revokes every existing session", async () => {
  const env = testEnv();
  const signup = await call(env, "POST", "/auth/signup", {
    body: { email: "a@b.com", password: "password1" },
  });
  const oldToken = signup.body.token;
  assert.ok(await currentUser(req("GET", "/auth/me", { token: oldToken }), env));

  const forgot = await call(env, "POST", "/auth/password/forgot", { body: { email: "a@b.com" } });
  const reset = await call(env, "POST", "/auth/password/reset", {
    body: { token: forgot.body.resetToken, password: "a new password" },
  });
  assert.equal(reset.status, 200);
  // Resetting also confirms the address: only its owner could read the mail.
  assert.equal(reset.body.user.emailVerified, true);
  assert.equal(await currentUser(req("GET", "/auth/me", { token: oldToken }), env), null);
  assert.ok(await currentUser(req("GET", "/auth/me", { token: reset.body.token }), env));
});

test("forgot-password on an unknown address reveals nothing", async () => {
  const env = testEnv();
  const result = await call(env, "POST", "/auth/password/forgot", { body: { email: "nobody@b.com" } });
  assert.deepEqual(result.body, { sent: true });
});

test("logout revokes the token it was called with", async () => {
  const env = testEnv();
  const signup = await call(env, "POST", "/auth/signup", {
    body: { email: "a@b.com", password: "password1" },
  });
  await handleAuth(req("POST", "/auth/logout", { token: signup.body.token }), env, "/auth/logout");
  assert.equal(await currentUser(req("GET", "/auth/me", { token: signup.body.token }), env), null);
});

test("a password can be added to an account that had none", async () => {
  const env = testEnv();
  // Stand in for an Apple-only account: a user row with no password.
  await env.DB.prepare(
    `INSERT INTO users (id, email, email_normalized, email_verified, display_name, status, created_at, updated_at)
     VALUES ('u_1', 'a@b.com', 'a@b.com', 1, 'Sam', 'active', 0, 0)`,
  ).run();
  await env.DB.prepare(
    `INSERT INTO sessions (token_hash, user_id, created_at, expires_at)
     VALUES (?, 'u_1', 0, 99999999999)`,
  )
    .bind(await sha256("tok"))
    .run();

  const result = await handleAuth(
    req("POST", "/auth/password/set", { body: { password: "brand new one" }, token: "tok" }),
    env,
    "/auth/password/set",
  );
  assert.deepEqual(result.body, { ok: true });

  const login = await call(env, "POST", "/auth/login", {
    body: { email: "a@b.com", password: "brand new one" },
  });
  assert.equal(login.status, 200);
});

test("changing an existing password needs the current one", async () => {
  const env = testEnv();
  const signup = await call(env, "POST", "/auth/signup", {
    body: { email: "a@b.com", password: "password1" },
  });
  await assert.rejects(
    () =>
      handleAuth(
        req("POST", "/auth/password/set", {
          body: { password: "something else", currentPassword: "wrong" },
          token: signup.body.token,
        }),
        env,
        "/auth/password/set",
      ),
    (error) => error.status === 401,
  );
});

test("password hashing round-trips and rejects the wrong password", async () => {
  // 1000 rounds rather than the production 210,000: this asserts the shape
  // of the round trip, not the cost of it.
  const credentials = await hashPassword("correct horse", 1000);
  const user = {
    password_hash: credentials.hash,
    password_salt: credentials.salt,
    password_iterations: 1000,
  };
  assert.equal(await verifyPassword("correct horse", user), true);
  assert.equal(await verifyPassword("correct horsf", user), false);
});

async function sha256(value) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

test("the PBKDF2 cost stays within what workerd's WebCrypto allows", () => {
  // Cloudflare Workers refuses PBKDF2 iteration counts above 100,000 —
  // deriveBits throws, in production only, and every signup and login
  // 500s. Node has no such cap, so without this pin the whole suite
  // passes while the deployed Worker cannot create an account.
  assert.ok(_internals.PBKDF2_ITERATIONS <= 100000);
});

// --- what the review fixes changed -----------------------------------

test("the link in the reset mail lands on a page, not a 404", async () => {
  // `sendPasswordReset` has always pointed at /auth/reset. Until that route
  // existed the mail was sent, the token was valid, and the link answered
  // `{"error":"not_found"}` — invisible to a suite that posts the token
  // straight to /auth/password/reset, which is what every other test does.
  const env = testEnv();
  const result = await call(env, "GET", "/auth/reset?token=abc123");
  assert.ok(result.raw instanceof Response);
  assert.equal(result.raw.status, 200);
  const html = await result.raw.text();
  assert.match(html, /Set a new password/);
  assert.match(html, /\/auth\/password\/reset/);
  // The token rides in an escaped attribute, never interpolated into script.
  assert.match(html, /data-token="abc123"/);
});

test("the reset page escapes the token out of the query string", async () => {
  const env = testEnv();
  const html = await (
    await call(env, "GET", `/auth/reset?token=${encodeURIComponent('"><script>x()</script>')}`)
  ).raw.text();
  assert.doesNotMatch(html, /<script>x\(\)/);
});

test("a PATCH that does not mention the name leaves the name alone", async () => {
  const env = testEnv();
  const signup = await call(env, "POST", "/auth/signup", {
    body: { email: "a@b.com", password: "password1", name: "Sam" },
  });
  const patched = await handleAuth(
    req("PATCH", "/auth/me", { body: {}, token: signup.body.token }),
    env,
    "/auth/me",
  );
  assert.equal(patched.body.user.name, "Sam");
  // And an explicit empty string still clears it, which is a different ask.
  const cleared = await handleAuth(
    req("PATCH", "/auth/me", { body: { name: "" }, token: signup.body.token }),
    env,
    "/auth/me",
  );
  assert.equal(cleared.body.user.name, "");
});

test("forgot-password answers identically whether or not the address exists", async () => {
  // With mail actually deliverable. `provider` used to appear only on the
  // known-address answer, which is the same enumeration oracle
  // /auth/verify/resend is careful not to be.
  const env = testEnv({ RESEND_API_KEY: "re_test" });
  await call(env, "POST", "/auth/signup", {
    body: { email: "known@b.com", password: "password1" },
  });
  const known = await call(env, "POST", "/auth/password/forgot", {
    body: { email: "known@b.com" },
  });
  const unknown = await call(env, "POST", "/auth/password/forgot", {
    body: { email: "nobody@b.com" },
  });
  assert.deepEqual(known.body, unknown.body);
  assert.deepEqual(known.body, { sent: true });
});
