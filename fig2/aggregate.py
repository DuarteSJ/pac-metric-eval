#!/usr/bin/env python3
"""Aggregate collect.sh raw perf files into PACT's Fig. 2 CSV.

  python3 aggregate.py results/<tag>     # -> results/<tag>/models.csv
  python3 aggregate.py --check DIR       # collect.sh check: DIR/<idx>_<label>.csv

Columns follow pact-modeling/skx/dat/r-l3_stall_skx.csv (tier i = 1, 2, 3),
so fig2.py and PACT's corr.plot read both:
  l3_stall_i              CYCLE_ACTIVITY.STALLS_L3_MISS
  demand_l2_mlp_i         OFFCORE_REQUESTS_OUTSTANDING.DEMAND_DATA_RD / .CYCLES_WITH_DEMAND_DATA_RD
  l3_miss_i               OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD (PACT: MEM_LOAD_RETIRED.L3_MISS,
                          which misses CXL loads on Emerald Rapids; see collect.sh)
  offcore_load_latency_i  OFFCORE_REQUESTS_OUTSTANDING.DEMAND_DATA_RD / OFFCORE_REQUESTS.DEMAND_DATA_RD (cycles)
  (l3_miss/mlp)_i, (lat*l3_miss/mlp)_i
plus:
  l3m_mlp_i               OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / the same with cmask=1
  window_mlp_i            OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / cycles
  l3m_latency_i           OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD
  cycles_i, instructions_i
  min_running_pct_i       lowest share of the run any event was counted (two alternating groups: ~33-66)
A workload is written only if every tier has a raw file.

collect.sh counts stalls_l3_miss and cycles in both of its two event groups;
their values here are the running-time-weighted mean of the two.
"""
import csv
import math
import sys
from pathlib import Path

E = {
    "stall": "cycle_activity.stalls_l3_miss",
    "oro": "offcore_requests_outstanding.demand_data_rd",
    "oro_cyc": "offcore_requests_outstanding.cycles_with_demand_data_rd",
    "req": "offcore_requests.demand_data_rd",
    "l3m": "offcore_requests_outstanding.l3_miss_demand_data_rd",
    "l3m_cyc": "l3m_cycles_with_demand_data_rd",  # raw 0x20/0x10 cmask=1, see collect.sh
    "l3m_req": "offcore_requests.l3_miss_demand_data_rd",
    "cycles": "cycles",
    "instructions": "instructions",
}
STARVED_PCT = 20.0  # an event counted for less of the run than this is too noisy


def read_perf(path):
    """perf stat -x, (no -I): value,unit,event,run_time,pct,... -> {event: [(value, pct), ...]}.

    One entry per occurrence (an event can be in several groups). Events perf
    could not count (<not counted>, <not supported>) are (nan, nan).
    """
    out = {}
    with open(path) as f:
        for rec in csv.reader(f):
            if len(rec) < 3 or rec[0].startswith("#"):
                continue
            # Some perf versions append ":u" etc. to the event name.
            name = rec[2].split(":")[0]
            try:
                value = float(rec[0])
                pct = float(rec[4]) if len(rec) > 4 and rec[4] else 100.0
            except ValueError:
                value = pct = math.nan
            out.setdefault(name, []).append((value, pct))
    return out


def value(c, name):
    """Running-time-weighted mean of an event's (already scaled) occurrences."""
    occ = c.get(name, [])
    if not occ or any(math.isnan(v) for v, _ in occ):
        return math.nan
    total = sum(p for _, p in occ)
    return sum(v * p for v, p in occ) / total if total else math.nan


def div(a, b):
    return a / b if b else math.nan


def tier_metrics(c):
    v = {k: value(c, name) for k, name in E.items()}
    mlp = div(v["oro"], v["oro_cyc"])
    lat = div(v["oro"], v["req"])
    pac = div(v["l3m_req"], mlp)
    return {
        "l3_stall": v["stall"],
        "demand_l2_mlp": mlp,
        "l3_miss": v["l3m_req"],
        "offcore_load_latency": lat,
        "(l3_miss/mlp)": pac,
        "(lat*l3_miss/mlp)": lat * pac,
        "l3m_mlp": div(v["l3m"], v["l3m_cyc"]),
        "window_mlp": div(v["l3m"], v["cycles"]),
        "l3m_latency": div(v["l3m"], v["l3m_req"]),
        "cycles": v["cycles"],
        "instructions": v["instructions"],
        "min_running_pct": min((p for occ in c.values() for _, p in occ if not math.isnan(p)),
                               default=math.nan),
    }


def problems(c):
    """List of problems with one perf file; empty if it is usable."""
    out = []
    for n in E.values():
        if n not in c or any(math.isnan(v) for v, _ in c[n]):
            out.append(f"{n} not counted (unknown event or no free counter)")
    for n, occ in c.items():
        for v, p in occ:
            if not math.isnan(p) and p < STARVED_PCT:
                out.append(f"{n} counted only {p:.0f}% of the run: too many events for the PMU")
    cycles = value(c, E["cycles"])
    stalls = [v for v, _ in c.get(E["stall"], []) if not math.isnan(v)]
    # stalls_l3_miss reads 0 at 100% running when MEM_LOAD_RETIRED.L3_MISS is
    # scheduled with it (see collect.sh). Any memory-touching run has some.
    if cycles > 1e8 and any(s < 1e-6 * cycles for s in stalls):
        out.append("stalls_l3_miss reads ~0 in a group: counter conflict, see collect.sh")
    elif len(stalls) > 1 and max(stalls) > 1.1 * min(stalls) and max(stalls) - min(stalls) > 1e-3 * cycles:
        out.append(f"stalls_l3_miss differs between groups ({min(stalls):.3g} vs {max(stalls):.3g})")
    return out


def check(run):
    """Pre-flight verdict for collect.sh check (pointer chase on every tier)."""
    files = sorted(run.glob("*_*.csv"), key=lambda p: int(p.stem.split("_", 1)[0]))
    if not files:
        sys.exit(f"no perf files in {run}")
    fail = False
    rows = []
    for p in files:
        label = p.stem.split("_", 1)[1]
        c = read_perf(p)
        for msg in problems(c):
            print(f"FAIL {label}: {msg}")
            fail = True
        rows.append((label, {k: value(c, n) for k, n in E.items()}, tier_metrics(c)))

    print(f"\n{'tier':6} {'cycles':>9} {'stall_l3':>9} {'stall/cyc':>9} {'offcore_l3m':>11} "
          f"{'l3m_lat':>7} {'l2mlp':>6} {'l3m_mlp':>7} {'min_run%':>8}")
    for label, v, m in rows:
        print(f"{label:6} {v['cycles'] / 1e9:8.2f}G {v['stall'] / 1e9:8.2f}G "
              f"{div(v['stall'], v['cycles']):9.2f} {v['l3m_req'] / 1e6:10.1f}M "
              f"{m['l3m_latency']:7.0f} {m['demand_l2_mlp']:6.2f} {m['l3m_mlp']:7.2f} "
              f"{m['min_running_pct']:8.0f}")

    print()
    base_label, base, _ = rows[0]
    for label, v, _ in rows[1:]:
        # Same program on every tier: the offcore L3-miss count should not depend on the tier.
        r = div(v["l3m_req"], base["l3m_req"])
        if not 0.8 <= r <= 1.25:
            print(f"WARN {label}: offcore L3 misses {r:.2f}x {base_label}'s for the same program")
        # The chase is all L3-miss stalls, so the extra cycles on a slower tier
        # should show up almost entirely as extra stalls_l3_miss.
        extra = v["cycles"] - base["cycles"]
        share = div(v["stall"] - base["stall"], extra)
        if extra <= 0:
            print(f"WARN {label}: not slower than {base_label} ({extra / 1e9:+.2f}G cycles); is it bound to the right node?")
        elif not 0.7 <= share <= 1.2:
            print(f"FAIL {label}: stalls_l3_miss grows by {share:.2f}x the extra cycles over {base_label} "
                  f"(expected ~1): it does not track this tier's stalls")
            fail = True
        else:
            print(f"ok   {label}: stalls_l3_miss covers {share:.2f}x the extra cycles over {base_label}")
    print("\nFAILED" if fail else "\npre-flight ok")
    sys.exit(1 if fail else 0)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    if sys.argv[1] == "--check":
        check(Path(sys.argv[2]))
    run = Path(sys.argv[1])
    raws = sorted((run / "raw").glob("*_[0-9].csv"))
    by_name = {}
    bad = []
    for p in raws:
        name, idx = p.stem.rsplit("_", 1)
        c = read_perf(p)
        for msg in problems(c):
            print(f"{p.name}: {msg}")
            bad.append(p.name)
        by_name.setdefault(name, {})[int(idx)] = tier_metrics(c)
    tiers = sorted({i for d in by_name.values() for i in d})
    keys = list(tier_metrics({}).keys())
    # PACT's column order: each metric for every tier, then the next metric.
    header = ["", "workload"] + [f"{k}_{i}" for k in keys for i in tiers]
    rows, partial = [], []
    for name in sorted(by_name):
        d = by_name[name]
        if set(d) != set(tiers):
            partial.append(name)
            continue
        rows.append([len(rows), name] + [d[i][k] for k in keys for i in tiers])
    with open(run / "models.csv", "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(header)
        w.writerows(rows)
    print(f"wrote {run / 'models.csv'}: {len(rows)} workloads x {len(tiers)} tiers")
    if partial:
        print(f"skipped (missing tiers): {' '.join(partial)}")
    if bad:
        print(f"{len(sorted(set(bad)))} raw files with problems (listed above); their rows are suspect")


if __name__ == "__main__":
    main()
