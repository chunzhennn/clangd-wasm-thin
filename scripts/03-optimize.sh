#!/usr/bin/env bash
# Phase 3 — a second Binaryen pass over the linked module.
#
# Emscripten already runs Binaryen internally, but an explicit -Oz pass over the
# whole module still shaves ~7% (74.3 MB -> 69.1 MB on the Asyncify variant,
# 49.8 MB -> 48.0 MB on the JSPI one).
#
# -Oz, not -O3: this workload is much faster when the module is smaller,
# because V8 spends its time on baseline compilation and the instruction cache,
# not on peak code quality (see docs/benchmarks.md).
set -euo pipefail
source "$(dirname "$0")/config.sh"

WASM_OPT=${WASM_OPT:-$ROOT/binaryen-$BINARYEN_VER/bin/wasm-opt}
IN=${IN:-$OUT/clangd.wasm}
OUT_FILE=${OUT_FILE:-$OUT/clangd.opt.wasm}

[ -x "$WASM_OPT" ] || die "wasm-opt not found at $WASM_OPT (run 01-toolchain.sh)"
[ -f "$IN" ] || die "missing $IN (run 02-clangd.sh first)"

echo "== wasm-opt -Oz ($(basename "$IN"))"
time "$WASM_OPT" "$IN" -Oz --all-features -o "$OUT_FILE"

# decimal MB, matching the numbers in the README
fmt_sz() { awk -v n="$1" 'BEGIN{printf "%.1f MB (%.1f MiB)", n/1000000, n/1048576}'; }
sz() { fmt_sz "$(wc -c < "$1")"; }
gz() { fmt_sz "$(gzip -9 -c "$1" | wc -c)"; }
br() {
  if command -v brotli >/dev/null 2>&1; then
    fmt_sz "$(brotli -q 9 -c "$1" | wc -c)"
  elif command -v node >/dev/null 2>&1; then
    fmt_sz "$(node -e 'const fs=require("fs"),z=require("zlib");console.log(z.brotliCompressSync(fs.readFileSync(process.argv[1]),{params:{[z.constants.BROTLI_PARAM_QUALITY]:9}}).length)' "$1")"
  else
    echo "n/a"
  fi
}
echo "   raw   : $(sz "$IN") -> $(sz "$OUT_FILE")"
echo "   gzip  : $(gz "$IN") -> $(gz "$OUT_FILE")"
echo "   brotli: $(br "$OUT_FILE")"
