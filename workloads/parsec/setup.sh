#!/usr/bin/env bash
# PARSEC 3.0: download into src/, build each package (config "gcc": its
# default parallel model, pthreads or OpenMP for freqmine), and prepare
# run/<package>/ with the native input unpacked once, the run config and the
# install dir. A package that fails to build is skipped (see build-<pkg>.log).
# run/<package>/.setup-done marks a finished package; delete it to redo one.
set -euo pipefail
WORKLOADS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$WORKLOADS_DIR/common.sh"
source "$WORKLOADS_DIR/parsec/workload.sh"

# parsec.cs.princeton.edu is gone (no DNS since ~Nov 2023). Its tarballs are
# re-hosted as a GitHub release of cirosantilli/parsec-benchmark: the core
# (sources) and the native inputs, split in 5 parts. Both unpack into
# parsec-3.0/, which together is what parsec-3.0.tar.gz used to hold minus the
# simulator inputs, which we don't use.
PARSEC_MIRROR=https://github.com/cirosantilli/parsec-benchmark/releases/download/3.0
if [[ ! -d $PARSEC_SRC ]]; then
	download "$PARSEC_MIRROR/parsec-3.0-core.tar.gz" "$PARSEC_HOME/parsec-3.0-core.tar.gz"
	for i in 0 1 2 3 4; do
		download "$PARSEC_MIRROR/parsec-3.0-input-native.tar.gz.$i" "$PARSEC_HOME/parsec-3.0-input-native.tar.gz.$i"
	done
	rm -rf "$PARSEC_HOME/parsec-3.0"
	tar -xzf "$PARSEC_HOME/parsec-3.0-core.tar.gz" -C "$PARSEC_HOME"
	cat "$PARSEC_HOME"/parsec-3.0-input-native.tar.gz.[0-4] | tar -xz -C "$PARSEC_HOME"
	mv "$PARSEC_HOME/parsec-3.0" "$PARSEC_SRC"
fi

# PARSEC 3.0 was written for gcc 4.x; GCC 15 (traquina) defaults to C23 and
# C++17 and fails 8 of 13 packages: bool/false are C23 keywords (raytrace's
# cmake, x264's yasm), K&R definitions break configure tests (vips, ferret's
# gsl), dynamic exception specs are gone in C++17 (bodytrack, swaptions' TBB),
# and ifstream != 0 needs C++98 (facesim). So: gcc 4.x's default standards,
# gnu89 and gnu++98, and -fpermissive for C too (GCC 14+: back to warnings for
# implicit declarations and the like). dedup's bundled OpenSSL forces the old
# termio API on Linux, whose termio.h glibc no longer has; disable that
# override so it keeps its termios default. Done once (.pac-patched), with the
# build trees of earlier builds removed so nothing keeps the old flags.
if [[ ! -f $PARSEC_SRC/.pac-patched ]]; then
	sed -i -e 's|^export CFLAGS=" -O3|export CFLAGS=" -std=gnu89 -fpermissive -O3|' \
		-e 's|^export CXXFLAGS="-O3|export CXXFLAGS="-std=gnu++98 -O3|' "$PARSEC_SRC/config/gcc.bldconf"
	grep -q 'std=gnu89' "$PARSEC_SRC/config/gcc.bldconf" && grep -q 'std=gnu++98' "$PARSEC_SRC/config/gcc.bldconf"
	ssl=("$PARSEC_SRC/pkgs/libs/ssl/src/crypto/ui/ui_openssl.c" "$PARSEC_SRC/pkgs/libs/ssl/src/crypto/des/read_pwd.c")
	sed -i 's|^#if defined(linux) && !defined(TERMIO)$|#if 0 /* pac-metric-eval: glibc has no termio.h, keep TERMIOS */|' "${ssl[@]}"
	[[ $(grep -l 'pac-metric-eval: glibc has no termio.h' "${ssl[@]}" | wc -l) == 2 ]]
	rm -rf "$PARSEC_SRC"/pkgs/*/*/obj
	for p in $PARSEC_WORKLOADS; do
		[[ -f $PARSEC_RUN/$p/.setup-done ]] || rm -rf "$PARSEC_SRC"/pkgs/*/"$p"/inst
	done
	touch "$PARSEC_SRC/.pac-patched"
fi

for p in $PARSEC_WORKLOADS; do
	rd="$PARSEC_RUN/$p"
	if [[ -f $rd/.setup-done ]]; then
		echo "have $p"
		continue
	fi
	log="$PARSEC_HOME/build-$p.log"
	# set +u: PARSEC's env.sh reads PARSECDIR before setting it.
	# shellcheck disable=SC1091
	if (set +u && cd "$PARSEC_SRC" && source env.sh && parsecmgmt -a build -p "$p" -c gcc) > "$log" 2>&1; then
		echo "built $p"
	else
		echo "FAILED $p (see $log)"
		continue
	fi
	pkg=$(echo "$PARSEC_SRC"/pkgs/*/"$p")
	rm -rf "$rd"
	mkdir -p "$rd"
	[[ -f $pkg/inputs/input_native.tar ]] && tar -xf "$pkg/inputs/input_native.tar" -C "$rd"
	cp "$pkg/parsec/native.runconf" "$rd/"
	echo "$pkg"/inst/*.gcc > "$rd/inst"
	touch "$rd/.setup-done"
done
