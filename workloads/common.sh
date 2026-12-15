# shellcheck shell=bash disable=SC2034  # sourced; variables are used by the sourcer
# Shared by every workloads/<name>/ folder (see workloads/README.md).

WORKLOADS_DIR="${WORKLOADS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

# Measured cores and threads (socket 0), as PACT (OMP_NUM_THREADS=8).
CPUS="${CPUS:-0-7}"
THREADS="${THREADS:-8}"

# QUICK=1: lighter inputs for early, cheaper collections (~3-4 h instead of
# ~12-14 h). Each workload.sh picks its own quick size (SPEC train inputs,
# 1 GAPBS trial, a smaller YCSB, fewer GPT-2 tokens); the working sets stay
# far beyond the LLC except for some SPEC train inputs. Not comparable with
# full runs: collect.sh keeps them apart (quick-<date> results).
QUICK="${QUICK:-0}"

# The Demeter fork's workloads (graph500, xsbench, btree, gups, liblinear,
# silo) are built from its workload/ tree, pinned for reproducibility.
DEMETER_REPO="${DEMETER_REPO:-https://github.com/DuarteSJ/demeter-criticality.git}"
DEMETER_REF="${DEMETER_REF:-70fb90a4602377a13036755990453fcfdeb79590}"

# Interrupt safety: a fetched or unpacked thing is built under <name>.part
# and renamed to <name> only once complete, so a killed setup.sh redoes it on
# the next run instead of keeping half of it. Builds are left to make.

# download URL FILE: FILE (resumes FILE.part if a previous try was cut off).
download() {
	local url=$1 file=$2
	[[ -f $file ]] && return 0
	wget -c -O "$file.part" "$url" && mv "$file.part" "$file"
}

# fetch_tar URL DIR: a .tar.gz unpacked into DIR, its top directory stripped.
fetch_tar() {
	local url=$1 dir=$2
	[[ -d $dir ]] && return 0
	rm -rf "$dir.part"
	mkdir -p "$dir.part"
	wget -qO- "$url" | tar -xz -C "$dir.part" --strip-components=1 && mv "$dir.part" "$dir"
}

# fetch_demeter_workload NAME DEST: copy workload/NAME of the Demeter fork at
# DEMETER_REF into DEST (a sparse, shallow fetch of just that directory).
fetch_demeter_workload() {
	local name=$1 dest=$2 tmp=$2.part
	[[ -d $dest ]] && return 0
	rm -rf "$tmp"
	git init -q "$tmp"
	git -C "$tmp" remote add origin "$DEMETER_REPO"
	git -C "$tmp" sparse-checkout set "workload/$name"
	git -C "$tmp" fetch -q --depth 1 --filter=blob:none origin "$DEMETER_REF"
	git -C "$tmp" checkout -q FETCH_HEAD &&
		mv "$tmp/workload/$name" "$dest" && rm -rf "$tmp"
	echo "fetched workload/$name at ${DEMETER_REF:0:7} -> $dest"
}
