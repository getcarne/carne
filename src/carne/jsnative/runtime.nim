# Carne vanjit runtime: parse (jsnative/parser) -> vanjit codegen ->
# vanjit interpreter. This is the only pure-Nim JS engine; the old
# VanCode stack/register pipeline has been removed from Carne.
#
# `runVanjitCodeEx(code, sourceURL, argv, baseDir) -> (output, code)`
# mirrors the JSC `runCodeEx` result shape. Raises `bridge.CarneError`
# on parse/compile/runtime failure.
#
# Native CommonJS `require` supports relative files, `pkg/...` packages,
# `--compat` bare packages, and JS-source `std/...` modules from the std
# store. Native Nim std modules and native addons are rejected clearly.
# Sync only, no timers, no top-level await, no ESM import/export.

import std/os
import ../bridge
import ./parser
import ./vanjit_adapter as vanjitAdapter

proc runVanjitCodeEx*(code: string, sourceURL = "script.js",
    argv: seq[string] = @[], baseDir = "",
    allowExprResult = true, jit = false,
    stackTrace = false, compat = false): tuple[output: string, code: int] =
  ## Run the supported JS subset on the vanjit interpreter. `jit` and
  ## `stackTrace` are accepted for call-shape parity. Native CommonJS
  ## `require` resolves relative, `pkg/`, and JS-source `std/` modules.
  discard jit
  discard stackTrace
  try:
    let res = vanjitAdapter.runJsVanjit(code, allowExprResult,
      sourceURL = sourceURL, baseDir = baseDir, compat = compat,
      argv = argv)
    # vanjit run statuses: 1 = done, 2 = return (see vanjit/vm.nim).
    if res.status != 1 and res.status != 2:
      if res.uncaught.len > 0:
        raise newException(CarneError, res.uncaught)
      raise newException(CarneError,
        "vanjit runtime error: status " & $res.status)
    return (res.output, res.exitCode)
  except JsParseError as e:
    raise newException(CarneError, sourceURL & "\n" &
      lineContext(code, e.ln, e.col) &
      "\nError (" & $e.ln & ":" & $e.col & ") " & e.msg)
  except CarneError:
    raise
  except Exception as e:
    raise newException(CarneError, e.msg)

proc runVanjitFileEx*(path: string,
    extraArgs: seq[string] = @[], jit = false,
    stackTrace = false, compat = false): tuple[output: string, code: int] =
  let code =
    try:
      readFile(path)
    except IOError as e:
      raise newException(CarneError, e.msg)
  let argv = @["carne", path] & extraArgs
  runVanjitCodeEx(code, sourceURL = path, argv = argv,
    baseDir = path.absolutePath.parentDir(), allowExprResult = false,
    jit = jit, stackTrace = stackTrace, compat = compat)
