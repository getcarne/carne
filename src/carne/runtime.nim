# Carne runtime: the pure-Nim vancode JS engine.
#
# `runCodeEx`/`runFileEx` mirror the historical result shape (completion
# text + exit code) and delegate to the native pipeline in
# `jsnative/runtime`. Native CommonJS `require` loads relative JS files,
# installed `pkg/...` packages, `--compat` bare packages, JS-source
# `std/...` modules, native Nim std providers, and native addons
# (`.addon`). `jit` and `stackTrace` are accepted for call-shape parity.
#
# Engine-only embeds (without `-d:features.carne.stdlib`) get relative
# file resolution plus any native providers they register themselves;
# `compat` is ignored and `setStdHome` is unavailable in that flavor.
#
# Embed API (both flavors): `runCode`/`runFile` raise CarneError on JS
# failure; `tryRunCode`/`tryRunFile` return (ok, output, error) instead
# of raising — start there. `bridge` is re-exported for embedders that
# register their own host functions/providers (Value helpers,
# registerNativeStd).

import ./bridge
import ./jsnative/runtime as nativeRuntime
import ./jsnative/parser
import vancode/frontend/ast
import pkg/openparser/json

export bridge
# The vancode `Ast`/`Node` types returned by `getAst` (embedders
# annotate/inspect results with them).
export ast

var loopCreatedLastRun* = false
  ## True when the most recent run on this thread created a powpow
  ## loop. Pure-sync scripts leave it false (lazy loop contract).

when defined(features.carne.stdlib):
  var stdHomeOverride* = ""
    ## Explicit std home for JS-source `std/...` modules (tests and
    ## embedders); "" means the default (`CARNE_HOME` or `~/.carne`).
    ## Full builds only: engine-only embeds have no JS std store.

  proc setStdHome*(home: string) =
    ## Points JS-source `std/...` resolution at `home` (the directory
    ## holding `std/js`) for subsequent runs on this thread.
    stdHomeOverride = home

proc runCodeEx*(code: string; sourceURL = "script.js";
    argv: seq[string] = @[]; baseDir = ""; jit = false;
    stackTrace = false; compat = false): tuple[output: string, code: int] =
  ## Evaluates `code`, drains async work, returns the completion value
  ## ("" for undefined) and the process exit code. Raises CarneError on
  ## JS exceptions (eval-time or uncaught async). The event loop is
  ## created lazily: pure-sync scripts never pay for it. `baseDir` seeds
  ## relative `require("./...")` for file-backed runs (see runFileEx).
  discard jit
  discard stackTrace
  let res = nativeRuntime.runVanCodeCodeEx(code, sourceURL, argv, baseDir,
    allowExprResult = true, jit = jit, stackTrace = stackTrace,
    compat = compat,
    stdHome = (when defined(features.carne.stdlib): stdHomeOverride
               else: ""))
  loopCreatedLastRun = nativeRuntime.loopCreatedLastRun
  res

proc runCode*(code: string; sourceURL = "script.js";
    argv: seq[string] = @[]): string =
  ## Evaluates `code`, returns the completion value as a string.
  ## Empty string for undefined results. Raises CarneError on JS exceptions.
  runCodeEx(code, sourceURL, argv).output

proc runFileEx*(path: string;
    extraArgs: seq[string] = @[]; jit = false;
    stackTrace = false; compat = false): tuple[output: string, code: int] =
  ## Reads `path` and evaluates it. process.argv is
  ## ["carne", path, extraArgs...]. Raises CarneError / IOError.
  let res = nativeRuntime.runVanCodeFileEx(path, extraArgs, jit = jit,
    stackTrace = stackTrace, compat = compat,
    stdHome = (when defined(features.carne.stdlib): stdHomeOverride
               else: ""))
  loopCreatedLastRun = nativeRuntime.loopCreatedLastRun
  res

proc runFile*(path: string; extraArgs: seq[string] = @[]): string =
  ## Reads `path` and evaluates it. Raises CarneError / IOError.
  runFileEx(path, extraArgs).output

proc tryRunCode*(code: string; sourceURL = "script.js";
    argv: seq[string] = @[]; baseDir = ""):
    tuple[ok: bool, output: string, error: string] =
  ## Non-raising `runCodeEx`: `ok` false and `error` set (the formatted
  ## CarneError message, source context included) on JS failure.
  try:
    (true, runCodeEx(code, sourceURL, argv, baseDir).output, "")
  except CarneError as e:
    (false, "", e.msg)

proc getAst*(code: string; sourceURL = "script.js";
    allowTLA = false): Ast =
  ## Parse JS source into a vancode `Ast` (no execution). Raises
  ## CarneError with source context on parse failure, like a run.
  try:
    parseJsToVanCode(code, sourceURL, allowTLA)
  except JsParseError as e:
    raise newException(CarneError, sourceURL & "\n" &
      lineContext(code, e.ln, e.col) &
      "\nError (" & $e.ln & ":" & $e.col & ") " & e.msg)

proc getAstJson*(code: string; sourceURL = "script.js";
    allowTLA = false): string =
  ## `getAst` serialized to JSON via openparser's `toJson`.
  toJson(getAst(code, sourceURL, allowTLA))

proc tryRunFile*(path: string; extraArgs: seq[string] = @[]):
    tuple[ok: bool, output: string, error: string] =
  ## Non-raising `runFile`: unreadable files and JS failures both
  ## report as `ok == false` with `error` set.
  try:
    (true, runFile(path, extraArgs), "")
  except CarneError as e:
    (false, "", e.msg)
  except IOError as e:
    (false, "", e.msg)
