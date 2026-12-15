#!/usr/bin/env bash
# Collect PACT Fig. 2 counters on traquina: every workload x every tier, one
# whole-run perf stat each, then aggregate into results/<tag>/models.csv.
#
#   ./collect.sh all                   # every workload folder (workloads/)
#   ./collect.sh gapbs spec            # some folders ...
#   ./collect.sh bc-kron 505.mcf_r     # ... or workload names
#   DRY=1 ./collect.sh all             # print the commands only
#   ./collect.sh check                 # pre-flight: counters on every tier
#   QUICK=1 ./collect.sh all           # lighter inputs, ~3-4 h (see below)
#
# Knobs (env):
#   TIERS    index:label:node, in PACT's order (1:dram:0 2:numa:1 3:cxl:2)
#   CPUS     workload cores, socket 0 (0-7); THREADS (8), as PACT
#   TIMEOUT  per run (60m; QUICK 20m); TAG results dir (date; QUICK quick-date)
#   QUICK=1  each folder's lighter inputs (workloads/common.sh): for early
#            runs that catch failures, not comparable with full ones
#   per-folder knobs (GAPBS_GRAPHS, YCSB_RECORDS, ...): workloads/*/workload.sh
# Existing raw files are skipped, so an interrupted collection resumes.
set -euo pipefail
export LC_ALL=C # perf prints decimal commas under e.g. pt_PT

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../workloads.sh
source "$HERE/../workloads.sh"

TIERS="${TIERS:-1:dram:0 2:numa:1 3:cxl:2}"
if [[ $QUICK == 1 ]]; then
	TIMEOUT="${TIMEOUT:-20m}"
	TAG="${TAG:-quick-$(date +%Y%m%d)}"
else
	TIMEOUT="${TIMEOUT:-60m}"
	TAG="${TAG:-$(date +%Y%m%d)}"
fi
OUT="$HERE/results/$TAG"
DRY="${DRY:-0}"

# Counters: PACT's (pact-modeling/run-models.sh: stalls, misses, the demand-read
# MLP pair) plus OFFCORE_REQUESTS.DEMAND_DATA_RD for the offcore_load_latency
# column, and the L3-miss count, occupancy and busy cycles for other MLP
# estimates. Constraints on Emerald Rapids, all checked on traquina with
# `./collect.sh check`'s pointer chase (2026-12-09):
#
# - LLC misses: PACT's MEM_LOAD_RETIRED.L3_MISS does not count loads served by
#   CXL (1% of the offcore count on node 2; local and remote DRAM agree). PACT's
#   slow tier was a remote socket, so they never hit this. The miss count is
#   OFFCORE_REQUESTS.L3_MISS_DEMAND_DATA_RD instead.
# - MEM_LOAD_RETIRED.L3_MISS is also left out entirely: scheduled together with
#   CYCLE_ACTIVITY.STALLS_L3_MISS and the 0x20 events, it makes stalls_l3_miss
#   read 0 at 100% running, with no error.
# - The demand-read pair and the L3-miss pair (two 0x20 events each) cannot
#   count at the same time: perf alternates them. So they are two groups, A and
#   B, each with stalls_l3_miss and cycles, and perf alternates the groups:
#   every ratio inside a group is over the same time slices, and stalls and
#   cycles are counted in both (aggregate.py merges them and checks they agree).
# - There is no named "cycles with an L3-miss demand read" event: it is
#   OFFCORE_REQUESTS_OUTSTANDING.L3_MISS_DEMAND_DATA_RD (0x20/0x10) with
#   cmask=1, as .CYCLES_WITH_DEMAND_DATA_RD is 0x20/0x01 cmask=1. That
#   occupancy counts only from when the core knows the request missed L3, so
#   l3m_mlp and l3m_latency read lower than the demand-read pair.
EVENTS=(
	-e '{cycle_activity.stalls_l3_miss,cycles,offcore_requests.l3_miss_demand_data_rd,offcore_requests_outstanding.l3_miss_demand_data_rd,cpu/event=0x20,umask=0x10,cmask=1,name=l3m_cycles_with_demand_data_rd/}'
	-e '{cycle_activity.stalls_l3_miss,cycles,offcore_requests_outstanding.demand_data_rd,offcore_requests_outstanding.cycles_with_demand_data_rd,offcore_requests.demand_data_rd}'
	-e instructions
)

# Pre-flight (./collect.sh check): a single-threaded pointer chase (512 MiB,
# far past the LLC) on every tier under the same perf command as the real runs.
# aggregate.py --check then fails if any event is unsupported or multiplexed,
# or if stalls_l3_miss does not grow with the slow tier's extra cycles, and
# warns if the miss counters disagree across tiers.
preflight() {
	local dir t idx label node
	dir=$(mktemp -d)
	# shellcheck disable=SC2064  # expand dir now
	trap "rm -rf '$dir'" EXIT
	cat > "$dir/chase.c" << 'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
int main(void)
{
	size_t n = (512UL << 20) / 8, i;
	uint64_t *a = malloc(n * 8), x = 88172645463325252ULL, p = 0;
	if (!a)
		return 1;
	for (i = 0; i < n; i++)
		a[i] = i;
	for (i = n - 1; i > 0; i--) { /* Sattolo: one cycle through all of a */
		x ^= x << 13, x ^= x >> 7, x ^= x << 17;
		size_t j = x % i;
		uint64_t t = a[i];
		a[i] = a[j], a[j] = t;
	}
	for (i = 0; i < 30000000; i++)
		p = a[p];
	printf("%lu\n", (unsigned long)p);
	return 0;
}
EOF
	gcc -O2 -o "$dir/chase" "$dir/chase.c"
	for t in $TIERS; do
		IFS=: read -r idx label node <<< "$t"
		echo "== check: pointer chase on $label (node $node)"
		sudo LC_ALL=C perf stat '-x,' -o "$dir/${idx}_$label.csv" "${EVENTS[@]}" -- \
			sudo -u "$USER" numactl --physcpubind="${CPUS%%[-,]*}" --membind="$node" "$dir/chase" > /dev/null
	done
	python3 "$HERE/aggregate.py" --check "$dir"
}

[[ $# -gt 0 ]] || { sed -n '2,19p' "$0"; exit 1; }
if [[ $1 == check ]]; then
	preflight
	exit
fi
names=()
for a in "$@"; do
	if group=$(workload_group "$a" 2>/dev/null); then
		mapfile -t -O "${#names[@]}" names <<< "$group"
	else
		names+=("$a")
	fi
done

if [[ $DRY != 1 ]]; then
	command -v vmtouch > /dev/null || { echo "needs vmtouch (apt install vmtouch)" >&2; exit 1; }
	mkdir -p "$OUT/raw"
	{
		echo "date    $(date -Is)"
		echo "host    $(hostname) $(uname -r)"
		echo "cpu     $(lscpu | sed -n 's/^Model name: *//p')"
		echo "cpus    $CPUS  threads $THREADS"
		echo "tiers   $TIERS"
		echo "quick   $QUICK  timeout $TIMEOUT  spec $SPEC_SIZE  gapbs trials ${GAPBS_TRIALS[*]}"
		echo "        ycsb $YCSB_RECORDS records $YCSB_OPS ops  gpt2 $GPT2_TOKENS tokens"
		echo "events  ${EVENTS[*]}"
		echo
		numactl -H
	} > "$OUT/meta.txt"
fi

run() {
	if [[ $DRY == 1 ]]; then echo "    $*"; else "$@"; fi
}

for name in "${names[@]}"; do
	workload_cmd "$name"
	for t in $TIERS; do
		IFS=: read -r idx label node <<< "$t"
		raw="$OUT/raw/${name}_$idx.csv"
		if [[ -s $raw ]]; then
			echo "skip $name/$label (have $raw)"
			continue
		fi
		echo "== $name / $label (node $node)"
		# Page cache of the input on the tier's node: evict, then load under
		# the same binding (as PACT's vmtouch preload).
		if [[ -n $PRELOAD ]]; then
			run vmtouch -q -e "$PRELOAD"
			run numactl --cpunodebind=0 --membind="$node" vmtouch -q -t -m 64G "$PRELOAD"
		fi
		# perf as root (paranoid 4); the workload as the invoking user.
		if [[ -z $ATTACH ]]; then
			perf_cmd=(sudo LC_ALL=C perf stat '-x,' -o "$raw.tmp" "${EVENTS[@]}" --
				sudo -u "$USER" env OMP_NUM_THREADS="$THREADS" OMP_PROC_BIND=true OMP_PLACES=cores
				timeout "$TIMEOUT" numactl --physcpubind="$CPUS" --membind="$node" "${CMD[@]}")
		else
			# Server workload: count only the server, bound to CPUS and the
			# tier, while the client (CMD, on CLIENT_CPUS) runs.
			perf_cmd=(sudo LC_ALL=C perf stat '-x,' -o "$raw.tmp" "${EVENTS[@]}" -p @SERVER_PID@ --
				sudo -u "$USER" timeout "$TIMEOUT" "${CMD[@]}")
		fi
		if [[ $DRY == 1 ]]; then
			[[ -n $ATTACH ]] && echo "    ${ATTACH}_start $node"
			echo "    ${perf_cmd[*]}"
			[[ -n $ATTACH ]] && echo "    ${ATTACH}_stop"
			continue
		fi
		rc=0
		if [[ -n $ATTACH ]]; then
			# shellcheck disable=SC2034  # read by the workload folder's _start
			YCSB_LOG="$OUT/raw/${name}_$idx.server.log"
			trap '"${ATTACH}_stop"' EXIT
			"${ATTACH}_start" "$node"
			perf_cmd=("${perf_cmd[@]/@SERVER_PID@/$SERVER_PID}")
		fi
		"${perf_cmd[@]}" > "$OUT/raw/${name}_$idx.log" 2>&1 || rc=$?
		if [[ -n $ATTACH ]]; then
			"${ATTACH}_stop"
			trap - EXIT
		fi
		if [[ $rc -eq 0 ]]; then
			mv "$raw.tmp" "$raw"
		else
			echo "   FAILED rc=$rc (see $OUT/raw/${name}_$idx.log)"
			mv "$raw.tmp" "$raw.failed" 2> /dev/null || true
		fi
	done
done

[[ $DRY == 1 ]] || python3 "$HERE/aggregate.py" "$OUT"
