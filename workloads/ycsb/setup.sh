#!/usr/bin/env bash
# YCSB on Redis: Redis 7.2.10 (built from source) into redis/, the YCSB 0.17.0
# Redis binding into ycsb/. The YCSB client needs Java
# (sudo apt install default-jre-headless).
set -euo pipefail
WORKLOADS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$WORKLOADS_DIR/common.sh"
source "$WORKLOADS_DIR/ycsb/workload.sh"

command -v java > /dev/null || { echo "YCSB needs Java: sudo apt install default-jre-headless" >&2; exit 1; }

# Pinned: redis-stable is Redis 8 now, whose make also builds bundled modules
# (RediSearch, RedisJSON, ...) that need cmake, clang headers and Rust, and
# fail on traquina; YCSB uses none of them. 7.2 has no modules.
REDIS_VERSION=7.2.10
if [[ -d $REDIS_SRC ]] && ! grep -q "\"$REDIS_VERSION\"" "$REDIS_SRC/src/version.h" 2> /dev/null; then
	echo "replacing $REDIS_SRC with Redis $REDIS_VERSION"
	rm -rf "$REDIS_SRC"
fi
fetch_tar "https://download.redis.io/releases/redis-$REDIS_VERSION.tar.gz" "$REDIS_SRC"
make -C "$REDIS_SRC" -j"$(nproc)"
fetch_tar https://github.com/brianfrankcooper/YCSB/releases/download/0.17.0/ycsb-redis-binding-0.17.0.tar.gz "$YCSB_SRC"
"$REDIS_SRC/src/redis-server" --version
ls "$YCSB_SRC/bin" "$YCSB_SRC/workloads"
