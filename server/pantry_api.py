#!/usr/bin/env python3
"""Local Cookery API.

Holds Fireworks and LangSmith keys in process environment. The iOS app never
receives them; it only talks to this process on loopback.
"""
from __future__ import annotations

import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = os.environ.get("PANTRY_API_HOST", "127.0.0.1")
PORT = int(os.environ.get("PANTRY_API_PORT", "8787"))
FIREWORKS_URL = "https://api.fireworks.ai/inference/v1/chat/completions"
LANGSMITH_URL = "https://api.smith.langchain.com/runs"
VISION_MODEL = "accounts/fireworks/models/qwen2p5-vl-7b-instruct"
TEXT_MODEL = "accounts/fireworks/models/llama-v3p1-8b-instruct"

IDENTIFY_PROMPT = """List every distinct grocery product visible on this shelf.
Return ONLY a JSON array:
[{"name": string, "quantity": number or null, "unit": string or null}]
Put the exact retail brand in the name when the label is readable. Do not invent items. Deduplicate.
When a label is ambiguous, prefer brands sold at the shopper's grocery store.
No markdown."""

CROP_PROMPT = """You identify one grocery package from a crop plus OCR.
Return ONLY JSON:
{"brand": string, "product": string, "fill_fraction": number or null, "identity_confidence": number, "fill_confidence": number}
brand is the exact retail brand. product is the item (not the brand alone).
fill_fraction is 0-1 remaining volume if you can see the fill line or package fullness, else null.
identity_confidence and fill_confidence are 0-1. Use 0.99+ only when the label is clearly readable.
Prefer brands sold at the shopper's grocery store and common in their region.
No markdown."""

VISION_CALLS = 0
VISION_CALL_LIMIT = 40
# The limit is per window, not per process lifetime: a lifetime counter turned
# the budget into a kill switch that 429'd every vision call forever once 40
# had ever been made, until someone restarted the server.
VISION_WINDOW_SECONDS = 3600.0
VISION_WINDOW_START = 0.0
LAST_VISION = 0.0
# Handler runs under ThreadingHTTPServer, so the check-then-increment below is
# a race without a lock: two concurrent requests could both pass the limit.
_BUDGET_LOCK = threading.Lock()


def _budget_ok() -> bool:
    global LAST_VISION, VISION_CALLS, VISION_WINDOW_START
    with _BUDGET_LOCK:
        now = time.time()
        if now - VISION_WINDOW_START >= VISION_WINDOW_SECONDS:
            VISION_WINDOW_START = now
            VISION_CALLS = 0
        if VISION_CALLS >= VISION_CALL_LIMIT:
            return False
        if now - LAST_VISION < 1.6:
            return False
        LAST_VISION = now
        VISION_CALLS += 1
        return True


def _utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def _fireworks_key() -> str:
    return os.environ.get("FIREWORKS_API_KEY", "").strip()


def _langsmith_key() -> str:
    return (os.environ.get("LANGSMITH_API_KEY") or os.environ.get("LANGCHAIN_API_KEY") or "").strip()


def _post_json(url: str, body: dict, headers: dict, timeout: int = 60) -> tuple[int, dict | str]:
    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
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


def _patch_json(url: str, body: dict, headers: dict) -> None:
    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers=headers, method="PATCH")
    try:
        urllib.request.urlopen(req, timeout=10).read()
    except (urllib.error.URLError, TimeoutError, OSError):
        return


def langsmith_trace(name: str, inputs: dict, work):
    key = _langsmith_key()
    run_id = str(uuid.uuid4())
    if key:
        _post_json(
            LANGSMITH_URL,
            {
                "id": run_id,
                "name": name,
                "run_type": "llm",
                "start_time": _utc_now(),
                "session_name": "cookery",
                "inputs": inputs,
            },
            {"x-api-key": key, "Content-Type": "application/json"},
            timeout=8,
        )
    try:
        result = work()
    except Exception as exc:
        if key:
            _patch_json(
                f"{LANGSMITH_URL}/{run_id}",
                {"end_time": _utc_now(), "error": str(exc), "outputs": {}},
                {"x-api-key": key, "Content-Type": "application/json"},
            )
        raise
    if key:
        _patch_json(
            f"{LANGSMITH_URL}/{run_id}",
            {"end_time": _utc_now(), "outputs": {"ok": "true"}},
            {"x-api-key": key, "Content-Type": "application/json"},
        )
    return result


def fireworks_chat(model: str, content: list, max_tokens: int) -> str:
    key = _fireworks_key()
    if not key:
        raise RuntimeError("missing_key")
    status, payload = _post_json(
        FIREWORKS_URL,
        {
            "model": model,
            "max_tokens": max_tokens,
            "temperature": 0,
            "messages": [{"role": "user", "content": content}],
        },
        {
            "Authorization": f"Bearer {key}",
            "Content-Type": "application/json",
        },
    )
    if status >= 300 or not isinstance(payload, dict):
        raise RuntimeError("bad_response")
    try:
        return payload["choices"][0]["message"]["content"].strip()
    except (KeyError, IndexError, TypeError, AttributeError) as exc:
        raise RuntimeError("bad_response") from exc


def parse_items(raw: str) -> list[dict]:
    text = raw.strip()
    if text.startswith("```"):
        text = text.replace("```json", "").replace("```", "").strip()
    start = text.find("[")
    end = text.rfind("]")
    if start < 0 or end < start:
        return []
    try:
        rows = json.loads(text[start : end + 1])
    except json.JSONDecodeError:
        return []
    if not isinstance(rows, list):
        return []
    seen: set[str] = set()
    items: list[dict] = []
    for row in rows:
        if not isinstance(row, dict):
            continue
        name = str(row.get("name") or "").strip()
        if not name:
            continue
        key = re.sub(r"\s+", " ", name.lower())
        if key in seen:
            continue
        seen.add(key)
        qty = row.get("quantity")
        if isinstance(qty, int):
            qty = float(qty)
        elif not isinstance(qty, float):
            qty = None
        unit = row.get("unit")
        unit = str(unit).strip() if isinstance(unit, str) and str(unit).strip() else None
        items.append({"name": name, "quantity": qty, "unit": unit})
    return items


def parse_crop(raw: str) -> dict:
    text = raw.strip()
    if text.startswith("```"):
        text = text.replace("```json", "").replace("```", "").strip()
    start = text.find("{")
    end = text.rfind("}")
    data: dict = {}
    if start >= 0 and end > start:
        try:
            parsed = json.loads(text[start : end + 1])
            if isinstance(parsed, dict):
                data = parsed
        except json.JSONDecodeError:
            data = {}
    brand = str(data.get("brand") or "").strip()
    product = str(data.get("product") or "").strip()
    fill = data.get("fill_fraction")
    if isinstance(fill, int):
        fill = float(fill)
    if not isinstance(fill, float):
        fill = None
    if fill is not None:
        fill = min(1.0, max(0.0, fill))
    idc = data.get("identity_confidence")
    fc = data.get("fill_confidence")
    if isinstance(idc, int):
        idc = float(idc)
    if isinstance(fc, int):
        fc = float(fc)
    if not isinstance(idc, float):
        idc = 0.0
    if not isinstance(fc, float):
        fc = 0.0
    return {
        "brand": brand,
        "product": product,
        "fill_fraction": fill,
        "identity_confidence": min(1.0, max(0.0, idc)),
        "fill_confidence": min(1.0, max(0.0, fc)),
    }


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args) -> None:
        sys_stderr = __import__("sys").stderr
        sys_stderr.write("pantry-api: " + (fmt % args) + "\n")

    def _send(self, code: int, payload: dict) -> None:
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _read_json(self) -> dict:
        length = int(self.headers.get("Content-Length") or "0")
        raw = self.rfile.read(length) if length else b"{}"
        data = json.loads(raw.decode("utf-8") or "{}")
        if not isinstance(data, dict):
            raise ValueError("expected object")
        return data

    def do_GET(self) -> None:
        if self.path.rstrip("/") == "/health":
            self._send(
                200,
                {
                    "ok": True,
                    "fireworks": bool(_fireworks_key()),
                    "langsmith": bool(_langsmith_key()),
                },
            )
            return
        self._send(404, {"error": "not_found"})

    def do_POST(self) -> None:
        path = self.path.rstrip("/")
        try:
            if path == "/v1/identify-shelf":
                self._identify()
                return
            if path == "/v1/identify-crop":
                self._identify_crop()
                return
            if path == "/v1/suggest-tonight":
                self._suggest()
                return
        except ValueError:
            # ValueError covers all three malformed-body shapes: invalid JSON
            # (json.JSONDecodeError), a non-UTF-8 body (UnicodeDecodeError),
            # and valid JSON that is not an object (_read_json's own raise).
            # Catching only JSONDecodeError dropped the connection on the
            # other two instead of answering 400.
            self._send(400, {"error": "invalid_json"})
            return
        self._send(404, {"error": "not_found"})

    def _identify(self) -> None:
        body = self._read_json()
        image = str(body.get("image_jpeg_base64") or "").strip()
        if not image:
            self._send(400, {"error": "missing_image"})
            return
        if not _fireworks_key():
            self._send(503, {"error": "missing_key"})
            return
        if not _budget_ok():
            self._send(429, {"error": "budget"})
            return
        store = str(body.get("grocery_store") or "").strip()
        place = str(body.get("place") or "").strip()
        extra = ""
        if store:
            extra += f" Shopper's store: {store}."
        if place:
            extra += f" Region: {place}."

        def work() -> list[dict]:
            content = [
                {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{image}"}},
                {"type": "text", "text": IDENTIFY_PROMPT + extra},
            ]
            text = fireworks_chat(VISION_MODEL, content, 800)
            return parse_items(text)

        try:
            items = langsmith_trace(
                "identify_pantry_items",
                {"model": VISION_MODEL, "bytes": str(len(image))},
                work,
            )
        except RuntimeError as exc:
            code = 503 if str(exc) == "missing_key" else 502
            self._send(code, {"error": str(exc)})
            return
        if not items:
            self._send(422, {"error": "empty_items"})
            return
        self._send(200, {"items": items})

    def _identify_crop(self) -> None:
        body = self._read_json()
        image = str(body.get("image_jpeg_base64") or "").strip()
        ocr = str(body.get("ocr_text") or "").strip()
        store = str(body.get("grocery_store") or "").strip()
        place = str(body.get("place") or "").strip()
        if not image:
            self._send(400, {"error": "missing_image"})
            return
        if not _fireworks_key():
            self._send(503, {"error": "missing_key"})
            return
        if not _budget_ok():
            self._send(429, {"error": "budget"})
            return
        prompt = (
            CROP_PROMPT
            + f"\nOCR: {ocr or 'none'}\nStore: {store or 'unknown'}\nPlace: {place or 'unknown'}"
        )

        def work() -> dict:
            content = [
                {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{image}"}},
                {"type": "text", "text": prompt},
            ]
            text = fireworks_chat(VISION_MODEL, content, 220)
            return parse_crop(text)

        try:
            hit = langsmith_trace(
                "identify_crop",
                {"model": VISION_MODEL, "ocr": ocr[:80]},
                work,
            )
        except RuntimeError as exc:
            code = 503 if str(exc) == "missing_key" else 502
            self._send(code, {"error": str(exc)})
            return
        self._send(200, hit)

    def _suggest(self) -> None:
        body = self._read_json()
        pantry = [str(x) for x in (body.get("pantry") or []) if str(x).strip()]
        ready = [str(x) for x in (body.get("ready") or []) if str(x).strip()]
        almost = [str(x) for x in (body.get("almost") or []) if str(x).strip()]
        if not pantry:
            self._send(200, {"suggestion": None})
            return
        if not _fireworks_key():
            self._send(503, {"error": "missing_key"})
            return
        prompt = (
            f"Pantry: {', '.join(pantry)}.\n"
            f"Ready now: {', '.join(ready) or 'none'}.\n"
            f"Almost: {', '.join(almost) or 'none'}.\n"
            "Write 2 short sentences suggesting what to cook tonight. No intro. No markdown."
        )

        def work() -> str:
            return fireworks_chat(TEXT_MODEL, [{"type": "text", "text": prompt}], 120)

        try:
            text = langsmith_trace(
                "suggest_tonight",
                {"model": TEXT_MODEL, "pantry_count": str(len(pantry))},
                work,
            )
        except RuntimeError as exc:
            self._send(502, {"error": str(exc), "suggestion": None})
            return
        self._send(200, {"suggestion": text})


def main() -> None:
    if not _fireworks_key():
        print("pantry-api: FIREWORKS_API_KEY is empty; /v1 routes will return 503.", flush=True)
    if not _langsmith_key():
        print("pantry-api: LANGSMITH_API_KEY is empty; tracing is off.", flush=True)
    httpd = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"pantry-api listening on http://{HOST}:{PORT} (keys stay in this process)", flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
