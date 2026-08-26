#!/usr/bin/env python3
"""The phone's OCR vs the Worker's vision models, on the same receipts.

eval_scan.py measures the Worker's receipt scan against one rendered receipt.
This answers the question that decides the app's architecture: would Apple
Vision OCR on the phone read those same receipts better than the vision model
does — including on the imperfect photos a phone actually takes?

Three receipt layouts (different stores, abbreviation styles, quantity
notations), each rendered clean and then perturbed the way kitchen photos go
wrong: tilt/perspective, slight blur, dim + shadow, heavy JPEG. For each image
both paths run:

  device  swiftc-compiled scripts/receipt_ocr.swift — the same Vision request
          the app would run — scored on line capture: is each purchased line's
          printed text recovered (fuzzily, >=0.75) in some OCR row?
  server  POST /scan?mode=receipt — scored two ways: enumeration (a returned
          item matches the line's accept aliases) and, looser, item count.

Line capture vs enumeration is the honest comparison: OCR returns the printed
abbreviation, the vision model returns an expanded name, and both are then one
naming step away from a pantry row. What this measures is which one still
*has* the line at all — the step that cannot be repaired downstream.

  python3 scripts/receipt_bench.py                # both paths, all cases
  python3 scripts/receipt_bench.py --skip-server  # device only (no network)
  COOKERY_WORKER=... python3 scripts/receipt_bench.py
"""

import argparse
import difflib
import io
import json
import os
import subprocess
import sys
import time
import urllib.request

try:
    from PIL import Image, ImageDraw, ImageFilter, ImageFont
except ImportError:
    sys.exit("Pillow is required: python3 -m pip install Pillow")

WORKER = os.environ.get("COOKERY_WORKER", "https://cookery-recipes.ceo-0ee.workers.dev")
CACHE = os.path.join(os.environ.get("TMPDIR", "/tmp"), "pantry-receipt-bench")
OCR_BIN = os.path.join(CACHE, "receipt_ocr")
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Each line: (printed text, price, accept aliases for the expanded name).
RECEIPTS = {
    "walmart": {
        "header": ["WALMART", "SUPERCENTER #2251", "555 MAIN ST"],
        "store": "walmart",
        "lines": [
            ("GV WHL MLK GAL", "3.48", ["milk"]),
            ("BNLS SKNLS CHKN BRST", "8.97", ["chicken"]),
            ("LG EGGS 18CT", "4.12", ["egg"]),
            ("WHT SNDWCH BREAD", "2.28", ["bread"]),
            ("HNZ TOM KETCHUP", "3.79", ["ketchup"]),
            ("BAN", "1.24", ["banana"]),
        ],
    },
    "kroger": {
        "header": ["KROGER", "STORE 00512", "OPEN 6AM-11PM"],
        "store": "kroger",
        "lines": [
            ("KRO 2% RDCD FAT MILK", "2.99", ["milk"]),
            ("2 @ 1.50 ROMA TOMATOES", "3.00", ["tomato"]),
            ("CHKN THGH BNLS", "6.49", ["chicken"]),
            ("SHRD MOZZ CHS 16OZ", "4.29", ["mozzarella", "cheese"]),
            ("PNT BTR CRMY", "3.19", ["peanut butter"]),
            ("GRND BF 80/20", "5.99", ["beef"]),
            ("AVCDO HASS", "1.25", ["avocado"]),
            ("SPGHTTI 16 OZ", "1.49", ["spaghetti", "pasta"]),
        ],
    },
    "safeway": {
        "header": ["SAFEWAY", "STORE #1123  REG #04", "GROCERY"],
        "store": "safeway",
        "lines": [
            ("LUC WHT BRD 20OZ", "2.99", ["bread"]),
            ("SIG SEL OJ 64FLOZ", "4.49", ["orange juice", "juice"]),
            ("YOPLT YGRT STRW", "0.89", ["yogurt", "yoghurt"]),
            ("QKR OATS OLD FSHN", "4.79", ["oat"]),
            ("FRSH EXP SALAD MIX", "3.49", ["salad", "lettuce"]),
            ("JIF PNT BTR 40OZ", "5.29", ["peanut butter"]),
            ("DZN LRG EGGS", "3.99", ["egg"]),
        ],
    },
}


def log(msg):
    print(msg, flush=True)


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


def compose(spec):
    lines = spec["lines"]
    W, H = 620, 330 + 46 * len(lines)
    img = Image.new("RGB", (W, H), (252, 252, 250))
    d = ImageDraw.Draw(img)
    big, mono = receipt_font(34), receipt_font(26)
    y = 30
    for i, line in enumerate(spec["header"]):
        d.text((W // 2, y), line, font=big if i == 0 else mono, fill=(20, 20, 20), anchor="ma")
        y += 42 if i == 0 else 34
    y += 18
    subtotal = 0.0
    for name, price, _ in lines:
        d.text((40, y), name, font=mono, fill=(25, 25, 25))
        d.text((W - 40, y), price, font=mono, fill=(25, 25, 25), anchor="ra")
        subtotal += float(price)
        y += 46
    y += 12
    tax = round(subtotal * 0.0675, 2)
    for label, amount in [
        ("SUBTOTAL", f"{subtotal:.2f}"),
        ("TAX 1  6.75%", f"{tax:.2f}"),
        ("TOTAL", f"{subtotal + tax:.2f}"),
    ]:
        d.text((40, y), label, font=mono, fill=(25, 25, 25))
        d.text((W - 40, y), amount, font=mono, fill=(25, 25, 25), anchor="ra")
        y += 40
    return img


# ---- photo-realism perturbations -------------------------------------------


def perturb_clean(img):
    return img


def perturb_tilt(img):
    """Slight rotation plus perspective, as a hand-held photo of paper."""
    rotated = img.rotate(3.5, expand=True, fillcolor=(180, 176, 168), resample=Image.BICUBIC)
    w, h = rotated.size
    # Mild keystone: top edge pinched, as when the phone leans over the paper.
    coeffs = perspective_coeffs(
        [(0, 0), (w, 0), (w, h), (0, h)],
        [(w * 0.06, h * 0.02), (w * 0.96, 0), (w, h), (0, h * 0.99)],
    )
    return rotated.transform((w, h), Image.PERSPECTIVE, coeffs, Image.BICUBIC, fillcolor=(180, 176, 168))


def perspective_coeffs(source, target):
    import numpy  # stdlib-adjacent on this machine via Pillow's dependency

    matrix = []
    for (x, y), (u, v) in zip(target, source):
        matrix.append([x, y, 1, 0, 0, 0, -u * x, -u * y])
        matrix.append([0, 0, 0, x, y, 1, -v * x, -v * y])
    A = numpy.array(matrix, dtype=float)
    B = numpy.array([c for point in source for c in point], dtype=float)
    return numpy.linalg.solve(A, B).tolist()


def perturb_blur(img):
    return img.filter(ImageFilter.GaussianBlur(1.1))


def perturb_dim(img):
    """Underexposed with a shadow falling across one side."""
    dark = img.point(lambda v: int(v * 0.55))
    w, h = dark.size
    shade = Image.new("L", (w, h), 0)
    ImageDraw.Draw(shade).polygon([(0, 0), (w // 2, 0), (w // 5, h), (0, h)], fill=90)
    return Image.composite(dark.point(lambda v: int(v * 0.6)), dark, shade)


def perturb_jpeg(img):
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=28)
    return Image.open(io.BytesIO(buf.getvalue())).convert("RGB")


PERTURBATIONS = [
    ("clean", perturb_clean),
    ("tilt", perturb_tilt),
    ("blur", perturb_blur),
    ("dim", perturb_dim),
    ("jpeg", perturb_jpeg),
]

# ---- scoring ----------------------------------------------------------------


def norm(text):
    return " ".join(
        "".join(c if c.isalnum() or c == " " else " " for c in text.lower()).split()
    )


def line_captured(printed, ocr_rows):
    """True when some OCR row contains this printed line, fuzzily.

    Substring ratio, not whole-row ratio: the OCR row carries the price too
    ("GV WHL MLK GAL 3.48"), which is exactly right for the app's parser and
    must not count against capture.
    """
    want = norm(printed)
    for row in ocr_rows:
        have = norm(row)
        if want in have:
            return True
        if difflib.SequenceMatcher(None, want, have[: len(want) + 8]).ratio() >= 0.75:
            return True
    return False


def alias_match(name, accepts):
    n = norm(name)
    return any(a in n or (len(n) >= 4 and n in a) for a in (norm(a) for a in accepts))


def scan_server(path, retries=4):
    with open(path, "rb") as f:
        body = f.read()
    return post_scan(body, "image/jpeg", retries)


def scan_lines(lines, retries=4):
    """The path the app actually takes now: OCR rows to the text model."""
    return post_scan(json.dumps({"lines": lines}).encode(), "application/json", retries)


def post_scan(body, content_type, retries=4):
    url = f"{WORKER}/scan?mode=receipt&photos=0"
    last = None
    for attempt in range(retries):
        req = urllib.request.Request(
            url, data=body,
            headers={"Content-Type": content_type, "User-Agent": "Cookery-dev-receipt-bench/1.0"},
        )
        started = time.time()
        try:
            with urllib.request.urlopen(req, timeout=180) as r:
                out = json.loads(r.read())
            out["_elapsed"] = round(time.time() - started, 2)
            return out
        except urllib.error.HTTPError as e:
            if e.code < 500 or attempt == retries - 1:
                raise
            last = e
            time.sleep(3 * 2**attempt)
    raise last


def build_ocr():
    os.makedirs(CACHE, exist_ok=True)
    src = os.path.join(ROOT, "scripts", "receipt_ocr.swift")
    if os.path.exists(OCR_BIN) and os.path.getmtime(OCR_BIN) >= os.path.getmtime(src):
        return
    log("building receipt_ocr…")
    subprocess.run(["swiftc", "-O", src, "-o", OCR_BIN], check=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--skip-server", action="store_true")
    ap.add_argument("--only", default="", help="run only cases whose name contains this")
    ap.add_argument("--pace", type=float, default=2.0)
    args = ap.parse_args()

    build_ocr()
    os.makedirs(CACHE, exist_ok=True)

    cases = []  # (case name, path, spec)
    for store, spec in RECEIPTS.items():
        base = compose(spec)
        for pname, fn in PERTURBATIONS:
            name = f"{store}:{pname}"
            if args.only and args.only not in name:
                continue
            path = os.path.join(CACHE, f"{store}-{pname}.jpg")
            fn(base).save(path, "JPEG", quality=88 if pname != "jpeg" else 92)
            cases.append((name, path, spec))

    if not cases:
        sys.exit("no cases matched --only")

    ocr_out = json.loads(
        subprocess.run([OCR_BIN] + [p for _, p, _ in cases], capture_output=True, check=True).stdout
    )

    def enumerate_hits(items, spec):
        hit_labels = set()
        for item in items:
            for printed, _, accepts in spec["lines"]:
                if printed not in hit_labels and alias_match(item.get("name", ""), accepts):
                    hit_labels.add(printed)
                    break
        return hit_labels

    device_total = hybrid_total = server_total = want_total = 0
    log(f"{'case':<16} {'ocr lines':<10} {'hybrid: ocr+text-LLM':<34} {'photo: vision model':<34} notes")
    for name, path, spec in cases:
        want = len(spec["lines"])
        want_total += want
        rows_ = ocr_out.get(os.path.basename(path), {}).get("lines", [])
        captured = sum(1 for printed, _, _ in spec["lines"] if line_captured(printed, rows_))
        device_total += captured
        dcol = f"{captured}/{want}"
        ms = ocr_out.get(os.path.basename(path), {}).get("ms", "?")

        if args.skip_server:
            log(f"{name:<16} {dcol:<10} {'(skipped)':<34} {'(skipped)':<34} ocr {ms}ms")
            continue

        try:
            hbody = scan_lines(rows_)
            hitems = hbody.get("items") or []
            hhits = enumerate_hits(hitems, spec)
            hybrid_total += len(hhits)
            hmissed = [p for p, _, _ in spec["lines"] if p not in hhits]
            hstore = "s✓" if spec["store"] in (hbody.get("store") or "").lower() else "s✗"
            hcol = f"{len(hhits)}/{want} {hstore} {hbody.get('ms')}ms" + (
                f" missed: {hmissed[0][:14]}" if hmissed else ""
            )
        except Exception as e:
            hcol = f"FAILED: {e}"
        time.sleep(args.pace)

        try:
            body = scan_server(path)
            items = body.get("items") or []
            hits = enumerate_hits(items, spec)
            server_total += len(hits)
            smissed = [p for p, _, _ in spec["lines"] if p not in hits]
            sstore = "s✓" if spec["store"] in (body.get("store") or "").lower() else "s✗"
            scol = f"{len(hits)}/{want} {sstore} {body.get('ms')}ms" + (
                f" missed: {smissed[0][:14]}" if smissed else ""
            )
        except Exception as e:
            scol = f"FAILED: {e}"
        log(f"{name:<16} {dcol:<10} {hcol:<34} {scol:<34} ocr {ms}ms")
        time.sleep(args.pace)

    log("")
    log(f"device line capture   : {device_total}/{want_total} ({100 * device_total // max(1, want_total)}%)")
    if not args.skip_server:
        log(f"hybrid item recall    : {hybrid_total}/{want_total} ({100 * hybrid_total // max(1, want_total)}%)")
        log(f"photo-path item recall: {server_total}/{want_total} ({100 * server_total // max(1, want_total)}%)")


if __name__ == "__main__":
    main()
