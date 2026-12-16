# fig2: PACT Fig. 2 on traquina

Reproduces Figure 2 ("PAC modeling") of *PACT: A Criticality-First Design for
Tiered Memory* (ASPLOS '26): per workload and memory tier, whole-run
LLC-stalls against LLC-misses and LLC-misses/MLP, and the per-tier fit
`LLC-stalls = k * LLC-misses / MLP`.

`pact-modeling/` is PACT's own code and data, unmodified (MoatLab/PACT
`modeling/` at `dd11678`, MIT, see `pact-modeling/LICENSE`). It has the paper's measurements
(`skx/dat/r-l3_stall_skx.csv`: 96 workloads x 3 tiers, Skylake-X), but its
collection script defines only 2 workloads, so the commands behind the 96 are
unpublished. The scripts here run our own workload set on traquina instead.

| file | role |
|---|---|
| `collect.sh` | run workloads x tiers under perf stat -> `results/<tag>/raw/` |
| `aggregate.py` | raw perf files -> `results/<tag>/models.csv` (PACT's columns) |
| `fig2.py` | Figure 2 + per-tier k, Pearson r and spread (p90/p10 of stalls/x), for LLC-miss, LLC-miss/L2MLP (PACT's MLP) and, when `models.csv` has `l3m_mlp`, LLC-miss/L3MLP (squares in their own colors, dashed fits) |
| `pact-modeling/` | PACT's own Fig. 2 code and data (unmodified, MIT) |

`fig2.py` on PACT's data gives the paper's numbers exactly (k = 238.0 /
441.6 / 771.1; r = 0.83-0.90 for misses, 0.97-0.98 for misses/MLP):

```sh
python3 fig2.py pact-modeling/skx/dat/r-l3_stall_skx.csv --tiers "DRAM (90ns),NUMA (140ns),CXL (190ns)"
```

## Workloads

See [`../workloads/README.md`](../workloads/README.md): 11 folders, 84 workloads
by default (252 runs over 3 tiers).

| folder | workloads | PACT's 96 |
|---|---|---|
| `gapbs` | 12 (6 kernels x kron, road); 30 with `GAPBS_GRAPHS` set to all 5 graphs | 30 |
| `spec` | 43 SPEC CPU 2017 (34 run: 36 built in the install, omnetpp broken) | 43 |
| `parsec` | 13 | 13 |
| `ycsb` | 6, on Redis | 6 |
| `gpt2` | 4 | 4 |
| `graph500`, `xsbench`, `btree`, `gups`, `liblinear`, `silo` | 1 each (Demeter's workloads) | extra |

## Tiers (traquina)

| index | tier | node | PACT |
|---|---|---|---|
| 1 | local DRAM | 0 | DRAM, 90 ns |
| 2 | remote socket DRAM | 1 | NUMA, 140 ns |
| 3 | CXL Type-3 expander | 2 | remote socket with throttled uncore, 190 ns |

Workloads run on cores 0-7 (socket 0) with 8 threads, as PACT
(`OMP_NUM_THREADS=8`), memory bound with `numactl --membind`. Inputs are
loaded into the page cache on the tier's node first (`vmtouch`, as PACT).

## Counters

PACT's four, plus the counters for the latency columns and other MLP estimates:

| column | events |
|---|---|
| `l3_stall` | `CYCLE_ACTIVITY.STALLS_L3_MISS` |
| `l3_miss` | `OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD` (PACT: `MEM_LOAD_RETIRED.L3_MISS`, see below) |
| `demand_l2_mlp` | `OFFCORE_REQUESTS_OUTSTANDING.DEMAND_DATA_RD / .CYCLES_WITH_DEMAND_DATA_RD` |
| `offcore_load_latency` | `OFFCORE_REQUESTS_OUTSTANDING.DEMAND_DATA_RD / OFFCORE_REQUESTS.DEMAND_DATA_RD` (cycles) |
| `l3m_mlp` | `OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD` / the same with cmask=1 (no named event on EMR) |
| `window_mlp` | `OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / cycles` |
| `l3m_latency` | `OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD` (cycles) |

The L3-miss occupancy counts only from when the core knows a request missed
L3, not from the L2 miss, so `l3m_mlp` and `l3m_latency` read lower than the
demand-read pair.

**Why not PACT's miss event.** On Emerald Rapids, `MEM_LOAD_RETIRED.L3_MISS`
does not count loads served by CXL. A random-access loop on node 2 retired
~115M loads that missed the LLC: `OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD`
counted 114M, and `MEM_LOAD_RETIRED.L3_MISS` counted 0.36M (1% in the
pre-flight chase). No `MEM_LOAD_L3_MISS_RETIRED.*` data-source bucket counted
them either. On local and remote DRAM, both events agree. PACT's slow tier
was a remote socket, so their numbers are not affected. Here, tier 3's x-axis
would be close to zero, so the model uses the offcore count.

**PMU constraints (found with `collect.sh check` on traquina, 2026-12-09):**
- `MEM_LOAD_RETIRED.L3_MISS` is not recorded at all. When it is scheduled
  together with `STALLS_L3_MISS` and the `OFFCORE_REQUESTS_OUTSTANDING`
  events, `STALLS_L3_MISS` reads 0 at 100% running, with no error.
- The demand-read pair and the L3-miss pair cannot count at the same time.
  They are two perf groups (A: L3-miss count, occupancy and busy cycles; B:
  the demand-read three), and perf alternates them (~33% of the run each).
- Every ratio is taken inside one group, so its two counters cover the same
  time slices. `STALLS_L3_MISS` and `cycles` are in both groups:
  `aggregate.py` uses the running-time-weighted mean, and flags a file whose
  two stall counts disagree or read ~0. `min_running_pct` is ~33 by design.
- `aggregate.py` only flags an event counted for less than 20% of the run.
- Pre-flight result: `stalls_l3_miss` grows by 1.02x the extra cycles on
  remote DRAM and on CXL (it counts CXL stalls); the offcore miss count is
  within 2% across tiers; L3-miss latency 215 / 640 / 900 cycles.

## Run (on traquina)

```sh
../setup.sh all                   # once, from fig2/ (see ../README.md)
./collect.sh check                # pre-flight, < 1 min: counters on every tier
DRY=1 ./collect.sh all            # check the commands
QUICK=1 ./collect.sh all          # ~3-4 h, lighter inputs: results/quick-<date>/
./collect.sh all                  # ~12-14 h: results/<date>/raw, then models.csv
python3 fig2.py results/<date>/models.csv
python3 fig2.py results/<date>/models.csv --per-ki        # per thousand instructions
python3 fig2.py results/<date>/models.csv --per-ki --log  # and log axes
```

The default plot is PACT's: whole-run totals, linear axes. There, a point's
position and its weight in the fit are set by run length as much as by
memory-boundness, and a few long, memory-heavy workloads (xsbench, GAPBS)
squeeze the rest onto the origin. `--per-ki` divides every count by
instructions/1000: each workload's own k is unchanged, but the fit weights
workloads by intensity, not length (needs `instructions_i`, so not on PACT's
files). `--log` makes every workload visible; a point's offset from its line
is how far its own k is off. Outputs are `fig2[-perki][-log].png`.

`collect.sh check` runs a single-threaded pointer chase (512 MiB) on every
tier under the same perf command as the real runs. It fails if:
- an event is not counted, or is counted for under 20% of the run;
- `stalls_l3_miss` reads ~0 in a group, or its two groups disagree;
- `stalls_l3_miss` does not grow with a slower tier's extra cycles (it
  should account for ~1x of them: the chase is all L3-miss stalls).

It warns if the offcore miss count differs across tiers for the same program,
and prints, per tier, stalls, misses, L3-miss latency and both MLPs.

`QUICK=1` is for early collections that are likely to hit a failure: each
folder's lighter inputs (SPEC `train`, 1 GAPBS trial, YCSB 2M records and 4M
operations, 64 GPT-2 tokens; the rest unchanged), a 20-minute timeout per run
and its own results tag. Its working sets stay far beyond the 160 MiB LLC
except for some SPEC train inputs, but its points are not comparable with a
full run's.

`collect.sh` takes folders or workload names (`./collect.sh gapbs 505.mcf_r`),
skips runs it already has (resume after an interruption), and records failed
runs as `*.failed`. `aggregate.py` writes only workloads with all three tiers
and reports runs whose counters perf multiplexed.

## Status

- Tested locally: `fig2.py` on PACT's data, `aggregate.py` (and `--check`,
  passing and failing cases) on synthetic perf output, `DRY=1 collect.sh all`
  (252 runs), shellcheck, and the pre-flight chase program.
- `./collect.sh check` passes on traquina (2026-12-09, see PMU constraints
  above). Still unverified there: each folder's setup (see the "Unverified"
  notes in the folder READMEs).
- Order on traquina: `./collect.sh check`, then `./collect.sh bc-kron`
  (3 runs, minutes), then one workload per folder, then `all`.
- Not covered: per-tier (TOR) MLP, an all-DRAM baseline for slow-tier stalls
  under mixed placement, and mixed DRAM+CXL placement. As in PACT, every run
  has all of its memory on one tier, so global and per-tier MLP coincide.
