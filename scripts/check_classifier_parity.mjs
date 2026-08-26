// Checks that the Worker's classifyRecipe agrees with scripts/recipe_category.py.
//
// There are three copies of this logic — Python (build-time loaders), JavaScript
// (the Worker's own seeding), and the vegetarian vocabulary in the iOS app's
// Diet.swift — and they have already drifted once, which is how 28,000 cakes
// ended up in the Vegetarian category. Run after touching any of them:
//
//   python3 scripts/recipe_category.py   # writes /tmp/recipe_category_cases.json
//   node    scripts/check_classifier_parity.mjs /tmp/recipe_category_cases.json
//
// Nothing to do with the retired *grocery* scan classifier: this one decides a
// recipe's category, and the Worker still runs it while seeding.
//
import { readFileSync, existsSync } from 'fs';
let src = readFileSync('server/worker/src/index.js', 'utf8');
// The file is a Worker module; pull out just the classifier region to eval.
const start = src.indexOf('const WORD = (w) =>');
const end = src.indexOf('async function wikibooksAllPages(');
const code = src.slice(start, end) + '\nexport { classifyRecipe };';
const b64 = Buffer.from(code).toString('base64');
const { classifyRecipe } = await import('data:text/javascript;base64,' + b64);
const casesPath = process.argv[2] || '/tmp/recipe_category_cases.json';
if (!existsSync(casesPath)) {
  console.error(`no cases file at ${casesPath} — run: python3 scripts/recipe_category.py`);
  process.exit(2);
}
const CASES = JSON.parse(readFileSync(casesPath, 'utf8'));
let bad = 0;
for (const [name, ings, expected] of CASES) {
  const got = classifyRecipe(name, ings);
  if (got !== expected) { bad++; console.log(`  MISMATCH ${name} -> js:${got} py:${expected}`); }
}
console.log(bad === 0 ? `  all ${CASES.length} cases agree with the Python classifier` : `  ${bad} mismatches`);
process.exit(bad ? 1 : 0);
