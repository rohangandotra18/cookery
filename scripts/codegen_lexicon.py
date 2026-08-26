#!/usr/bin/env python3
"""Build-time lexicon. One cheap Fireworks call, traced in LangSmith. iOS never sees keys."""
from __future__ import annotations

import json
import os
import re
import ssl
import sys
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timezone
from pathlib import Path

try:
    import certifi

    SSL_CTX = ssl.create_default_context(cafile=certifi.where())
except ImportError:
    SSL_CTX = ssl.create_default_context()

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "Sources" / "Pantry" / "Resources" / "ScanLexicon.json"
FIREWORKS_URL = "https://api.fireworks.ai/inference/v1/chat/completions"
LANGSMITH_URL = "https://api.smith.langchain.com/runs"
MODEL = "accounts/fireworks/routers/kimi-k2p7-code-fast"

BASE = {
    "brands": [
        "365", "annie's", "barilla", "best foods", "boar's head", "bush's",
        "campbell", "chobani", "classico", "daisy", "dave's killer", "fage",
        "good & gather", "great value", "heinz", "hellmann's", "hidden valley",
        "horizon", "jif", "kellogg's", "kirkland", "kraft", "lucerne", "mutti",
        "nature's own", "nestle", "nutella", "o organics", "organic valley",
        "pepperidge farm", "progresso", "rao's", "signature select", "silk",
        "simple truth", "skippy", "smucker's", "specially selected", "tillamook",
        "trader joe's",
    ],
    "skip": [
        "best by", "calories", "distributed by", "ingredients",
        "net wt", "nutrition facts", "per serving", "use by",
    ],
    "stores": {
        "Aldi": ["simply nature", "never any", "specially selected"],
        "Costco": ["kirkland"],
        "H-E-B": ["h-e-b", "heb"],
        "Kroger": ["kroger", "simple truth", "private selection"],
        "Publix": ["publix", "greenwise"],
        "Safeway": ["safeway", "signature select", "o organics", "lucerne"],
        "Target": ["good & gather", "favorite day"],
        "Trader Joe's": ["trader joe's"],
        "Walmart": ["great value"],
        "Whole Foods": ["365"],
    },
    "densities": [
        {"keys": ["water", "stock", "broth", "juice"], "g_ml": 1.0},
        {"keys": ["olive oil", "oil", "vegetable oil"], "g_ml": 0.91},
        {"keys": ["butter", "ghee"], "g_ml": 0.91},
        {"keys": ["milk"], "g_ml": 1.03},
        {"keys": ["cream"], "g_ml": 0.994},
        {"keys": ["yogurt", "yoghurt"], "g_ml": 1.06},
        {"keys": ["honey"], "g_ml": 1.42},
        {"keys": ["maple syrup", "syrup"], "g_ml": 1.32},
        {"keys": ["flour"], "g_ml": 0.53},
        {"keys": ["sugar"], "g_ml": 0.85},
        {"keys": ["brown sugar"], "g_ml": 0.80},
        {"keys": ["rice"], "g_ml": 0.75},
        {"keys": ["oat", "oats"], "g_ml": 0.41},
        {"keys": ["salt"], "g_ml": 1.20},
        {"keys": ["peanut butter"], "g_ml": 1.08},
        {"keys": ["tomato", "tomato sauce"], "g_ml": 0.96},
        {"keys": ["vinegar"], "g_ml": 1.01},
        {"keys": ["wine"], "g_ml": 0.99},
        {"keys": ["cheese"], "g_ml": 0.96},
        {"keys": ["sour cream"], "g_ml": 1.01},
    ],
}

PROMPT = (
    'Reply with a JSON array of 25 lowercase US grocery food brand names that are NOT '
    "kirkland, lucerne, kraft, heinz, skippy, jif, chobani, barilla, tillamook. "
    "JSON array of strings only. Example: [\"brand a\",\"brand b\"]"
)


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def post_json(url: str, body: dict, headers: dict, timeout: int = 60) -> tuple[int, dict | str]:
    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers=headers, method="POST")
    req.add_header("User-Agent", "CookeryBuild/1.0")
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=SSL_CTX) as resp:
            raw = resp.read().decode("utf-8")
            try:
                return resp.status, json.loads(raw)
            except json.JSONDecodeError:
                return resp.status, raw
    except urllib.error.HTTPError as exc:
        raw = extra = exc.read().decode("utf-8", errors="replace")
        try:
            return exc.code, json.loads(raw)
        except json.JSONDecodeError:
            return exc.code, extra


def patch_json(url: str, body: dict, headers: dict) -> None:
    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers=headers, method="PATCH")
    req.add_header("User-Agent", "CookeryBuild/1.0")
    try:
        urllib.request.urlopen(req, timeout=10, context=SSL_CTX).read()
    except (urllib.error.URLError, TimeoutError, OSError):
        return


def fireworks_key() -> str:
    return os.environ.get("FIREWORKS_API_KEY", "").strip()


def langsmith_key() -> str:
    return (os.environ.get("LANGSMITH_API_KEY") or os.environ.get("LANGCHAIN_API_KEY") or "").strip()


def chat(prompt: str) -> str:
    key = fireworks_key()
    if not key:
        raise SystemExit("FIREWORKS_API_KEY is empty. Load it in the shell, then rerun.")
    status, payload = post_json(
        FIREWORKS_URL,
        {
            "model": MODEL,
            "max_tokens": 250,
            "temperature": 0,
            "messages": [{"role": "user", "content": prompt}],
        },
        {"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
    )
    if status >= 300 or not isinstance(payload, dict):
        raise SystemExit(f"Fireworks failed: {status} {payload}")
    msg = payload["choices"][0]["message"]
    content = (msg.get("content") or msg.get("reasoning_content") or "").strip()
    return content


def extra_brands(raw: str) -> list[str]:
    start = raw.find("[")
    end = raw.rfind("]")
    names: list[str] = []
    if start >= 0 and end > start:
        try:
            parsed = json.loads(raw[start : end + 1])
            if isinstance(parsed, list):
                names = [str(x).strip().lower() for x in parsed if str(x).strip()]
        except json.JSONDecodeError:
            names = []
    if len(names) < 8:
        names = [m.lower() for m in re.findall(r'"([^"]{2,40})"', raw)]
    blocked = {"brand a", "brand b", "example"}
    clean = []
    seen = set()
    for name in names:
        if name in blocked or name in seen:
            continue
        if not any(ch.isalpha() for ch in name):
            continue
        seen.add(name)
        clean.append(name)
    return clean


def main() -> None:
    ls_key = langsmith_key()
    run_id = str(uuid.uuid4())
    if ls_key:
        post_json(
            LANGSMITH_URL,
            {
                "id": run_id,
                "name": "codegen_on_device_lexicon",
                "run_type": "llm",
                "start_time": utc_now(),
                "session_name": "pantry-build",
                "inputs": {"model": MODEL, "purpose": "extra grocery brands for receipt OCR"},
            },
            {"x-api-key": ls_key, "Content-Type": "application/json"},
            timeout=8,
        )
    try:
        raw = chat(PROMPT)
        extras = extra_brands(raw)
    except Exception as exc:
        if ls_key:
            patch_json(
                f"{LANGSMITH_URL}/{run_id}",
                {"end_time": utc_now(), "error": str(exc), "outputs": {}},
                {"x-api-key": ls_key, "Content-Type": "application/json"},
            )
        raise
    brands = sorted(set(BASE["brands"]) | set(extras))
    lexicon = {
        "source": MODEL,
        "brands": brands,
        "skip": BASE["skip"],
        "stores": BASE["stores"],
        "densities": BASE["densities"],
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(lexicon, indent=2) + "\n")
    if ls_key:
        patch_json(
            f"{LANGSMITH_URL}/{run_id}",
            {
                "end_time": utc_now(),
                "outputs": {
                    "extra": str(len(extras)),
                    "brands": str(len(brands)),
                    "raw_preview": raw[:180],
                },
            },
            {"x-api-key": ls_key, "Content-Type": "application/json"},
        )
    print(f"wrote {OUT.relative_to(ROOT)} ({len(brands)} brands, {len(extras)} from Fireworks)", flush=True)


if __name__ == "__main__":
    sys.exit(main())
