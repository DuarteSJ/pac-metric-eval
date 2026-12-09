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
| `fig2.py` | Figure 2 + per-tier k and Pearson r |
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
| `spec` | 43 SPEC CPU 2017 (36 built in the install) | 43 |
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

PACT's four, plus four for the latency columns and for other MLP estimates
(T1/T2 pairs are perf groups, so both see the same time slices):

| column | events |
|---|---|
| `l3_stall` | `CYCLE_ACTIVITY.STALLS_L3_MISS` |
| `l3_miss` | `OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD` (PACT: `MEM_LOAD_RETIRED.L3_MISS`, see below) |
| `demand_l2_mlp` | `OFFCORE_REQUESTS_OUTSTANDING.DEMAND_DATA_RD / .CYCLES_WITH_DEMAND_DATA_RD` |
| `offcore_load_latency` | `OFFCORE_REQUESTS_OUTSTANDING.DEMAND_DATA_RD / OFFCORE_REQUESTS.DEMAND_DATA_RD` (cycles) |
| `mem_load_l3_miss` | `MEM_LOAD_RETIRED.L3_MISS` (PACT's miss event, for comparison) |
| `l3m_mlp` | `OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / .CYCLES_WITH_L3_MISS_DEMAND_DATA_RD` |
| `window_mlp` | `OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / cycles` |
| `l3m_latency` | `OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD / OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD` (cycles) |

**Why not PACT's miss event.** On Emerald Rapids, `MEM_LOAD_RETIRED.L3_MISS`
does not count loads served by CXL. A random-access loop on node 2 retired
~115M loads that missed the LLC: `OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD`
counted 114M, and `MEM_LOAD_RETIRED.L3_MISS` counted 0.36M. No
`MEM_LOAD_L3_MISS_RETIRED.*` data-source bucket counted them either. On
local and remote DRAM, both events agree. PACT's slow tier was a remote
socket, so their numbers are not affected. Here, tier 3's x-axis would be
close to zero, so the model uses the offcore count, and `mem_load_l3_miss`
records PACT's event for comparison.

## Run (on traquina)

```sh
../setup.sh all                   # once, from fig2/ (see ../README.md)
./collect.sh check                # pre-flight, < 1 min: counters on every tier
DRY=1 ./collect.sh all            # check the commands
./collect.sh all                  # results/<date>/raw, then models.csv
python3 fig2.py results/<date>/models.csv
```

`collect.sh check` runs a single-threaded pointer chase (512 MiB) on every
tier under the same perf command as the real runs. It fails if:
- an event is not counted, or is multiplexed (too many events for the PMU);
- `stalls_l3_miss` does not grow with a slower tier's extra cycles (it
  should account for ~1x of them: the chase is all L3-miss stalls).

It warns if the offcore miss count differs across tiers for the same program,
and reports how much of it `MEM_LOAD_RETIRED.L3_MISS` sees on each tier
(expected near 0 on CXL).

`collect.sh` takes folders or workload names (`./collect.sh gapbs 505.mcf_r`),
skips runs it already has (resume after an interruption), and records failed
runs as `*.failed`. `aggregate.py` writes only workloads with all three tiers
and reports runs whose counters perf multiplexed.

## Status

- Tested locally: `fig2.py` on PACT's data, `aggregate.py` (and `--check`,
  passing and failing cases) on synthetic perf output, `DRY=1 collect.sh all`
  (252 runs), shellcheck, and the pre-flight chase program.
- Not yet run on traquina. Unverified there:
  - that the 8 general-purpose events fit without multiplexing;
  - that `stalls_l3_miss` counts CXL stalls;
  - each folder's setup (see the "Unverified" notes in the folder READMEs).

  `./collect.sh check` covers the first two.
- Order on traquina: `./collect.sh check`, then `./collect.sh bc-kron`
  (3 runs, minutes), then one workload per folder, then `all`.
- Not covered: per-tier (TOR) MLP, an all-DRAM baseline for slow-tier stalls
  under mixed placement, and mixed DRAM+CXL placement. As in PACT, every run
  has all of its memory on one tier, so global and per-tier MLP coincide.
