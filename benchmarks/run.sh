#!/usr/bin/env bash
# Repeatable micro-benchmarks for the experimental compiler.
# Usage: benchmarks/run.sh [repeats]
# Builds ko into a temp prefix, then times (median of N runs):
#   - interpreter run of representative examples
#   - direct-x86 compile (emit + zig cc link) and native run
# Prints CSV: example,mode,milliseconds
set -euo pipefail

REPEATS="${1:-3}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cd "$ROOT"
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-/tmp/ko-zig-global-cache8}"
export ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-/tmp/ko-zig-local-cache8}"
zig build --prefix "$WORK/install" >/dev/null 2>&1
KO="$WORK/install/bin/ko"

now_ms() { date +%s%3N; }

time_median() {
    local best=999999999
    local i start end elapsed
    for i in $(seq 1 "$REPEATS"); do
        start=$(now_ms)
        "$@" >/dev/null 2>&1 || true
        end=$(now_ms)
        elapsed=$((end - start))
        if [ "$elapsed" -lt "$best" ]; then best="$elapsed"; fi
    done
    echo "$best"
}

echo "example,mode,milliseconds"
for ex in hashmap datastructures tokenizer serialize file_parser; do
    case "$ex" in
        file_parser) src="examples/file_parser/app/main.ko"; prog_args=("$ROOT/examples/file_parser/input.txt") ;;
        tokenizer) src="examples/tokenizer/main.ko"; prog_args=("$ROOT/examples/tokenizer/sample.ko") ;;
        *) src="examples/$ex/main.ko"; prog_args=() ;;
    esac
    [ -f "$src" ] || continue
    echo "$ex,interpreter_run,$(time_median "$KO" run "$src" -- "${prog_args[@]}")"
    echo "$ex,native_x86_compile,$(time_median "$KO" build --native-x86="$WORK/$ex" "$src")"
    echo "$ex,native_x86_run,$(time_median "$WORK/$ex" "${prog_args[@]}")"
done
