#!/usr/bin/env python3
"""Heuristic SPEEDUP suggestions for 03_trace from 01_capacity results."""

from __future__ import annotations

import argparse
import csv
import json
from pathlib import Path
from typing import Any


DEFAULT_TRACE_RPS = {
    "mooncake": 6.56,
    "qwen_coder": 5.98,
}


def _f(row: dict[str, str], key: str) -> float | None:
    val = row.get(key)
    if val is None or val == "":
        return None
    try:
        return float(val)
    except ValueError:
        return None


def suggest(rows: list[dict[str, str]], trace_rps: dict[str, float]) -> dict[str, Any]:
    """Pick max SLA-passing RPS per ISL×OSL and compare to trace average RPS."""
    by_combo: dict[tuple[str, str], list[dict[str, str]]] = {}
    for row in rows:
        key = (row.get("isl") or "", row.get("osl") or "")
        by_combo.setdefault(key, []).append(row)

    suggestions: list[dict[str, Any]] = []
    for (isl, osl), group in sorted(by_combo.items()):
        passing = [r for r in group if str(r.get("sla_pass")).lower() in {"1", "true", "yes"}]
        pool = passing or group
        best = max(pool, key=lambda r: _f(r, "rps") or 0.0)
        rps = _f(best, "rps")
        if rps is None or rps <= 0:
            continue
        item: dict[str, Any] = {
            "isl": isl,
            "osl": osl,
            "concurrency": best.get("concurrency"),
            "rps": rps,
            "sla_pass": best.get("sla_pass"),
            "speedup_vs_trace": {},
        }
        for name, base in trace_rps.items():
            if base > 0:
                item["speedup_vs_trace"][name] = round(rps / base, 3)
        suggestions.append(item)
    return {"suggestions": suggestions, "trace_avg_rps": trace_rps}


def main() -> None:
    """Print and optionally write speedup suggestions."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--metrics-csv", required=True, type=Path)
    parser.add_argument("--out-json", type=Path)
    parser.add_argument("--mooncake-rps", type=float, default=DEFAULT_TRACE_RPS["mooncake"])
    parser.add_argument("--qwen-coder-rps", type=float, default=DEFAULT_TRACE_RPS["qwen_coder"])
    args = parser.parse_args()

    if not args.metrics_csv.exists():
        print("[suggest] metrics.csv missing, skip")
        return
    with args.metrics_csv.open(encoding="utf-8", newline="") as f:
        rows = list(csv.DictReader(f))
    if not rows:
        print("[suggest] no rows, skip")
        return

    result = suggest(
        rows,
        {"mooncake": args.mooncake_rps, "qwen_coder": args.qwen_coder_rps},
    )
    if args.out_json:
        args.out_json.write_text(
            json.dumps(result, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )

    print("[suggest] 03_trace SPEEDUP 参考（合成可持续 RPS / trace 平均到达率）:")
    for item in result["suggestions"]:
        speeds = ", ".join(
            f"{k}≈{v}" for k, v in item["speedup_vs_trace"].items()
        )
        print(
            f"  ISL={item['isl']} OSL={item['osl']} "
            f"C={item['concurrency']} RPS={item['rps']:.3f} "
            f"sla_pass={item['sla_pass']} → {speeds}"
        )
    print("[suggest] 不会自动改 03 脚本；请按需编辑 SPEEDUP_LIST。")


if __name__ == "__main__":
    main()
