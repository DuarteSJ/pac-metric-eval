# shellcheck shell=bash disable=SC2034  # sets CMD/PRELOAD/ATTACH for the sourcer
# SPEC CPU 2017, reference inputs (train with QUICK), one copy (interface:
# workloads/README.md).

SPEC_HOME="$WORKLOADS_DIR/spec"
# Input size: ref (refrate/refspeed), or train with QUICK. setup.sh prepares
# both; run/ holds ref, run-train/ train.
SPEC_SIZE="${SPEC_SIZE:-$([[ $QUICK == 1 ]] && echo train || echo ref)}"
spec_run_dir() { if [[ $1 == ref ]]; then echo "$SPEC_HOME/run"; else echo "$SPEC_HOME/run-$1"; fi; }
SPEC_RUN=$(spec_run_dir "$SPEC_SIZE")
# The licensed install (shared, read-only for us) and the binaries' label.
SPEC_DIR="${SPEC_DIR:-/mnt/nas/inesc/ist196723/benchmarks/cpu2017}"
SPEC_LABEL="${SPEC_LABEL:-mytest}"

SPEC_RATE="500.perlbench_r 502.gcc_r 503.bwaves_r 505.mcf_r 507.cactuBSSN_r 508.namd_r 510.parest_r 511.povray_r 519.lbm_r 520.omnetpp_r 521.wrf_r 523.xalancbmk_r 525.x264_r 526.blender_r 527.cam4_r 531.deepsjeng_r 538.imagick_r 541.leela_r 544.nab_r 548.exchange2_r 549.fotonik3d_r 554.roms_r 557.xz_r"
SPEC_SPEED="600.perlbench_s 602.gcc_s 603.bwaves_s 605.mcf_s 607.cactuBSSN_s 619.lbm_s 620.omnetpp_s 621.wrf_s 623.xalancbmk_s 625.x264_s 627.cam4_s 628.pop2_s 631.deepsjeng_s 638.imagick_s 641.leela_s 644.nab_s 648.exchange2_s 649.fotonik3d_s 654.roms_s 657.xz_s"

# Not run: no "$SPEC_LABEL" binary in the install (setup.sh skips them, see
# README.md), and omnetpp, whose binary fails at startup ('attempt to register
# function "SPEC_HYPOT" with wrong number of arguments 2, should be 3', ref and
# train alike).
SPEC_SKIP="${SPEC_SKIP-510.parest_r 521.wrf_r 526.blender_r 527.cam4_r 621.wrf_s 627.cam4_s 628.pop2_s 520.omnetpp_r 620.omnetpp_s}"

list_spec() {
	local b
	for b in $SPEC_RATE $SPEC_SPEED; do
		[[ " $SPEC_SKIP " == *" $b "* ]] || echo "$b"
	done
}

# $SPEC_RUN/<benchmark>/pact-run.sh (written by setup.sh) runs the
# benchmark's command lines for SPEC_SIZE in sequence, in its run directory.
# Rate benchmarks are single-threaded; speed fp ones use OpenMP
# (OMP_NUM_THREADS, set by collect.sh).
cmd_spec() {
	local rd="$SPEC_RUN/$1"
	PRELOAD="$rd"
	CMD=(bash "$rd/pact-run.sh")
}
