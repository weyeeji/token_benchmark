#!/usr/bin/env python3
"""Plot capacity / agentic / trace curves from metrics.csv."""

from __future__ import annotations

import argparse
import csv
from collections import defaultdict
from pathlib import Path
from typing import Any


def _read_rows(path: Path) -> list[dict[str, Any]]:
    with path.open(encoding="utf-8", newline="") as f:
        return list(csv.DictReader(f))


def _f(row: dict[str, str], key: str) -> float | None:
    val = row.get(key)
    if val is None or val == "":
        return None
    try:
        return float(val)
    except ValueError:
        return None


def plot_capacity(rows: list[dict[str, str]], out_dir: Path) -> list[Path]:
    """Latency / throughput vs concurrency, faceted by ISL×OSL."""
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    groups: dict[tuple[str, str], list[dict[str, str]]] = defaultdict(list)
    for row in rows:
        isl = row.get("isl") or ""
        osl = row.get("osl") or ""
        groups[(isl, osl)].append(row)

    written: list[Path] = []
    for (isl, osl), group in sorted(groups.items()):
        group = sorted(group, key=lambda r: _f(r, "concurrency") or 0)
        xs = [_f(r, "concurrency") for r in group]
        if not xs or any(x is None for x in xs):
            continue
        fig, axes = plt.subplots(1, 3, figsize=(12, 3.5))
        series = [
            ("ttft_p99_ms", "TTFT p99 (ms)"),
            ("tpot_p99_ms", "TPOT p99 (ms)"),
            ("rps", "RPS"),
        ]
        for ax, (key, ylabel) in zip(axes, series, strict=True):
            ys = [_f(r, key) for r in group]
            ax.plot(xs, ys, marker="o")
            ax.set_xlabel("concurrency")
            ax.set_ylabel(ylabel)
            ax.grid(True, alpha=0.3)
        fig.suptitle(f"ISL={isl} OSL={osl}")
        fig.tight_layout()
        path = out_dir / f"capacity_isl{isl}_osl{osl}.png"
        fig.savefig(path, dpi=120)
        plt.close(fig)
        written.append(path)
    return written


def plot_agentic(rows: list[dict[str, str]], out_dir: Path) -> list[Path]:
    """KV hit / latency vs reuse or concurrency."""
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    rows = sorted(
        rows,
        key=lambda r: (
            _f(r, "concurrency") or 0,
            _f(r, "reuse") or 0,
        ),
    )
    written: list[Path] = []
    fig, axes = plt.subplots(1, 3, figsize=(12, 3.5))
    xs_labels = [f"C{r.get('concurrency')}/r{r.get('reuse')}" for r in rows]
    series = [
        ("kv_hit_ratio_pct", "KV hit ratio (%)"),
        ("cached_tokens_avg", "cached_tokens avg"),
        ("ttft_p99_ms", "TTFT p99 (ms)"),
    ]
    for ax, (key, ylabel) in zip(axes, series, strict=True):
        ys = [_f(r, key) for r in rows]
        ax.plot(range(len(ys)), ys, marker="o")
        ax.set_xticks(range(len(xs_labels)))
        ax.set_xticklabels(xs_labels, rotation=45, ha="right", fontsize=8)
        ax.set_ylabel(ylabel)
        ax.grid(True, alpha=0.3)
    fig.suptitle("Agentic prefix reuse")
    fig.tight_layout()
    path = out_dir / "agentic_kv.png"
    fig.savefig(path, dpi=120)
    plt.close(fig)
    written.append(path)
    return written


def plot_trace(rows: list[dict[str, str]], out_dir: Path) -> list[Path]:
    """Metrics vs speedup, faceted by trace kind."""
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    groups: dict[str, list[dict[str, str]]] = defaultdict(list)
    for row in rows:
        groups[row.get("trace_kind") or "trace"].append(row)

    written: list[Path] = []
    for kind, group in sorted(groups.items()):
        group = sorted(group, key=lambda r: _f(r, "speedup") or 0)
        xs = [_f(r, "speedup") for r in group]
        fig, axes = plt.subplots(1, 3, figsize=(12, 3.5))
        series = [
            ("ttft_p99_ms", "TTFT p99 (ms)"),
            ("tpot_p99_ms", "TPOT p99 (ms)"),
            ("rps", "RPS"),
        ]
        for ax, (key, ylabel) in zip(axes, series, strict=True):
            ys = [_f(r, key) for r in group]
            ax.plot(xs, ys, marker="o")
            ax.set_xlabel("speedup")
            ax.set_ylabel(ylabel)
            ax.grid(True, alpha=0.3)
        fig.suptitle(f"Trace replay: {kind}")
        fig.tight_layout()
        path = out_dir / f"trace_{kind}.png"
        fig.savefig(path, dpi=120)
        plt.close(fig)
        written.append(path)
    return written


def main() -> None:
    """CLI entry for plotting suite metrics."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--metrics-csv", required=True, type=Path)
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument(
        "--mode",
        required=True,
        choices=("capacity", "agentic", "trace"),
    )
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    if not args.metrics_csv.exists():
        print("[plot] metrics.csv missing, skip")
        return
    rows = _read_rows(args.metrics_csv)
    if not rows:
        print("[plot] metrics.csv empty, skip")
        return
    if args.mode == "capacity":
        paths = plot_capacity(rows, args.out_dir)
    elif args.mode == "agentic":
        paths = plot_agentic(rows, args.out_dir)
    else:
        paths = plot_trace(rows, args.out_dir)
    for p in paths:
        print(f"[plot] {p}")


if __name__ == "__main__":
    main()
