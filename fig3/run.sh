#!/usr/bin/env bash
# Profile bc-kron for PACT Fig. 3 on traquina (2x Xeon Gold 6530, Emerald
# Rapids, two CXL Type-3 expanders as CPU-less nodes 2 and 3): per-interval
# L2MLP, L3-miss MLP, TOR-MLP and the Bandwidth x Latency / 64B approximation.
#
#   ./run.sh                          # all memory on the slow tier, CXL (node 2)
#   TIER=numa ./run.sh                # slow tier = remote-socket DDR (node 1)
#   PLACEMENT=interleave ./run.sh     # pages interleaved over node 0 and the slow tier
#   PLACEMENT=tiered ./run.sh         # hot pages in DRAM, cold on CXL (see below)
#   PLACEMENT=capped ./run.sh         # same, with only FAST_GB of DRAM (see below)
#
# PLACEMENT=tiered (cxl only): bc starts with no memory policy (so the graph
# loads into node 0), its pages are moved to CXL with migratepages once the
# load is done, and kernel.numa_balancing=2 (memory tiering) promotes the hot
# ones back. The sysctl is system-wide: it is restored to its old value on
# exit. In that mode the kernel only scans pages on lower-tier nodes, so
# processes in DRAM are not affected. Placement over time -> placement.csv,
# event times (on perf -I's clock) -> events.txt.
#
# PLACEMENT=capped (cxl only), PACT's setup without its memmap= reboot: node
# 0's free memory beyond FAST_GB is reserved as hugepages (after dropping the
# page cache), bc is bound to node 0 and CXL with NUMA balancing allowed
# (numactl -b --membind=0,2), so first touch fills the small DRAM and spills
# to CXL, then kernel.numa_balancing=2 promotes hot pages and
# demotion_enabled=true lets kswapd demote cold ones to make room. Hugepages,
# demotion and numa_balancing are restored on exit.
#
# TOR-MLP is filtered to the slow tier in every placement, so with interleave
# or tiered it is the slow tier's own MLP while the core MLPs mix both tiers:
# that difference is what those runs measure.
#
# Knobs (env):
#   TIER        cxl | numa                                (cxl)
#   PLACEMENT   bind | interleave | tiered | capped       (bind)
#   FAST_GB     capped: DRAM left on node 0 for bc, GB    (10: 1:1 for bc-kron's ~20 GB RSS)
#   CPUS        workload cores, physical, socket 0        (0-7)
#   THREADS     OMP threads                               (8)
#   INTERVAL_MS perf sampling interval; PACT uses 20 ms   (20)
#   GRAPH       .sg graph   (../workloads/gapbs/graphs/kron.sg: GAP kron, -g27 -k16)
#   BC_ARGS     bc arguments                              (-i4 -n4)
#   TIMEOUT     workload timeout                          (30m)
#   TAG         run directory prefix                      ($TIER, or $TIER-$PLACEMENT)
#   FORCE       1: run even if a fig2 collection is running (it shares the
#               uncore counters and socket 0, so both results would be off)
#
# Needs sudo for perf (system-wide uncore) and, with tiered or capped, for
# the sysctls and hugepages.
set -euo pipefail
# perf prints decimal commas under e.g. pt_PT, which breaks -x, output.
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GAPBS_DIR="${GAPBS_DIR:-$HERE/../workloads/gapbs/src}"
GRAPH="${GRAPH:-$HERE/../workloads/gapbs/graphs/kron.sg}"
TIER="${TIER:-cxl}"
CPUS="${CPUS:-0-7}"
THREADS="${THREADS:-8}"
INTERVAL_MS="${INTERVAL_MS:-20}"
BC_ARGS="${BC_ARGS:--i4 -n4}"
TIMEOUT="${TIMEOUT:-30m}"
PLACEMENT="${PLACEMENT:-bind}"
FAST_GB="${FAST_GB:-10}"
if [[ $PLACEMENT == bind ]]; then TAG="${TAG:-$TIER}"; else TAG="${TAG:-$TIER-$PLACEMENT}"; fi
OUT="${OUT:-$HERE/runs/$TAG-$(date +%Y%m%d-%H%M%S)}"
CPU_SOCKET=0

[[ -x $GAPBS_DIR/bc ]] || { echo "no $GAPBS_DIR/bc, run ../setup.sh gapbs" >&2; exit 1; }
[[ -f $GRAPH ]] || { echo "no graph $GRAPH, run ../setup.sh gapbs" >&2; exit 1; }
if [[ ${FORCE:-0} != 1 ]] && pgrep -f 'collect\.sh' > /dev/null; then
	echo "a fig2 collect.sh is running (shared uncore and socket 0); FORCE=1 to run anyway" >&2
	exit 1
fi

# --- slow tier ----------------------------------------------------------------
# TOR umask (incl. umask_ext) selects LLC-miss demand reads to that tier:
#   UNC_CHA_TOR_*.IA_MISS_DRD_CXL_ACC   0x10c8178201  (counts Type-3 memory here;
#                                                      _CXL_EXP_LOCAL stays 0)
#   UNC_CHA_TOR_*.IA_MISS_DRD_REMOTE    0xc8177e01
# Slow-tier bandwidth (all traffic incl. prefetch and writebacks):
#   cxl:  host CXL.mem link, UNC_CXLCM_RXC_PACK_BUF_INSERTS.MEM_DATA = one per
#         64B line read, UNC_CXLCM_TXC_PACK_BUF_INSERTS.MEM_DATA = one per 16B
#         slot written (checked against a 4 GB read/zero sweep). Counted on S0.
#   numa: socket-1 DRAM, UNC_M_CAS_COUNT.RD / .WR, 64B each.
case $TIER in
cxl)
	MEMNODE=2
	TOR_UMASK=0x10c8178201
	BW_SOCKET=0
	BW_RD="uncore_cxlcm/event=0x41,umask=0x10,name=bw_rd/"
	BW_WR="uncore_cxlcm/event=0x02,umask=0x10,name=bw_wr/"
	RD_BYTES=64 WR_BYTES=16
	;;
numa)
	MEMNODE=1
	TOR_UMASK=0xc8177e01
	BW_SOCKET=1
	BW_RD="uncore_imc/event=0x05,umask=0xcf,name=bw_rd/"
	BW_WR="uncore_imc/event=0x05,umask=0xf0,name=bw_wr/"
	RD_BYTES=64 WR_BYTES=64
	;;
*) echo "TIER must be cxl or numa" >&2; exit 1 ;;
esac

case $PLACEMENT in
bind) NUMA_ARGS=(--membind="$MEMNODE") ;;
interleave) NUMA_ARGS=(--interleave="0,$MEMNODE") ;;
tiered | capped)
	[[ $TIER == cxl ]] || { echo "PLACEMENT=$PLACEMENT needs TIER=cxl (a lower memory tier)" >&2; exit 1; }
	NUMA_ARGS=()
	[[ $PLACEMENT == capped ]] && NUMA_ARGS=(--balancing --membind="0,$MEMNODE")
	;;
*) echo "PLACEMENT must be bind, interleave, tiered or capped" >&2; exit 1 ;;
esac

# --- events -------------------------------------------------------------------
# TOR-MLP, Table 1 / Alg. 1 of the paper, summed over the CPU socket's CHAs:
#   T1 = TOR_OCCUPANCY (0x36), pinned to counter 0 of each CHA
#   T2 = COUNTER0_OCCUPANCY (0x1f) thresh=1: cycles with T1 >= 1. A second 0x36
#        with thresh=1 would also need counter 0 and get multiplexed.
#   TOR_INSERTS (0x35) gives latency = T1 / inserts in CHA cycles.
# L2MLP, the paper's [7] (Info_Memory_Latency_Load_L2_MLP, SKX definition):
#   OFFCORE_REQUESTS_OUTSTANDING.DEMAND_DATA_RD / .CYCLES_WITH_DEMAND_DATA_RD
#   (umask 0x01, demand loads only).
# L3-miss MLP, the global (all-tier) estimator a VM can read:
#   OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD (umask 0x10) / the same
#   with cmask=1 (no named CYCLES_WITH_ event on EMR).
# Each T1/T2 pair is a perf group, so both see the same time slices. Event
# 0x20 fits two such groups per thread with SMT on; a third (e.g. DATA_RD,
# umask 0x08, which earlier runs recorded) is multiplexed to 66%.
EVENTS=(
	"uncore_cha/event=0x36,umask=$TOR_UMASK,name=tor_occ/"
	"uncore_cha/event=0x1f,thresh=1,name=tor_cyc/"
	"uncore_cha/event=0x35,umask=$TOR_UMASK,name=tor_ins/"
	"uncore_cha/event=0x01,name=cha_clk/"
	"$BW_RD"
	"$BW_WR"
	"{cpu/event=0x20,umask=0x01,name=oro_demand_rd/,cpu/event=0x20,umask=0x01,cmask=1,name=oro_cyc_demand_rd/}"
	"{cpu/event=0x20,umask=0x10,name=oro_l3m/,cpu/event=0x20,umask=0x10,cmask=1,name=oro_cyc_l3m/}"
)
EV=$(IFS=,; echo "${EVENTS[*]}")

# Count on the workload CPUs plus each socket's uncore reader CPU (CHA cpumask)
# only: core events on all 128 CPUs make perf take ~45 ms per 20 ms interval.
expand() {
	local p parts
	IFS=, read -ra parts <<< "$1"
	for p in "${parts[@]}"; do
		if [[ $p == *-* ]]; then seq "${p%-*}" "${p#*-}"; else echo "$p"; fi
	done
}
PERF_CPUS=$({ expand "$CPUS"; expand "$(cat /sys/bus/event_source/devices/uncore_cha_0/cpumask)"; } | sort -nu | paste -sd,)

mkdir -p "$OUT"
{
	echo "date        $(date -Is)"
	echo "host        $(hostname) $(uname -r)"
	echo "cpu         $(lscpu | sed -n 's/^Model name: *//p')"
	echo "tier        $TIER"
	echo "placement   $PLACEMENT"
	echo "memnode     $MEMNODE"
	echo "cpus        $CPUS"
	echo "perf_cpus   $PERF_CPUS"
	echo "cpu_socket  $CPU_SOCKET"
	echo "bw_socket   $BW_SOCKET"
	echo "rd_bytes    $RD_BYTES"
	echo "wr_bytes    $WR_BYTES"
	# uncore_cha_N are per-socket box indices, so this is CHAs per socket.
	echo "nr_cha      $(find /sys/bus/event_source/devices -maxdepth 1 -name 'uncore_cha_*' | wc -l)"
	echo "graph       $GRAPH"
	echo "bc_args     $BC_ARGS"
	echo "threads     $THREADS"
	echo "interval_ms $INTERVAL_MS"
	echo "thp         $(cat /sys/kernel/mm/transparent_hugepage/enabled)"
	echo "events      $EV"
	echo
	numactl -H
} > "$OUT/meta.txt"

# perf -I's t is seconds since perf started; events are logged on that clock.
T0=$(date +%s.%N)
now() { awk -v t0="$T0" -v t="$(date +%s.%N)" 'BEGIN { printf "%.3f", t - t0 }'; }
: > "$OUT/events.txt"

# System settings changed for tiered/capped, restored on exit.
HP=/sys/devices/system/node/node0/hugepages
RESTORE=()
restore() {
	local cmd
	for cmd in "${RESTORE[@]}"; do eval "$cmd" || echo "restore failed: $cmd" >&2; done
}
trap restore EXIT
setting() { # setting FILE VALUE: write as root, restore the old value on exit
	RESTORE+=("echo $(cat "$1") | sudo tee $1 > /dev/null")
	echo "$2" | sudo tee "$1" > /dev/null
}
node0_free_gb() { awk '/MemFree/ { printf "%d", $4 / 1048576 }' /sys/devices/system/node/node0/meminfo; }

if [[ $PLACEMENT == tiered || $PLACEMENT == capped ]]; then
	echo "numa_balancing $(cat /proc/sys/kernel/numa_balancing) -> 2 (restored on exit)"
	setting /proc/sys/kernel/numa_balancing 2
fi
if [[ $PLACEMENT == capped ]]; then
	setting /sys/kernel/mm/numa/demotion_enabled true
	sync
	echo 1 | sudo tee /proc/sys/vm/drop_caches > /dev/null
	free_gb=$(node0_free_gb)
	want=$((free_gb - FAST_GB))
	((want > 0)) || { echo "node 0 has only $free_gb GB free" >&2; exit 1; }
	# 1 GB pages first; fragmentation can leave some unallocated, so top up
	# with 2 MB pages.
	g1=$(cat "$HP/hugepages-1048576kB/nr_hugepages")
	setting "$HP/hugepages-1048576kB/nr_hugepages" $((g1 + want))
	got=$(($(cat "$HP/hugepages-1048576kB/nr_hugepages") - g1))
	if ((got < want)); then
		m2=$(cat "$HP/hugepages-2048kB/nr_hugepages")
		setting "$HP/hugepages-2048kB/nr_hugepages" $((m2 + (want - got) * 512))
	fi
	left=$(node0_free_gb)
	echo "node 0: $free_gb GB free, reserved $want GB as hugepages ($got x 1 GB), $left GB left for bc"
	# Into meta.txt's key/value block (plot.py stops at its first blank line).
	sed -i "s/^placement   .*/& (node 0: $left GB free for bc, FAST_GB=$FAST_GB)/" "$OUT/meta.txt"
fi

# Placement watcher: once bc's graph is loaded, a numastat snapshot (with
# bind, everything should be on MEMNODE); with tiered, the move to CXL; then
# every 2 s the MB per node and the promotions so far (placement.csv).
(
	pid=""
	for _ in $(seq 600); do
		# The workload by its full path ("bc" alone would also match the calculator).
		pid=$(pgrep -n -u "$USER" -f "^$GAPBS_DIR/bc -f" || true)
		[[ -n $pid ]] && break
		sleep 0.1
	done
	[[ -n $pid ]] || exit 0
	until grep -q '^Read Time:' "$OUT/bc.log" 2> /dev/null; do
		test -d "/proc/$pid" || exit 0
		sleep 0.2
	done
	echo "$(now) loaded" >> "$OUT/events.txt"
	numastat -p "$pid" > "$OUT/numastat.txt" 2>&1
	if [[ $PLACEMENT == tiered ]]; then
		echo "$(now) migrate_start" >> "$OUT/events.txt"
		migratepages "$pid" 0 "$MEMNODE"
		echo "$(now) migrate_end" >> "$OUT/events.txt"
		numastat -p "$pid" > "$OUT/numastat-migrated.txt" 2>&1
	fi
	echo "t,node0_mb,node${MEMNODE}_mb,pgpromote_success,pgdemote_kswapd" > "$OUT/placement.csv"
	while test -d "/proc/$pid"; do
		# numastat -p's "Total" row: one column per node (node N is field N+2).
		row=$(numastat -p "$pid" 2> /dev/null | awk -v f="$((MEMNODE + 2))" '/^Total/ { print $2 "," $f }')
		promo=$(awk '/^pgpromote_success/ { p = $2 } /^pgdemote_kswapd/ { d = $2 } END { print p "," d }' /proc/vmstat)
		[[ -n $row ]] && echo "$(now),$row,$promo" >> "$OUT/placement.csv"
		sleep 2
	done
) &

echo "profiling bc-kron, slow tier $TIER (node $MEMNODE) -> $OUT"
# perf runs as root (uncore); the workload runs as the invoking user.
# perf -I timestamps start at workload exec.
# shellcheck disable=SC2086
sudo LC_ALL=C perf stat -C "$PERF_CPUS" --per-socket -I "$INTERVAL_MS" -x, -o "$OUT/perf.csv" -e "$EV" -- \
	sudo -u "$USER" env OMP_NUM_THREADS="$THREADS" OMP_PROC_BIND=true OMP_PLACES=cores \
	timeout "$TIMEOUT" numactl --physcpubind="$CPUS" "${NUMA_ARGS[@]}" \
	"$GAPBS_DIR/bc" -f "$GRAPH" $BC_ARGS 2>&1 | tee "$OUT/bc.log"

wait
echo "done: $OUT"
echo "plot: python3 $HERE/plot.py $OUT"
