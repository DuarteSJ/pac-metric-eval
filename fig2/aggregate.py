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
  mem_load_l3_miss_i      MEM_LOAD_RETIRED.L3_MISS (PACT's miss event, for comparison)
  l3m_mlp_i               OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / .CYCLES_WITH_L3_MISS_DEMAND_DATA_RD
  window_mlp_i            OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / cycles
  l3m_latency_i           OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD
  cycles_i, instructions_i, min_running_pct_i (lowest perf running share: < 100 = multiplexed)
A workload is written only if every tier has a raw file.
"""
import csv
import math
import sys
from pathlib import Path

E = {
    "stall": "cycle_activity.stalls_l3_miss",
    "mem_miss": "mem_load_retired.l3_miss",
    "oro": "offcore_requests_outstanding.demand_data_rd",
    "oro_cyc": "offcore_requests_outstanding.cycles_with_demand_data_rd",
    "req": "offcore_requests.demand_data_rd",
    "l3m": "offcore_requests_outstanding.l3_miss_demand_data_rd",
    "l3m_cyc": "offcore_requests_outstanding.cycles_with_l3_miss_demand_data_rd",
    "l3m_req": "offcore_requests.l3_miss_demand_data_rd",
    "cycles": "cycles",
    "instructions": "instructions",
}


def read_perf(path):
    """perf stat -x, (no -I): value,unit,event,run_time,pct,... -> {event: (value, pct)}.

    Events perf could not count (<not counted>, <not supported>) map to (nan, nan).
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
            except ValueError:
                out[name] = (math.nan, math.nan)
                continue
            pct = float(rec[4]) if len(rec) > 4 and rec[4] else 100.0
            out[name] = (value, pct)
    return out


def div(a, b):
    return a / b if b else math.nan


def tier_metrics(c):
    v = {k: c.get(name, (math.nan, 0))[0] for k, name in E.items()}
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
        "mem_load_l3_miss": v["mem_miss"],
        "l3m_mlp": div(v["l3m"], v["l3m_cyc"]),
        "window_mlp": div(v["l3m"], v["cycles"]),
        "l3m_latency": div(v["l3m"], v["l3m_req"]),
        "cycles": v["cycles"],
        "instructions": v["instructions"],
        "min_running_pct": min((p for _, p in c.values() if not math.isnan(p)), default=math.nan),
    }


def problems(c):
    """Events missing or not counted, and multiplexed events, of one perf file."""
    missing = [n for n in E.values() if n not in c or math.isnan(c[n][0])]
    muxed = [n for n, (_, p) in c.items() if not math.isnan(p) and p < 99.0]
    return missing, muxed


def check(run):
    """Pre-flight verdict for collect.sh check (pointer chase on every tier)."""
    files = sorted(run.glob("*_*.csv"), key=lambda p: int(p.stem.split("_", 1)[0]))
    if not files:
        sys.exit(f"no perf files in {run}")
    fail = False
    rows = []
    for p in files:
        idx, label = p.stem.split("_", 1)
        c = read_perf(p)
        missing, muxed = problems(c)
        for n in missing:
            print(f"FAIL {label}: {n} not counted (unknown event or no free counter)")
        for n in muxed:
            print(f"FAIL {label}: {n} multiplexed ({c[n][1]:.0f}% running): too many events for the PMU")
        fail |= bool(missing or muxed)
        v = {k: c.get(n, (math.nan, 0))[0] for k, n in E.items()}
        rows.append((label, v))

    print(f"\n{'tier':6} {'cycles':>9} {'stall_l3':>9} {'stall/cyc':>9} {'offcore_l3m':>11} "
          f"{'mem_load_l3m':>12} {'mem/offc':>8} {'l3m_lat':>7}")
    for label, v in rows:
        print(f"{label:6} {v['cycles'] / 1e9:8.2f}G {v['stall'] / 1e9:8.2f}G "
              f"{div(v['stall'], v['cycles']):9.2f} {v['l3m_req'] / 1e6:10.1f}M "
              f"{v['mem_miss'] / 1e6:11.1f}M {div(v['mem_miss'], v['l3m_req']):8.2f} "
              f"{div(v['l3m'], v['l3m_req']):7.0f}")

    print()
    base_label, base = rows[0]
    for label, v in rows:
        # Same program on every tier: the offcore L3-miss count should not depend on the tier.
        r = div(v["l3m_req"], base["l3m_req"])
        if not 0.8 <= r <= 1.25:
            print(f"WARN {label}: offcore L3 misses {r:.2f}x {base_label}'s for the same program")
        if div(v["mem_miss"], v["l3m_req"]) < 0.5:
            print(f"WARN {label}: MEM_LOAD_RETIRED.L3_MISS sees {div(v['mem_miss'], v['l3m_req']):.0%} of the "
                  f"offcore L3 misses (expected on CXL; the model uses the offcore count)")
        if label == base_label:
            continue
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
    for p in raws:
        name, idx = p.stem.rsplit("_", 1)
        c = read_perf(p)
        missing, _ = problems(c)
        if missing:
            print(f"{p.name}: not counted: {' '.join(missing)}")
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
    muxed = [r[1] for r in rows if min(r[2 + keys.index("min_running_pct") * len(tiers) + j]
                                       for j in range(len(tiers))) < 99.0]
    if muxed:
        print(f"multiplexed (counts scaled by perf): {' '.join(muxed)}")


if __name__ == "__main__":
    main()
