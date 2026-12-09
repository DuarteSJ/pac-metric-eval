#!/usr/bin/env bash
# GAPBS: clone + build into src/, and the graphs of GAPBS_GRAPHS into graphs/
# with GAP's own recipes (src/benchmark/bench.mk). kron is generated, road
# converted from SuiteSparse's GAP-road (bench.mk's source is gone, see below);
# the others (urand generated, twitter and web downloaded) only if listed.
# All 5: ~200 GB, hours. fig3 uses kron.sg too.
set -euo pipefail
WORKLOADS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$WORKLOADS_DIR/common.sh"
source "$WORKLOADS_DIR/gapbs/workload.sh"

if [[ ! -d $GAPBS_SRC ]]; then
	rm -rf "$GAPBS_SRC.part"
	git clone https://github.com/sbeamer/gapbs.git "$GAPBS_SRC.part"
	mv "$GAPBS_SRC.part" "$GAPBS_SRC"
fi
make -C "$GAPBS_SRC" -j"$(nproc)"

# bench.mk writes to src/benchmark/graphs; point that at graphs/.
mkdir -p "$GAPBS_GRAPHS_DIR"
if [[ ! -L $GAPBS_SRC/benchmark/graphs ]]; then
	rm -rf "$GAPBS_SRC/benchmark/graphs"
	ln -s "$GAPBS_GRAPHS_DIR" "$GAPBS_SRC/benchmark/graphs"
fi

# sg_complete FILE: FILE is a whole serialized graph, i.e. its size is the one
# its header implies (src/writer.h: directed flag, edges m, nodes n, then n+1
# 8-byte offsets and m neighbours, twice if directed; a .wsg neighbour has a
# 4-byte weight next to its 4-byte id). A graph cut off while being written
# fails this and is remade.
sg_complete() {
	local f=$1 directed m n per=4
	[[ -s $f ]] || return 1
	read -r directed < <(od -An -tu1 -N1 "$f")
	read -r m n < <(od -An -td8 -j1 -N16 "$f")
	[[ $f == *.wsg ]] && per=8
	[[ $(stat -Lc %s "$f") == $((17 + (1 + directed) * ((n + 1) * 8 + m * per))) ]]
}

# road: bench.mk downloads DIMACS's USA-road-d.USA.gr from uniroma1.it, which
# answers 404 on every known URL (checked 2026-12-09). SuiteSparse has GAP's
# own road graph (GAP/GAP-road, Matrix Market, which GAPBS reads), so the three
# road graphs are converted from it here, with bench.mk's converter flags. They
# are then complete, so the loop below marks them old and make never needs the
# .gr file.
if [[ " $GAPBS_GRAPHS " == *" road "* ]]; then
	raw="$GAPBS_GRAPHS_DIR/raw"
	mtx="$raw/GAP-road/GAP-road.mtx"
	declare -A ROAD_FLAGS=([road.sg]="-f" [road.wsg]="-wf" [roadU.sg]="-sf")
	for t in road.sg road.wsg roadU.sg; do
		sg_complete "$GAPBS_GRAPHS_DIR/$t" && continue
		if [[ ! -f $mtx ]]; then
			mkdir -p "$raw"
			download https://sparse.tamu.edu/MM/GAP/GAP-road.tar.gz "$raw/GAP-road.tar.gz"
			rm -rf "$raw/GAP-road"
			tar -xzf "$raw/GAP-road.tar.gz" -C "$raw"
		fi
		rm -f "$GAPBS_GRAPHS_DIR/$t"
		# shellcheck disable=SC2086  # flags
		numactl --interleave=0,1 "$GAPBS_SRC/converter" ${ROAD_FLAGS[$t]} "$mtx" -b "$GAPBS_GRAPHS_DIR/$t"
	done
fi

# bench.mk's intermediates decompressed from the downloads, per graph. A killed
# make can leave them half-written, so they are redone with the graph.
declare -A UNPACKED=([twitter]="twitter_rv.net" [web]="sk-2005")

# Complete graphs are marked old (make -o): make would otherwise remake them
# as older than the freshly built converter.
targets=() olds=() redo=()
for g in $GAPBS_GRAPHS; do
	for t in "$g.sg" "$g.wsg" "${g}U.sg"; do
		if sg_complete "$GAPBS_GRAPHS_DIR/$t"; then
			olds+=(-o "benchmark/graphs/$t")
		else
			rm -f "$GAPBS_GRAPHS_DIR/$t"
			targets+=("benchmark/graphs/$t")
			redo+=("$g")
		fi
	done
done
if [[ ${#targets[@]} -gt 0 ]]; then
	raw="$GAPBS_GRAPHS_DIR/raw"
	mkdir -p "$raw"
	for g in $(printf '%s\n' "${redo[@]}" | sort -u); do
		for u in ${UNPACKED[$g]:-}; do rm -rf "${raw:?}/$u"; done
	done
	# A download cut off by a kill (bench.mk's wget writes in place).
	for f in "$raw"/*.gz; do
		[[ -e $f ]] || continue
		gzip -tq "$f" || { echo "incomplete $f, downloading again"; rm -f "$f"; }
	done
	# Generation peaks well above the graph size; keep it on DRAM.
	# .DELETE_ON_ERROR: a failed step leaves no half file behind.
	(cd "$GAPBS_SRC" && numactl --interleave=0,1 make -f benchmark/bench.mk -f <(echo .DELETE_ON_ERROR:) \
		"${olds[@]}" "${targets[@]}")
fi
ls -lh "$GAPBS_GRAPHS_DIR"
