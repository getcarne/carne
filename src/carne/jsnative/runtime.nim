# Carne vancode runtime: parse (jsnative/parser) -> vancode codegen ->
# vancode interpreter. This is the only pure-Nim JS engine; the old
# VanCode stack/register pipeline has been removed from Carne.
#
# `runVanCodeCodeEx(code, sourceURL, argv, baseDir) -> (output, code)`
# mirrors the JSC `runCodeEx` result shape. Raises `bridge.CarneError`
# on parse/compile/runtime failure.
#
# Native CommonJS `require` supports relative files, `pkg/...` packages,
# `--compat` bare packages, JS-source `std/...` modules from the std
# store, native Nim std providers, and native addons (`.addon`).

import std/os
import ../bridge
import ./parser
import ./vancode_adapter as vancodeAdapter

var loopCreatedLastRun* = false
  ## True when the most recent native run created a powpow loop.
  ## Pure-sync scripts leave it false (lazy loop contract).

proc runVanCodeCodeEx*(code: string, sourceURL = "script.js",
    argv: seq[string] = @[], baseDir = "",
    allowExprResult = true, jit = false,
    stackTrace = false, compat = false,
    stdHome = ""): tuple[output: string, code: int] =
  ## Run the supported JS subset on the vancode interpreter. `jit` and
  ## `stackTrace` are accepted for call-shape parity. Native CommonJS
  ## `require` resolves relative, `pkg/`, and JS-source `std/` modules.
  discard jit
  discard stackTrace
  loopCreatedLastRun = false
  try:
    let res = vancodeAdapter.runJavaScript(code, allowExprResult,
      sourceURL = sourceURL, baseDir = baseDir, compat = compat,
      stdHome = stdHome, argv = argv)
    loopCreatedLastRun = res.loopCreated
    # vancode run statuses: 1 = done, 2 = return (see vancode/vm.nim).
    if res.status != 1 and res.status != 2:
      if res.uncaught.len > 0:
        raise newException(CarneError, res.uncaught)
      raise newException(CarneError,
        "vancode runtime error: status " & $res.status)
    return (res.output, res.exitCode)
  except JsParseError as e:
    raise newException(CarneError, sourceURL & "\n" &
      lineContext(code, e.ln, e.col) &
      "\nError (" & $e.ln & ":" & $e.col & ") " & e.msg)
  except CarneError:
    raise
  except Exception as e:
    raise newException(CarneError, e.msg)

proc runVanCodeFileEx*(path: string,
    extraArgs: seq[string] = @[], jit = false,
    stackTrace = false, compat = false,
    stdHome = ""): tuple[output: string, code: int] =
  let code =
    try:
      readFile(path)
    except IOError as e:
      raise newException(CarneError, e.msg)
  let argv = @["carne", path] & extraArgs
  runVanCodeCodeEx(code, sourceURL = path, argv = argv,
    baseDir = path.absolutePath.parentDir(), allowExprResult = false,
    jit = jit, stackTrace = stackTrace, compat = compat,
    stdHome = stdHome)
