#!/usr/bin/env python3
"""Plot PACT Fig. 2 (PAC modeling) from a per-workload, per-tier CSV.

  python3 fig2.py results/models.csv [-o fig2.png] [--tiers "DRAM,NUMA,CXL"] [--per-ki] [--log]
  python3 fig2.py pact-modeling/skx/dat/r-l3_stall_skx.csv   # paper's data

Input columns (PACT's format, tier i = 1, 2, 3): workload, l3_stall_i,
l3_miss_i, (l3_miss/mlp)_i, where MLP is PACT's L2MLP (demand data reads
outstanding at L2, L3 hits included); optionally l3m_mlp_i (L3-miss MLP,
written by aggregate.py, not in PACT's files). Panels (a)-(c): LLC-stalls
against LLC-misses (gray), LLC-misses/L2MLP (filled triangles) and, with
l3m_mlp_i, LLC-misses/L3MLP (squares, own colors), one point per workload. Panel
(d): the per-tier fits LLC-stalls = k * LLC-misses/MLP through the origin
(least squares, as PACT's gnuplot `fit f(x) = a*x`): solid for L2MLP, dashed
for L3MLP. Prints, per tier and predictor, k, Pearson r and the spread of
stalls/x across workloads (p90/p10: lower means one k fits workloads better;
unlike r and k, not dominated by the largest workloads).

--per-ki divides every count by the run's instructions (thousands; needs
instructions_i, which PACT's files lack): each workload's stalls/x, so its
own k, is unchanged, but run length no longer sets a point's position or its
weight in the fit. --log uses log axes (y = k*x lines stay straight, one
per k; points at 0 are dropped): every workload visible, a point's offset
from its line is how far its own k is off. Outputs: fig2[-perki][-log].png
and .pdf, and fig2-summary[-perki].txt.
"""
import argparse
import csv
import math
from pathlib import Path

COLORS = ("#e8312f", "#4b4bff", "#22c022")  # paper: red, blue, green
COLORS3 = ("#000000", "#ff8c00", "#e000e0")  # L3MLP: black, orange, magenta (contrast with each tier's L2MLP color)


def read(path):
    with open(path) as f:
        rows = list(csv.DictReader(f))
    tiers = sorted({int(k.rsplit("_", 1)[1]) for k in rows[0] if k.startswith("l3_stall_")})
    return rows, tiers


def col(rows, name):
    out = []
    for r in rows:
        try:
            out.append(float(r[name]))
        except (KeyError, ValueError):
            out.append(math.nan)
    return out


def pearson(xs, ys):
    p = [(x, y) for x, y in zip(xs, ys) if not (math.isnan(x) or math.isnan(y))]
    if len(p) < 3:
        return math.nan
    n = len(p)
    mx, my = sum(x for x, _ in p) / n, sum(y for _, y in p) / n
    sxy = sum((x - mx) * (y - my) for x, y in p)
    sxx = sum((x - mx) ** 2 for x, _ in p)
    syy = sum((y - my) ** 2 for _, y in p)
    return sxy / math.sqrt(sxx * syy) if sxx and syy else math.nan


def fit_origin(xs, ys):
    """Least-squares slope of y = k*x."""
    p = [(x, y) for x, y in zip(xs, ys) if not (math.isnan(x) or math.isnan(y))]
    sxx = sum(x * x for x, _ in p)
    return sum(x * y for x, y in p) / sxx if sxx else math.nan


def spread(xs, ys):
    """p90/p10 of y/x over the workloads (x > 0)."""
    q = sorted(y / x for x, y in zip(xs, ys) if x > 0 and not (math.isnan(x) or math.isnan(y)))
    if len(q) < 3:
        return math.nan
    p10, p90 = q[round(0.1 * (len(q) - 1))], q[round(0.9 * (len(q) - 1))]
    return p90 / p10 if p10 > 0 else math.nan


def stats(name, xs, stall):
    return f"{name} k = {fit_origin(xs, stall):7.1f}  r = {pearson(xs, stall):.3f}  spread = {spread(xs, stall):4.1f}x"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("csv", type=Path)
    ap.add_argument("-o", "--out", type=Path, help="figure path (default: next to the CSV, fig2.png + .pdf)")
    ap.add_argument("--tiers", default="DRAM,NUMA,CXL", help="tier labels, comma-separated, in column order")
    ap.add_argument("--per-ki", action="store_true", help="per thousand instructions instead of run totals")
    ap.add_argument("--log", action="store_true", help="log axes")
    args = ap.parse_args()

    rows, tiers = read(args.csv)
    labels = args.tiers.split(",")
    fits = []
    if args.per_ki and f"instructions_{tiers[0]}" not in rows[0]:
        ap.error(f"--per-ki: {args.csv} has no instructions_<tier> columns")
    lines = [f"{args.csv}: {len(rows)} workloads" + (", per thousand instructions" if args.per_ki else "")]
    for i, t in enumerate(tiers):
        if args.per_ki:
            ki = [n / 1e3 if n > 0 else math.nan for n in col(rows, f"instructions_{t}")]
        else:
            ki = [1.0] * len(rows)
        stall = [v / n for v, n in zip(col(rows, f"l3_stall_{t}"), ki)]
        miss = [v / n for v, n in zip(col(rows, f"l3_miss_{t}"), ki)]
        pac = [v / n for v, n in zip(col(rows, f"(l3_miss/mlp)_{t}"), ki)]
        k = fit_origin(pac, stall)
        if f"l3m_mlp_{t}" in rows[0]:
            pac3 = [m / p if p > 0 else math.nan for m, p in zip(miss, col(rows, f"l3m_mlp_{t}"))]
            k3 = fit_origin(pac3, stall)
        else:
            pac3, k3 = None, None
        fits.append((t, k, stall, miss, pac, k3, pac3))
        lines.append(f"  tier {t} ({labels[i]}):")
        lines.append("    " + stats("miss       ", miss, stall))
        lines.append("    " + stats("miss/L2MLP ", pac, stall))
        if pac3:
            lines.append("    " + stats("miss/L3MLP ", pac3, stall))
    print("\n".join(lines))

    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    # Axis units: run totals in 1e10 (x) and 1e12 (y), as PACT; per-KI as is.
    sx, sy = (1, 1) if args.per_ki else (1e10, 1e12)
    ux, uy = ("", "") if args.per_ki else (" (x$10^{10}$)", " (x$10^{12}$)")
    per = " per KI" if args.per_ki else ""

    def limits(ax):
        if args.log:
            ax.set_xscale("log")
            ax.set_yscale("log")
        else:
            ax.set_xlim(left=0)
            ax.set_ylim(bottom=0)

    fig, axes = plt.subplots(1, len(tiers) + 1, figsize=(3.0 * (len(tiers) + 1), 2.8),
                             constrained_layout=True)
    for ax, (t, k, stall, miss, pac, k3, pac3), label, color, color3 in zip(axes, fits, labels, COLORS, COLORS3):
        ax.scatter([x / sx for x in miss], [y / sy for y in stall], s=14, color="0.65",
                   label="LLC-miss")
        ax.scatter([x / sx for x in pac], [y / sy for y in stall], s=16, marker="^",
                   color=color, label="LLC-miss/L2MLP")
        if pac3:
            ax.scatter([x / sx for x in pac3], [y / sy for y in stall], s=18, marker="s",
                       color=color3, label="LLC-miss/L3MLP")
        limits(ax)
        ax.set_title(f"[{'abc'[t - 1]}] {label}")
        ax.legend(loc="upper left" if args.log else "lower right", frameon=False, fontsize=7)
    axes[0].set_ylabel(f"LLC-Stalls{per}{uy}")
    have3 = any(f[6] for f in fits)
    fig.supxlabel("Metrics: LLC-miss (●), PAC = LLC-miss/L2MLP (▲)"
                  + (", LLC-miss/L3MLP (■)" if have3 else "") + f"{per}{ux}", fontsize=9)

    ax = axes[-1]
    xs_all = [x / sx for f in fits for xs in (f[4], f[6] or []) for x in xs if x > 0]
    xmax = max(xs_all)
    xmin = min(xs_all) if args.log else 0
    for (t, k, _, _, _, k3, _), label, color, color3 in zip(fits, labels, COLORS, COLORS3):
        ax.plot([xmin, xmax], [k * x * sx / sy for x in (xmin, xmax)], color=color, lw=2,
                label=f"{label} L2MLP: y={k:.1f}x")
        if k3 is not None:
            ax.plot([xmin, xmax], [k3 * x * sx / sy for x in (xmin, xmax)], color=color3, lw=2, ls="--",
                    label=f"{label} L3MLP: y={k3:.1f}x")
    limits(ax)
    ax.set_xlim(xmin if args.log else 0, xmax)
    ax.set_title("[d] PAC Models")
    ax.set_xlabel(f"LLC-miss/MLP{per}{ux}")
    ax.legend(loc="upper left", frameon=False, fontsize=7)

    tag = ("-perki" if args.per_ki else "") + ("-log" if args.log else "")
    out = args.out or args.csv.with_name(f"fig2{tag}.png")
    fig.savefig(out, dpi=200)
    fig.savefig(out.with_suffix(".pdf"))
    out.with_name(f"fig2-summary{'-perki' if args.per_ki else ''}.txt").write_text("\n".join(lines) + "\n")
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
