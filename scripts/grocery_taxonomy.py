#!/usr/bin/env python3
"""The grocery category tree and the canonical item list.

Shared by `load_openfoodfacts.py` and `build_grocery_embeddings.py`, and
mirrored on the phone by `GroceryAisle` — the aisle slugs here are that
enum's cases, spelt the same, so an item's aisle survives the round trip
into the app without a translation table.

Two levels:

    aisle       how you walk a shop      produce, dairy-eggs, pantry
    section     what shelf you stop at   milk, yoghurt, pasta-sauce

A canonical item is what a shopper *calls* the food, brand-free: "whole
milk", not "Horizon Organic Whole Milk 1 gal". Real packages live in
`grocery_products` and point at one of these.

The keyword lists do double duty. They classify an Open Food Facts product
into a section, and they are the text the item's embedding is built from,
which is why they carry the abbreviations a till receipt prints ("whl
mlk") as well as the regional names ("courgette" / "zucchini").
"""
from __future__ import annotations

# aisle slug -> (title, SF Symbol, sort). The slugs match GroceryAisle in
# Sources/Pantry/Models/GroceryAisle.swift.
AISLES: dict[str, tuple[str, str, int]] = {
    "produce": ("Produce", "carrot.fill", 0),
    "meatSeafood": ("Meat & Seafood", "fish.fill", 1),
    "dairyEggs": ("Dairy & Eggs", "refrigerator.fill", 2),
    "bakery": ("Bakery", "birthday.cake.fill", 3),
    "pantry": ("Pantry", "cabinet.fill", 4),
    "frozen": ("Frozen", "snowflake", 5),
    "spices": ("Spices & Seasoning", "leaf.fill", 6),
    "beverages": ("Beverages", "cup.and.saucer.fill", 7),
    "other": ("Other", "bag.fill", 8),
}

# section slug -> (title, aisle, keywords). Keywords are lowercase, comma
# free, and matched as whole words against a product's name and its Open
# Food Facts categories.
SECTIONS: dict[str, tuple[str, str, tuple[str, ...]]] = {
    # --- produce ---
    "fresh-vegetables": ("Fresh vegetables", "produce", (
        "vegetable", "veg", "salad", "lettuce", "spinach", "kale", "broccoli", "cauliflower",
        "carrot", "potato", "onion", "garlic", "tomato", "cucumber", "pepper", "courgette",
        "zucchini", "aubergine", "eggplant", "mushroom", "celery", "leek", "cabbage",
        "green bean", "pea", "sweetcorn", "beetroot", "radish", "asparagus", "squash")),
    "fresh-fruit": ("Fresh fruit", "produce", (
        "fruit", "apple", "banana", "orange", "lemon", "lime", "grape", "strawberry",
        "blueberry", "raspberry", "melon", "watermelon", "pineapple", "mango", "peach",
        "pear", "plum", "cherry", "kiwi", "avocado", "grapefruit", "pomegranate")),
    "fresh-herbs": ("Fresh herbs", "produce", (
        "fresh herb", "basil", "coriander", "cilantro", "parsley", "mint", "dill",
        "rosemary", "thyme", "sage", "chive", "tarragon")),
    # --- meat and seafood ---
    "poultry": ("Poultry", "meatSeafood", (
        "chicken", "turkey", "duck", "poultry", "chicken breast", "chicken thigh", "chkn")),
    "beef": ("Beef", "meatSeafood", (
        # Not bare "mince" or "steak". Both name a cut of anything, and the
        # longest-match rule made them win: "Lamb Mince" scored "mince"(5)
        # over "lamb"(4) and was filed as beef, and "Tuna Steak" beat "tuna"
        # the same way.
        "beef", "ground beef", "beef mince", "minced beef", "beef steak", "braising steak",
        "stewing beef", "brisket", "sirloin", "ribeye", "chuck", "short rib", "rump")),
    "pork": ("Pork", "meatSeafood", (
        # The cured meats moved to `deli-meat`, which is where their canonical
        # items are. Left here they sent "Sliced Ham" to a section holding
        # nothing but raw cuts, so it matched no item and attached to none.
        "pork", "bacon", "sausage", "gammon")),
    "lamb": ("Lamb", "meatSeafood", ("lamb", "mutton", "hogget")),
    "fish": ("Fish", "meatSeafood", (
        "fish", "salmon", "tuna", "cod", "haddock", "mackerel", "sardine", "anchovy",
        "tilapia", "trout", "sea bass", "pollock")),
    "shellfish": ("Shellfish", "meatSeafood", (
        "shrimp", "prawn", "crab", "lobster", "mussel", "clam", "scallop", "oyster", "squid")),
    "deli-meat": ("Deli", "meatSeafood", (
        "deli", "salami", "pastrami", "cold cut", "pate", "ham", "chorizo",
        "pancetta", "prosciutto", "pepperoni", "mortadella", "bresaola", "charcuterie")),
    # --- dairy and eggs ---
    "milk": ("Milk", "dairyEggs", (
        "milk", "whole milk", "skim milk", "semi skimmed", "full fat milk", "oat milk",
        "almond milk", "soy milk", "soya milk", "coconut milk drink", "whl mlk", "mlk")),
    "cheese": ("Cheese", "dairyEggs", (
        "cheese", "cheddar", "mozzarella", "parmesan", "feta", "brie", "gouda", "halloumi",
        "cream cheese", "ricotta", "mascarpone", "chz")),
    "yoghurt": ("Yoghurt", "dairyEggs", (
        "yogurt", "yoghurt", "greek yogurt", "skyr", "kefir", "fromage frais")),
    "butter-spreads": ("Butter & spreads", "dairyEggs", (
        "butter", "margarine", "spread", "ghee", "buttr")),
    "cream": ("Cream", "dairyEggs", (
        "cream", "double cream", "single cream", "heavy cream", "whipping cream",
        "sour cream", "creme fraiche", "half and half")),
    "eggs": ("Eggs", "dairyEggs", ("egg", "eggs", "free range egg", "egg white")),
    # --- bakery ---
    "bread": ("Bread", "bakery", (
        "bread", "loaf", "sourdough", "baguette", "ciabatta", "pitta", "pita", "naan",
        "tortilla", "wrap", "roll", "bun", "bagel", "brioche", "focaccia")),
    "pastries": ("Pastries & cakes", "bakery", (
        "cake", "muffin", "croissant", "pastry", "doughnut", "donut", "brownie", "scone",
        "pain au chocolat", "cookie", "biscuit")),
    # --- pantry ---
    "pasta-rice-grains": ("Pasta, rice & grains", "pantry", (
        "pasta", "spaghetti", "penne", "macaroni", "fusilli", "linguine", "tagliatelle",
        "lasagne", "lasagna", "noodle", "rice", "basmati", "jasmine rice", "risotto",
        "couscous", "quinoa", "bulgur", "barley", "polenta", "oats", "oatmeal")),
    "canned-vegetables": ("Canned vegetables", "pantry", (
        "canned tomato", "chopped tomato", "passata", "tinned tomato", "canned corn",
        "canned bean", "baked bean", "chickpea", "kidney bean", "black bean", "lentil",
        "canned pea", "tinned")),
    "canned-fish": ("Canned fish", "pantry", (
        "canned tuna", "tinned tuna", "canned salmon", "sardines in", "anchovies in")),
    "pasta-sauce": ("Pasta & cooking sauces", "pantry", (
        "pasta sauce", "marinara", "bolognese", "pesto", "arrabbiata", "curry sauce",
        "cooking sauce", "stir fry sauce")),
    # Not "tomato sauce": that is what a thing is packed in, not what it is.
    # At 12 characters it beat "baked bean"(10) and filed a tin of beans as
    # a pasta sauce.
    "condiments": ("Condiments", "pantry", (
        "ketchup", "mustard", "mayonnaise", "mayo", "relish", "bbq sauce", "hot sauce",
        "soy sauce", "fish sauce", "worcestershire", "sriracha", "vinegar", "salad dressing",
        "hummus", "tahini")),
    "oils": ("Oils", "pantry", (
        "olive oil", "vegetable oil", "sunflower oil", "rapeseed oil", "canola oil",
        "coconut oil", "sesame oil", "cooking oil", "evoo")),
    "baking": ("Baking", "pantry", (
        "flour", "plain flour", "self raising", "all purpose flour", "sugar", "caster sugar",
        "brown sugar", "icing sugar", "baking powder", "bicarbonate", "baking soda", "yeast",
        "cocoa", "chocolate chip", "vanilla extract", "cornflour", "cornstarch")),
    "spreads-jam": ("Spreads & jam", "pantry", (
        "jam", "marmalade", "honey", "peanut butter", "nut butter", "chocolate spread",
        "syrup", "maple syrup")),
    "stock-soup": ("Stock & soup", "pantry", (
        "stock", "broth", "bouillon", "stock cube", "soup", "consomme")),
    "snacks": ("Snacks", "pantry", (
        "crisp", "chip", "cracker", "popcorn", "pretzel", "nuts", "almond", "cashew",
        "peanut", "walnut", "trail mix", "dried fruit", "raisin", "granola bar", "cereal bar")),
    "cereal": ("Cereal", "pantry", (
        "cereal", "cornflake", "corn flake", "corn flakes", "muesli", "granola", "porridge",
        "bran flake", "bran flakes", "wheat bisk", "shredded wheat", "rice krispie")),
    "sweets": ("Sweets & chocolate", "pantry", (
        "chocolate bar", "candy", "sweets", "gummy", "toffee", "fudge", "marshmallow")),
    # --- frozen ---
    "frozen-vegetables": ("Frozen vegetables", "frozen", (
        "frozen pea", "frozen vegetable", "frozen sweetcorn", "frozen spinach", "frozen bean")),
    "frozen-meals": ("Frozen meals", "frozen", (
        "frozen pizza", "frozen meal", "ready meal", "frozen lasagne", "frozen curry")),
    "frozen-desserts": ("Ice cream & frozen desserts", "frozen", (
        "ice cream", "gelato", "sorbet", "frozen yogurt", "ice lolly", "popsicle")),
    "frozen-potato": ("Frozen potato", "frozen", (
        "chips frozen", "french fries", "hash brown", "potato waffle", "frozen roast potato")),
    # --- spices ---
    "spices-dried": ("Spices", "spices", (
        "salt", "pepper", "black pepper", "paprika", "cumin", "coriander seed", "turmeric",
        "cinnamon", "nutmeg", "chilli powder", "chili powder", "curry powder", "garam masala",
        "oregano", "dried basil", "bay leaf", "cardamom", "clove", "ginger ground", "seasoning")),
    # --- beverages ---
    "coffee-tea": ("Coffee & tea", "beverages", (
        "coffee", "espresso", "instant coffee", "coffee bean", "tea", "green tea", "herbal tea")),
    "juice": ("Juice", "beverages", (
        "juice", "orange juice", "apple juice", "smoothie", "cordial", "squash drink")),
    "soft-drinks": ("Soft drinks", "beverages", (
        "cola", "lemonade", "soda", "fizzy drink", "sparkling water", "tonic", "energy drink")),
    "water": ("Water", "beverages", ("water", "mineral water", "still water", "spring water")),
    "alcohol": ("Beer, wine & spirits", "beverages", (
        "beer", "lager", "ale", "cider", "wine", "prosecco", "champagne", "vodka", "gin",
        "whisky", "whiskey", "rum", "brandy")),
    # --- other ---
    "household": ("Household", "other", (
        "washing", "detergent", "cleaner", "bleach", "kitchen roll", "toilet",
        "bin bag", "foil", "cling film", "sponge")),
    "baby": ("Baby", "other", ("baby food", "infant", "formula milk", "nappy", "diaper")),
    "pet": ("Pet", "other", ("dog food", "cat food", "pet food", "cat litter")),
}

# Canonical items, as (slug, name, section, extra keywords).
#
# These are the rows a pantry stores and a recipe joins to, so the list is
# what a person cooks with rather than everything a shop sells. It is seeded
# by hand for the common core and then grown from the recipe corpus's own
# ingredient vocabulary by `load_openfoodfacts.py --from-corpus`.
CORE_ITEMS: list[tuple[str, str, str, str]] = [
    ("whole-milk", "whole milk", "milk", "full fat milk,vitamin d milk,whl mlk,homo milk"),
    ("semi-skimmed-milk", "semi-skimmed milk", "milk", "2% milk,reduced fat milk,two percent milk"),
    ("skim-milk", "skim milk", "milk", "skimmed milk,fat free milk,nonfat milk,skm mlk"),
    ("oat-milk", "oat milk", "milk", "oat drink,oatly"),
    ("almond-milk", "almond milk", "milk", "almond drink"),
    ("butter", "butter", "butter-spreads", "salted butter,unsalted butter,buttr"),
    ("cheddar-cheese", "cheddar cheese", "cheese", "mature cheddar,sharp cheddar,ched"),
    ("mozzarella", "mozzarella", "cheese", "fresh mozzarella,pizza cheese"),
    ("parmesan", "parmesan", "cheese", "parmigiano,parmigiano reggiano,grated parmesan"),
    ("cream-cheese", "cream cheese", "cheese", "soft cheese,philadelphia"),
    ("greek-yogurt", "greek yogurt", "yoghurt", "greek yoghurt,strained yogurt"),
    ("natural-yogurt", "natural yogurt", "yoghurt", "plain yogurt,plain yoghurt"),
    ("double-cream", "double cream", "cream", "heavy cream,whipping cream"),
    ("sour-cream", "sour cream", "cream", "soured cream"),
    ("eggs", "eggs", "eggs", "large eggs,free range eggs,dozen eggs,egg"),
    ("chicken-breast", "chicken breast", "poultry", "boneless skinless chicken,bnls sknls chkn brst"),
    ("chicken-thigh", "chicken thighs", "poultry", "chicken thigh"),
    ("whole-chicken", "whole chicken", "poultry", "roasting chicken,fryer chicken"),
    ("ground-beef", "ground beef", "beef", "beef mince,minced beef,hamburger meat"),
    ("beef-steak", "beef steak", "beef", "sirloin,ribeye,rump steak"),
    ("bacon", "bacon", "pork", "streaky bacon,back bacon,rashers"),
    ("pork-sausages", "pork sausages", "pork", "sausages,bangers,breakfast sausage"),
    ("salmon-fillet", "salmon fillet", "fish", "salmon,fresh salmon"),
    ("canned-tuna", "canned tuna", "canned-fish", "tinned tuna,tuna chunks,tuna in water"),
    ("prawns", "prawns", "shellfish", "shrimp,king prawns"),
    ("onion", "onion", "fresh-vegetables", "onions,brown onion,yellow onion"),
    ("garlic", "garlic", "fresh-vegetables", "garlic bulb,garlic clove,cloves of garlic"),
    ("tomato", "tomato", "fresh-vegetables", "tomatoes,vine tomatoes,fresh tomato"),
    ("potato", "potato", "fresh-vegetables", "potatoes,baking potato,maris piper,russet"),
    ("carrot", "carrot", "fresh-vegetables", "carrots"),
    ("bell-pepper", "bell pepper", "fresh-vegetables", "capsicum,red pepper,sweet pepper"),
    ("broccoli", "broccoli", "fresh-vegetables", "broccoli florets"),
    ("spinach", "spinach", "fresh-vegetables", "baby spinach,fresh spinach"),
    ("mushroom", "mushrooms", "fresh-vegetables", "chestnut mushrooms,button mushrooms"),
    ("courgette", "courgette", "fresh-vegetables", "zucchini"),
    ("aubergine", "aubergine", "fresh-vegetables", "eggplant"),
    ("lemon", "lemon", "fresh-fruit", "lemons,fresh lemon"),
    ("lime", "lime", "fresh-fruit", "limes"),
    ("apple", "apple", "fresh-fruit", "apples,gala,granny smith"),
    ("banana", "banana", "fresh-fruit", "bananas"),
    ("avocado", "avocado", "fresh-fruit", "avocados,hass avocado"),
    ("fresh-basil", "fresh basil", "fresh-herbs", "basil leaves"),
    ("fresh-coriander", "fresh coriander", "fresh-herbs", "cilantro,fresh cilantro"),
    ("fresh-parsley", "fresh parsley", "fresh-herbs", "flat leaf parsley"),
    ("bread", "bread", "bread", "sliced bread,white bread,wholemeal bread,loaf"),
    ("tortilla-wraps", "tortilla wraps", "bread", "tortillas,flour tortilla,wraps"),
    ("spaghetti", "spaghetti", "pasta-rice-grains", "spaghetti pasta"),
    ("penne", "penne", "pasta-rice-grains", "penne pasta,rigatoni"),
    ("rice", "rice", "pasta-rice-grains", "long grain rice,white rice"),
    ("basmati-rice", "basmati rice", "pasta-rice-grains", "basmati"),
    ("rolled-oats", "rolled oats", "pasta-rice-grains", "porridge oats,oatmeal,old fashioned oats"),
    ("chopped-tomatoes", "chopped tomatoes", "canned-vegetables", "canned tomatoes,tinned tomatoes,diced tomatoes"),
    ("passata", "passata", "canned-vegetables", "sieved tomatoes,tomato puree sauce"),
    ("chickpeas", "chickpeas", "canned-vegetables", "garbanzo beans,canned chickpeas"),
    ("black-beans", "black beans", "canned-vegetables", "canned black beans"),
    ("kidney-beans", "kidney beans", "canned-vegetables", "red kidney beans"),
    ("red-lentils", "red lentils", "canned-vegetables", "split red lentils,masoor dal"),
    ("coconut-milk", "coconut milk", "canned-vegetables", "canned coconut milk,tinned coconut milk"),
    ("marinara-sauce", "marinara sauce", "pasta-sauce", "pasta sauce,tomato pasta sauce,red sauce"),
    ("pesto", "pesto", "pasta-sauce", "basil pesto,green pesto"),
    ("ketchup", "ketchup", "condiments", "tomato ketchup,catsup"),
    ("mayonnaise", "mayonnaise", "condiments", "mayo,real mayonnaise"),
    ("mustard", "mustard", "condiments", "dijon mustard,wholegrain mustard,english mustard"),
    ("soy-sauce", "soy sauce", "condiments", "light soy sauce,dark soy sauce,shoyu"),
    ("hot-sauce", "hot sauce", "condiments", "sriracha,tabasco,chilli sauce"),
    ("olive-oil", "olive oil", "oils", "extra virgin olive oil,evoo"),
    ("vegetable-oil", "vegetable oil", "oils", "sunflower oil,rapeseed oil,canola oil"),
    ("plain-flour", "plain flour", "baking", "all purpose flour,ap flour"),
    ("self-raising-flour", "self-raising flour", "baking", "self rising flour"),
    ("caster-sugar", "caster sugar", "baking", "superfine sugar,granulated sugar,white sugar"),
    ("brown-sugar", "brown sugar", "baking", "light brown sugar,demerara,muscovado"),
    ("baking-powder", "baking powder", "baking", "raising agent"),
    ("cocoa-powder", "cocoa powder", "baking", "unsweetened cocoa,cacao powder"),
    ("vanilla-extract", "vanilla extract", "baking", "vanilla essence"),
    ("honey", "honey", "spreads-jam", "runny honey,clear honey"),
    ("peanut-butter", "peanut butter", "spreads-jam", "smooth peanut butter,crunchy peanut butter,pnut butter"),
    ("strawberry-jam", "strawberry jam", "spreads-jam", "strawberry preserve"),
    ("chicken-stock", "chicken stock", "stock-soup", "chicken broth,chicken bouillon,chkn brth"),
    ("vegetable-stock", "vegetable stock", "stock-soup", "vegetable broth,veg stock"),
    ("salt", "salt", "spices-dried", "table salt,sea salt,kosher salt"),
    ("black-pepper", "black pepper", "spices-dried", "ground black pepper,peppercorns"),
    ("paprika", "paprika", "spices-dried", "smoked paprika,sweet paprika"),
    ("ground-cumin", "ground cumin", "spices-dried", "cumin,jeera"),
    ("ground-turmeric", "ground turmeric", "spices-dried", "turmeric,haldi"),
    ("cinnamon", "cinnamon", "spices-dried", "ground cinnamon"),
    ("chilli-flakes", "chilli flakes", "spices-dried", "red pepper flakes,crushed chillies"),
    ("dried-oregano", "dried oregano", "spices-dried", "oregano"),
    ("coffee", "coffee", "coffee-tea", "ground coffee,coffee beans,instant coffee"),
    ("tea-bags", "tea bags", "coffee-tea", "black tea,breakfast tea"),
    ("orange-juice", "orange juice", "juice", "oj,fresh orange juice"),
    ("cola", "cola", "soft-drinks", "coke,pepsi,soda"),
    ("sparkling-water", "sparkling water", "water", "fizzy water,soda water,seltzer"),
    ("still-water", "bottled water", "water", "mineral water,spring water"),
    ("frozen-peas", "frozen peas", "frozen-vegetables", "garden peas frozen"),
    ("ice-cream", "ice cream", "frozen-desserts", "vanilla ice cream"),
    ("cornflakes", "cornflakes", "cereal", "corn flakes"),
    ("granola", "granola", "cereal", "crunchy oat cereal"),
    ("tortilla-chips", "tortilla chips", "snacks", "corn chips,nachos"),
    ("potato-crisps", "potato crisps", "snacks", "potato chips,crisps"),

    # ---- grown catalogue -------------------------------------------------
    #
    # Everything above is the hand-seeded core. Everything below fills the
    # sections that had no canonical item at all — a product Open Food Facts
    # files under `lamb` or `household` used to attach to nothing, because
    # `item_for_product` only falls back to a section when that section holds
    # exactly one item — and deepens the sections that were too thin to tell
    # two products apart.
    # --- fresh vegetables ---
    ('cucumber', 'cucumber', 'fresh-vegetables', ''),
    ('celery', 'celery', 'fresh-vegetables', ''),
    ('lettuce', 'lettuce', 'fresh-vegetables', 'round lettuce'),
    ('romaine-lettuce', 'romaine lettuce', 'fresh-vegetables', 'cos lettuce'),
    ('iceberg-lettuce', 'iceberg lettuce', 'fresh-vegetables', ''),
    ('kale', 'kale', 'fresh-vegetables', 'curly kale'),
    ('cabbage', 'cabbage', 'fresh-vegetables', 'white cabbage'),
    ('red-cabbage', 'red cabbage', 'fresh-vegetables', ''),
    ('cauliflower', 'cauliflower', 'fresh-vegetables', ''),
    ('green-beans', 'green beans', 'fresh-vegetables', 'french beans,string beans'),
    ('asparagus', 'asparagus', 'fresh-vegetables', ''),
    ('leek', 'leek', 'fresh-vegetables', 'leeks'),
    ('spring-onion', 'spring onion', 'fresh-vegetables', 'scallion,green onion'),
    ('shallot', 'shallot', 'fresh-vegetables', 'shallots'),
    ('sweet-potato', 'sweet potato', 'fresh-vegetables', 'yam'),
    ('butternut-squash', 'butternut squash', 'fresh-vegetables', ''),
    ('pumpkin', 'pumpkin', 'fresh-vegetables', ''),
    ('sweetcorn-on-the-cob', 'sweetcorn on the cob', 'fresh-vegetables', 'corn on the cob'),
    ('radish', 'radish', 'fresh-vegetables', 'radishes'),
    ('beetroot', 'beetroot', 'fresh-vegetables', 'beets,beet'),
    ('parsnip', 'parsnip', 'fresh-vegetables', 'parsnips'),
    ('turnip', 'turnip', 'fresh-vegetables', 'turnips'),
    ('brussels-sprouts', 'brussels sprouts', 'fresh-vegetables', 'sprouts'),
    ('pak-choi', 'pak choi', 'fresh-vegetables', 'bok choy'),
    ('rocket', 'rocket', 'fresh-vegetables', 'arugula'),
    ('mixed-salad', 'mixed salad', 'fresh-vegetables', 'salad bag,mixed leaves'),
    ('cherry-tomatoes', 'cherry tomatoes', 'fresh-vegetables', ''),
    ('red-onion', 'red onion', 'fresh-vegetables', ''),
    ('ginger', 'ginger', 'fresh-vegetables', 'fresh ginger,root ginger'),
    ('chilli-pepper', 'chilli pepper', 'fresh-vegetables', 'chili,fresh chilli,red chilli'),
    ('jalapeno', 'jalapeno', 'fresh-vegetables', 'jalapenos'),
    ('chestnut-mushrooms', 'chestnut mushrooms', 'fresh-vegetables', 'brown mushrooms'),
    ('portobello-mushrooms', 'portobello mushrooms', 'fresh-vegetables', 'field mushrooms'),
    ('butternut', 'butternut', 'fresh-vegetables', ''),
    ('fennel', 'fennel', 'fresh-vegetables', 'fennel bulb'),
    ('watercress', 'watercress', 'fresh-vegetables', ''),
    ('chard', 'chard', 'fresh-vegetables', 'swiss chard'),
    ('mangetout', 'mangetout', 'fresh-vegetables', 'snow peas'),
    ('sugar-snap-peas', 'sugar snap peas', 'fresh-vegetables', ''),
    ('artichoke', 'artichoke', 'fresh-vegetables', 'globe artichoke'),
    ('okra', 'okra', 'fresh-vegetables', 'ladies fingers'),
    # --- fresh fruit ---
    ('orange', 'orange', 'fresh-fruit', 'oranges'),
    ('grapefruit', 'grapefruit', 'fresh-fruit', ''),
    ('grapes', 'grapes', 'fresh-fruit', 'green grapes,red grapes'),
    ('strawberries', 'strawberries', 'fresh-fruit', 'strawberry'),
    ('blueberries', 'blueberries', 'fresh-fruit', 'blueberry'),
    ('raspberries', 'raspberries', 'fresh-fruit', 'raspberry'),
    ('blackberries', 'blackberries', 'fresh-fruit', 'blackberry'),
    ('pineapple', 'pineapple', 'fresh-fruit', ''),
    ('mango', 'mango', 'fresh-fruit', 'mangoes'),
    ('watermelon', 'watermelon', 'fresh-fruit', ''),
    ('cantaloupe-melon', 'cantaloupe melon', 'fresh-fruit', 'cantaloupe'),
    ('honeydew-melon', 'honeydew melon', 'fresh-fruit', 'honeydew'),
    ('peach', 'peach', 'fresh-fruit', 'peaches'),
    ('nectarine', 'nectarine', 'fresh-fruit', 'nectarines'),
    ('pear', 'pear', 'fresh-fruit', 'pears'),
    ('plum', 'plum', 'fresh-fruit', 'plums'),
    ('cherries', 'cherries', 'fresh-fruit', 'cherry'),
    ('kiwi', 'kiwi', 'fresh-fruit', 'kiwi fruit'),
    ('pomegranate', 'pomegranate', 'fresh-fruit', ''),
    ('clementine', 'clementine', 'fresh-fruit', 'clementines,satsuma,mandarin'),
    ('fig', 'fig', 'fresh-fruit', 'figs'),
    ('apricot', 'apricot', 'fresh-fruit', 'apricots'),
    ('papaya', 'papaya', 'fresh-fruit', ''),
    ('passion-fruit', 'passion fruit', 'fresh-fruit', ''),
    ('rhubarb', 'rhubarb', 'fresh-fruit', ''),
    ('cranberries', 'cranberries', 'fresh-fruit', 'cranberry'),
    ('dates', 'dates', 'fresh-fruit', 'medjool dates'),
    # --- fresh herbs ---
    ('fresh-mint', 'fresh mint', 'fresh-herbs', 'mint'),
    ('fresh-dill', 'fresh dill', 'fresh-herbs', 'dill'),
    ('fresh-rosemary', 'fresh rosemary', 'fresh-herbs', 'rosemary'),
    ('fresh-thyme', 'fresh thyme', 'fresh-herbs', 'thyme'),
    ('fresh-sage', 'fresh sage', 'fresh-herbs', 'sage'),
    ('fresh-chives', 'fresh chives', 'fresh-herbs', 'chives'),
    ('fresh-tarragon', 'fresh tarragon', 'fresh-herbs', 'tarragon'),
    ('lemongrass', 'lemongrass', 'fresh-herbs', ''),
    ('fresh-oregano', 'fresh oregano', 'fresh-herbs', ''),
    # --- poultry ---
    ('chicken-drumsticks', 'chicken drumsticks', 'poultry', 'drumsticks'),
    ('chicken-wings', 'chicken wings', 'poultry', 'wings'),
    ('chicken-mince', 'chicken mince', 'poultry', 'ground chicken'),
    ('turkey-breast', 'turkey breast', 'poultry', ''),
    ('turkey-mince', 'turkey mince', 'poultry', 'ground turkey'),
    ('whole-turkey', 'whole turkey', 'poultry', ''),
    ('duck-breast', 'duck breast', 'poultry', 'duck'),
    ('chicken-livers', 'chicken livers', 'poultry', 'chicken liver'),
    ('chicken-legs', 'chicken legs', 'poultry', ''),
    # --- beef ---
    ('stewing-beef', 'stewing beef', 'beef', 'braising steak,beef chunks'),
    ('beef-brisket', 'beef brisket', 'beef', 'brisket'),
    ('sirloin-steak', 'sirloin steak', 'beef', 'sirloin'),
    ('ribeye-steak', 'ribeye steak', 'beef', 'ribeye,rib eye'),
    ('beef-short-ribs', 'beef short ribs', 'beef', 'beef ribs'),
    ('beef-roasting-joint', 'beef roasting joint', 'beef', 'roast beef joint'),
    ('beef-mince', 'beef mince', 'beef', 'minced beef'),
    ('ox-cheek', 'ox cheek', 'beef', 'beef cheek'),
    # --- pork ---
    ('pork-chops', 'pork chops', 'pork', 'pork chop'),
    ('pork-loin', 'pork loin', 'pork', ''),
    ('pork-belly', 'pork belly', 'pork', ''),
    ('pork-mince', 'pork mince', 'pork', 'ground pork'),
    ('pork-ribs', 'pork ribs', 'pork', 'ribs,spare ribs'),
    ('pork-shoulder', 'pork shoulder', 'pork', 'pork butt'),
    ('gammon', 'gammon', 'pork', 'gammon joint'),
    # --- lamb ---
    ('lamb-chops', 'lamb chops', 'lamb', 'lamb chop'),
    ('lamb-mince', 'lamb mince', 'lamb', 'ground lamb,minced lamb'),
    ('leg-of-lamb', 'leg of lamb', 'lamb', 'lamb leg'),
    ('lamb-shoulder', 'lamb shoulder', 'lamb', ''),
    ('lamb-shank', 'lamb shank', 'lamb', 'lamb shanks'),
    ('rack-of-lamb', 'rack of lamb', 'lamb', ''),
    ('diced-lamb', 'diced lamb', 'lamb', 'lamb pieces'),
    # --- fish ---
    ('cod-fillet', 'cod fillet', 'fish', 'cod'),
    ('tuna-steak', 'tuna steak', 'fish', ''),
    ('haddock', 'haddock', 'fish', 'haddock fillet'),
    ('sea-bass', 'sea bass', 'fish', 'seabass'),
    ('mackerel', 'mackerel', 'fish', ''),
    ('trout', 'trout', 'fish', 'trout fillet'),
    ('tilapia', 'tilapia', 'fish', ''),
    ('halibut', 'halibut', 'fish', ''),
    ('smoked-salmon', 'smoked salmon', 'fish', 'lox'),
    ('smoked-haddock', 'smoked haddock', 'fish', ''),
    ('pollock', 'pollock', 'fish', ''),
    ('swordfish', 'swordfish', 'fish', ''),
    # --- shellfish ---
    ('crab', 'crab', 'shellfish', 'crab meat'),
    ('lobster', 'lobster', 'shellfish', ''),
    ('mussels', 'mussels', 'shellfish', ''),
    ('scallops', 'scallops', 'shellfish', ''),
    ('squid', 'squid', 'shellfish', 'calamari'),
    ('clams', 'clams', 'shellfish', ''),
    ('oysters', 'oysters', 'shellfish', ''),
    ('crayfish', 'crayfish', 'shellfish', 'langoustine'),
    # --- deli ---
    ('ham', 'ham', 'deli-meat', 'sliced ham,cooked ham'),
    ('salami', 'salami', 'deli-meat', ''),
    ('prosciutto', 'prosciutto', 'deli-meat', 'parma ham'),
    ('chorizo', 'chorizo', 'deli-meat', ''),
    ('pepperoni', 'pepperoni', 'deli-meat', ''),
    ('pastrami', 'pastrami', 'deli-meat', ''),
    ('sliced-turkey', 'sliced turkey', 'deli-meat', 'turkey slices'),
    ('corned-beef', 'corned beef', 'deli-meat', ''),
    ('mortadella', 'mortadella', 'deli-meat', ''),
    ('bresaola', 'bresaola', 'deli-meat', ''),
    ('pancetta', 'pancetta', 'deli-meat', ''),
    # --- milk ---
    ('soy-milk', 'soy milk', 'milk', 'soya milk,soy drink'),
    ('coconut-milk-drink', 'coconut milk drink', 'milk', 'coconut drink'),
    ('buttermilk', 'buttermilk', 'milk', ''),
    ('lactose-free-milk', 'lactose free milk', 'milk', 'lactofree'),
    ('cashew-milk', 'cashew milk', 'milk', ''),
    ('rice-milk', 'rice milk', 'milk', ''),
    ('goat-milk', 'goat milk', 'milk', 'goats milk'),
    # --- cheese ---
    ('feta', 'feta', 'cheese', 'feta cheese'),
    ('brie', 'brie', 'cheese', ''),
    ('blue-cheese', 'blue cheese', 'cheese', 'stilton,gorgonzola'),
    ('goat-cheese', 'goat cheese', 'cheese', 'goats cheese,chevre'),
    ('gouda', 'gouda', 'cheese', ''),
    ('swiss-cheese', 'swiss cheese', 'cheese', 'emmental'),
    ('ricotta', 'ricotta', 'cheese', 'ricotta cheese'),
    ('mascarpone', 'mascarpone', 'cheese', ''),
    ('halloumi', 'halloumi', 'cheese', ''),
    ('cottage-cheese', 'cottage cheese', 'cheese', ''),
    ('grated-cheese', 'grated cheese', 'cheese', 'shredded cheese'),
    ('camembert', 'camembert', 'cheese', ''),
    ('monterey-jack', 'monterey jack', 'cheese', ''),
    ('provolone', 'provolone', 'cheese', ''),
    ('red-leicester', 'red leicester', 'cheese', ''),
    ('gruyere', 'gruyere', 'cheese', ''),
    # --- yoghurt ---
    ('fruit-yogurt', 'fruit yogurt', 'yoghurt', 'fruit yoghurt'),
    ('low-fat-yogurt', 'low fat yogurt', 'yoghurt', 'low fat yoghurt'),
    ('skyr', 'skyr', 'yoghurt', ''),
    ('kefir', 'kefir', 'yoghurt', ''),
    ('coconut-yogurt', 'coconut yogurt', 'yoghurt', 'coconut yoghurt'),
    ('soy-yogurt', 'soy yogurt', 'yoghurt', 'soya yoghurt'),
    # --- butter & spreads ---
    ('margarine', 'margarine', 'butter-spreads', ''),
    ('ghee', 'ghee', 'butter-spreads', 'clarified butter'),
    ('spreadable-butter', 'spreadable butter', 'butter-spreads', ''),
    ('plant-butter', 'plant butter', 'butter-spreads', 'vegan butter'),
    ('lard', 'lard', 'butter-spreads', ''),
    # --- cream ---
    ('single-cream', 'single cream', 'cream', 'light cream'),
    ('whipping-cream', 'whipping cream', 'cream', 'heavy cream,heavy whipping cream'),
    ('creme-fraiche', 'creme fraiche', 'cream', ''),
    ('clotted-cream', 'clotted cream', 'cream', ''),
    ('half-and-half', 'half and half', 'cream', ''),
    ('whipped-cream', 'whipped cream', 'cream', 'squirty cream'),
    # --- eggs ---
    ('egg-whites', 'egg whites', 'eggs', ''),
    ('duck-eggs', 'duck eggs', 'eggs', ''),
    ('quail-eggs', 'quail eggs', 'eggs', ''),
    # --- bread ---
    ('white-bread', 'white bread', 'bread', 'white loaf'),
    ('wholemeal-bread', 'wholemeal bread', 'bread', 'whole wheat bread,brown bread'),
    ('sourdough', 'sourdough', 'bread', 'sourdough bread'),
    ('baguette', 'baguette', 'bread', 'french stick'),
    ('ciabatta', 'ciabatta', 'bread', ''),
    ('bagels', 'bagels', 'bread', 'bagel'),
    ('pitta-bread', 'pitta bread', 'bread', 'pita bread'),
    ('naan-bread', 'naan bread', 'bread', 'naan'),
    ('brioche', 'brioche', 'bread', ''),
    ('english-muffins', 'english muffins', 'bread', 'english muffin'),
    ('burger-buns', 'burger buns', 'bread', 'burger bun,brioche buns'),
    ('hot-dog-buns', 'hot dog buns', 'bread', ''),
    ('crumpets', 'crumpets', 'bread', ''),
    ('rye-bread', 'rye bread', 'bread', ''),
    ('focaccia', 'focaccia', 'bread', ''),
    ('breadcrumbs', 'breadcrumbs', 'bread', ''),
    ('panko-breadcrumbs', 'panko breadcrumbs', 'bread', 'panko'),
    ('flatbread', 'flatbread', 'bread', ''),
    # --- pastries & cakes ---
    ('croissants', 'croissants', 'pastries', 'croissant'),
    ('pain-au-chocolat', 'pain au chocolat', 'pastries', ''),
    ('danish-pastry', 'danish pastry', 'pastries', 'danish pastries'),
    ('muffins', 'muffins', 'pastries', 'blueberry muffins'),
    ('doughnuts', 'doughnuts', 'pastries', 'donuts,doughnut'),
    ('scones', 'scones', 'pastries', 'scone'),
    ('cinnamon-rolls', 'cinnamon rolls', 'pastries', 'cinnamon buns'),
    ('brownies', 'brownies', 'pastries', 'brownie'),
    ('cookies', 'cookies', 'pastries', 'cookie'),
    ('biscuits', 'biscuits', 'pastries', 'digestives'),
    ('shortbread', 'shortbread', 'pastries', ''),
    ('sponge-cake', 'sponge cake', 'pastries', 'victoria sponge'),
    ('apple-pie', 'apple pie', 'pastries', ''),
    ('puff-pastry', 'puff pastry', 'pastries', ''),
    ('shortcrust-pastry', 'shortcrust pastry', 'pastries', ''),
    ('filo-pastry', 'filo pastry', 'pastries', 'phyllo pastry'),
    ('chocolate-cake', 'chocolate cake', 'pastries', ''),
    ('flapjacks', 'flapjacks', 'pastries', 'flapjack'),
    # --- pasta, rice & grains ---
    ('fusilli', 'fusilli', 'pasta-rice-grains', 'pasta twists'),
    ('macaroni', 'macaroni', 'pasta-rice-grains', 'elbow macaroni'),
    ('linguine', 'linguine', 'pasta-rice-grains', ''),
    ('tagliatelle', 'tagliatelle', 'pasta-rice-grains', ''),
    ('farfalle', 'farfalle', 'pasta-rice-grains', 'bow tie pasta'),
    ('rigatoni', 'rigatoni', 'pasta-rice-grains', ''),
    ('lasagne-sheets', 'lasagne sheets', 'pasta-rice-grains', 'lasagna sheets'),
    ('orzo', 'orzo', 'pasta-rice-grains', ''),
    ('couscous', 'couscous', 'pasta-rice-grains', ''),
    ('quinoa', 'quinoa', 'pasta-rice-grains', ''),
    ('bulgur-wheat', 'bulgur wheat', 'pasta-rice-grains', 'bulgur'),
    ('pearl-barley', 'pearl barley', 'pasta-rice-grains', ''),
    ('brown-rice', 'brown rice', 'pasta-rice-grains', ''),
    ('jasmine-rice', 'jasmine rice', 'pasta-rice-grains', ''),
    ('arborio-rice', 'arborio rice', 'pasta-rice-grains', 'risotto rice'),
    ('wild-rice', 'wild rice', 'pasta-rice-grains', ''),
    ('egg-noodles', 'egg noodles', 'pasta-rice-grains', ''),
    ('rice-noodles', 'rice noodles', 'pasta-rice-grains', ''),
    ('ramen-noodles', 'ramen noodles', 'pasta-rice-grains', 'instant ramen'),
    ('udon-noodles', 'udon noodles', 'pasta-rice-grains', ''),
    ('polenta', 'polenta', 'pasta-rice-grains', 'cornmeal'),
    ('semolina', 'semolina', 'pasta-rice-grains', ''),
    ('steel-cut-oats', 'steel cut oats', 'pasta-rice-grains', 'pinhead oats'),
    ('gnocchi', 'gnocchi', 'pasta-rice-grains', ''),
    ('vermicelli', 'vermicelli', 'pasta-rice-grains', ''),
    ('wholewheat-pasta', 'wholewheat pasta', 'pasta-rice-grains', 'wholemeal pasta'),
    ('tortellini', 'tortellini', 'pasta-rice-grains', ''),
    ('ravioli', 'ravioli', 'pasta-rice-grains', ''),
    ('long-grain-rice', 'long grain rice', 'pasta-rice-grains', ''),
    # --- canned vegetables ---
    ('baked-beans', 'baked beans', 'canned-vegetables', ''),
    ('cannellini-beans', 'cannellini beans', 'canned-vegetables', ''),
    ('butter-beans', 'butter beans', 'canned-vegetables', 'lima beans'),
    ('pinto-beans', 'pinto beans', 'canned-vegetables', ''),
    ('refried-beans', 'refried beans', 'canned-vegetables', ''),
    ('canned-sweetcorn', 'canned sweetcorn', 'canned-vegetables', 'tinned sweetcorn,canned corn'),
    ('canned-peas', 'canned peas', 'canned-vegetables', 'garden peas,mushy peas'),
    ('green-lentils', 'green lentils', 'canned-vegetables', ''),
    ('split-peas', 'split peas', 'canned-vegetables', ''),
    ('canned-mushrooms', 'canned mushrooms', 'canned-vegetables', ''),
    ('artichoke-hearts', 'artichoke hearts', 'canned-vegetables', ''),
    ('olives', 'olives', 'canned-vegetables', 'black olives,green olives'),
    ('sun-dried-tomatoes', 'sun dried tomatoes', 'canned-vegetables', ''),
    ('tomato-puree', 'tomato puree', 'canned-vegetables', 'tomato paste'),
    ('canned-potatoes', 'canned potatoes', 'canned-vegetables', ''),
    ('jackfruit', 'jackfruit', 'canned-vegetables', ''),
    ('water-chestnuts', 'water chestnuts', 'canned-vegetables', ''),
    ('bamboo-shoots', 'bamboo shoots', 'canned-vegetables', ''),
    ('roasted-red-peppers', 'roasted red peppers', 'canned-vegetables', 'piquillo peppers'),
    ('canned-beetroot', 'canned beetroot', 'canned-vegetables', ''),
    ('borlotti-beans', 'borlotti beans', 'canned-vegetables', ''),
    # --- canned fish ---
    ('canned-salmon', 'canned salmon', 'canned-fish', 'tinned salmon'),
    ('canned-sardines', 'canned sardines', 'canned-fish', 'tinned sardines'),
    ('anchovies', 'anchovies', 'canned-fish', 'canned anchovies'),
    ('canned-mackerel', 'canned mackerel', 'canned-fish', ''),
    ('canned-crab', 'canned crab', 'canned-fish', ''),
    # --- pasta & cooking sauces ---
    ('tomato-pasta-sauce', 'tomato pasta sauce', 'pasta-sauce', 'pasta sauce'),
    ('alfredo-sauce', 'alfredo sauce', 'pasta-sauce', ''),
    ('arrabbiata-sauce', 'arrabbiata sauce', 'pasta-sauce', ''),
    ('carbonara-sauce', 'carbonara sauce', 'pasta-sauce', ''),
    ('bolognese-sauce', 'bolognese sauce', 'pasta-sauce', 'ragu'),
    ('red-pesto', 'red pesto', 'pasta-sauce', ''),
    ('white-sauce', 'white sauce', 'pasta-sauce', 'bechamel'),
    # --- condiments ---
    ('bbq-sauce', 'bbq sauce', 'condiments', 'barbecue sauce'),
    ('worcestershire-sauce', 'worcestershire sauce', 'condiments', ''),
    ('fish-sauce', 'fish sauce', 'condiments', 'nam pla'),
    ('oyster-sauce', 'oyster sauce', 'condiments', ''),
    ('hoisin-sauce', 'hoisin sauce', 'condiments', ''),
    ('sriracha', 'sriracha', 'condiments', ''),
    ('tartare-sauce', 'tartare sauce', 'condiments', 'tartar sauce'),
    ('horseradish', 'horseradish', 'condiments', 'horseradish sauce'),
    ('brown-sauce', 'brown sauce', 'condiments', 'hp sauce'),
    ('salad-cream', 'salad cream', 'condiments', ''),
    ('ranch-dressing', 'ranch dressing', 'condiments', ''),
    ('caesar-dressing', 'caesar dressing', 'condiments', ''),
    ('vinaigrette', 'vinaigrette', 'condiments', 'french dressing'),
    ('balsamic-vinegar', 'balsamic vinegar', 'condiments', ''),
    ('white-wine-vinegar', 'white wine vinegar', 'condiments', ''),
    ('apple-cider-vinegar', 'apple cider vinegar', 'condiments', 'cider vinegar'),
    ('malt-vinegar', 'malt vinegar', 'condiments', ''),
    ('rice-vinegar', 'rice vinegar', 'condiments', ''),
    ('sweet-chilli-sauce', 'sweet chilli sauce', 'condiments', ''),
    ('teriyaki-sauce', 'teriyaki sauce', 'condiments', ''),
    ('mint-sauce', 'mint sauce', 'condiments', ''),
    ('cranberry-sauce', 'cranberry sauce', 'condiments', ''),
    ('gravy-granules', 'gravy granules', 'condiments', 'gravy'),
    ('pickles', 'pickles', 'condiments', 'dill pickles'),
    ('gherkins', 'gherkins', 'condiments', ''),
    ('sauerkraut', 'sauerkraut', 'condiments', ''),
    ('kimchi', 'kimchi', 'condiments', ''),
    ('relish', 'relish', 'condiments', 'burger relish'),
    ('tahini', 'tahini', 'condiments', ''),
    ('miso-paste', 'miso paste', 'condiments', 'miso'),
    ('curry-paste', 'curry paste', 'condiments', 'thai curry paste'),
    ('harissa', 'harissa', 'condiments', ''),
    ('wasabi', 'wasabi', 'condiments', ''),
    ('hummus', 'hummus', 'condiments', 'houmous'),
    # --- oils ---
    ('sunflower-oil', 'sunflower oil', 'oils', ''),
    ('rapeseed-oil', 'rapeseed oil', 'oils', 'canola oil'),
    ('coconut-oil', 'coconut oil', 'oils', ''),
    ('sesame-oil', 'sesame oil', 'oils', 'toasted sesame oil'),
    ('avocado-oil', 'avocado oil', 'oils', ''),
    ('groundnut-oil', 'groundnut oil', 'oils', 'peanut oil'),
    ('cooking-spray', 'cooking spray', 'oils', 'oil spray,frylight'),
    # --- baking ---
    ('bread-flour', 'bread flour', 'baking', 'strong white flour'),
    ('wholemeal-flour', 'wholemeal flour', 'baking', 'whole wheat flour'),
    ('cornflour', 'cornflour', 'baking', 'cornstarch'),
    ('icing-sugar', 'icing sugar', 'baking', 'powdered sugar,confectioners sugar'),
    ('granulated-sugar', 'granulated sugar', 'baking', 'white sugar'),
    ('baking-soda', 'baking soda', 'baking', 'bicarbonate of soda,bicarb'),
    ('dried-yeast', 'dried yeast', 'baking', 'yeast,instant yeast,active dry yeast'),
    ('chocolate-chips', 'chocolate chips', 'baking', 'choc chips'),
    ('dark-chocolate', 'dark chocolate', 'baking', 'plain chocolate'),
    ('milk-chocolate', 'milk chocolate', 'baking', ''),
    ('white-chocolate', 'white chocolate', 'baking', ''),
    ('condensed-milk', 'condensed milk', 'baking', 'sweetened condensed milk'),
    ('evaporated-milk', 'evaporated milk', 'baking', ''),
    ('golden-syrup', 'golden syrup', 'baking', ''),
    ('treacle', 'treacle', 'baking', 'black treacle'),
    ('molasses', 'molasses', 'baking', ''),
    ('desiccated-coconut', 'desiccated coconut', 'baking', 'shredded coconut'),
    ('ground-almonds', 'ground almonds', 'baking', 'almond flour'),
    ('almond-extract', 'almond extract', 'baking', ''),
    ('food-colouring', 'food colouring', 'baking', 'food coloring'),
    ('gelatin', 'gelatin', 'baking', 'gelatine'),
    ('custard-powder', 'custard powder', 'baking', ''),
    ('marzipan', 'marzipan', 'baking', ''),
    ('sprinkles', 'sprinkles', 'baking', 'hundreds and thousands'),
    ('caster-sugar-substitute', 'caster sugar substitute', 'baking', 'sweetener'),
    ('cake-mix', 'cake mix', 'baking', ''),
    # --- spreads & jam ---
    ('chocolate-spread', 'chocolate spread', 'spreads-jam', 'nutella'),
    ('raspberry-jam', 'raspberry jam', 'spreads-jam', ''),
    ('apricot-jam', 'apricot jam', 'spreads-jam', ''),
    ('marmalade', 'marmalade', 'spreads-jam', 'orange marmalade'),
    ('lemon-curd', 'lemon curd', 'spreads-jam', ''),
    ('almond-butter', 'almond butter', 'spreads-jam', ''),
    ('maple-syrup', 'maple syrup', 'spreads-jam', ''),
    ('mixed-berry-jam', 'mixed berry jam', 'spreads-jam', ''),
    ('blackcurrant-jam', 'blackcurrant jam', 'spreads-jam', ''),
    # --- stock & soup ---
    ('beef-stock', 'beef stock', 'stock-soup', 'beef broth'),
    ('fish-stock', 'fish stock', 'stock-soup', ''),
    ('stock-cubes', 'stock cubes', 'stock-soup', 'bouillon cubes,oxo'),
    ('bone-broth', 'bone broth', 'stock-soup', ''),
    ('tomato-soup', 'tomato soup', 'stock-soup', ''),
    ('chicken-soup', 'chicken soup', 'stock-soup', ''),
    ('vegetable-soup', 'vegetable soup', 'stock-soup', ''),
    ('mushroom-soup', 'mushroom soup', 'stock-soup', ''),
    ('lentil-soup', 'lentil soup', 'stock-soup', ''),
    ('minestrone', 'minestrone', 'stock-soup', ''),
    ('bouillon-powder', 'bouillon powder', 'stock-soup', 'stock powder'),
    # --- snacks ---
    ('pretzels', 'pretzels', 'snacks', ''),
    ('popcorn', 'popcorn', 'snacks', ''),
    ('salted-peanuts', 'salted peanuts', 'snacks', 'peanuts'),
    ('cashews', 'cashews', 'snacks', 'cashew nuts'),
    ('almonds', 'almonds', 'snacks', ''),
    ('walnuts', 'walnuts', 'snacks', ''),
    ('pistachios', 'pistachios', 'snacks', ''),
    ('mixed-nuts', 'mixed nuts', 'snacks', ''),
    ('trail-mix', 'trail mix', 'snacks', ''),
    ('rice-cakes', 'rice cakes', 'snacks', ''),
    ('crackers', 'crackers', 'snacks', 'cream crackers'),
    ('breadsticks', 'breadsticks', 'snacks', 'grissini'),
    ('oatcakes', 'oatcakes', 'snacks', ''),
    ('dried-fruit', 'dried fruit', 'snacks', ''),
    ('raisins', 'raisins', 'snacks', 'sultanas'),
    ('granola-bars', 'granola bars', 'snacks', 'cereal bars'),
    ('protein-bars', 'protein bars', 'snacks', ''),
    ('seaweed-snacks', 'seaweed snacks', 'snacks', 'nori snacks'),
    ('pork-scratchings', 'pork scratchings', 'snacks', 'pork rinds'),
    ('tortilla-wraps-snack', 'tortilla wraps snack', 'snacks', ''),
    ('peanuts-in-shell', 'peanuts in shell', 'snacks', ''),
    # --- cereal ---
    ('muesli', 'muesli', 'cereal', ''),
    ('bran-flakes', 'bran flakes', 'cereal', ''),
    ('shredded-wheat', 'shredded wheat', 'cereal', ''),
    ('weetabix', 'weetabix', 'cereal', ''),
    ('rice-krispies', 'rice krispies', 'cereal', ''),
    ('cheerios', 'cheerios', 'cereal', ''),
    ('frosted-flakes', 'frosted flakes', 'cereal', 'frosties'),
    ('coco-pops', 'coco pops', 'cereal', 'cocoa puffs'),
    ('special-k', 'special k', 'cereal', ''),
    ('instant-porridge', 'instant porridge', 'cereal', 'instant oatmeal'),
    ('wheat-biscuits', 'wheat biscuits', 'cereal', ''),
    # --- sweets & chocolate ---
    ('chocolate-bar', 'chocolate bar', 'sweets', ''),
    ('gummy-sweets', 'gummy sweets', 'sweets', 'haribo,gummy bears'),
    ('mints', 'mints', 'sweets', 'polos'),
    ('chewing-gum', 'chewing gum', 'sweets', 'gum'),
    ('marshmallows', 'marshmallows', 'sweets', ''),
    ('toffee', 'toffee', 'sweets', ''),
    ('fudge', 'fudge', 'sweets', ''),
    ('liquorice', 'liquorice', 'sweets', 'licorice'),
    ('boiled-sweets', 'boiled sweets', 'sweets', 'hard candy'),
    ('lollipops', 'lollipops', 'sweets', 'lollipop'),
    ('jelly-beans', 'jelly beans', 'sweets', ''),
    ('chocolate-buttons', 'chocolate buttons', 'sweets', ''),
    ('wine-gums', 'wine gums', 'sweets', ''),
    ('candy-bars', 'candy bars', 'sweets', ''),
    ('chocolate-truffles', 'chocolate truffles', 'sweets', ''),
    # --- frozen vegetables ---
    ('frozen-sweetcorn', 'frozen sweetcorn', 'frozen-vegetables', 'frozen corn'),
    ('frozen-spinach', 'frozen spinach', 'frozen-vegetables', ''),
    ('frozen-broccoli', 'frozen broccoli', 'frozen-vegetables', ''),
    ('frozen-mixed-vegetables', 'frozen mixed vegetables', 'frozen-vegetables', 'frozen mixed veg'),
    ('frozen-green-beans', 'frozen green beans', 'frozen-vegetables', ''),
    ('frozen-edamame', 'frozen edamame', 'frozen-vegetables', 'edamame'),
    ('frozen-cauliflower', 'frozen cauliflower', 'frozen-vegetables', ''),
    ('frozen-stir-fry-vegetables', 'frozen stir fry vegetables', 'frozen-vegetables', ''),
    # --- frozen meals ---
    ('frozen-pizza', 'frozen pizza', 'frozen-meals', ''),
    ('frozen-lasagne', 'frozen lasagne', 'frozen-meals', 'frozen lasagna'),
    ('frozen-curry', 'frozen curry', 'frozen-meals', ''),
    ('ready-meal', 'ready meal', 'frozen-meals', 'microwave meal'),
    ('fish-fingers', 'fish fingers', 'frozen-meals', 'fish sticks'),
    ('chicken-nuggets', 'chicken nuggets', 'frozen-meals', 'frozen chicken nuggets'),
    ('frozen-burgers', 'frozen burgers', 'frozen-meals', 'beef burgers'),
    ('frozen-sausages', 'frozen sausages', 'frozen-meals', ''),
    ('frozen-pie', 'frozen pie', 'frozen-meals', ''),
    ('frozen-dumplings', 'frozen dumplings', 'frozen-meals', 'gyoza'),
    ('frozen-spring-rolls', 'frozen spring rolls', 'frozen-meals', ''),
    ('frozen-garlic-bread', 'frozen garlic bread', 'frozen-meals', ''),
    ('frozen-fish-fillets', 'frozen fish fillets', 'frozen-meals', ''),
    # --- ice cream & frozen desserts ---
    ('frozen-yogurt', 'frozen yogurt', 'frozen-desserts', 'froyo'),
    ('sorbet', 'sorbet', 'frozen-desserts', ''),
    ('gelato', 'gelato', 'frozen-desserts', ''),
    ('ice-lollies', 'ice lollies', 'frozen-desserts', 'popsicles,ice lolly'),
    ('frozen-cheesecake', 'frozen cheesecake', 'frozen-desserts', ''),
    ('frozen-berries', 'frozen berries', 'frozen-desserts', 'frozen fruit'),
    ('whipped-topping', 'whipped topping', 'frozen-desserts', 'cool whip'),
    # --- frozen potato ---
    ('frozen-chips', 'frozen chips', 'frozen-potato', 'frozen fries,oven chips'),
    ('hash-browns', 'hash browns', 'frozen-potato', ''),
    ('potato-waffles', 'potato waffles', 'frozen-potato', ''),
    ('frozen-roast-potatoes', 'frozen roast potatoes', 'frozen-potato', ''),
    ('potato-wedges', 'potato wedges', 'frozen-potato', 'frozen wedges'),
    ('tater-tots', 'tater tots', 'frozen-potato', ''),
    ('frozen-mashed-potato', 'frozen mashed potato', 'frozen-potato', ''),
    # --- spices ---
    ('garlic-powder', 'garlic powder', 'spices-dried', 'garlic granules'),
    ('onion-powder', 'onion powder', 'spices-dried', ''),
    ('ground-ginger', 'ground ginger', 'spices-dried', ''),
    ('ground-coriander', 'ground coriander', 'spices-dried', ''),
    ('curry-powder', 'curry powder', 'spices-dried', ''),
    ('garam-masala', 'garam masala', 'spices-dried', ''),
    ('chilli-powder', 'chilli powder', 'spices-dried', 'chili powder'),
    ('cayenne-pepper', 'cayenne pepper', 'spices-dried', 'cayenne'),
    ('dried-basil', 'dried basil', 'spices-dried', ''),
    ('dried-thyme', 'dried thyme', 'spices-dried', ''),
    ('dried-rosemary', 'dried rosemary', 'spices-dried', ''),
    ('dried-parsley', 'dried parsley', 'spices-dried', ''),
    ('bay-leaves', 'bay leaves', 'spices-dried', 'bay leaf'),
    ('nutmeg', 'nutmeg', 'spices-dried', 'ground nutmeg'),
    ('cloves', 'cloves', 'spices-dried', 'ground cloves'),
    ('cardamom', 'cardamom', 'spices-dried', 'cardamom pods'),
    ('star-anise', 'star anise', 'spices-dried', ''),
    ('fennel-seeds', 'fennel seeds', 'spices-dried', ''),
    ('mustard-seeds', 'mustard seeds', 'spices-dried', ''),
    ('sesame-seeds', 'sesame seeds', 'spices-dried', ''),
    ('italian-seasoning', 'italian seasoning', 'spices-dried', ''),
    ('mixed-herbs', 'mixed herbs', 'spices-dried', 'dried mixed herbs'),
    ('chinese-five-spice', 'chinese five spice', 'spices-dried', 'five spice'),
    ('zaatar', 'zaatar', 'spices-dried', "za'atar"),
    ('sumac', 'sumac', 'spices-dried', ''),
    ('saffron', 'saffron', 'spices-dried', ''),
    ('vanilla-pods', 'vanilla pods', 'spices-dried', 'vanilla bean'),
    ('celery-salt', 'celery salt', 'spices-dried', ''),
    ('garlic-salt', 'garlic salt', 'spices-dried', ''),
    ('sea-salt', 'sea salt', 'spices-dried', 'flaky sea salt'),
    ('peppercorns', 'peppercorns', 'spices-dried', 'whole peppercorns'),
    ('mixed-spice', 'mixed spice', 'spices-dried', ''),
    ('allspice', 'allspice', 'spices-dried', ''),
    ('smoked-paprika', 'smoked paprika', 'spices-dried', ''),
    ('dried-dill', 'dried dill', 'spices-dried', ''),
    ('fajita-seasoning', 'fajita seasoning', 'spices-dried', ''),
    ('jerk-seasoning', 'jerk seasoning', 'spices-dried', ''),
    # --- coffee & tea ---
    ('instant-coffee', 'instant coffee', 'coffee-tea', ''),
    ('coffee-beans', 'coffee beans', 'coffee-tea', 'whole bean coffee'),
    ('ground-coffee', 'ground coffee', 'coffee-tea', ''),
    ('decaf-coffee', 'decaf coffee', 'coffee-tea', ''),
    ('coffee-pods', 'coffee pods', 'coffee-tea', 'nespresso pods,k cups'),
    ('green-tea', 'green tea', 'coffee-tea', ''),
    ('black-tea', 'black tea', 'coffee-tea', ''),
    ('earl-grey', 'earl grey', 'coffee-tea', ''),
    ('herbal-tea', 'herbal tea', 'coffee-tea', ''),
    ('chamomile-tea', 'chamomile tea', 'coffee-tea', ''),
    ('peppermint-tea', 'peppermint tea', 'coffee-tea', ''),
    ('chai', 'chai', 'coffee-tea', ''),
    ('matcha', 'matcha', 'coffee-tea', ''),
    ('hot-chocolate', 'hot chocolate', 'coffee-tea', 'drinking chocolate'),
    # --- juice ---
    ('apple-juice', 'apple juice', 'juice', ''),
    ('cranberry-juice', 'cranberry juice', 'juice', ''),
    ('pineapple-juice', 'pineapple juice', 'juice', ''),
    ('grapefruit-juice', 'grapefruit juice', 'juice', ''),
    ('tomato-juice', 'tomato juice', 'juice', ''),
    ('smoothie', 'smoothie', 'juice', ''),
    ('orange-squash', 'orange squash', 'juice', 'squash,cordial'),
    ('blackcurrant-squash', 'blackcurrant squash', 'juice', 'ribena'),
    ('coconut-water', 'coconut water', 'juice', ''),
    # --- soft drinks ---
    ('diet-cola', 'diet cola', 'soft-drinks', 'diet coke,coke zero'),
    ('lemonade', 'lemonade', 'soft-drinks', ''),
    ('ginger-ale', 'ginger ale', 'soft-drinks', ''),
    ('tonic-water', 'tonic water', 'soft-drinks', ''),
    ('energy-drink', 'energy drink', 'soft-drinks', 'red bull'),
    ('iced-tea', 'iced tea', 'soft-drinks', ''),
    ('root-beer', 'root beer', 'soft-drinks', ''),
    ('lemon-lime-soda', 'lemon lime soda', 'soft-drinks', 'sprite,7up'),
    ('fizzy-orange', 'fizzy orange', 'soft-drinks', 'fanta,orangeade'),
    ('ginger-beer', 'ginger beer', 'soft-drinks', ''),
    # --- water ---
    ('flavoured-water', 'flavoured water', 'water', 'flavored water'),
    ('coconut-flavoured-water', 'coconut flavoured water', 'water', ''),
    # --- beer, wine & spirits ---
    ('red-wine', 'red wine', 'alcohol', ''),
    ('white-wine', 'white wine', 'alcohol', ''),
    ('rose-wine', 'rose wine', 'alcohol', ''),
    ('prosecco', 'prosecco', 'alcohol', ''),
    ('champagne', 'champagne', 'alcohol', ''),
    ('beer', 'beer', 'alcohol', ''),
    ('lager', 'lager', 'alcohol', ''),
    ('ale', 'ale', 'alcohol', 'real ale'),
    ('cider', 'cider', 'alcohol', ''),
    ('vodka', 'vodka', 'alcohol', ''),
    ('gin', 'gin', 'alcohol', ''),
    ('whisky', 'whisky', 'alcohol', 'whiskey,bourbon,scotch'),
    ('rum', 'rum', 'alcohol', ''),
    ('tequila', 'tequila', 'alcohol', ''),
    ('brandy', 'brandy', 'alcohol', 'cognac'),
    ('sherry', 'sherry', 'alcohol', ''),
    ('port', 'port', 'alcohol', ''),
    ('vermouth', 'vermouth', 'alcohol', ''),
    ('cooking-wine', 'cooking wine', 'alcohol', ''),
    # --- household ---
    ('kitchen-roll', 'kitchen roll', 'household', 'paper towels'),
    ('toilet-paper', 'toilet paper', 'household', 'toilet roll,loo roll'),
    ('bin-bags', 'bin bags', 'household', 'trash bags,garbage bags'),
    ('washing-up-liquid', 'washing up liquid', 'household', 'dish soap'),
    ('dishwasher-tablets', 'dishwasher tablets', 'household', 'dishwasher pods'),
    ('laundry-detergent', 'laundry detergent', 'household', 'washing powder,laundry liquid'),
    ('fabric-softener', 'fabric softener', 'household', ''),
    ('cling-film', 'cling film', 'household', 'plastic wrap,saran wrap'),
    ('aluminium-foil', 'aluminium foil', 'household', 'aluminum foil,tin foil'),
    ('baking-paper', 'baking paper', 'household', 'parchment paper,greaseproof paper'),
    ('sandwich-bags', 'sandwich bags', 'household', 'freezer bags,ziploc bags'),
    ('sponges', 'sponges', 'household', 'washing up sponges'),
    ('surface-cleaner', 'surface cleaner', 'household', 'antibacterial spray'),
    ('bleach', 'bleach', 'household', ''),
    ('hand-soap', 'hand soap', 'household', ''),
    ('tissues', 'tissues', 'household', 'kleenex'),
    ('batteries', 'batteries', 'household', ''),
    ('light-bulbs', 'light bulbs', 'household', 'lightbulbs'),
    # --- baby ---
    ('baby-formula', 'baby formula', 'baby', 'infant formula,baby milk'),
    ('baby-food', 'baby food', 'baby', 'baby puree'),
    ('nappies', 'nappies', 'baby', 'diapers'),
    ('baby-wipes', 'baby wipes', 'baby', ''),
    ('rusks', 'rusks', 'baby', ''),
    ('baby-porridge', 'baby porridge', 'baby', 'baby cereal'),
    # --- pet ---
    ('dog-food', 'dog food', 'pet', 'dry dog food'),
    ('cat-food', 'cat food', 'pet', 'dry cat food'),
    ('dog-treats', 'dog treats', 'pet', ''),
    ('cat-treats', 'cat treats', 'pet', ''),
    ('cat-litter', 'cat litter', 'pet', ''),
    ('dog-biscuits', 'dog biscuits', 'pet', ''),
    ('wet-cat-food', 'wet cat food', 'pet', ''),
    ('wet-dog-food', 'wet dog food', 'pet', ''),
]


def section_for(name: str, categories: str = "") -> str | None:
    """Best section for a product, from its name and its OFF categories.

    A match in the *name* is worth twice a match in the category list, and
    that weighting is doing real work rather than tuning. "Extra Virgin
    Olive Oil", filed by Open Food Facts under "Plant-based foods,
    Vegetable oils, Olive oils", matched the word "vegetable" from the
    produce section and the phrase "olive oil" from the oils section at the
    same keyword length — and the tie went to whichever section happened to
    be declared first, which put a bottle of olive oil in the produce
    aisle. The name says what the thing is; the categories are a tree
    somebody else maintains.

    Whole-word matching throughout, so "corn" does not fire on "cornflour"
    and put a baking staple in produce.
    """
    import re

    def hits(text: str, weight: int) -> dict[str, int]:
        haystack = f" {text.lower()} "
        scores: dict[str, int] = {}
        for slug, (_title, _aisle, keywords) in SECTIONS.items():
            for keyword in keywords:
                if len(keyword) < 3:
                    continue
                # The trailing `s?` is load-bearing. Section keywords are
                # written singular ("baked bean", "kidney bean", "cold cut")
                # and shelves are stocked plural, so a strict word boundary
                # refused "Baked Beans" outright — the tin then scored on
                # "tomato" from its own sauce and was filed under produce.
                if re.search(rf"(?<![a-z]){re.escape(keyword)}s?(?![a-z])", haystack):
                    scores[slug] = max(scores.get(slug, 0), len(keyword) * weight)
        return scores

    scores = hits(categories, 1)
    for slug, score in hits(name, 2).items():
        scores[slug] = max(scores.get(slug, 0), score)
    if not scores:
        return None
    return max(scores.items(), key=lambda pair: (pair[1], pair[0]))[0]


def aisle_for(section_slug: str | None) -> str:
    if not section_slug:
        return "other"
    return SECTIONS.get(section_slug, ("", "other", ()))[1]


def category_rows() -> list[tuple[int, str, str, int | None, str, str, int]]:
    """(id, slug, title, parent_id, aisle, icon, sort) for grocery_categories.

    Aisles occupy ids 1..N and sections follow, so a section's parent id is
    knowable without a second pass or a round trip to the database.
    """
    rows: list[tuple[int, str, str, int | None, str, str, int]] = []
    aisle_ids: dict[str, int] = {}
    for index, (slug, (title, icon, sort)) in enumerate(AISLES.items(), start=1):
        aisle_ids[slug] = index
        rows.append((index, slug, title, None, slug, icon, sort))
    next_id = len(AISLES) + 1
    for sort, (slug, (title, aisle, _keywords)) in enumerate(SECTIONS.items()):
        rows.append((next_id, slug, title, aisle_ids[aisle], aisle, "", sort))
        next_id += 1
    return rows


def section_ids() -> dict[str, int]:
    return {row[1]: row[0] for row in category_rows() if row[3] is not None}


if __name__ == "__main__":
    # Self-test: python3 scripts/grocery_taxonomy.py
    #
    # Every case here is a product that was filed in the wrong section, found
    # by running the loader over a sample rather than by reading the keyword
    # lists. Section keywords are a pile of substrings competing on length,
    # and the only way to know one is too greedy is to watch it win.
    CASES = [
        # (name, off categories, expected section)
        ("Lamb Mince 20% Fat", "Meats, Lamb", "lamb"),
        ("Baked Beans in Tomato Sauce", "Canned foods, Baked beans", "canned-vegetables"),
        ("Tuna Steak", "Fish, Tuna", "fish"),
        ("Sliced Ham", "Meats, Hams", "deli-meat"),
        ("Ribeye Steak", "Meats, Beef", "beef"),
        ("Pork Sausages", "Meats, Pork", "pork"),
        ("Kidney Beans", "Canned foods", "canned-vegetables"),
        ("Green Beans", "Vegetables, Fresh vegetables", "fresh-vegetables"),
        ("Organic Whole Milk", "Dairies, Milks", "milk"),
        ("Extra Virgin Olive Oil", "Plant-based foods, Vegetable oils, Olive oils", "oils"),
        ("Bin Bags", "Household", "household"),
        ("Cornflour", "Baking, Flours", "baking"),
    ]
    failures = 0
    for name, categories, expected in CASES:
        got = section_for(name, categories)
        ok = got == expected
        failures += not ok
        print(f"{'ok ' if ok else 'FAIL'} {name:<30} -> {str(got):<20} (expected {expected})")

    # "corn" must not fire on "cornflour" and put a baking staple in produce.
    # The plural tolerance added for "Baked Beans" is the thing most likely to
    # break this, so it is asserted rather than left to the cases above.
    assert section_for("Cornflour", "") != "fresh-vegetables", "cornflour is not produce"
    assert section_for("Sweetcorn", "Canned foods") is not None, "sweetcorn must still match"

    # Every section holds at least one canonical item. A section with none is
    # a hole: `item_for_product` can neither name-match nor fall back into it,
    # so every product Open Food Facts files there attaches to nothing.
    empty = sorted(s for s in SECTIONS if not any(i[2] == s for i in CORE_ITEMS))
    assert not empty, f"sections with no canonical item: {empty}"

    # Slugs are primary keys in D1 and names are what a person searches for.
    slugs = [i[0] for i in CORE_ITEMS]
    assert len(slugs) == len(set(slugs)), "duplicate item slug"
    names = [i[1] for i in CORE_ITEMS]
    assert len(names) == len(set(names)), "duplicate item name"
    unknown = {i[2] for i in CORE_ITEMS} - set(SECTIONS)
    assert not unknown, f"items name unknown sections: {unknown}"

    print(f"\n{len(CASES) - failures}/{len(CASES)} passed, "
          f"{len(CORE_ITEMS)} items across {len(SECTIONS)} sections")
    raise SystemExit(1 if failures else 0)
