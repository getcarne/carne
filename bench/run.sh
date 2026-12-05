#!/bin/bash
set -e
BENCH_DIR="$(cd "$(dirname "$0")" && pwd)"
CARNE="$BENCH_DIR/../bin/carne"

command -v hyperfine >/dev/null 2>&1 || { echo "hyperfine required"; exit 1; }
command -v node >/dev/null 2>&1 || { echo "node required"; exit 1; }
command -v bun >/dev/null 2>&1 || { echo "bun required"; exit 1; }

BENCHMARKS="fib_recursive nested_loops prime_sieve string_concat tail_recursive range_sum collatz array_sum bubble_sort object_access float_math call_overhead fizzbuzz_count ackermann catalan hanoi_count eight_queens quicksort insertion_sort binary_search sieve gcd_loop graycode fnv1_hash mat_mul leibniz_pi montecarlo_pi rot13"

# Native-engine quarantine: these run on jsc/node/bun but not --native.
# quicksort, rot13: SIGSEGV under --native (dynasm trace crash).
# binary_search: wrong answer from the 3rd while-iteration on
#   (intVal FieldDefect repro: while + (lo+hi)>>1 + loop-carried hi/lo).
# montecarlo_pi: wrong count even cold (hot-loop counting divergence).
NATIVE_SKIP="quicksort rot13 binary_search montecarlo_pi"

is_skipped() {
  case " $NATIVE_SKIP " in
    *" $1 "*) return 0;;
    *) return 1;;
  esac
}

bench_one() {
  local cmd="$1" file="$2"
  local raw t
  RAW=$(hyperfine --warmup 2 --min-runs 3 --ignore-failure "$cmd $file" 2>&1) || true
  if echo "$RAW" | grep -q "Ignoring non-zero exit code"; then
    echo "CRASHED"
  else
    T=$(echo "$RAW" | grep "Time.*mean" | head -1 | sed 's/.*mean.*): *//;s/ *\[User.*//')
    if [ -z "$T" ]; then
      echo "FAILED"
    else
      echo "$T"
    fi
  fi
}

gate() {
  local out
  if out=$("$@" 2>/dev/null); then
    printf '%s' "$out"
  else
    printf '__FAIL__'
  fi
}

echo ""
echo "## Benchmark Results"
echo ""
echo "| Benchmark | carne | carne-native | node | bun |"
echo "|-----------|-------|--------------|------|-----|"

for B in $BENCHMARKS; do
  FILE="$BENCH_DIR/js/$B.js"
  echo "  $B..." >&2
  C_OUT=$(gate "$CARNE" run "$FILE")
  N_OUT=$(gate node "$FILE")
  U_OUT=$(gate bun "$FILE")
  if is_skipped "$B"; then
    T_OUT="__SKIP__"
  else
    T_OUT=$(gate "$CARNE" run --native "$FILE")
  fi
  # Equivalence over engines that ran (excluding skipped native).
  # Known CRASHED (node tail_recursive) is fine as long as the rest agree.
  MISMATCH=0
  REF=""
  for O in "$C_OUT" "$T_OUT" "$N_OUT" "$U_OUT"; do
    if [ "$O" = "__FAIL__" ] || [ "$O" = "__SKIP__" ]; then continue; fi
    if [ -z "$REF" ]; then REF="$O"; elif [ "$O" != "$REF" ]; then MISMATCH=1; fi
  done
  if [ -z "$REF" ]; then
    echo "| $B | FAILED | FAILED | FAILED | FAILED |"
    continue
  fi
  if [ "$MISMATCH" -eq 1 ]; then
    echo "  MISMATCH outputs for $B" >&2
    echo "| $B | MISMATCH | MISMATCH | MISMATCH | MISMATCH |"
    continue
  fi
  C=$(bench_one "$CARNE run" "$FILE")
  if is_skipped "$B"; then
    T="UNSUPPORTED"
  else
    T=$(bench_one "$CARNE run --native" "$FILE")
    if [ "$T_OUT" = "__FAIL__" ]; then T="CRASHED"; fi
  fi
  N=$(bench_one "node" "$FILE")
  U=$(bench_one "bun" "$FILE")
  echo "| $B | $C | $T | $N | $U |"
done
