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

# PARSEC 3.0 was written for gcc 4.x and glibc of its time; GCC 15 and glibc
# 2.43 (traquina) fail 11 of 13 packages. The patches, all idempotent:
# - gcc 4.x's default standards, gnu89 and gnu++98: bool/false are C23
#   keywords (raytrace's cmake, x264's yasm), K&R definitions break configure
#   tests (vips, ferret's gsl), dynamic exception specs are gone in C++17
#   (bodytrack), ifstream != 0 needs C++98 (facesim). -fpermissive for C too:
#   GCC 14+ made implicit declarations and the like errors.
# - and its defaults -no-pie (x264's hand-written assembly isn't PIC) and
#   -fcommon (dedup defines the same globals in several files).
# - dedup's bundled OpenSSL builds with -DTERMIO, the old terminal API whose
#   termio.h glibc no longer has; use TERMIOS (and keep ui_openssl.c and
#   read_pwd.c from switching back to TERMIO on Linux), and skip installing
#   its man pages, which today's pod2man rejects.
# - ferret uses HUGE, an SVID name glibc dropped; HUGE_VAL is the same value.
# - raytrace's mesa builds GLw, which needs the libXt headers (not on
#   traquina); raytrace doesn't use it. RTTL's test_rtvec unit test, built
#   with raytrace, defines a pow() that clashes with today's <cmath>: skip it.
# - canneal's atomic.h #defines u_char ... as macros, which break glibc's
#   typedefs of the same names under gnu++98: include <sys/types.h> instead.
# - canneal's thread entry point has no return: GCC 8+ treats falling off a
#   non-void function as unreachable, so each thread ran on into the next
#   function in the binary and crashed (rc 139) at the end of the run.
# - facesim's PhysBAM arrays keep base_pointer = array - 1, so an empty one
#   frees NULL - 1 + 1; GCC treats null arithmetic as impossible, drops
#   delete[]'s null check and it segfaults at startup. That inference comes
#   from the pointer arithmetic itself, which -fno-delete-null-pointer-checks
#   (also set) doesn't stop: compute those two delete[] addresses in size_t.
# - raytrace hangs at exit: a static destructor destroys a condition variable
#   its worker threads still wait on, which today's glibc waits out forever.
#   Exit with _exit after rendering (its PARSEC hooks aren't built in).
# - swaptions' gcc config is its TBB version, which the global gcc config
#   gives no TBB include path; build its pthreads version (same native.runconf).
# Applied when .pac-patched is below PARSEC_PATCH_LEVEL, removing the build
# trees and the installs of packages not yet set up, so nothing keeps old
# flags.
PARSEC_PATCH_LEVEL=10
old_level=$(cat "$PARSEC_SRC/.pac-patched" 2> /dev/null || true)
[[ $old_level =~ ^[0-9]+$ ]] || old_level=0
if ((old_level != PARSEC_PATCH_LEVEL)); then
	cfg="$PARSEC_SRC/config/gcc.bldconf"
	sed -i -e 's|^export CFLAGS=" -O3|export CFLAGS=" -std=gnu89 -fpermissive -O3|' \
		-e 's|^export CXXFLAGS="-O3|export CXXFLAGS="-std=gnu++98 -O3|' \
		-e 's|^export LDFLAGS="-L|export LDFLAGS="-no-pie -L|' "$cfg"
	grep -q -e '-fcommon' "$cfg" || sed -i 's|^export CFLAGS=" -std=gnu89 -fpermissive|& -fcommon|' "$cfg"
	grep -q 'std=gnu89 -fpermissive -fcommon' "$cfg" && grep -q 'std=gnu++98' "$cfg" && grep -q 'LDFLAGS="-no-pie' "$cfg"

	ssl="$PARSEC_SRC/pkgs/libs/ssl/src"
	sed -i 's|^#if defined(linux) && !defined(TERMIO)$|#if 0 /* pac-metric-eval: glibc has no termio.h, keep TERMIOS */|' \
		"$ssl/crypto/ui/ui_openssl.c" "$ssl/crypto/des/read_pwd.c"
	[[ $(grep -l 'pac-metric-eval: glibc has no termio.h' "$ssl/crypto/ui/ui_openssl.c" "$ssl/crypto/des/read_pwd.c" | wc -l) == 2 ]]
	# (PARSEC's copy names OpenSSL's Configure Configure.pl.)
	sed -i 's/-DTERMIO\b/-DTERMIOS/g' "$ssl/Configure.pl"
	if grep -qw -e '-DTERMIO' "$ssl/Configure.pl"; then exit 1; fi
	# Its install_docs fails on today's pod2man; only the library is needed.
	sed -i 's/^install: all install_docs install_sw$/install: all install_sw/' "$ssl/Makefile.org"
	grep -q '^install: all install_sw$' "$ssl/Makefile.org"

	{ grep -rlw --include='*.[ch]' HUGE "$PARSEC_SRC/pkgs/apps/ferret/src" || true; } | xargs -r sed -i 's/\bHUGE\b/HUGE_VAL/g'

	mesa="$PARSEC_SRC/pkgs/libs/mesa/parsec/gcc.bldconf"
	grep -q -e '--disable-glw' "$mesa" || sed -i 's|--enable-glut|--enable-glut --disable-glw|' "$mesa"
	grep -q -e '--disable-glw' "$mesa"

	rttl="$PARSEC_SRC/pkgs/apps/raytrace/src/RTTL/CMakeLists.txt"
	sed -i 's|^ADD_EXECUTABLE(test_rtvec |#&|' "$rttl"
	grep -q '^#ADD_EXECUTABLE(test_rtvec ' "$rttl"

	sw="$PARSEC_SRC/pkgs/apps/swaptions/parsec/gcc.bldconf"
	sed -i 's|/gcc-tbb\.bldconf|/gcc-pthreads.bldconf|' "$sw"
	grep -q 'gcc-pthreads.bldconf' "$sw"

	cn="$PARSEC_SRC/pkgs/kernels/canneal/src/main.cpp"
	grep -A4 '^void\* entry_pt(void\* data)$' "$cn" | grep -q 'return NULL;' ||
		sed -i '/^void\* entry_pt(void\* data)$/,/^}$/ s|^\tptr->Run();$|&\n\treturn NULL;|' "$cn"
	grep -A4 '^void\* entry_pt(void\* data)$' "$cn" | grep -q 'return NULL;'

	at="$PARSEC_SRC/pkgs/kernels/canneal/src/atomic/atomic.h"
	sed -i -e 's|^#define u_char unsigned char$|#include <sys/types.h> /* pac-metric-eval: u_char ... as typedefs */|' \
		-e '/^#define u_\(short\|int\|long\) unsigned \(short\|int\|long\)$/d' "$at"
	if grep -q '^#define u_' "$at"; then exit 1; fi

	fs="$PARSEC_SRC/pkgs/apps/facesim/parsec/gcc-pthreads.bldconf"
	grep -q 'fno-delete-null-pointer-checks' "$fs" ||
		sed -i 's| -fexceptions\\"| -fexceptions -fno-delete-null-pointer-checks\\"|' "$fs"
	grep -q 'fno-delete-null-pointer-checks' "$fs"

	pa="$PARSEC_SRC/pkgs/apps/facesim/src/Public_Library/Arrays"
	sed -i 's|^\t\tdelete\[\] (base_pointer + 1);$|\t\tdelete[] (T*) ((size_t) base_pointer + sizeof (T)); // pac-metric-eval: no null-arithmetic UB|' "$pa/ARRAY.h"
	sed -i 's|^\t\tdelete\[\] (base_pointer + length + 1);$|\t\tdelete[] (T*) ((size_t) base_pointer + (size_t) (length + 1) * sizeof (T)); // pac-metric-eval: no null-arithmetic UB|' "$pa/ARRAYS.h"
	[[ $(grep -c 'pac-metric-eval: no null-arithmetic UB' "$pa/ARRAY.h" "$pa/ARRAYS.h" | grep -c ':1$') == 2 ]]

	rv="$PARSEC_SRC/pkgs/apps/raytrace/src/MiniView/rtview.cxx"
	if ! grep -q 'pac-metric-eval: skip static destructors' "$rv"; then
		sed -i -e 's|^    cout << "Done" << endl << flush;$|&\n    fflush(NULL); _exit(0); // pac-metric-eval: skip static destructors, which deadlock|' \
			-e '1i #include <cstdio>\n#include <unistd.h>' "$rv"
	fi
	[[ $(grep -c 'pac-metric-eval: skip static destructors' "$rv") == 1 ]]

	rm -rf "$PARSEC_SRC"/pkgs/*/*/obj "$PARSEC_SRC"/pkgs/libs/{ssl,mesa}/inst
	# Packages set up before a later fix to their own source: rebuild them
	# if the tree was patched below the level of that fix.
	declare -A PARSEC_FIXED_AT=([raytrace]=7 [canneal]=8 [facesim]=10)
	for p in "${!PARSEC_FIXED_AT[@]}"; do
		if ((old_level < PARSEC_FIXED_AT[$p])); then
			rm -rf "$PARSEC_SRC"/pkgs/*/"$p"/inst "$PARSEC_RUN/$p/.setup-done"
		fi
	done
	for p in $PARSEC_WORKLOADS; do
		[[ -f $PARSEC_RUN/$p/.setup-done ]] || rm -rf "$PARSEC_SRC"/pkgs/*/"$p"/inst
	done
	echo "$PARSEC_PATCH_LEVEL" > "$PARSEC_SRC/.pac-patched"
fi

# vips' configure requires gettext's msgfmt. If it isn't installed, unpack it
# from the distribution's package into PARSEC_HOME (no root needed).
GETTEXT="$PARSEC_HOME/gettext"
if ! command -v msgfmt > /dev/null && [[ ! -x $GETTEXT/usr/bin/msgfmt ]]; then
	tmp=$(mktemp -d)
	(cd "$tmp" && apt-get download gettext)
	rm -rf "$GETTEXT"
	dpkg-deb -x "$tmp"/gettext_*.deb "$GETTEXT"
	rm -rf "$tmp"
fi
if [[ -x $GETTEXT/usr/bin/msgfmt ]]; then
	export PATH="$GETTEXT/usr/bin:$PATH"
	export LD_LIBRARY_PATH="$GETTEXT/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
	msgfmt --version > /dev/null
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
