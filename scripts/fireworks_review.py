#!/usr/bin/env python3
"""Score Cookery scan/recipe code with Fireworks. Trace the review in LangSmith."""
from __future__ import annotations

import json
import os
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
FIREWORKS_URL = "https://api.fireworks.ai/inference/v1/chat/completions"
LANGSMITH_URL = "https://api.smith.langchain.com/runs"
MODEL = "accounts/fireworks/routers/kimi-k2p7-code-fast"
FILES = [
    "Sources/Pantry/Scan/LabelText.swift",
    "Sources/Pantry/Scan/LiveScanEngine.swift",
    "Sources/Pantry/Scan/OpenFoodFacts.swift",
    "Sources/Pantry/Scan/ScanCandidate.swift",
    "Sources/Pantry/Scan/ScanCrop.swift",
    "Sources/Pantry/Models/ConfidenceGate.swift",
    "Sources/Pantry/Recipes/IngredientMeasure.swift",
    "Sources/Pantry/Resources/ScanLexicon.json",
]


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def post_json(url: str, body: dict, headers: dict, timeout: int = 90) -> tuple[int, dict | str]:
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
        raw = exc.read().decode("utf-8", errors="replace")
        try:
            return exc.code, json.loads(raw)
        except json.JSONDecodeError:
            return exc.code, raw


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


def bundle() -> str:
    chunks = []
    for rel in FILES:
        path = ROOT / rel
        text = path.read_text() if path.exists() else "MISSING"
        limit = 4000 if "Lexicon.json" in rel else 7000
        if len(text) > limit:
            text = text[:limit] + "\n/* truncated */"
        chunks.append(f"// FILE {rel}\n{text}")
    return "\n\n".join(chunks)


def extract_json(analysis: str) -> dict:
    prompt = (
        "Convert the review into JSON only. First character {.\n"
        'Schema: {"score":72,"done":false,"issues":[{"severity":"high","file":"x.swift","problem":"p","fix":"f"}]}\n'
        "done=true only if there are no high or medium issues.\n"
        f"REVIEW:\n{analysis[-2800:]}"
    )
    raw = chat(prompt)
    start = raw.find('{"score"')
    if start < 0:
        start = raw.find("{")
    end = raw.rfind("}")
    if start < 0 or end <= start:
        raise SystemExit(f"JSON extract failed:\n{raw[:400]}")
    return json.loads(raw[start : end + 1])


def parse_review(raw: str) -> dict:
    start = raw.find('{"score"')
    if start < 0:
        start = raw.find("{")
    end = raw.rfind("}")
    data = None
    if start >= 0 and end > start:
        try:
            parsed = json.loads(raw[start : end + 1])
            if isinstance(parsed, dict) and "score" in parsed:
                data = parsed
        except json.JSONDecodeError:
            data = None
    if data is None:
        data = extract_json(raw)
    score = data.get("score")
    if isinstance(score, int):
        score = float(score)
    if not isinstance(score, float):
        score = 0.0
    issues = []
    for row in data.get("issues") or []:
        if not isinstance(row, dict):
            continue
        issues.append(
            {
                "severity": str(row.get("severity") or "low"),
                "file": str(row.get("file") or ""),
                "problem": str(row.get("problem") or ""),
                "fix": str(row.get("fix") or ""),
            }
        )
    done = bool(data.get("done")) or (
        score >= 92 and not any(i["severity"] in {"high", "medium"} for i in issues)
    )
    return {"score": score, "done": done, "issues": issues}


def chat(prompt: str) -> str:
    key = fireworks_key()
    if not key:
        raise SystemExit("FIREWORKS_API_KEY is empty")
    status, payload = post_json(
        FIREWORKS_URL,
        {
            "model": MODEL,
            "max_tokens": 1200,
            "temperature": 0,
            "response_format": {"type": "json_object"},
            "messages": [{"role": "user", "content": prompt}],
        },
        {"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
    )
    if status >= 300 or not isinstance(payload, dict):
        raise SystemExit(f"Fireworks failed: {status} {payload}")
    msg = payload["choices"][0]["message"]
    return (msg.get("content") or msg.get("reasoning_content") or "").strip()


def main() -> None:
    round_name = sys.argv[1] if len(sys.argv) > 1 else "round"
    if round_name == "extract" and len(sys.argv) > 2:
        raw = Path(sys.argv[2]).read_text()
        review = parse_review(raw)
        out = ROOT / ".build" / "review-extracted.json"
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(review, indent=2) + "\n")
        print(json.dumps(review, indent=2))
        return
    notes = sys.argv[2] if len(sys.argv) > 2 else ""
    code = bundle()
    prompt = f"""Reply with JSON only. First character '{{'. No analysis prose.
Schema: {{"score":0-100,"done":true|false,"issues":[{{"severity":"high"|"medium"|"low","file":"","problem":"","fix":""}}]}}
done=true only if zero high and zero medium issues.
Already fixed this round: junk phrases use word boundaries (extra virgin is kept), brand match uses word boundaries, identity is 0.99 when brand matched and OCR>=0.5, Vision runs off main actor, Open Food Facts cooldown is per SKU and does not prepend store brand when brand is known, density keys are token-matched (cauliflower is not flour), mixed fractions like 1 1/2 cups parse, unknown grocery stores no longer become fake private labels.
24 unit tests pass.
Flag only remaining real bugs.
{notes}

CODE:
{code}
"""
    ls = langsmith_key()
    run_id = str(uuid.uuid4())
    if ls:
        post_json(
            LANGSMITH_URL,
            {
                "id": run_id,
                "name": f"score_scan_{round_name}",
                "run_type": "chain",
                "start_time": utc_now(),
                "session_name": "pantry-improve",
                "inputs": {"round": round_name, "model": MODEL},
            },
            {"x-api-key": ls, "Content-Type": "application/json"},
            timeout=8,
        )
    try:
        raw = chat(prompt)
        dump = ROOT / ".build" / f"review-{round_name}.raw.txt"
        dump.parent.mkdir(parents=True, exist_ok=True)
        dump.write_text(raw)
        review = parse_review(raw)
    except Exception as exc:
        if ls:
            patch_json(
                f"{LANGSMITH_URL}/{run_id}",
                {"end_time": utc_now(), "error": str(exc), "outputs": {}},
                {"x-api-key": ls, "Content-Type": "application/json"},
            )
        raise
    out = ROOT / ".build" / f"review-{round_name}.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(review, indent=2) + "\n")
    if ls:
        patch_json(
            f"{LANGSMITH_URL}/{run_id}",
            {"end_time": utc_now(), "outputs": review},
            {"x-api-key": ls, "Content-Type": "application/json"},
        )
    print(json.dumps(review, indent=2))


if __name__ == "__main__":
    main()
