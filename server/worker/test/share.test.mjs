/**
 * Sharing a recipe in from a link.
 *
 * The network is not exercised here; the parsing is. That is where the
 * bugs live — a JSON-LD block nested three ways, a caption that is not a
 * recipe, a URL with three tracking parameters on it.
 */

import test from "node:test";
import assert from "node:assert/strict";
import {
  _internals,
  findJSONLDRecipe,
  fromJSONLD,
  isoDurationMinutes,
  platformOf,
  readMeta,
  splitIngredient,
  urlKey,
} from "../src/share.js";
import { freshDB } from "./d1.mjs";

const { safeURL, parseModelJSON, stripTags, elementTexts, claimImport, reusableRecipe } =
  _internals;

test("platforms are recognised from the host", () => {
  const cases = [
    ["https://www.instagram.com/reel/Cabc/", "instagram"],
    ["https://vm.tiktok.com/ZM123/", "tiktok"],
    ["https://youtu.be/dQw4w9WgXcQ", "youtube"],
    ["https://www.youtube.com/shorts/abc", "youtube"],
    ["https://pin.it/abc", "web"],
    ["https://www.pinterest.co.uk/pin/123/", "pinterest"],
    ["https://smittenkitchen.com/2024/01/soup/", "web"],
  ];
  for (const [url, expected] of cases) assert.equal(platformOf(new URL(url)), expected, url);
});

test("the same link shared two ways dedupes to one key", () => {
  const a = urlKey(new URL("https://www.tiktok.com/@cook/video/123?_t=8x&_r=1&is_from_webapp=1"));
  const b = urlKey(new URL("https://tiktok.com/@cook/video/123/?utm_source=share#top"));
  assert.equal(a, b);
});

test("a link to a private address is refused", () => {
  for (const url of [
    "http://127.0.0.1/admin",
    "http://localhost:8787/x",
    "https://192.168.0.1/",
    "https://10.1.2.3/",
    "https://172.16.0.1/",
    "https://169.254.169.254/latest/meta-data/",
    "https://metadata.internal/",
    "file:///etc/passwd",
    "ftp://example.com/x",
  ]) {
    assert.throws(() => safeURL(url), /cannot be imported|only http/, url);
  }
  assert.equal(safeURL("https://smittenkitchen.com/x").hostname, "smittenkitchen.com");
});

test("a private address spelled a different way is refused too", () => {
  // One address has many spellings, and a check written against dotted-quad
  // waves every other one through. All of these are 127.0.0.1 or
  // 169.254.169.254 wearing a different hat.
  for (const url of [
    "http://2130706433/", // 127.0.0.1 as a single integer
    "http://0177.0.0.1/", // octal
    "http://0x7f000001/", // hex
    "http://127.1/", // inet_aton short form
    "http://[::ffff:127.0.0.1]/", // IPv4-mapped IPv6
    "http://2852039166/", // 169.254.169.254, the metadata address
    "http://0.0.0.0/",
    "http://[::1]/",
    "https://100.64.0.1/", // carrier-grade NAT
  ]) {
    assert.throws(() => safeURL(url), /cannot be imported/, url);
  }
  // And a real host that merely looks numeric is still fine.
  assert.equal(safeURL("https://8.8.8.8/recipe").hostname, "8.8.8.8");
  assert.equal(safeURL("https://1.1.1.1/x").hostname, "1.1.1.1");
});

test("an IPv4-mapped IPv6 literal is read as the address it carries", () => {
  // `URL` rewrites the last 32 bits of a mapped address as hex, so
  // `::ffff:169.254.169.254` arrives as `::ffff:a9fe:a9fe`. Matching the text
  // after the last colon only catches the ones whose final group happens to
  // spell out in decimal — `7f00:1` looks like the number 1 and refuses,
  // `a9fe:a9fe` looks like nothing and sailed through to the metadata service.
  for (const url of [
    "http://[::ffff:169.254.169.254]/", // -> [::ffff:a9fe:a9fe]
    "http://[::ffff:172.31.255.1]/", // -> [::ffff:ac1f:ff01]
    "http://[::ffff:10.255.255.254]/", // -> [::ffff:aff:fffe]
    "http://[::ffff:192.168.1.1]/",
    "http://[::ffff:100.64.0.1]/",
    "http://[::127.0.0.1]/", // IPv4-compatible, the other /96
    "http://[::]/",
    "http://[fc00::1]/",
    "http://[fd12:3456::1]/",
    "http://[fe80::1]/",
    "http://[febf::1]/", // top of fe80::/10, which a "starts with fe80" test misses
  ]) {
    assert.throws(() => safeURL(url), /cannot be imported/, url);
  }
});

test("a public IPv6 host is not refused for the shape of its last group", () => {
  // The mirror of the test above, and the reason it is a parse and not a
  // string match: a public address whose final group is all digits is not a
  // private IPv4 address wearing a hat.
  for (const url of [
    "http://[2001:4860:4860::8888]/", // Google public DNS
    "http://[2606:4700:4700::1111]/", // Cloudflare public DNS
    "http://[2001:db8::1234]/",
    "http://[2400:cb00:2048:1::1]/",
    "http://[2620:fe::9]/",
    "http://[::ffff:8.8.8.8]/", // mapped, but mapped onto a public address
    "http://[fec0::1]/", // site-local is deprecated, not private
  ]) {
    assert.doesNotThrow(() => safeURL(url), url);
  }
});

test("JSON-LD is found however the publisher nested it", () => {
  const plain = `<script type="application/ld+json">{"@type":"Recipe","name":"A"}</script>`;
  const array = `<script type="application/ld+json">[{"@type":"WebPage"},{"@type":"Recipe","name":"B"}]</script>`;
  const graph = `<script type="application/ld+json">{"@graph":[{"@type":"Organization"},{"@type":["Recipe"],"name":"C"}]}</script>`;
  assert.equal(findJSONLDRecipe(plain).name, "A");
  assert.equal(findJSONLDRecipe(array).name, "B");
  assert.equal(findJSONLDRecipe(graph).name, "C");
  assert.equal(findJSONLDRecipe("<html>no recipe</html>"), null);
});

test("a malformed JSON-LD block does not stop a good one being found", () => {
  const html =
    `<script type="application/ld+json">{ this is not json </script>` +
    `<script type="application/ld+json">{"@type":"Recipe","name":"Good"}</script>`;
  assert.equal(findJSONLDRecipe(html).name, "Good");
});

test("a JSON-LD recipe becomes ingredients, steps and a time", () => {
  const parsed = fromJSONLD({
    "@type": "Recipe",
    name: "Tomato soup",
    recipeIngredient: ["2 cups whole milk", "1 large onion, diced", "salt to taste"],
    recipeInstructions: [
      { "@type": "HowToStep", text: "Sweat the <b>onion</b>." },
      { "@type": "HowToStep", text: "Add the milk." },
    ],
    totalTime: "PT45M",
    recipeYield: "Serves 4",
    recipeCuisine: "Italian",
    image: [{ url: "https://img/soup.jpg" }],
  });
  assert.equal(parsed.name, "Tomato soup");
  assert.equal(parsed.ingredients.length, 3);
  assert.equal(parsed.instructions, "Sweat the onion.\n\nAdd the milk.");
  assert.equal(parsed.minutes, 45);
  assert.equal(parsed.servings, 4);
  assert.equal(parsed.cuisine, "Italian");
  assert.equal(parsed.imageUrl, "https://img/soup.jpg");
  assert.equal(parsed.method, "json-ld");
});

test("a page with one ingredient is not a recipe", () => {
  assert.equal(fromJSONLD({ "@type": "Recipe", name: "X", recipeIngredient: ["water"] }), null);
});

test("cook time plus prep time stands in for a missing total", () => {
  const parsed = fromJSONLD({
    name: "X",
    recipeIngredient: ["a", "b"],
    prepTime: "PT15M",
    cookTime: "PT1H",
  });
  assert.equal(parsed.minutes, 75);
});

test("ISO durations parse, and nonsense does not become zero", () => {
  assert.equal(isoDurationMinutes("PT1H15M"), 75);
  assert.equal(isoDurationMinutes("PT30M"), 30);
  assert.equal(isoDurationMinutes("PT2H"), 120);
  assert.equal(isoDurationMinutes("about an hour"), null);
  assert.equal(isoDurationMinutes(""), null);
});

test("ingredient lines split into a measure and a food", () => {
  assert.deepEqual(splitIngredient("2 cups whole milk"), { name: "whole milk", measure: "2 cups" });
  assert.deepEqual(splitIngredient("200g plain flour"), { name: "plain flour", measure: "200g" });
  assert.deepEqual(splitIngredient("3 cloves garlic, minced"), { name: "garlic", measure: "3 cloves" });
  assert.deepEqual(splitIngredient("2 cups of milk"), { name: "milk", measure: "2 cups" });
  // No leading quantity: the whole line is the food, and no measure is invented.
  assert.deepEqual(splitIngredient("salt to taste"), { name: "salt to taste", measure: "" });
  assert.equal(splitIngredient(""), null);
});

test("Open Graph beats the title tag, and entities are decoded", () => {
  const html = `<html><head><title>Blog &amp; Co</title>
    <meta property="og:title" content="Mac &amp; cheese">
    <meta property="og:description" content="It&#39;s good">
    <meta property="og:image" content="https://img/x.jpg"></head></html>`;
  const meta = readMeta(html);
  assert.equal(meta.title, "Mac & cheese");
  assert.equal(meta.description, "It's good");
  assert.equal(meta.image, "https://img/x.jpg");
});

test("the title tag is the fallback when there is no Open Graph", () => {
  assert.equal(readMeta("<html><head><title>Just a title</title></head></html>").title, "Just a title");
});

test("script and style content never reaches the model as page text", () => {
  const html = `<p>Real text</p><script>var secret = 1;</script><style>.a{color:red}</style><p>More</p>`;
  const text = stripTags(html);
  assert.match(text, /Real text/);
  assert.match(text, /More/);
  assert.equal(text.includes("secret"), false);
  assert.equal(text.includes("color:red"), false);
});

test("model output is read out of whatever it wrapped the JSON in", () => {
  assert.deepEqual(parseModelJSON('```json\n{"name":"X"}\n```'), { name: "X" });
  assert.deepEqual(parseModelJSON('Sure! Here you go: {"name":"X"} Hope that helps.'), { name: "X" });
  assert.deepEqual(parseModelJSON({ response: '{"name":"Y"}' }), { name: "Y" });
  assert.equal(parseModelJSON("no json at all"), null);
  assert.equal(parseModelJSON('{"broken":'), null);
});

// ---------------------------------------------------------------------
// Regression guards
//
// Every test below fails on the code as it stood before the defect pass.
// They are here because each one is a defect that reached the app: a recipe
// truncated to its first step and still labelled exact, a page that could
// spin the isolate's CPU for a minute, a second person losing their history
// row, and a model's own "I am not sure" being read as certainty.
// ---------------------------------------------------------------------

test("microdata instructions in nested divs are not truncated", () => {
  const html = `<div itemprop="recipeInstructions">
      <div class="step"><p>Chop the onion.</p></div>
      <div class="step"><p>Fry it in the oil.</p></div>
      <div class="step"><p>Add the tomatoes and simmer for 20 minutes.</p></div>
    </div>`;
  const text = elementTexts(html, "itemprop", "recipeInstructions|instructions").join("\n");
  assert.match(text, /Chop the onion\./);
  assert.match(text, /Fry it in the oil\./);
  assert.match(text, /Add the tomatoes and simmer for 20 minutes\./);
});

test("an li left unclosed is still read", () => {
  // Counting opens here would find no matching close for the first <li>
  // and drop it entirely; HTML lets an <li> end tag be left out.
  const html = `<ul><li itemprop="recipeIngredient">2 cups flour<li itemprop="recipeIngredient">1 tsp salt</li></ul>`;
  const found = elementTexts(html, "itemprop", "recipeIngredient");
  assert.equal(found.length, 2);
  assert.match(found[0], /2 cups flour/);
  assert.equal(found[1], "1 tsp salt");
});

test("ol/li instructions still read one step per line", () => {
  const html = `<ol itemprop="recipeInstructions"><li>Chop it.</li><li>Fry it.</li></ol>`;
  assert.deepEqual(
    elementTexts(html, "itemprop", "recipeInstructions").join("\n").split("\n").filter(Boolean),
    ["Chop it.", "Fry it."],
  );
});

test("a long run of digits does not hang the ingredient split", () => {
  const started = process.hrtime.bigint();
  splitIngredient("1".repeat(40) + "x plain flour");
  const ms = Number(process.hrtime.bigint() - started) / 1e6;
  assert.ok(ms < 50, `${ms} ms`);
});

test("a fresh database has the post-0006 import shape", async () => {
  const DB = freshDB();
  const columns = (await DB.prepare("PRAGMA table_info(recipe_imports)").all()).results.map(
    (r) => r.name,
  );
  assert.ok(columns.includes("quality"), columns.join(","));
  assert.ok(columns.includes("confidence"), columns.join(","));
  const indexes = (await DB.prepare("PRAGMA index_list(recipe_imports)").all()).results;
  const unique = indexes
    .filter((i) => i.unique && !i.name.startsWith("sqlite_"))
    .map((i) => i.name);
  assert.deepEqual(unique, ["idx_recipe_imports_user_url"]);
});

test("two people sharing the same link each keep a history row", async () => {
  const env = { DB: freshDB() };
  const args = {
    key: "https://tiktok.com/@a/video/1",
    url: "https://tiktok.com/@a/video/1?_t=x",
    platform: "tiktok",
    householdId: null,
  };
  const one = await claimImport(env, { ...args, user: { id: "u_one" } });
  const two = await claimImport(env, { ...args, user: { id: "u_two" } });
  assert.ok(one);
  assert.ok(two);
  assert.notEqual(one, two);
  const rows = (
    await env.DB.prepare("SELECT user_id FROM recipe_imports ORDER BY user_id").all()
  ).results;
  assert.deepEqual(
    rows.map((r) => r.user_id),
    ["u_one", "u_two"],
  );
  // Sharing it again reuses this person's own row rather than making a second.
  assert.equal(await claimImport(env, { ...args, user: { id: "u_one" } }), one);
});

test("a stored confidence of zero is not read as certainty", async () => {
  const env = { DB: freshDB() };
  await env.DB.prepare(
    `INSERT INTO recipes (id, name, visibility, submitted_by, minutes, ingredient_count, created_at, updated_at)
     VALUES ('r_2','Soup','public','u_one',20,5,1,1)`,
  ).run();
  const id = await claimImport(env, {
    key: "k2",
    url: "https://x/2",
    platform: "web",
    user: { id: "u_one" },
    householdId: null,
  });
  // No stored quality, so it is derived: an unknown confidence must read as rough.
  await env.DB.prepare(
    `UPDATE recipe_imports SET status='done', recipe_id='r_2', method='model:llama', quality='', confidence=0 WHERE id=?`,
  )
    .bind(id)
    .run();
  const reused = await reusableRecipe(env, "k2", { id: "u_two" });
  assert.equal(reused.quality, "rough");
  assert.equal(reused.confidence, 0);
});
