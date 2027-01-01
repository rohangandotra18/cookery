# Cookery server

A Cloudflare Worker plus a D1 database. Accounts, the recipe catalogue,
ratings and the taste groups over them, households and their meal plans, the
grocery catalogue, and scanning — all of it, one deploy.

## Two APIs, deliberately

`/v2/*` is the real one. `/filter.php`, `/lookup.php`, `/search.php` and
`/categories.php` are TheMealDB's shape, which is what the corpus was first
mirrored in and what shipped builds of the app call. They are a thin read-only
shim over the same tables (`handleShim` in `src/index.js`) and they stay until
no installed build needs them. Nothing new goes there.

The full route list is at the top of [`src/index.js`](src/index.js).

## Files

| File | What it owns |
| --- | --- |
| `src/index.js` | Routing, the TheMealDB shim, seeding |
| `src/auth.js` | Apple, Google and password sign-in; sessions; email confirmation |
| `src/email.js` | Outbound mail — Resend, MailChannels, or a log-only dev mode |
| `src/recipes.js` | The category taxonomy, classification, browse, search, detail |
| `src/ratings.js` | Scores and the aspect vocabulary behind "what you liked and didn't" |
| `src/taste.js` | Taste vectors, k-means, group recipe scores, recommendations |
| `src/households.js` | Membership and the two planning tiers |
| `src/grocery.js` | The grocery catalogue and label matching |
| `src/share.js` | Turning a social link into a recipe |
| `src/scan.js` | Shelf and receipt scanning |
| `src/sizes.js` | Package sizes by store and country |

## Tests

```bash
npm test
```

171 tests, no network and no wrangler. `test/d1.mjs` puts a D1-shaped binding
over Node's built-in SQLite and applies the real `schema.sql`, so the FTS5
queries, the keyset cursor comparisons, the `ON CONFLICT` upserts and the
race guards are exercised as written rather than against a fake that agrees
with whatever the code happens to do.

## Secrets

| Name | Needed for |
| --- | --- |
| `SEED_TOKEN` | `/seed`, `/scan/probe`, `/scan/health`, `/taste/recompute`. Fails closed: unset means refused, not open. |
| `APPLE_BUNDLE_IDS` | Sign in with Apple. Defaults to `com.aptoswasthy.cookery`. |
| `GOOGLE_CLIENT_IDS` | Sign in with Google. Unset means the app hides the button. |
| `RESEND_API_KEY` or `MAILCHANNELS_DOMAIN` | Sending confirmation and reset mail. Unset means log-only, and the token comes back in the API response so a local run works. |
| `MAIL_FROM`, `PUBLIC_BASE_URL` | The From line and where confirm links point. |

## D1

Database `pantry-recipes`, UUID `45ec0fe0-673d-4cbd-abd6-30136effdbcb`,
primary region WNAM. Schema in `schema.sql`, migrations in `migrations/`.
Free tier: 5 GB storage, 5 M reads / 100 k writes per day.
