#!/usr/bin/env python3
"""Summarize AIPerf profile_export JSON into suite metrics.csv / summary files."""

from __future__ import annotations

import argparse
import csv
import json
from collections import defaultdict
from pathlib import Path
from typing import Any


def _stat(block: Any, name: str) -> float | None:
    if not isinstance(block, dict):
        return None
    val = block.get(name)
    if val is None and name != "avg":
        val = block.get("avg")
    if val is None:
        return None
    return float(val)


def extract_row(export_json: Path, meta: dict[str, Any]) -> dict[str, Any]:
    """Build one metrics row from an AIPerf export JSON."""
    with export_json.open(encoding="utf-8") as f:
        data: dict[str, Any] = json.load(f)

    prompt_tokens = _stat(data.get("usage_prompt_tokens"), "avg")
    cached = _stat(data.get("usage_prompt_cache_read_tokens"), "avg")
    cache_pct = _stat(data.get("overall_usage_prompt_cache_read_pct"), "avg")
    if cache_pct is None and prompt_tokens and cached is not None and prompt_tokens > 0:
        cache_pct = 100.0 * cached / prompt_tokens

    kv_unavailable = cached is None and cache_pct is None
    error_count = 0
    if isinstance(data.get("error_summary"), list):
        error_count = len(data["error_summary"])

    goodput = _stat(data.get("goodput"), "avg")
    good_frac = _stat(data.get("good_request_fraction"), "avg")
    if good_frac is not None and good_frac <= 1.0:
        good_frac_pct = 100.0 * good_frac
    else:
        good_frac_pct = good_frac

    row: dict[str, Any] = {
        **meta,
        "request_count": _stat(data.get("request_count"), "avg"),
        "rps": _stat(data.get("request_throughput"), "avg"),
        "goodput_rps": goodput,
        "good_request_fraction_pct": good_frac_pct,
        "output_tps": _stat(data.get("output_token_throughput"), "avg"),
        "ttft_p50_ms": _stat(data.get("time_to_first_token"), "p50"),
        "ttft_p99_ms": _stat(data.get("time_to_first_token"), "p99"),
        "tpot_p50_ms": _stat(data.get("inter_token_latency"), "p50"),
        "tpot_p99_ms": _stat(data.get("inter_token_latency"), "p99"),
        "e2e_p99_ms": _stat(data.get("request_latency"), "p99"),
        "isl_avg": _stat(data.get("input_sequence_length"), "avg"),
        "osl_avg": _stat(data.get("output_sequence_length"), "avg"),
        "cached_tokens_avg": cached,
        "kv_hit_ratio_pct": cache_pct,
        "client_kv": "unavailable" if kv_unavailable else "ok",
        "error_count": error_count,
        "benchmark_duration_s": _stat(data.get("benchmark_duration"), "avg"),
        "export_json": str(export_json),
    }
    return row


def sla_pass(row: dict[str, Any], ttft_p99_ms: float, tpot_p99_ms: float) -> bool:
    """Return True when TTFT/TPOT p99 meet configured SLAs."""
    ttft = row.get("ttft_p99_ms")
    tpot = row.get("tpot_p99_ms")
    if ttft is None or tpot is None:
        return False
    return float(ttft) <= ttft_p99_ms and float(tpot) <= tpot_p99_ms


def write_metrics_csv(rows: list[dict[str, Any]], path: Path) -> None:
    """Write metrics.csv with a stable column order."""
    if not rows:
        path.write_text("", encoding="utf-8")
        return
    keys: list[str] = []
    for row in rows:
        for k in row:
            if k not in keys:
                keys.append(k)
    with path.open("w", encoding="utf-8", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=keys)
        writer.writeheader()
        writer.writerows(rows)


def _fmt(val: Any, digits: int = 3) -> str:
    if val is None or val == "":
        return "—"
    try:
        return f"{float(val):.{digits}f}"
    except (TypeError, ValueError):
        return str(val)


def _num(val: Any) -> float:
    try:
        return float(val)
    except (TypeError, ValueError):
        return 0.0


def _sort_key(row: dict[str, Any]) -> tuple[Any, ...]:
    return (
        str(row.get("isl", "")),
        str(row.get("osl", "")),
        str(row.get("trace_kind", "")),
        _num(row.get("speedup")),
        _num(row.get("reuse")),
        _num(row.get("concurrency")),
        str(row.get("tag", "")),
    )


def _md_table(headers: list[str], rows: list[list[str]]) -> list[str]:
    lines = [
        "| " + " | ".join(headers) + " |",
        "| " + " | ".join(["---"] * len(headers)) + " |",
    ]
    for cells in rows:
        lines.append("| " + " | ".join(cells) + " |")
    return lines


def write_summary_md(
    rows: list[dict[str, Any]],
    path: Path,
    *,
    title: str,
    ttft_p99_ms: float,
    tpot_p99_ms: float,
    highlight_kv: bool = False,
) -> None:
    """Write a readable markdown summary with SLA overview and comparison tables."""
    rows = sorted(rows, key=_sort_key)
    n_pass = sum(1 for r in rows if r.get("sla_pass"))
    n_fail = len(rows) - n_pass

    lines: list[str] = [
        f"# {title}",
        "",
        "## SLA",
        "",
        f"- TTFT p99 ≤ **{ttft_p99_ms:g} ms**",
        f"- TPOT p99 ≤ **{tpot_p99_ms:g} ms**",
        f"- 本轮共 **{len(rows)}** 档：`PASS` **{n_pass}** / `FAIL` **{n_fail}**",
        "",
        "> 判据：该档实测 TTFT p99 与 TPOT p99 **同时**满足阈值 → `PASS`。"
        "定界时优先看 **goodput**（满足 SLA 的请求速率），裸 RPS 仅作参考。",
        "",
    ]

    # Capacity: group by ISL×OSL and suggest C_max
    has_isl = any(r.get("isl") not in (None, "") for r in rows)
    if has_isl and not highlight_kv:
        lines.extend(["## 按 ISL×OSL 对比", ""])
        groups: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
        for row in rows:
            groups[(str(row.get("isl", "")), str(row.get("osl", "")))].append(row)

        for (isl, osl), group in sorted(groups.items(), key=lambda x: (_num(x[0][0]), _num(x[0][1]))):
            group = sorted(group, key=lambda r: _num(r.get("concurrency")))
            passing = [r for r in group if r.get("sla_pass")]
            if passing:
                best = max(passing, key=lambda r: (_num(r.get("goodput_rps")), _num(r.get("concurrency"))))
                cmax = best.get("concurrency")
                hint = (
                    f"建议 C_max ≈ **{cmax}** "
                    f"(goodput={_fmt(best.get('goodput_rps'))} rps, "
                    f"RPS={_fmt(best.get('rps'))})"
                )
            else:
                hint = "建议 C_max：本组合 **无 SLA PASS 档**（可降并发/查入口）"

            lines.append(f"### ISL={isl} × OSL={osl}")
            lines.append("")
            lines.append(hint)
            lines.append("")
            headers = [
                "concurrency",
                "goodput",
                "RPS",
                "out_tps",
                "TTFT_p99",
                "TPOT_p99",
                "SLA",
            ]
            table_rows: list[list[str]] = []
            for row in group:
                ok = bool(row.get("sla_pass"))
                table_rows.append(
                    [
                        str(row.get("concurrency", "")),
                        _fmt(row.get("goodput_rps")),
                        _fmt(row.get("rps")),
                        _fmt(row.get("output_tps")),
                        _fmt(row.get("ttft_p99_ms"), 1),
                        _fmt(row.get("tpot_p99_ms"), 1),
                        "**PASS**" if ok else "FAIL",
                    ]
                )
            lines.extend(_md_table(headers, table_rows))
            lines.append("")
    else:
        # Agentic / trace / smoke: single flat table
        lines.extend(["## 档位对比", ""])
        headers = [
            "tag",
            "concurrency",
            "goodput",
            "RPS",
            "TTFT_p99",
            "TPOT_p99",
            "SLA",
        ]
        if highlight_kv:
            headers.extend(["cached_tok", "kv_hit%", "client_kv"])
        # Trace extras
        if any(r.get("speedup") not in (None, "") for r in rows):
            headers = [
                "tag",
                "speedup",
                "goodput",
                "RPS",
                "TTFT_p99",
                "TPOT_p99",
                "SLA",
            ]
            if highlight_kv:
                headers.extend(["cached_tok", "kv_hit%", "client_kv"])

        table_rows = []
        for row in rows:
            ok = bool(row.get("sla_pass"))
            if "speedup" in headers:
                cells = [
                    str(row.get("tag", "")),
                    _fmt(row.get("speedup")),
                    _fmt(row.get("goodput_rps")),
                    _fmt(row.get("rps")),
                    _fmt(row.get("ttft_p99_ms"), 1),
                    _fmt(row.get("tpot_p99_ms"), 1),
                    "**PASS**" if ok else "FAIL",
                ]
            else:
                cells = [
                    str(row.get("tag", "")),
                    str(row.get("concurrency", "—")),
                    _fmt(row.get("goodput_rps")),
                    _fmt(row.get("rps")),
                    _fmt(row.get("ttft_p99_ms"), 1),
                    _fmt(row.get("tpot_p99_ms"), 1),
                    "**PASS**" if ok else "FAIL",
                ]
            if highlight_kv:
                cells.extend(
                    [
                        _fmt(row.get("cached_tokens_avg"), 1),
                        _fmt(row.get("kv_hit_ratio_pct"), 1),
                        str(row.get("client_kv", "")),
                    ]
                )
            table_rows.append(cells)
        lines.extend(_md_table(headers, table_rows))
        lines.append("")

        if highlight_kv:
            lines.extend(
                [
                    "## KV 提示",
                    "",
                    "- `kv_hit%` = cached_tokens / prompt_tokens（服务端返回 usage 时才有）。",
                    "- `client_kv=unavailable` 表示入口未给出 `cached_tokens`，不要据此判断命中。",
                    "",
                ]
            )

    # Embed plots from image/ (relative paths for markdown viewers)
    image_dir = path.parent / "image"
    pngs = sorted(image_dir.glob("*.png")) if image_dir.is_dir() else []
    if pngs:
        lines.extend(["## 可视化", ""])
        for png in pngs:
            rel = f"image/{png.name}"
            lines.append(f"### `{png.name}`")
            lines.append("")
            lines.append(f"![{png.stem}]({rel})")
            lines.append("")
    else:
        lines.extend(
            [
                "## 可视化",
                "",
                "_暂无图（跑完出图后会写入本段；或执行 refresh 重新生成 summary.md）。_",
                "",
            ]
        )

    lines.extend(
        [
            "## 同目录其它产物",
            "",
            "- `metrics.csv` / `summary.json`：全字段明细",
            "- `image/`：对比曲线（已嵌入上方）",
            "- `logs/console.log`：完整终端输出",
            "- `raw/`：各档 AIPerf 原始 export",
            "",
        ]
    )
    path.write_text("\n".join(lines), encoding="utf-8")


def refresh_summary_md(
    run_dir: Path,
    *,
    title: str,
    ttft_p99_ms: float,
    tpot_p99_ms: float,
    highlight_kv: bool = False,
) -> None:
    """Rewrite summary.md from existing summary.json (e.g. after plots are ready)."""
    rows_path = run_dir / "summary.json"
    if not rows_path.exists():
        raise FileNotFoundError(f"missing {rows_path}")
    rows = json.loads(rows_path.read_text(encoding="utf-8"))
    if not isinstance(rows, list):
        rows = [rows]
    for row in rows:
        row["sla_pass"] = sla_pass(row, ttft_p99_ms, tpot_p99_ms)
    write_summary_md(
        rows,
        run_dir / "summary.md",
        title=title,
        ttft_p99_ms=ttft_p99_ms,
        tpot_p99_ms=tpot_p99_ms,
        highlight_kv=highlight_kv,
    )


def main() -> None:
    """CLI: append one export, or --refresh-md after plots."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-dir", required=True, type=Path)
    parser.add_argument("--ttft-p99-ms", type=float, default=500.0)
    parser.add_argument("--tpot-p99-ms", type=float, default=50.0)
    parser.add_argument("--title", default="Benchmark summary")
    parser.add_argument("--highlight-kv", action="store_true")
    parser.add_argument(
        "--refresh-md",
        action="store_true",
        help="Rewrite summary.md from summary.json (embed image/*.png)",
    )
    parser.add_argument("--export-json", type=Path)
    parser.add_argument("--meta-json", help="JSON object of run tags")
    args = parser.parse_args()

    if args.refresh_md:
        refresh_summary_md(
            args.run_dir,
            title=args.title,
            ttft_p99_ms=args.ttft_p99_ms,
            tpot_p99_ms=args.tpot_p99_ms,
            highlight_kv=args.highlight_kv,
        )
        print(f"[summary] refreshed {args.run_dir / 'summary.md'}")
        return

    if args.export_json is None or args.meta_json is None:
        parser.error("--export-json and --meta-json required unless --refresh-md")

    meta = json.loads(args.meta_json)
    row = extract_row(args.export_json, meta)
    row["sla_pass"] = sla_pass(row, args.ttft_p99_ms, args.tpot_p99_ms)

    args.run_dir.mkdir(parents=True, exist_ok=True)
    rows_path = args.run_dir / "summary.json"
    rows: list[dict[str, Any]] = []
    if rows_path.exists():
        rows = json.loads(rows_path.read_text(encoding="utf-8"))
        if not isinstance(rows, list):
            rows = [rows]
    rows.append(row)
    rows_path.write_text(json.dumps(rows, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    write_metrics_csv(rows, args.run_dir / "metrics.csv")
    write_summary_md(
        rows,
        args.run_dir / "summary.md",
        title=args.title,
        ttft_p99_ms=args.ttft_p99_ms,
        tpot_p99_ms=args.tpot_p99_ms,
        highlight_kv=args.highlight_kv,
    )

    print(
        f"[summary] {meta.get('tag', '')} "
        f"C={meta.get('concurrency', '')} "
        f"goodput={_fmt(row.get('goodput_rps'))} "
        f"RPS={_fmt(row.get('rps'))} "
        f"TTFT_p99={_fmt(row.get('ttft_p99_ms'), 1)} "
        f"TPOT_p99={_fmt(row.get('tpot_p99_ms'), 1)} "
        f"SLA={'PASS' if row['sla_pass'] else 'FAIL'}"
        + (
            f" cached={_fmt(row.get('cached_tokens_avg'), 1)}"
            f" hit%={_fmt(row.get('kv_hit_ratio_pct'), 1)}"
            f" kv={row.get('client_kv')}"
            if args.highlight_kv
            else ""
        )
    )


if __name__ == "__main__":
    main()
