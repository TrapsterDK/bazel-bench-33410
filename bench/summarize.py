"""Summarizes results.tsv files written by bench.sh as Markdown.

Usage: summarize.py RESULTS_TSV...

Per OS, scenario and binary: median and interquartile range (p25-p75) of the
measured builds, plus the median of paired ratios between binaries measured in
the same job, round and scenario (B/A: #33410 alone, D/C: #33410 on top of the
other changes, C/A: the other changes alone). Pairing cancels the
runner-to-runner variance that the unpaired medians include.
"""

import csv
import re
import statistics
import sys
from collections import defaultdict

VARIANTS = "ABCD"
SCENARIOS = ["hits", "partial", "local", "cold"]
METRICS = [
    ("wall_s", "wall s"),
    ("critical_s", "critical path s"),
    ("merkle_s", "Merkle wait s"),
    ("lookup_s", "cache lookup s"),
]
RATIOS = [("B", "A"), ("D", "C"), ("C", "A")]


def quantiles(xs):
    xs = sorted(xs)
    if len(xs) == 1:
        return xs[0], xs[0], xs[0]
    q = statistics.quantiles(xs, n=4, method="inclusive")
    return q[0], statistics.median(xs), q[2]


def fmt(xs):
    if not xs:
        return "-"
    lo, med, hi = quantiles(xs)
    return f"{med:.1f} ({lo:.1f}-{hi:.1f})"


def hit_ratio(processes):
    hits = re.search(r"(\d+) remote cache hit", processes)
    total = re.search(r"(\d+) processes", processes)
    internal = re.search(r"(\d+) internal", processes)
    if not total:
        return None
    n = int(total.group(1)) - (int(internal.group(1)) if internal else 0)
    return (int(hits.group(1)) if hits else 0) / n if n else None


def main(paths):
    rows = []
    for p in paths:
        with open(p, newline="", encoding="utf-8") as f:
            rows += [r for r in csv.DictReader(f, delimiter="\t") if r["scenario"] != "warm"]
    failed = [r for r in rows if r["rc"] != "0"]
    rows = [r for r in rows if r["rc"] == "0"]
    out = []
    for os_name in sorted({r["os"] for r in rows}):
        os_rows = [r for r in rows if r["os"] == os_name]
        out.append(f"## {os_name}\n")
        out.append("Median (p25-p75) over n builds.\n")
        out.append("| scenario | bin | n | cache hits | " + " | ".join(m[1] for m in METRICS) + " |")
        out.append("|---|---|---|---|" + "---|" * len(METRICS))
        for s in SCENARIOS:
            for v in VARIANTS:
                sel = [r for r in os_rows if r["scenario"] == s and r["variant"] == v]
                if not sel:
                    continue
                ratios = [x for x in (hit_ratio(r["processes"]) for r in sel) if x is not None]
                hits = f"{statistics.median(ratios):.0%}" if ratios else "-"
                cells = [fmt([float(r[k]) for r in sel if r[k]]) for k, _ in METRICS]
                out.append(f"| {s} | {v} | {len(sel)} | {hits} | " + " | ".join(cells) + " |")
        out.append("")
        out.append("Paired wall time ratios within one job and round: median (min-max), n.\n")
        out.append("| scenario | " + " | ".join(f"{a}/{b}" for a, b in RATIOS) + " |")
        out.append("|---|" + "---|" * len(RATIOS))
        for s in SCENARIOS:
            by_block = defaultdict(dict)
            for r in os_rows:
                if r["scenario"] == s:
                    by_block[(r["shard"], r["round"])][r["variant"]] = float(r["wall_s"])
            cells = []
            for a, b in RATIOS:
                rs = [blk[a] / blk[b] for blk in by_block.values() if a in blk and b in blk]
                cells.append(
                    f"{statistics.median(rs):.3f} ({min(rs):.3f}-{max(rs):.3f}), {len(rs)}"
                    if rs
                    else "-"
                )
            if any(c != "-" for c in cells):
                out.append(f"| {s} | " + " | ".join(cells) + " |")
        out.append("")
    if failed:
        out.append("Failed builds (excluded): " + ", ".join(
            f"{r['os']}/{r['shard']}/{r['round']}/{r['scenario']}/{r['variant']} rc={r['rc']}"
            for r in failed))
    print("\n".join(out))


if __name__ == "__main__":
    main(sys.argv[1:])
