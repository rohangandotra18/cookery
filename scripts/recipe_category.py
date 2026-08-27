#!/usr/bin/env python3
"""Shared recipe-category classifier for build-time recipe loaders.

Mirrors the keyword logic in the iOS app's ``GroceryAisle.classify`` and the
Worker's ``classifyRecipe`` so recipes from Gutenberg, OpenRecipeDatabase, and
Wikibooks all land in a browse category the app can discover.
"""
from __future__ import annotations

import re

CATEGORIES = [
    "Chicken", "Beef", "Seafood", "Pasta", "Vegetarian", "Vegan",
    "Breakfast", "Dessert", "Baking", "Pork", "Lamb", "Side", "Starter",
]

# Keyword groups, checked in priority order. The first match wins. This mirrors
# GroceryAisle.classify's ordering: specific sections before broad buckets so
# "fish sauce" lands in Pantry, not Seafood — but here we're classifying *dishes*,
# not pantry items, so the priority is protein-first.
# The corpus is not monolingual: it carries Spanish, French and Italian dish
# names verbatim from four different sources. Without these, "Pollo en Salsa"
# matched nothing but "salsa" and was filed as a side dish.
_CHICKEN = {"chicken", "hen", "rooster", "poultry", "wing", "drumstick", "thigh", "breast",
            "pollo", "poulet", "poule", "gallina", "frango", "huhn", "hahnchen"}
_BEEF = {"beef", "steak", "brisket", "mince", "meatloaf", "meat loaf", "meatball",
         "roast beef", "veal", "hamburger", "burger patty",
         "carne", "ternera", "boeuf", "bœuf", "manzo", "rindfleisch", "bistec"}
_PORK = {"pork", "bacon", "ham", "sausage", "chorizo", "ribs", "pork chop",
         "cerdo", "puerco", "porc", "maiale", "schwein", "jamon", "jambon",
         "salchicha", "saucisse", "salsiccia", "lardons"}
_LAMB = {"lamb", "mutton", "rack of lamb", "lamb chop",
         "cordero", "agneau", "agnello", "lammfleisch"}
_SEAFOOD = {"fish", "salmon", "tuna", "cod", "prawn", "shrimp", "anchovy", "haddock",
            "mackerel", "crab", "lobster", "squid", "oyster", "clam", "mussel", "scallop",
            "sardine", "herring", "trout", "bass", "perch", "pike", "sole", "halibut",
            "eel", "caviar", "roe", "whitefish", "flounder", "turbot", "smelt", "shad",
            "crayfish", "crawfish", "terrapin", "shellfish", "seafood", "kipper",
            "whiting", "plaice", "bloater", "sturgeon", "mullet", "snapper",
            "pescado", "poisson", "pesce", "gambas", "camarones", "crevette",
            "atun", "thon", "bacalao", "morue", "marisco", "fruits de mer"}
_PASTA = {"pasta", "spaghetti", "penne", "fettuccine", "linguine", "rigatoni", "noodle",
          "lasagna", "macaroni", "ravioli", "gnocchi", "orzo"}
# A *hint*, not a verdict.
#
# These used to be treated as proof: any title containing "stew", "soup",
# "curry" or "casserole" returned "Vegetarian" outright, so "Hunter's Stew" made
# of venison and "Grandma's Casserole" made of turkey were both vegetarian
# dishes. They are dish forms, not diets. When the recipe has an ingredient list
# the list decides; the hint only survives when there is nothing to check it
# against.
_VEGETARIAN_HINT = {"vegetable", "vegetarian", "veggie", "salad", "soup", "stew",
                    "curry", "risotto", "casserole", "gratin", "ratatouille",
                    "mushroom", "pumpkin", "lentil"}
_VEGAN = {"vegan", "tofu", "tempeh", "seitan", "plant-based"}
_BREAKFAST = {"breakfast", "pancake", "waffle", "oatmeal", "porridge", "cereal",
              "omelet", "omelette", "frittata", "quiche", "hash", "granola",
              "french toast", "eggs benedict", "scrambled egg"}
_SIDE = {"side", "sauce", "dressing", "dip", "relish", "chutney", "salsa",
         "gravy", "spread", "topping", "garnish", "jam", "jelly", "marmalade",
         "pickle", "pickled", "preserve", "condiment", "marinade", "rub",
         "seasoning", "stock", "broth", "brine", "syrup", "butter sauce"}
_STARTER = {"starter", "appetizer", "appetiser", "canape", "tapas", "antipasto",
            "bruschetta", "crostini", "finger food", "snack"}

# Sweet things. Checked before everything except breakfast, because a chocolate
# cake is a dessert and not "a vegetarian dish that happens to contain butter" —
# which is what it used to be filed as, along with 28,000 of its friends.
# Sweet things, in two halves.
#
# `_DESSERT_STRONG` is unambiguous and is checked before the proteins: nothing
# savoury is called a cupcake. `_DESSERT_WEAK` is the words that are sweet most
# of the time and savoury the rest — pie, tart, pudding, crumble — and those are
# checked *after* the proteins and behind a savoury guard, so "Chicken Pot Pie"
# and "Steak and Kidney Pudding" stay where they belong.
_DESSERT_STRONG = {"cake", "cupcake", "cookie", "biscotti", "brownie", "blondie",
                   "cheesecake", "shortcake", "custard", "mousse", "trifle",
                   "parfait", "ice cream", "sorbet", "sherbet", "gelato",
                   "sundae", "popsicle", "candy", "fudge", "toffee", "praline",
                   "brittle", "frosting", "icing", "ganache", "dessert",
                   "eclair", "meringue", "macaron", "macaroon", "baklava",
                   "churro", "doughnut", "donut", "cannoli", "tiramisu",
                   "flan", "creme brulee", "panna cotta", "compote", "marzipan"}

# "danish" is deliberately absent: in this corpus it is a nationality far more
# often than a pastry, and it filed "Frigidillies (Danish Meatballs)" as dessert.
_DESSERT_WEAK = {"pie", "tart", "tartlet", "pudding", "crumble", "cobbler",
                 "turnover", "strudel"}

# Words that make a `_DESSERT_WEAK` title savoury. "Black pudding" is a sausage
# and "shepherd's pie" is mince under mash.
_SAVOURY_GUARD = {"shepherd", "cottage", "pot pie", "meat", "savoury", "savory",
                  "black pudding", "white pudding", "blood", "yorkshire",
                  "kidney", "onion", "cheese", "spinach", "leek", "quiche"}

# Bread and the baking that is not a dessert.
_BAKING = {"bread", "loaf", "roll", "bun", "biscuit", "scone", "muffin",
           "bagel", "brioche", "croissant", "focaccia", "ciabatta",
           "baguette", "sourdough", "cornbread", "flatbread", "pita",
           "naan", "tortilla", "pretzel", "dough", "pastry", "crust"}

# Ingredient-based detection (when the name alone is ambiguous)
_MEAT_INGREDIENTS = {"chicken", "beef", "pork", "lamb", "bacon", "ham", "sausage",
                     "mince", "steak", "salmon", "tuna", "prawn", "shrimp", "cod",
                     "fish", "turkey", "duck", "veal", "mutton",
                     # Offal and the bare word, matching Diet.meatWords in the
                     # iOS app: without them "Liver and Onions" was a
                     # vegetarian dish wearing the dietary screen's own "not
                     # vegetarian" badge.
                     "liver", "kidney", "meat",
                     # Cured. Without these a brie wrapped in prosciutto was
                     # baking rather than pork.
                     "prosciutto", "pancetta", "salami", "chorizo", "speck",
                     "capicola", "coppa", "bresaola", "pastrami", "pepperoni",
                     "guanciale", "lardon", "andouille", "kielbasa"}
_VEGAN_BLOCKERS = {"milk", "cream", "butter", "cheese", "egg", "yogurt", "yoghurt",
                   "honey", "gelatin", "whey", "casein", "lard", "bacon", "pancetta"}

# Birds and game that have no bucket of their own. Without these, a turkey
# casserole fell past every protein rule, hit the dairy test, and was filed
# as Vegetarian.
_POULTRY_OTHER = {"turkey", "duck", "goose", "poultry", "quail", "pheasant"}
_GAME = {"venison", "rabbit", "hare", "bison", "boar", "elk", "goat"}

# Words that make a `_GAME` hit a false positive. "Goat" is the whole reason
# this exists: goat's cheese and goat's milk are dairy, and without this a roast
# aubergine with goat's cheese was classified as a game dish.
_GAME_FALSE_FRIENDS = {"goat cheese", "goats cheese", "goat's cheese",
                       "goat milk", "goats milk", "goat's milk",
                       "goat butter", "goat yogurt", "goat curd"}

# Plant foods that carry a dairy word, and would otherwise make a vegan dish
# vegetarian. Same idea as `_GAME_FALSE_FRIENDS` one list up: a coconut milk
# curry is vegan, and "milk" matching inside "coconut milk" said otherwise.
# `VEGAN_FALSE_FRIENDS` in server/worker/src/index.js and
# `GroceryAisle.falseFriends` in the iOS app are the same list; the three
# classifiers have to agree.
_VEGAN_FALSE_FRIENDS = {"coconut milk", "coconut cream", "coconut butter",
                        "coconut yogurt", "coconut yoghurt", "almond milk",
                        "almond butter", "soy milk", "soya milk", "oat milk",
                        "rice milk", "cashew milk", "cashew butter",
                        "hemp milk", "peanut butter", "nut butter",
                        "seed butter", "cocoa butter", "shea butter",
                        "milk thistle", "cream of tartar",
                        "buttermilk substitute", "butternut", "butterhead",
                        "vegan butter", "vegan cheese", "vegan cream",
                        "plant milk", "nutritional yeast"}

# Animal-derived ingredients that are not what the dish is *about*, but which
# do rule out the vegetarian labels. A lard biscuit is not a vegetarian recipe
# and it is not a pork recipe either — it is baking, and this list is what stops
# it being called the first one. Mirrors `Diet.meatWords` in the iOS app, which
# is what the *user-facing* dietary screen already used; only the corpus
# classifier disagreed.
# A tuple, not a set, and in the Worker's exact array order. The blanking loop
# below replaces these phrases in sequence, and for overlapping phrases the
# order decides the category: "chicken stock cube" is Side when "chicken stock"
# is blanked first and Chicken when "stock cube" is. Set iteration order varies
# per interpreter run under hash randomization, so the same corpus classified
# differently between reseeds — and randomly disagreed with the JS twin.
_NON_VEGETARIAN_TRACE = ("lard", "suet", "tallow", "dripping", "gelatin",
                         "gelatine", "isinglass", "rennet",
                         "anchovy", "fish sauce", "worcestershire",
                         "chicken stock", "beef stock", "chicken broth",
                         "beef broth", "bone broth", "meat stock", "bacon fat",
                         "chicken bouillon", "beef bouillon", "chicken cube",
                         "beef cube", "stock cube", "bouillon cube",
                         "chicken powder", "chicken seasoning", "chicken base",
                         "beef base", "oyster sauce", "shrimp paste", "lard oil")


def _has(text: str, words) -> bool:
    """Whole-word containment test.

    A plain ``in`` check is wrong here in ways that reach the user: "graham
    cracker" contains "ham" and files dessert recipes under Pork, and
    "beefsteak tomato" reads as beef. Matching on word boundaries (with an
    optional plural) keeps multi-word keys like "bay leaf" working while
    stopping substrings.
    """
    if not text:
        return False
    for w in words:
        if re.search(r"(?<![a-z])" + re.escape(w) + r"(?:s|es)?(?![a-z])", text):
            return True
    return False


def classify(name: str, ingredients: list[str] | None = None) -> str:
    """Return a browse category for a recipe.

    Args:
        name: Recipe title.
        ingredients: Optional list of ingredient name strings. When present it
            is authoritative: a title is a claim, an ingredient list is evidence.

    Returns:
        One of ``CATEGORIES``. Defaults to ``"Starter"`` when nothing matches.
    """
    n = name.lower()
    for friend in _GAME_FALSE_FRIENDS:
        n = n.replace(friend, " ")
    ing_text = " ".join(i.lower() for i in (ingredients or []))

    # Stock, broth and fish sauce carry the animal's name but are not the dish's
    # protein. Blanked before the protein tests run, or "Italian Bean Soup" made
    # with chicken stock is filed under Chicken. They are still visible to the
    # `_NON_VEGETARIAN_TRACE` test below, which is the one that should see them.
    flesh_text = ing_text
    for trace in _NON_VEGETARIAN_TRACE:
        flesh_text = flesh_text.replace(trace, " ")
    for friend in _GAME_FALSE_FRIENDS:
        flesh_text = flesh_text.replace(friend, " ")

    # The same text again with the plant foods that carry a dairy word taken
    # out, for the `_VEGAN_BLOCKERS` test only. `ing_text` stays intact for
    # everything else, which is why this is a third string.
    dairy_text = ing_text
    for friend in _VEGAN_FALSE_FRIENDS:
        dairy_text = dairy_text.replace(friend, " ")

    veg_hint = _has(n, _VEGETARIAN_HINT)

    def meat_in_ingredients() -> bool:
        """Actual flesh — something the dish could be *about*."""
        return (
            _has(flesh_text, _MEAT_INGREDIENTS)
            or _has(flesh_text, _POULTRY_OTHER)
            or _has(flesh_text, _GAME)
            or _has(flesh_text, _SEAFOOD)
        )

    # 1. Breakfast and the unmistakably sweet, before anything else.
    if _has(n, _BREAKFAST):
        return "Breakfast"
    if _has(n, _DESSERT_STRONG):
        return "Dessert"

    # 2. Protein in the title. The strongest signal there is about a main dish.
    if _has(n, _CHICKEN) or _has(n, _POULTRY_OTHER):
        return "Chicken"
    if _has(n, _BEEF) or _has(n, _GAME):
        return "Beef"
    if _has(n, _PORK):
        return "Pork"
    if _has(n, _LAMB):
        return "Lamb"
    if _has(n, _SEAFOOD):
        return "Seafood"
    if _has(n, _PASTA):
        return "Pasta"

    # 3. The sweet-or-savoury words, now that no protein has claimed them.
    if _has(n, _DESSERT_WEAK) and not _has(n, _SAVOURY_GUARD):
        return "Dessert"

    # A vegan-sounding title is believed only when the ingredient list does not
    # contradict it. "Tofu Curry" made with fish sauce is not a vegan dish, and
    # answering the category off the title alone is the same mistake that once
    # filed lard biscuits as vegetarian: a claim accepted without establishing
    # the negative. With no ingredients there is nothing to check it against,
    # and the title is the only evidence there is. The Worker's own copy in
    # server/worker/src/index.js guards this rule the same way.
    if _has(n, _VEGAN) and not (
        ingredients
        and (
            _has(dairy_text, _VEGAN_BLOCKERS)
            or _has(ing_text, _NON_VEGETARIAN_TRACE)
            or meat_in_ingredients()
        )
    ):
        return "Vegan"

    # 4. A vegetarian-sounding title. Believed only when there is no ingredient
    #    list to check it against — otherwise fall through and let the list
    #    speak, which is what stops a venison stew being vegetarian.
    if veg_hint and not ingredients:
        return "Vegetarian"

    # Meat, not merely animal-derived. A loaf with beef in it is about the beef;
    # a biscuit shortened with lard is still a biscuit, and demoting it on the
    # fat was how "Beaten Biscuit" stopped being baking.
    baking_title = _has(n, _BAKING)
    if baking_title and not (ingredients and meat_in_ingredients()):
        return "Baking"
    if not baking_title:
        if _has(n, _SIDE):
            return "Side"
        if _has(n, _STARTER):
            return "Starter"
    # A baked thing with meat in it falls through on purpose: the ingredient
    # rules below name the protein, so "Cheddarburger Loaf" reads as Beef rather
    # than being swept into Side.

    # 5. Ingredient-based classification.
    if ingredients:
        if _has(flesh_text, {"chicken", "hen"}) or _has(flesh_text, _POULTRY_OTHER):
            return "Chicken"
        # Lamb and pork before beef: "mince" on its own reads as beef, but
        # "lamb mince" is lamb, and checking the generic word first turned every
        # shepherd's pie into a beef dish.
        if _has(flesh_text, {"lamb", "mutton"}):
            return "Lamb"
        if _has(flesh_text, {"pork", "bacon", "ham", "sausage", "prosciutto",
                             "pancetta", "salami", "chorizo", "speck", "coppa",
                             "pepperoni", "guanciale", "lardon", "kielbasa"}):
            return "Pork"
        # Generic offal and bare "meat" read as beef; species-qualified offal
        # ("chicken liver", "lamb's kidney") was claimed by the checks above.
        if _has(flesh_text, {"beef", "steak", "veal", "mince",
                             "meat", "liver", "kidney"}) or _has(flesh_text, _GAME):
            return "Beef"
        if _has(flesh_text, _SEAFOOD):
            return "Seafood"
        if _has(ing_text, _PASTA):
            return "Pasta"

        # Everything animal-derived is settled *before* the vegetarian branch.
        #
        # This ordering is the whole fix. The old code asked "does it contain
        # dairy or egg?" and answered "Vegetarian" — without ever having
        # established that it contains no meat. Every animal fat or setting
        # agent the protein rules miss (lard, suet, gelatin, dripping) therefore
        # produced a vegetarian recipe, and a vegetarian browsing that category
        # was handed lard biscuits and jellied fruit.
        # Not "Baking if it has flour" — flour thickens soups too, and that
        # heuristic filed French onion soup as baking. A baked thing has
        # already been caught by the title rule above.
        if _has(ing_text, _NON_VEGETARIAN_TRACE):
            return "Side"

        # Soy protein says the dish is plant-based, not that it is vegan: a tofu
        # curry finished with butter is vegetarian. Same guard as the title rule
        # above, and needed in both places — the title rule sends "Tofu Curry"
        # here rather than answering it, so a check in only one of them leaves
        # the case open.
        if _has(ing_text, {"tofu", "tempeh", "seitan"}):
            return "Vegetarian" if _has(dairy_text, _VEGAN_BLOCKERS) else "Vegan"

        # Meatless, and nothing else has claimed it.
        #
        # This is where the old classifier went wrong at scale, so it is worth
        # being explicit about why it is safe *now*: everything that made the
        # old "Vegetarian" bucket meaningless has already been taken by an
        # earlier rule. Cakes went to Dessert, bread went to Baking, sauces and
        # pickles and preserves went to Side on their titles, and anything
        # carrying lard, stock or gelatin was sent to Side above. What reaches
        # here really is a meatless dish, so it gets a meatless label.
        return "Vegetarian" if _has(dairy_text, _VEGAN_BLOCKERS) else "Vegan"

    return "Starter"


if __name__ == "__main__":
    # Self-test: python3 scripts/recipe_category.py
    CASES = [
        # (name, ingredients, expected)
        ("Ham and Cheese Bake", ["ham", "cheese", "eggs"], "Pork"),
        ("Grilled Chicken", ["chicken breast", "olive oil"], "Chicken"),
        ("Shrimp Scampi", ["shrimp", "garlic", "butter"], "Seafood"),
        ("Bacon Wrapped Dates", ["bacon", "dates"], "Pork"),
        ("Spaghetti Bolognese", ["spaghetti", "beef mince"], "Pasta"),
        ("Lamb Korma", ["lamb", "yogurt"], "Lamb"),
        ("Blueberry Pancakes", ["flour", "blueberries", "milk"], "Breakfast"),

        # Sweet things are desserts, not "vegetarian dishes containing butter".
        # 28,472 recipes were filed the second way.
        ("Reeses Cups(Candy)", ["graham cracker crumbs", "peanut butter"], "Dessert"),
        ("Chocolate Fudge Cake", ["flour", "butter", "eggs", "cocoa"], "Dessert"),
        ("Lemon Meringue Pie", ["eggs", "sugar", "lemon"], "Dessert"),
        ("Vanilla Ice Cream", ["cream", "sugar", "vanilla"], "Dessert"),

        # Bread is its own thing, and comes after the proteins so a sausage
        # roll still reads as pork.
        ("Amish Friendship Bread", ["flour", "sugar", "milk"], "Baking"),
        ("Buttermilk Biscuits", ["flour", "buttermilk", "butter"], "Baking"),
        ("Sausage Rolls", ["sausage meat", "puff pastry"], "Pork"),

        # The mis-shelving this rewrite exists for: animal-derived ingredients
        # that no protein rule catches must never produce "Vegetarian".
        ("Beaten Biscuit", ["flour", "sweet lard", "milk"], "Baking"),
        ("Apple Jelly", ["apples", "sugar", "leaf gelatine"], "Side"),
        ("Grandma's Casserole", ["turkey", "cream of mushroom soup"], "Chicken"),
        ("Hunter's Stew", ["venison", "onion", "butter"], "Beef"),

        # And the genuine vegetarian/vegan split still works.
        ("Creamy Mushroom Bake", ["mushrooms", "cream", "butter"], "Vegetarian"),
        ("Chickpea Stew", ["chickpeas", "tomato", "onion"], "Vegan"),

        # A vegan-sounding *title* over an ingredient list that contradicts it.
        # None of these reached the ingredient rules before, because the title
        # rule answered "Vegan" first — and the Python twin kept answering it
        # after the Worker had stopped, which is the drift the parity check is
        # meant to catch and did not.
        ("Vegan Bowl", ["ground chicken", "tomato", "beans"], "Chicken"),
        ("Tofu Stew", ["beef mince", "carrot"], "Beef"),
        ("Seitan Salad", ["prawn", "rocket"], "Seafood"),
        ("Plant-based Dinner", ["salmon", "dill"], "Seafood"),
        ("Tofu Curry", ["tofu", "fish sauce", "rice"], "Side"),
        ("Tofu Curry", ["tofu", "butter", "onion"], "Vegetarian"),
        ("Tempeh Salad", ["tempeh", "cheese", "lettuce"], "Vegetarian"),
        # Still vegan when nothing contradicts it, title or ingredients.
        ("Tofu Curry", ["tofu", "coconut milk", "rice"], "Vegan"),
        ("Vegan Chili", ["beans", "tomato", "cumin"], "Vegan"),
        ("Vegan Brownies", [], "Dessert"),

        # Words the Python and JS twins have already drifted on once: the
        # original 20 cases avoided every one of them, so the parity check
        # passed while "Crawfish Etouffee" was a vegetarian dish in the Worker.
        ("Crawfish Etouffee", ["crawfish", "butter", "flour"], "Seafood"),
        ("Smelt Fry", ["smelt", "flour", "oil"], "Seafood"),
        ("Eggs Benedict", ["eggs", "ham", "english muffin"], "Breakfast"),
        ("Scrambled Eggs on Toast", ["eggs", "butter", "toast"], "Breakfast"),
        ("Rooster Stew", ["rooster", "onion", "butter"], "Chicken"),
        ("Burger Patty Melt", ["ground beef", "cheese", "bread"], "Beef"),
        ("Finger Food Platter", ["cheese", "crackers", "grapes"], "Starter"),

        # Overlapping trace phrases must blank in one fixed order — "chicken
        # stock" before "stock cube", the Worker's order — or this is Chicken
        # on some interpreter runs and Side on others.
        ("Weeknight Rice", ["rice", "chicken stock cube", "butter"], "Side"),

        # Generic offal and bare "meat" are meat, as Diet.meatWords already
        # said; classifying them Vegetarian handed offal to vegetarians with a
        # "not vegetarian" badge on the very same screen.
        ("Liver and Onions", ["liver", "onion", "butter"], "Beef"),
        ("Devilled Kidneys", ["kidney", "butter", "toast"], "Beef"),
        ("Stuffed Peppers", ["minced meat", "rice", "onion", "butter"], "Beef"),
    ]
    failures = 0
    for name, ings, expected in CASES:
        got = classify(name, ings)
        ok = got == expected
        if not ok:
            failures += 1
        print(f"{'ok ' if ok else 'FAIL'} {name:<28} -> {got:<12} (expected {expected})")
    # Graham must never read as ham, in either the title or the ingredients.
    assert not _has("graham cracker crumbs", ["ham"]), "graham must not match ham"
    assert _has("smoked ham hock", ["ham"]), "ham must still match"
    assert not _has("beefsteak tomato", ["beef"]), "beefsteak must not match beef"
    # A recipe is never labelled vegetarian on the strength of its dairy alone
    # while an animal-derived ingredient is sitting in the list.
    for animal in ("lard", "suet", "gelatin", "turkey", "duck", "venison"):
        got = classify("Something Or Other", [animal, "butter", "milk"])
        assert got not in ("Vegetarian", "Vegan"), f"{animal} classified as {got}"
    print(f"\n{len(CASES) - failures}/{len(CASES)} passed")

    # Hand the same cases to the JavaScript twin, which has to agree.
    import json as _json
    import pathlib as _pathlib
    out = _pathlib.Path("/tmp/recipe_category_cases.json")
    out.write_text(_json.dumps([[n, i, classify(n, i)] for n, i, _ in CASES]))
    print(f"wrote {out} for scripts/check_classifier_parity.mjs")
    raise SystemExit(1 if failures else 0)
