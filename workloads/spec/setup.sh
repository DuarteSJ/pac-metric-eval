#!/usr/bin/env bash
# SPEC CPU 2017: one run directory per benchmark in run/, from the licensed
# install in SPEC_DIR (read-only for us: runcpu writes only under out/).
#
#   1. config: a copy of SPEC's Example-gcc-linux-x86.cfg, whose default label
#      "mytest" is the one the install's binaries were built with (and the
#      one PACT's own script runs). runcpu writes build hashes into its
#      config, so it must not be the shared one.
#   2. runcpu --action setup --nobuild --output_root out/: run directories
#      for each size in SPEC_SIZES (ref, and train for QUICK=1 collections),
#      using the existing binaries. With --output_root, runcpu looks for them
#      under out/benchspec/CPU/*/exe/, so they are copied there; and the config copy has none of their build
#      hashes, so it sets verify_binaries = no (else every benchmark fails
#      with "no checksums were found ... nobuild is on"). Fine for setting up
#      run directories; nothing here is a reportable run.
#   3. run/<benchmark> (ref) and run-<size>/<benchmark> (others): a link to
#      that run directory, with pact-run.sh in it: the command lines
#      (specinvoke -n), run in that directory.
# A benchmark and size is done once its pact-run.sh exists (written last, via
# .part); one without it is set up again from fresh run directories of that
# size (the other sizes' are kept).
# Benchmarks without a "$SPEC_LABEL" binary are skipped (7 were never built in
# the install: see README.md).
set -euo pipefail
WORKLOADS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$WORKLOADS_DIR/common.sh"
source "$WORKLOADS_DIR/spec/workload.sh"

OUT="$SPEC_HOME/out"
CFG="$SPEC_HOME/pact-fig2.cfg"
mkdir -p "$OUT"
if [[ ! -f $CFG ]]; then
	{
		echo "# pac-metric-eval: reuse the install's binaries (see setup.sh)"
		echo "verify_binaries = no"
		cat "$SPEC_DIR/config/Example-gcc-linux-x86.cfg"
	} > "$CFG.part"
	mv "$CFG.part" "$CFG"
fi
grep -q '^verify_binaries = no' "$CFG" || sed -i '1i verify_binaries = no' "$CFG"

# setup_size SIZE: steps 2 and 3 for one input size.
setup_size() {
	local size=$1 run b src
	local -a benches=()
	run=$(spec_run_dir "$size")
	mkdir -p "$run"
	for b in $(list_spec); do
		if ! ls "$SPEC_DIR/benchspec/CPU/$b/exe/"*"_base.$SPEC_LABEL-m64" > /dev/null 2>&1; then
			echo "skip $b: no $SPEC_LABEL binary in $SPEC_DIR"
		elif [[ -f $run/$b/pact-run.sh ]]; then
			# Scripts written before the status line was filtered out.
			sed -i '/^specinvoke exit:/d' "$run/$b/pact-run.sh"
			echo "have $b ($size)"
		else
			rm -rf "${OUT:?}/benchspec/CPU/$b/run/run_base_$size"*
			benches+=("$b")
		fi
	done
	[[ ${#benches[@]} -gt 0 ]] || return 0

	# The install's binaries where runcpu looks for them under --output_root.
	for b in "${benches[@]}"; do
		mkdir -p "$OUT/benchspec/CPU/$b/exe"
		cp -p "$SPEC_DIR/benchspec/CPU/$b/exe/"*"_base.$SPEC_LABEL-m64" "$OUT/benchspec/CPU/$b/exe/"
	done

	# shellcheck disable=SC1091
	(cd "$SPEC_DIR" && source shrc &&
		runcpu --config="$CFG" --define label="$SPEC_LABEL" --action=setup --nobuild \
			--size="$size" --tune=base --copies=1 --threads="$THREADS" --noreportable \
			--output_root="$OUT" "${benches[@]}")

	for b in "${benches[@]}"; do
		# The newest run directory of this size (refrate/refspeed for ref).
		# shellcheck disable=SC2012  # SPEC run dir names are plain
		src=$(ls -td "$OUT/benchspec/CPU/$b/run/run_base_$size"*"_$SPEC_LABEL-m64."* 2> /dev/null | head -1)
		if [[ -z $src ]]; then
			echo "FAILED $b ($size): no run directory under $OUT"
			continue
		fi
		# <run>/<benchmark> -> the run directory; pact-run.sh inside it.
		ln -sfn "$src" "$run/$b"
		{
			echo "#!/usr/bin/env bash"
			echo "# $b $size run (specinvoke -n), from its run directory"
			echo "set -e"
			echo "cd \"\$(dirname \"\${BASH_SOURCE[0]}\")\""
			# specinvoke -n ends with a "specinvoke exit: rc=0" status line, not a command.
			(cd "$SPEC_DIR" && source shrc > /dev/null && cd "$src" && specinvoke -n) | grep -v -e '^#' -e '^specinvoke exit:'
		} > "$src/pact-run.sh.part"
		mv "$src/pact-run.sh.part" "$src/pact-run.sh"
		echo "set up $b ($size)"
	done
}

for size in ${SPEC_SIZES:-ref train}; do
	setup_size "$size"
done
