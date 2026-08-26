#!/usr/bin/env python3
"""Scan quality benchmark for the Cookery Worker.

`test_scan.sh` answers "does one image scan"; this answers "how good is the
scanner", repeatably, against ground truth we control:

  * single products  — real Open Food Facts front-of-pack photos
  * composed shelves — grids of those photos, so the full item list is known
  * a rendered till receipt — store header plus abbreviated line items
  * (optional) any real photos dropped in the eval cache's `real/` folder

Each case reports recall against the expected list, extras (hallucinations),
latency, and which model answered. When items carry a `box`, the composed
grids also score grounding: the box centre must land in the grid cell the
product was pasted into.

  python3 scripts/eval_scan.py                 # everything
  python3 scripts/eval_scan.py --only receipt  # one case, by substring
  COOKERY_WORKER=http://localhost:8787 python3 scripts/eval_scan.py

Images are fetched once into $TMPDIR/pantry-scan-eval and reused, so repeat
runs cost only the scans themselves.
"""

import argparse
import io
import json
import os
import sys
import time
import urllib.parse
import urllib.request

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    sys.exit("Pillow is required: python3 -m pip install Pillow")

WORKER = os.environ.get("COOKERY_WORKER", "https://cookery-recipes.ceo-0ee.workers.dev")
CACHE = os.path.join(os.environ.get("TMPDIR", "/tmp"), "pantry-scan-eval")
UA = "Cookery-dev-eval/1.0"

# Product term -> OFF search term and the names we accept as a correct match.
# Aliases are loose on purpose: "semi skimmed milk" for "milk" is a correct
# scan, not an error.
PRODUCTS = {
    "ketchup": {"search": "tomato ketchup", "accept": ["ketchup"]},
    "olive oil": {"search": "olive oil", "accept": ["olive oil", "oil"]},
    "cereal": {"search": "cheerios", "accept": ["cereal", "cheerios", "oat"]},
    "peanut butter": {"search": "peanut butter", "accept": ["peanut butter"]},
    "cola": {"search": "coca cola", "accept": ["cola", "coke", "soda", "soft drink"]},
    "milk": {"search": "whole milk", "accept": ["milk"]},
    "pasta": {"search": "spaghetti", "accept": ["pasta", "spaghetti", "noodle"]},
    # Brand-as-name counts as found: "lavazza" for the Lavazza tin is the
    # right item named by its brand, not a miss.
    "coffee": {"search": "ground coffee", "accept": ["coffee", "lavazza", "espresso"]},
    # ---- held-out products -------------------------------------------------
    # Never used while tuning prompts or thresholds. `--only holdout` runs the
    # cases built from these; a gap between the tuned cases and these is the
    # overfitting measurement.
    "yogurt": {"search": "greek yogurt", "accept": ["yogurt", "yoghurt", "skyr"]},
    "orange juice": {"search": "orange juice", "accept": ["orange juice", "juice"]},
    "tuna": {"search": "canned tuna", "accept": ["tuna"]},
    "rice": {"search": "basmati rice", "accept": ["rice"]},
    "honey": {"search": "honey", "accept": ["honey"]},
    "mustard": {"search": "dijon mustard", "accept": ["mustard", "dijon"]},
}

RECEIPT_LINES = [
    ("GV WHL MLK GAL", "3.48", ["milk"]),
    ("BNLS SKNLS CHKN BRST", "8.97", ["chicken"]),
    ("LG EGGS 18CT", "4.12", ["egg"]),
    ("WHT SNDWCH BREAD", "2.28", ["bread"]),
    ("HNZ TOM KETCHUP", "3.79", ["ketchup"]),
    ("BAN", "1.24", ["banana"]),
]

# A second receipt in a different house style — Kroger-ish abbreviations, a
# quantity line, sizes on the rows, and coupon/loyalty rows that must be
# skipped. Held out of all prompt tuning; exercised via the receipt-LINES
# path too, which is the one production actually uses (the app OCRs on
# device and POSTs text — the image receipt above tests only the fallback).
HOLDOUT_RECEIPT_STORE = "KROGER"
HOLDOUT_RECEIPT_LINES = [
    ("KRO 2% RDCD FAT MLK GAL", "2.99", ["milk"]),
    ("SHRD MOZZ CHS 8OZ", "2.49", ["mozzarella", "cheese"]),
    ("GRK YGRT PLN 32OZ", "4.99", ["yogurt", "yoghurt"]),
    ("AVOCADOS 2 @ 0.99", "1.98", ["avocado"]),
    ("ORG BNLS CHKN THGH", "6.49", ["chicken"]),
    ("TLPA FLLT FRZ 1LB", "5.99", ["tilapia", "fish"]),
    ("SPRING MIX 5OZ", "3.49", ["spring mix", "salad", "lettuce", "greens"]),
]
HOLDOUT_RECEIPT_JUNK = [
    ("SCANNED COUPON", "-1.00"),
    ("KROGER PLUS SAVINGS", "2.31"),
    ("BALANCE", "26.62"),
]


def log(msg):
    print(msg, flush=True)


def fetch(url, timeout=30):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def product_photo(term):
    """One cached front-of-pack photo for an OFF search term, as a PIL image."""
    os.makedirs(CACHE, exist_ok=True)
    path = os.path.join(CACHE, "product-" + term.replace(" ", "_") + ".jpg")
    if not os.path.exists(path):
        q = urllib.parse.quote_plus(term)
        search = (
            "https://world.openfoodfacts.org/cgi/search.pl?search_simple=1&action=process"
            f"&json=1&page_size=6&fields=image_front_url&search_terms={q}"
        )
        data = json.loads(fetch(search))
        url = next(
            (p["image_front_url"] for p in data.get("products", []) if p.get("image_front_url")),
            None,
        )
        if not url:
            raise RuntimeError(f"no OFF photo for {term!r}")
        raw = fetch(url)
        Image.open(io.BytesIO(raw)).convert("RGB").save(path, "JPEG", quality=90)
    return Image.open(path).convert("RGB")


def paste_fitted(canvas, photo, cell):
    """Photo aspect-fitted into a cell rect, centred. Returns nothing."""
    x0, y0, x1, y1 = cell
    w, h = x1 - x0, y1 - y0
    scale = min(w / photo.width, h / photo.height)
    size = (max(1, int(photo.width * scale)), max(1, int(photo.height * scale)))
    fitted = photo.resize(size, Image.LANCZOS)
    canvas.paste(fitted, (x0 + (w - size[0]) // 2, y0 + (h - size[1]) // 2))


def compose_grid(terms, cols, cell=420, pad=30):
    """A shelf of known products: grid image + normalized cell rect per term."""
    rows = (len(terms) + cols - 1) // cols
    W, H = cols * cell + pad * (cols + 1), rows * cell + pad * (rows + 1)
    canvas = Image.new("RGB", (W, H), (245, 243, 238))
    cells = {}
    for i, term in enumerate(terms):
        r, c = divmod(i, cols)
        x0 = pad + c * (cell + pad)
        y0 = pad + r * (cell + pad)
        rect = (x0, y0, x0 + cell, y0 + cell)
        paste_fitted(canvas, product_photo(PRODUCTS[term]["search"]), rect)
        cells[term] = (x0 / W, y0 / H, (x0 + cell) / W, (y0 + cell) / H)
    return canvas, cells


def receipt_font(size):
    for path in (
        "/System/Library/Fonts/Menlo.ttc",
        "/System/Library/Fonts/Monaco.ttf",
        "/System/Library/Fonts/Courier.ttc",
    ):
        try:
            return ImageFont.truetype(path, size)
        except OSError:
            continue
    return ImageFont.load_default()


def compose_receipt():
    """A believable till receipt: header, abbreviated items, totals to skip."""
    W, H = 620, 300 + 46 * len(RECEIPT_LINES)
    img = Image.new("RGB", (W, H), (252, 252, 250))
    d = ImageDraw.Draw(img)
    big, mono = receipt_font(34), receipt_font(26)
    y = 30
    for line in ["WALMART", "SUPERCENTER #2251", "555 MAIN ST"]:
        d.text((W // 2, y), line, font=big if y == 30 else mono, fill=(20, 20, 20), anchor="ma")
        y += 42 if y == 30 else 34
    y += 18
    for name, price, _ in RECEIPT_LINES:
        d.text((40, y), name, font=mono, fill=(25, 25, 25))
        d.text((W - 40, y), price, font=mono, fill=(25, 25, 25), anchor="ra")
        y += 46
    y += 12
    for label, amount in [("SUBTOTAL", "23.88"), ("TAX 1  6.75%", "1.61"), ("TOTAL", "25.49")]:
        d.text((40, y), label, font=mono, fill=(25, 25, 25))
        d.text((W - 40, y), amount, font=mono, fill=(25, 25, 25), anchor="ra")
        y += 40
    return img


def scan(img, mode="shelf"):
    """One scan, with backoff on 5xx — rapid bursts hit the platform's limits,
    and the benchmark is measuring recognition, not rate limiting."""
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=85)
    url = f"{WORKER}/scan?mode={mode}&photos=0"
    last = None
    for attempt in range(4):
        req = urllib.request.Request(
            url, data=buf.getvalue(), headers={"Content-Type": "image/jpeg", "User-Agent": UA}
        )
        started = time.time()
        try:
            with urllib.request.urlopen(req, timeout=180) as r:
                body = json.loads(r.read())
            body["_elapsed"] = time.time() - started
            body["_retries"] = attempt
            return body
        except urllib.error.HTTPError as e:
            if e.code < 500 or attempt == 3:
                raise
            last = e
            time.sleep(3 * 2**attempt)
    raise last


def scan_lines(lines, store=""):
    """The production receipt path: OCR text from the phone, POSTed as JSON lines."""
    url = f"{WORKER}/scan?mode=receipt&photos=0"
    payload = json.dumps({"lines": lines, **({"store": store} if store else {})}).encode()
    last = None
    for attempt in range(4):
        req = urllib.request.Request(
            url, data=payload, headers={"Content-Type": "application/json", "User-Agent": UA}
        )
        started = time.time()
        try:
            with urllib.request.urlopen(req, timeout=180) as r:
                body = json.loads(r.read())
            body["_elapsed"] = time.time() - started
            return body
        except urllib.error.HTTPError as e:
            if e.code < 500 or attempt == 3:
                raise
            last = e
            time.sleep(3 * 2**attempt)
    raise last


def norm(name):
    return " ".join("".join(c if c.isalnum() or c == " " else " " for c in name.lower()).split())


def matches(item_name, accept):
    n = norm(item_name)
    return any(a in n or (len(n) >= 4 and n in a) for a in (norm(a) for a in accept))


def score(body, expected, cells=None):
    """expected: {label: [accept aliases]}. Returns a result dict."""
    items = body.get("items") or []
    hits, extras = {}, []
    for item in items:
        label = next((k for k, accept in expected.items() if matches(item["name"], accept)), None)
        if label and label not in hits:
            hits[label] = item
        elif label is None:
            extras.append(item["name"])
    boxed = [i for i in items if isinstance(i.get("box"), list) and len(i["box"]) == 4]
    box_hits = box_total = 0
    if cells:
        for label, item in hits.items():
            box = item.get("box")
            if not (isinstance(box, list) and len(box) == 4):
                continue
            box_total += 1
            cx, cy = (box[0] + box[2]) / 2, (box[1] + box[3]) / 2
            x0, y0, x1, y1 = cells[label]
            slack_x, slack_y = (x1 - x0) * 0.25, (y1 - y0) * 0.25
            if x0 - slack_x <= cx <= x1 + slack_x and y0 - slack_y <= cy <= y1 + slack_y:
                box_hits += 1
    return {
        "recall": (len(hits), len(expected)),
        "missed": sorted(set(expected) - set(hits)),
        "extras": extras,
        "grounded": (len(boxed), len(items)),
        "box_in_cell": (box_hits, box_total) if cells else None,
        "model": (body.get("model") or "none").split("/")[-1],
        "worker_ms": body.get("ms"),
        "round_trip_s": round(body["_elapsed"], 2),
        "store": body.get("store"),
        "items": items,
    }


def report(name, result, store_expected=None):
    got, want = result["recall"]
    parts = [f"recall {got}/{want}"]
    if result["missed"]:
        parts.append("missed: " + ", ".join(result["missed"]))
    if result["extras"]:
        parts.append("extra: " + ", ".join(result["extras"][:4]))
    g, total = result["grounded"]
    parts.append(f"boxes {g}/{total}")
    if result["box_in_cell"] and result["box_in_cell"][1]:
        bh, bt = result["box_in_cell"]
        parts.append(f"in-cell {bh}/{bt}")
    if store_expected is not None:
        ok = (result["store"] or "").lower().find(store_expected.lower()) >= 0
        parts.append(f"store {'✓' if ok else '✗ (' + str(result['store']) + ')'}")
    parts.append(f"{result['model']} {result['worker_ms']}ms worker / {result['round_trip_s']}s total")
    log(f"  {name:<26} " + " · ".join(parts))
    if VERBOSE or result["missed"] or result["extras"]:
        for item in result["items"]:
            box = " @" + ",".join(f"{v:.2f}" for v in item["box"]) if item.get("box") else ""
            log(f"      - {item['name']} x{item.get('quantity')} conf {item.get('confidence')}{box}")
    return result


VERBOSE = False


def main():
    global VERBOSE
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="", help="run only cases whose name contains this")
    ap.add_argument("--pace", type=float, default=2.0, help="seconds between cases")
    ap.add_argument("--verbose", action="store_true", help="print every item, not just misses")
    args = ap.parse_args()
    VERBOSE = args.verbose

    ran = [0]

    def wanted(name):
        if args.only.lower() not in name.lower():
            return False
        if ran[0]:
            time.sleep(args.pace)
        ran[0] += 1
        return True

    log(f"worker: {WORKER}")
    log(f"cache : {CACHE}")
    results = {}

    singles = ["ketchup", "cereal", "peanut butter", "cola"]
    for term in singles:
        name = f"single:{term}"
        if not wanted(name):
            continue
        try:
            img = product_photo(PRODUCTS[term]["search"])
            longest = max(img.size)
            if longest > 1280:
                img = img.resize((img.width * 1280 // longest, img.height * 1280 // longest))
            results[name] = report(name, score(scan(img), {term: PRODUCTS[term]["accept"]}))
        except Exception as e:
            log(f"  {name:<26} FAILED: {e}")

    for label, terms, cols in [
        ("grid:2x2", ["ketchup", "olive oil", "cereal", "cola"], 2),
        ("grid:2x3", ["milk", "pasta", "peanut butter", "coffee", "ketchup", "cereal"], 3),
    ]:
        if not wanted(label):
            continue
        try:
            img, cells = compose_grid(terms, cols)
            img.save(os.path.join(CACHE, label.replace(":", "-") + ".jpg"), "JPEG", quality=85)
            expected = {t: PRODUCTS[t]["accept"] for t in terms}
            results[label] = report(label, score(scan(img), expected, cells))
        except Exception as e:
            log(f"  {label:<26} FAILED: {e}")

    if wanted("receipt"):
        try:
            img = compose_receipt()
            img.save(os.path.join(CACHE, "receipt.jpg"), "JPEG", quality=92)
            expected = {line[0]: line[2] for line in RECEIPT_LINES}
            results["receipt"] = report(
                "receipt", score(scan(img, mode="receipt"), expected), store_expected="walmart"
            )
        except Exception as e:
            log(f"  {'receipt':<26} FAILED: {e}")

    # ---- held-out cases: none of these were seen while tuning ---------------
    for term in ["yogurt", "mustard"]:
        name = f"holdout:single:{term}"
        if not wanted(name):
            continue
        try:
            img = product_photo(PRODUCTS[term]["search"])
            longest = max(img.size)
            if longest > 1280:
                img = img.resize((img.width * 1280 // longest, img.height * 1280 // longest))
            results[name] = report(name, score(scan(img), {term: PRODUCTS[term]["accept"]}))
        except Exception as e:
            log(f"  {name:<26} FAILED: {e}")

    holdout_grid = ["yogurt", "orange juice", "tuna", "rice", "honey", "mustard"]
    if wanted("holdout:grid:2x3"):
        try:
            img, cells = compose_grid(holdout_grid, 3)
            img.save(os.path.join(CACHE, "holdout-grid-2x3.jpg"), "JPEG", quality=85)
            expected = {t: PRODUCTS[t]["accept"] for t in holdout_grid}
            results["holdout:grid:2x3"] = report(
                "holdout:grid:2x3", score(scan(img), expected, cells)
            )
        except Exception as e:
            log(f"  {'holdout:grid:2x3':<26} FAILED: {e}")

    if wanted("holdout:receipt-lines"):
        # The path production actually takes: OCR text straight to the worker.
        try:
            lines = [HOLDOUT_RECEIPT_STORE, "1014 DELL RANGE BLVD"]
            lines += [f"{name} {price}" for name, price, _ in HOLDOUT_RECEIPT_LINES]
            lines += [f"{label} {amount}" for label, amount in HOLDOUT_RECEIPT_JUNK]
            body = scan_lines(lines)
            expected = {line[0]: line[2] for line in HOLDOUT_RECEIPT_LINES}
            result = report(
                "holdout:receipt-lines", score(body, expected), store_expected="kroger"
            )
            results["holdout:receipt-lines"] = result
            avocado = next(
                (i for i in body.get("items", []) if "avocado" in norm(i["name"])), None
            )
            if avocado:
                ok = avocado.get("quantity") == 2
                log(f"      avocado quantity {'✓ 2' if ok else '✗ ' + str(avocado.get('quantity'))} (line said 2 @ 0.99)")
        except Exception as e:
            log(f"  {'holdout:receipt-lines':<26} FAILED: {e}")

    real_dir = os.path.join(CACHE, "real")
    if os.path.isdir(real_dir):
        for fname in sorted(os.listdir(real_dir)):
            if not fname.lower().endswith((".jpg", ".jpeg", ".png")):
                continue
            name = f"real:{fname}"
            if not wanted(name):
                continue
            try:
                img = Image.open(os.path.join(real_dir, fname)).convert("RGB")
                body = scan(img)
                log(f"  {name:<26} {len(body.get('items') or [])} items · "
                    f"{(body.get('model') or 'none').split('/')[-1]} {body.get('ms')}ms")
                for item in (body.get("items") or [])[:12]:
                    box = "  @" + ",".join(f"{v:.2f}" for v in item["box"]) if item.get("box") else ""
                    log(f"      - {item['name']} x{item.get('quantity')} conf {item.get('confidence')}{box}")
            except Exception as e:
                log(f"  {name:<26} FAILED: {e}")

    if results:
        want = sum(r["recall"][1] for r in results.values())
        got = sum(r["recall"][0] for r in results.values())
        extras = sum(len(r["extras"]) for r in results.values())
        log("")
        log(f"overall recall {got}/{want} ({100 * got // max(1, want)}%) · {extras} extras · "
            f"{len(results)} cases")
    return 0 if results else 1


if __name__ == "__main__":
    sys.exit(main())
