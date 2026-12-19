"""Counterfactual uncached token prices for the same recorded memory trials."""
from __future__ import annotations

from decimal import Decimal
import json
import re


def estimate(folder, currency, input_price, output_price, version):
    if not re.fullmatch(r"[A-Z]{3}", currency) or not version.strip():
        raise ValueError("specify currency and the date or source of the price assumption")
    for price in (input_price, output_price):
        if not re.fullmatch(r"[0-9]{1,9}(?:\.[0-9]{1,9})?", price):
            raise ValueError("prices must be non-negative plain decimals per million tokens")
    source = json.loads((folder / "summary.json").read_text(encoding="utf-8"))
    if not source.get("answers") or not source.get("model"):
        raise ValueError("no recorded local memory answers")
    i, o = Decimal(input_price), Decimal(output_price)

    def amount(n):
        return format(n.quantize(Decimal("0.000000001")), "f") if n is not None else None

    totals = {}
    for method, group in source["answers"].items():
        s = group["all"]
        n, passes = s["planned"], s["passes"]
        if not 0 <= passes <= s["executed"] <= n or not 0 <= s["receipts"] <= s["executed"]:
            raise ValueError("inconsistent receipt counts")
        total = (s["input_tokens"]*i + s["output_tokens"]*o) / 1_000_000
        complete = n > 0 and s["receipts"] == n
        totals[method] = {
            "planned": n, "passed": passes, "missing_usage": n-s["receipts"],
            "total": amount(total) if complete else None,
            "per_request": amount(total/n) if complete else None,
            "per_pass": amount(total/passes) if complete and passes else None,
        }
    return {
        "basis": "假设本地记录的 token 全按指定非缓存单价计费，包含失败请求。实际未调用云服务。",
        "limits": "换模型会改变分词和答题表现。这里未估计硬件、索引、工具或缓存折扣。",
        "currency": currency, "price_version": version, "input_per_million": input_price,
        "output_per_million": output_price, "run_utc": source["utc"],
        "local_model_sha256": source["model"]["file_sha256"], "estimates": totals,
    }
