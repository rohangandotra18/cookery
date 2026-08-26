#!/usr/bin/env python3
"""
Generate synthetic training images for the grocery classifier.

READ THIS BEFORE TRUSTING THE MODEL IT PRODUCES.

These are flat-colour shapes with the product name printed across them, drawn
with PIL. They are not photographs and they do not resemble photographs. A
model trained on them learns "orange rectangle bearing the words ORANGE JUICE",
which is a rule that does not survive contact with a camera:

  - On real shelf frames the model is out of distribution on every input, and a
    closed-set classifier out of distribution still returns a confident winner.
    A plain gaussian blob scores `tuna` at 0.97 against the current model.
  - Because the class name is printed on the image, the model partly learned to
    read that text — duplicating, badly, the OCR pass that already runs first.

So this exists to make the pipeline compile and run end to end, not to ship. A
model built from this data is stamped `trainingData: synthetic` in its metadata
and `GroceryClassifier` refuses to load it, which leaves the scan on its OCR and
barcode path exactly as if no model were bundled.

To get a model that earns its place, replace this with photographs — a few
hundred per class, shot on shelves, in cupboards, at angles, under the lighting
the app will actually see — then set `synthetic` to false in PROVENANCE.json.
Grocery datasets worth starting from: Freiburg Groceries, GroceryStoreDataset
(Klasson et al.), RP2K, and Open Food Facts product photography.

The `background/` class below is the other half of the fix. A classifier's
probabilities always sum to one, so without a "none of these" class it is
obliged to name a wall. Real background photos — counters, hands, floors, shelf
edges, products outside the class list — belong there too.
"""

import json
import random
import os
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter, ImageFont

# Common grocery categories with characteristic colors and shapes.
CATEGORIES = {
    "tomato_ketchup": {
        "colors": [(180, 0, 0), (200, 20, 0), (160, 0, 10), (220, 30, 10)],
        "shape": "bottle",
        "label": "KETCHUP",
    },
    "whole_milk": {
        "colors": [(240, 240, 245), (250, 248, 255), (230, 235, 240)],
        "shape": "carton",
        "label": "MILK",
    },
    "orange_juice": {
        "colors": [(255, 165, 0), (255, 140, 0), (255, 180, 30)],
        "shape": "carton",
        "label": "ORANGE JUICE",
    },
    "cola": {
        "colors": [(80, 80, 80), (60, 60, 60), (40, 40, 40)],
        "shape": "can",
        "label": "COLA",
    },
    "canned_beans": {
        "colors": [(120, 80, 40), (140, 100, 50), (100, 70, 30)],
        "shape": "can",
        "label": "BEANS",
    },
    "pasta": {
        "colors": [(220, 200, 160), (230, 210, 170), (210, 190, 150)],
        "shape": "box",
        "label": "PASTA",
    },
    "cereal": {
        "colors": [(200, 150, 50), (180, 130, 40), (220, 170, 60)],
        "shape": "box",
        "label": "CEREAL",
    },
    "olive_oil": {
        "colors": [(100, 120, 40), (120, 140, 50), (80, 100, 30)],
        "shape": "bottle",
        "label": "OLIVE OIL",
    },
    "peanut_butter": {
        "colors": [(160, 100, 50), (180, 120, 60), (140, 90, 40)],
        "shape": "jar",
        "label": "PEANUT BUTTER",
    },
    "coffee": {
        "colors": [(60, 40, 20), (80, 50, 25), (50, 35, 15)],
        "shape": "bag",
        "label": "COFFEE",
    },
    "rice": {
        "colors": [(230, 220, 200), (240, 230, 210), (220, 210, 190)],
        "shape": "bag",
        "label": "RICE",
    },
    "sugar": {
        "colors": [(250, 250, 250), (245, 245, 245), (255, 255, 255)],
        "shape": "bag",
        "label": "SUGAR",
    },
    "flour": {
        "colors": [(220, 210, 190), (230, 220, 200), (210, 200, 180)],
        "shape": "bag",
        "label": "FLOUR",
    },
    "salt": {
        "colors": [(240, 240, 240), (250, 250, 250), (230, 230, 230)],
        "shape": "box",
        "label": "SALT",
    },
    "butter": {
        "colors": [(250, 240, 180), (255, 245, 190), (245, 235, 170)],
        "shape": "box",
        "label": "BUTTER",
    },
    "yogurt": {
        "colors": [(220, 220, 240), (230, 230, 250), (210, 210, 230)],
        "shape": "cup",
        "label": "YOGURT",
    },
    "cheese": {
        "colors": [(255, 230, 100), (250, 220, 90), (255, 240, 110)],
        "shape": "block",
        "label": "CHEESE",
    },
    "bread": {
        "colors": [(180, 140, 80), (200, 160, 90), (170, 130, 70)],
        "shape": "loaf",
        "label": "BREAD",
    },
    "banana": {
        "colors": [(255, 220, 50), (250, 210, 40), (255, 230, 60)],
        "shape": "curved",
        "label": "BANANA",
    },
    "apple": {
        "colors": [(200, 30, 30), (180, 20, 20), (220, 40, 40)],
        "shape": "round",
        "label": "APPLE",
    },
    "onion": {
        "colors": [(200, 160, 100), (210, 170, 110), (190, 150, 90)],
        "shape": "round",
        "label": "ONION",
    },
    "garlic": {
        "colors": [(240, 235, 220), (230, 225, 210), (250, 245, 230)],
        "shape": "cluster",
        "label": "GARLIC",
    },
    "potato": {
        "colors": [(180, 150, 100), (190, 160, 110), (170, 140, 90)],
        "shape": "oval",
        "label": "POTATO",
    },
    "egg": {
        "colors": [(250, 245, 230), (245, 240, 225), (255, 250, 235)],
        "shape": "oval",
        "label": "EGG",
    },
    "tomato": {
        "colors": [(220, 50, 40), (200, 40, 30), (230, 60, 50)],
        "shape": "round",
        "label": "TOMATO",
    },
    "carrot": {
        "colors": [(230, 130, 30), (220, 120, 20), (240, 140, 40)],
        "shape": "elongated",
        "label": "CARROT",
    },
    "broccoli": {
        "colors": [(40, 120, 40), (50, 140, 50), (30, 100, 30)],
        "shape": "cluster",
        "label": "BROCCOLI",
    },
    "chicken_broth": {
        "colors": [(180, 80, 20), (200, 100, 30), (160, 70, 15)],
        "shape": "can",
        "label": "CHICKEN BROTH",
    },
    "tuna": {
        "colors": [(100, 130, 150), (90, 120, 140), (110, 140, 160)],
        "shape": "can",
        "label": "TUNA",
    },
    "water": {
        "colors": [(180, 220, 240), (170, 210, 235), (190, 230, 245)],
        "shape": "bottle",
        "label": "WATER",
    },
    "black_pepper": {
        "colors": [(40, 40, 40), (50, 50, 50), (30, 30, 30)],
        "shape": "jar",
        "label": "BLACK PEPPER",
    },
}

SHAPES = ["bottle", "carton", "can", "box", "jar", "bag", "cup", "block",
          "loaf", "curved", "round", "oval", "elongated", "cluster"]


def get_font(size=20):
    """Try to load a system font, fall back to default."""
    for path in [
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/Supplemental/Arial.ttf",
        "/Library/Fonts/Arial.ttf",
    ]:
        if os.path.exists(path):
            try:
                return ImageFont.truetype(path, size)
            except Exception:
                pass
    return ImageFont.load_default()


def draw_shape(draw, shape, color, cx, cy, w, h):
    """Draw a simplified product shape."""
    x0, y0 = cx - w // 2, cy - h // 2
    x1, y1 = cx + w // 2, cy + h // 2

    if shape == "bottle":
        draw.rounded_rectangle([x0, y0, x1, y1], radius=8, fill=color)
        draw.rectangle([cx - w//6, y0 - 15, cx + w//6, y0], fill=color)
    elif shape == "carton":
        draw.rectangle([x0, y0, x1, y1], fill=color)
    elif shape == "can":
        draw.rounded_rectangle([x0, y0, x1, y1], radius=w//4, fill=color)
    elif shape == "box":
        draw.rectangle([x0, y0, x1, y1], fill=color)
    elif shape == "jar":
        draw.rounded_rectangle([x0, y0, x1, y1], radius=6, fill=color)
        draw.rectangle([x0 - 4, y0 - 10, x1 + 4, y0], fill=color)
    elif shape == "bag":
        draw.polygon([(x0, y0), (x1, y0), (x1 - 5, y1), (x0 + 5, y1)], fill=color)
    elif shape == "cup":
        draw.ellipse([x0, y0, x1, y1 + 10], fill=color)
    elif shape == "block":
        draw.rectangle([x0, y0, x1, y1], fill=color)
    elif shape == "loaf":
        draw.rounded_rectangle([x0, y0, x1, y1], radius=h//3, fill=color)
    elif shape == "curved":
        draw.arc([x0, y0 - 20, x1, y1 + 20], start=30, end=150, fill=color, width=max(w//8, 8))
    elif shape == "round":
        draw.ellipse([x0, y0, x1, y1], fill=color)
    elif shape == "oval":
        draw.ellipse([x0, y0, x1, y1], fill=color)
    elif shape == "elongated":
        draw.rounded_rectangle([x0, y0, x1, y1], radius=h//2, fill=color)
    elif shape == "cluster":
        for i in range(5):
            ox = cx + random.randint(-w//4, w//4)
            oy = cy + random.randint(-h//4, h//4)
            r = min(w, h) // 6
            draw.ellipse([ox - r, oy - r, ox + r, oy + r], fill=color)
    else:
        draw.rectangle([x0, y0, x1, y1], fill=color)


def jitter_color(color, amount=30):
    """Add random variation to a color."""
    return tuple(
        max(0, min(255, c + random.randint(-amount, amount)))
        for c in color
    )


def generate_image(category, config, idx, output_dir, size=299):
    """Generate one training image for a category."""
    img = Image.new("RGB", (size, size), color=(
        random.randint(200, 255),
        random.randint(200, 255),
        random.randint(200, 255),
    ))
    draw = ImageDraw.Draw(img)

    # Jitter the base color for variety.
    base_color = jitter_color(random.choice(config["colors"]), 25)

    # Random position and size.
    margin = size // 6
    cx = random.randint(margin, size - margin)
    cy = random.randint(margin, size - margin)
    w = random.randint(size // 3, size // 2)
    h = random.randint(size // 3, size // 2)

    # Draw the product shape.
    draw_shape(draw, config["shape"], base_color, cx, cy, w, h)

    # Add label text.
    try:
        font = get_font(size=random.randint(14, 22))
        text_color = (
            max(0, 255 - base_color[0]),
            max(0, 255 - base_color[1]),
            max(0, 255 - base_color[2]),
        )
        # Clamp text color for readability.
        brightness = sum(base_color) / 3
        text_color = (255, 255, 255) if brightness < 128 else (0, 0, 0)

        text = config["label"]
        bbox = draw.textbbox((0, 0), text, font=font)
        tw = bbox[2] - bbox[0]
        th = bbox[3] - bbox[1]
        tx = cx - tw // 2
        ty = cy - th // 2
        draw.text((tx, ty), text, fill=text_color, font=font)
    except Exception:
        pass

    # Add a secondary detail line.
    if random.random() > 0.5:
        try:
            small_font = get_font(size=random.randint(8, 14))
            detail = str(random.randint(1, 500))
            draw.text((cx - 10, cy + h // 4), detail, fill=text_color, font=small_font)
        except Exception:
            pass

    # Add some noise/texture.
    for _ in range(random.randint(20, 80)):
        px = random.randint(0, size - 1)
        py = random.randint(0, size - 1)
        img.putpixel((px, py), jitter_color(img.getpixel((px, py)), 15))

    # Save.
    cat_dir = output_dir / category
    cat_dir.mkdir(parents=True, exist_ok=True)
    img.save(cat_dir / f"img{idx:04d}.jpg", quality=90)


# The "none of these" class. Everything a camera sees that is not a product:
# bare counters, walls, wood, tiling, shadow, out-of-focus sweeps. Without it
# the classifier has no vocabulary for rejection and must call a countertop
# something edible.
BACKGROUND_KINDS = ["wall", "wood", "tile", "gradient", "noise", "blur", "edge", "skin"]


def generate_background(idx, output_dir, size=299):
    """Generate one negative example."""
    kind = BACKGROUND_KINDS[idx % len(BACKGROUND_KINDS)]
    img = Image.new("RGB", (size, size), color=(200, 200, 200))
    draw = ImageDraw.Draw(img)

    if kind == "wall":
        base = jitter_color((random.randint(120, 245),) * 3, 12)
        img = Image.new("RGB", (size, size), color=base)
        draw = ImageDraw.Draw(img)
    elif kind == "wood":
        base = (random.randint(120, 180), random.randint(80, 130), random.randint(40, 80))
        img = Image.new("RGB", (size, size), color=base)
        draw = ImageDraw.Draw(img)
        for y in range(0, size, random.randint(6, 14)):
            draw.line([(0, y), (size, y)], fill=jitter_color(base, 25), width=random.randint(1, 4))
    elif kind == "tile":
        a = jitter_color((random.randint(180, 240),) * 3, 15)
        b = jitter_color(a, 40)
        step = random.randint(30, 70)
        for y in range(0, size, step):
            for x in range(0, size, step):
                fill = a if (x // step + y // step) % 2 == 0 else b
                draw.rectangle([x, y, x + step, y + step], fill=fill)
    elif kind == "gradient":
        top = jitter_color((random.randint(60, 220),) * 3, 60)
        bottom = jitter_color((random.randint(60, 220),) * 3, 60)
        for y in range(size):
            t = y / size
            draw.line(
                [(0, y), (size, y)],
                fill=tuple(int(top[c] * (1 - t) + bottom[c] * t) for c in range(3)),
            )
    elif kind == "noise":
        img = Image.new("RGB", (size, size))
        img.putdata([
            (random.randint(0, 255), random.randint(0, 255), random.randint(0, 255))
            for _ in range(size * size)
        ])
        draw = ImageDraw.Draw(img)
    elif kind == "blur":
        # A product-ish blob smeared past recognition: the motion-blurred frame
        # that arrives while the phone is still swinging towards the shelf.
        base = jitter_color((random.randint(80, 220),) * 3, 70)
        img = Image.new("RGB", (size, size), color=base)
        draw = ImageDraw.Draw(img)
        for _ in range(random.randint(2, 5)):
            cx, cy = random.randint(0, size), random.randint(0, size)
            r = random.randint(40, 120)
            draw.ellipse([cx - r, cy - r, cx + r, cy + r], fill=jitter_color(base, 80))
        img = img.filter(ImageFilter.GaussianBlur(radius=random.randint(8, 20)))
        draw = ImageDraw.Draw(img)
    elif kind == "edge":
        # A shelf lip: a strong horizontal boundary and nothing else.
        upper = jitter_color((random.randint(150, 240),) * 3, 20)
        lower = jitter_color((random.randint(40, 120),) * 3, 20)
        split = random.randint(size // 4, size * 3 // 4)
        draw.rectangle([0, 0, size, split], fill=upper)
        draw.rectangle([0, split, size, size], fill=lower)
    elif kind == "skin":
        base = (random.randint(180, 240), random.randint(130, 190), random.randint(100, 160))
        img = Image.new("RGB", (size, size), color=jitter_color(base, 20))
        draw = ImageDraw.Draw(img)
        for _ in range(random.randint(2, 4)):
            cx, cy = random.randint(0, size), random.randint(0, size)
            w, h = random.randint(40, 120), random.randint(90, 200)
            draw.ellipse([cx - w, cy - h, cx + w, cy + h], fill=jitter_color(base, 30))

    for _ in range(random.randint(20, 120)):
        px, py = random.randint(0, size - 1), random.randint(0, size - 1)
        img.putpixel((px, py), jitter_color(img.getpixel((px, py)), 20))

    cat_dir = output_dir / "background"
    cat_dir.mkdir(parents=True, exist_ok=True)
    img.save(cat_dir / f"img{idx:04d}.jpg", quality=90)


def main():
    output = Path("training_data")
    images_per_category = 80
    # Twice the per-class count. The negative class has to cover everything the
    # world contains rather than one product, so it needs more room, and an
    # under-represented reject class is one the model never picks.
    background_images = images_per_category * 2

    print(f"Generating {images_per_category} images per category across {len(CATEGORIES)} categories...")
    for category, config in CATEGORIES.items():
        for i in range(images_per_category):
            generate_image(category, config, i, output)
        print(f"  {category}: {images_per_category} images")

    for i in range(background_images):
        generate_background(i, output)
    print(f"  background: {background_images} images")

    # Recorded so the trainer can stamp the model and the app can refuse to
    # trust a classifier built from drawings. Flip `synthetic` to false once
    # this directory holds photographs.
    provenance = {
        "synthetic": True,
        "generator": "scripts/generate_training_data.py",
        "note": (
            "Flat-colour PIL shapes with the class name printed on them. "
            "Not photographs; not fit for a camera. See the module docstring."
        ),
    }
    (output / "PROVENANCE.json").write_text(json.dumps(provenance, indent=2) + "\n")

    total = len(CATEGORIES) * images_per_category + background_images
    print(f"\nDone! {total} images in {output}/")
    print("Now train with:")
    print(f"  python3 scripts/train_grocery_classifier.py --data {output}/ --augment")


if __name__ == "__main__":
    random.seed(42)
    main()
