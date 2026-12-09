#!/usr/bin/env bash
# liblinear: the Demeter fork's workload/liblinear into src/, built, and the
# kdda dataset (KDD Cup 2010, 274 MB compressed) unpacked into src/kdda.
set -euo pipefail
WORKLOADS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$WORKLOADS_DIR/common.sh"
source "$WORKLOADS_DIR/liblinear/workload.sh"

src="$LIBLINEAR_HOME/src"
fetch_demeter_workload liblinear "$src"
make -C "$src" train predict
# kdda here rather than by the Makefile (its "all" target), whose rules keep a
# half-done download or bunzip2 as if complete.
if [[ ! -f $src/kdda ]]; then
	download https://www.csie.ntu.edu.tw/~cjlin/libsvmtools/datasets/binary/kdda.bz2 "$src/kdda.bz2"
	bunzip2 -c "$src/kdda.bz2" > "$src/kdda.part"
	mv "$src/kdda.part" "$src/kdda"
fi
ls -la "$src/train" "$src/kdda"
