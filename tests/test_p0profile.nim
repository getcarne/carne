import std/os
import unittest
import carne/runtime

# P0 profiler driver (temporary, JSC-lite spec phase). Runs the full
# collatz bench through the pure interpreter (JIT off) with
# -d:vancodeP0Profile, dumping per-PC value ranges to /tmp/p0profile.txt
# and loop inventories to /tmp/p0loops.txt. Removed before any P1 work.
test "p0 profile collatz value ranges":
  let code = readFile("bench/js/collatz.js")
  let res = runCodeEx(code, sourceURL = "bench/js/collatz.js",
    engine = ekNative)
  check res.code == 0
