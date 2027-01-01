# Embed smoke test: engine-only Carne (no stdlib feature defined).
# Run with `clue test` or `nimble test` from this directory.

import std/[strutils, unittest]

import embedded_nim
import carne

test "evalJs evaluates and returns completion":
  check evalJs("1 + 2") == "3"

test "tryEvalJs reports JS failures without raising":
  let bad = tryEvalJs("class User {}\nUser();")
  check not bad.ok
  check bad.error.contains("Class constructor User cannot be invoked without 'new'")
  check bad.error.contains("^")

test "std modules are unavailable engine-only":
  let res = tryEvalJs("require('std/os');")
  check not res.ok
  check res.error.contains("full carne build")
