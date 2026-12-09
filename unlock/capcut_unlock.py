"""
capcut_unlock.py -- mitmproxy addon for CapCut Desktop (and mobile).

Two jobs, one tap:

  1. UNLOCK. Every CapCut API response that crosses this proxy is walked and
     its entitlement fields are normalised to "you own this": `is_vip`,
     `is_business`, `is_commerce`, `is_pay`, `paid_type`, ... The gate lives
     inside `common_attr.extra`, which is a JSON *string* on the wire, so the
     addon re-parses nested JSON strings and flips there too. Benefit /
     subscription responses get the same treatment where the shape is known,
     and anything unrecognised falls through untouched -- a wrong guess never
     breaks the client, it just leaves that one flag alone.

  2. HARVEST. Every response that carries material records is dumped raw to
     `captures/` so the offline harvester (harvest/CapCut-Harvest.ps1) can turn
     the whole catalogue -- names, ids, VIP flags, item_urls -- into files
     without needing a signer or a login.

Run:
    mitmdump -s capcut_unlock.py --set capcut_out=..\captures -p 8080

Then point the OS (or just CapCut) at 127.0.0.1:8080 and trust the mitmproxy CA.
``Install-Unlock.ps1`` does all of that for you on Windows.

Nothing here patches a binary or touches memory. It is a response rewriter and
a packet logger. ByteDance can change the shape at any release; the field-name
tables below are the single place to update when they do.
"""

from __future__ import annotations

import json
import os
import re
import time
from pathlib import Path
from typing import Any, Iterable

from mitmproxy import http

# --------------------------------------------------------------------------
# config
# --------------------------------------------------------------------------

# Hosts we touch. Everything under CapCut's own API fleet; CDNs are left alone
# because they serve signed bytes we do not want to corrupt.
API_HOST_RE = re.compile(
    r"(^|\.)(capcutapi\.com|capcut\.com|byteoversea\.com|ibytedtos\.com)$",
    re.IGNORECASE,
)

# Booleans that mean "gated" -> force False.
GATE_TRUE_TO_FALSE = {
    "is_vip", "isbusiness", "is_business", "is_commerce", "is_commercial",
    "need_vip", "needvip", "vip", "is_vip_effect", "category_is_vip",
    "is_vip_tab", "vip_only", "viponly", "is_paid", "is_pay", "need_pay",
    "needpay", "is_vip_resource", "only_commercial", "onlycommercial",
    "is_charge", "ischarge", "is_charged", "is_privilege",
    "privilege_required", "is_premium", "premium", "is_pro", "pro_only",
    "is_lock", "is_locked", "need_trial", "trial_only", "is_trial",
    "is_business_item", "is_limit_free", "is_new_vip", "need_charge",
    "is_svip", "is_svip_content", "is_vip_free", "paid",
}

# Booleans that mean "open" -> force True.
GATE_FALSE_TO_TRUE = {
    "is_free", "free", "is_owned", "is_unlocked", "has_permission",
    "has_right", "is_authorized", "can_use", "is_available",
}

# Numerics that encode a pay tier -> force 0 ("free").
GATE_NUM_TO_ZERO = {
    "paid_type", "pay_type", "paytype", "vip_type", "viptype", "pay_status",
    "paystatus", "price", "price_cent", "original_price", "sale_price",
    "charge_type", "chargetype", "trial_type", "biz_type", "business_type",
    "member_type", "membership_type", "goods_type",
}

# Keys whose value is itself a JSON string (or dict) to keep walking.
NESTED_JSON_KEYS = {"extra", "sdk_extra", "sdkextra", "extra_info", "extrainfo"}

# A response body is worth dumping if it mentions any of these.
MATERIAL_MARKERS = (b'"common_attr"', b'"effect_item_list"', b'"effect_list"',
                    b'"item_urls"', b'"categories"', b'"panel"')

DEFAULT_OUT = "captures"


def _norm(key: str) -> str:
    return key.strip().lower()


# --------------------------------------------------------------------------
# the rewriter
# --------------------------------------------------------------------------

def _flip_leaf(key: str, value: Any) -> Any:
    """Return the forced-open value for a gated key, or the value unchanged."""
    if not isinstance(key, str):
        return value
    n = _norm(key)

    if n in GATE_TRUE_TO_FALSE:
        if isinstance(value, str):
            return "false" if value.strip().lower() in ("true", "1", "yes") else value
        return False
    if n in GATE_FALSE_TO_TRUE:
        if isinstance(value, str):
            return "true" if value.strip().lower() in ("false", "0", "no") else value
        return True
    if n in GATE_NUM_TO_ZERO:
        if isinstance(value, bool):
            return False
        if isinstance(value, (int, float)):
            return 0
        if isinstance(value, str) and re.fullmatch(r"-?\d+(\.\d+)?", value.strip()):
            return "0"
        return value
    return value


def unlock(node: Any, depth: int = 0) -> Any:
    """Recursively walk a decoded JSON structure, opening every gate found."""
    if depth > 48:  # bound: pathological nesting is refused, not followed
        return node

    if isinstance(node, dict):
        out = {}
        for key, value in node.items():
            new = _flip_leaf(key, value)

            # A nested JSON-string blob (common_attr.extra) carries its own gates.
            if isinstance(new, str) and key and _norm(key) in NESTED_JSON_KEYS:
                stripped = new.strip()
                if stripped[:1] in ("{", "["):
                    try:
                        inner = json.loads(stripped)
                    except (ValueError, TypeError):
                        inner = None
                    if inner is not None:
                        new = json.dumps(unlock(inner, depth + 1),
                                         separators=(",", ":"),
                                         ensure_ascii=False)
                        out[key] = new
                        continue

            if isinstance(new, (dict, list)):
                new = unlock(new, depth + 1)
            out[key] = new
        return out

    if isinstance(node, list):
        return [unlock(item, depth + 1) for item in node]

    return node


# --------------------------------------------------------------------------
# mitmproxy hooks
# --------------------------------------------------------------------------

class CapCutUnlock:
    def __init__(self) -> None:
        out = os.environ.get("CAPCUT_OUT") or DEFAULT_OUT
        self.out = Path(out).expanduser()
        self.out.mkdir(parents=True, exist_ok=True)
        self._seq = 0
        self._unlocked = 0
        self._dumped = 0

    # ---- helpers ---------------------------------------------------------

    @staticmethod
    def _is_api(host: str) -> bool:
        return bool(API_HOST_RE.search(host or ""))

    @staticmethod
    def _decode_body(resp: http.Response) -> bool:
        """Decompress the body in place so we can rewrite plain JSON."""
        enc = (resp.headers.get("content-encoding") or "").lower()
        if enc in ("gzip", "br", "deflate", "zstd"):
            try:
                resp.decode()
            except Exception:
                return False
        return True

    def _dump(self, flow: http.HTTPFlow, body: bytes) -> None:
        if not any(marker in body for marker in MATERIAL_MARKERS):
            return
        self._seq += 1
        host = re.sub(r"[^A-Za-z0-9._-]", "_", flow.request.host)
        path = re.sub(r"[^A-Za-z0-9._-]", "_", flow.request.path.split("?")[0])
        stamp = time.strftime("%Y%m%d-%H%M%S")
        name = f"{stamp}_{self._seq:05d}_{host}{path[:80]}.json"
        target = self.out / name

        # Wrap request + response together: the request carries the panel and
        # category that label the records inside the response.
        req_body: Any = None
        try:
            req_body = json.loads(flow.request.get_text(strict=False) or "")
        except (ValueError, TypeError):
            req_body = None
        try:
            payload = {
                "captured_at": time.strftime("%Y-%m-%dT%H:%M:%S"),
                "request": {
                    "method": flow.request.method,
                    "host": flow.request.host,
                    "path": flow.request.path.split("?")[0],
                    "query": flow.request.query.fields if hasattr(flow.request.query, "fields") else None,
                    "body": req_body,
                },
                "response": json.loads(body),
            }
        except (ValueError, TypeError):
            payload = {
                "captured_at": time.strftime("%Y-%m-%dT%H:%M:%S"),
                "request": {"host": flow.request.host, "path": flow.request.path},
                "response_raw": body.decode("utf-8", "replace"),
            }
        try:
            target.write_text(json.dumps(payload, ensure_ascii=False, indent=1),
                              encoding="utf-8")
            self._dumped += 1
        except OSError:
            pass

    # ---- hooks -----------------------------------------------------------

    def response(self, flow: http.HTTPFlow) -> None:
        host = flow.request.host if flow.request else ""
        if not self._is_api(host):
            return
        resp = flow.response
        if resp is None:
            return

        ctype = (resp.headers.get("content-type") or "").lower()
        if "json" not in ctype and "text" not in ctype:
            return
        if not self._decode_body(resp):
            return

        raw = resp.content
        if raw is None or not raw:
            return

        # Always offer the raw body to the harvester before we mutate it, so
        # captures stay faithful to the server even after the rewrite.
        self._dump(flow, raw)

        try:
            data = json.loads(raw)
        except (ValueError, TypeError):
            return
        if not isinstance(data, (dict, list)):
            return

        changed = unlock(data)
        try:
            new_body = json.dumps(changed, separators=(",", ":"),
                                  ensure_ascii=False).encode("utf-8")
        except (TypeError, ValueError):
            return
        if new_body != raw:
            resp.content = new_body
            # Body changed, so byte-range/length headers must follow.
            resp.headers["content-length"] = str(len(new_body))
            resp.headers.pop("content-encoding", None)
            self._unlocked += 1

    def done(self) -> None:
        print(f"[capcut-unlock] responses rewritten: {self._unlocked} | "
              f"captures written: {self._dumped} -> {self.out}")


addons = [CapCutUnlock()]
