# Carne native JS runtime: parse (jsnative/parser) -> codegen -> VM.
#
# Mirrors `src/carne/runtime.nim:233` `runCodeEx` shape:
# `runNativeCodeEx(code, sourceURL, argv, baseDir) -> (output, code)`.
# Raises `bridge.CarneError` on parse/compile/runtime failure.
#
# Phase 0 limits (experimental):
# - sync only, no `require`, no `std/*`, no timers, no top-level await
# - `console.log`/`print` via `echo(toStr(...))`; output goes to stdout,
#   completion value is the last statement's display string ("" for nil)
# - gradual typing ON (`-d:vancodeGradualTypes` + strictTypes=false) so
#   undeclared names degrade to `any` instead of hard compile errors.
#   NOTE: caseSensitive stays OFF in Phase 0. VanCode `newProc`/`addProc`
#   lowercases host names (`toStr` -> `tostr`) while case-sensitive
#   lookups keep spelling, so `toStr` becomes unresolvable with
#   `withCaseSensitive()`. Keep insensitive until `addProc` forwards
#   the flag (then re-enable for true JS `Foo` vs `foo` semantics).

import std/options
import pkg/vancode/interpreter/[ast, codegen, chunk, sym, value, vm]
import ../bridge
import ./parser
import ./host
import ./wires

export wires

proc nativeCompletionText*(v: Value): string =
  ## JS-style completion text: "" for nil (matches the JSC engine, whose
  ## completion value for `undefined` is ""), display formatting otherwise.
  if v == nil or v.typeId == tyNil:
    return ""
  jsToDisplayString(v)

proc runNativeCodeEx*(code: string, sourceURL = "script.js",
    argv: seq[string] = @[], baseDir = ""): tuple[output: string, code: int] =
  var program: Ast
  try:
    program = parseJsToVanCode(code, sourceURL)
  except JsParseError as e:
    # sweetsyntax-style context: source line, caret, then `Error (ln:col)`.
    raise newException(CarneError, sourceURL & "\n" &
      lineContext(code, e.ln, e.col) &
      "\nError (" & $e.ln & ":" & $e.col & ") " & e.msg)
  var
    mainChunk = newChunk(sourceURL)
    script = newScript(mainChunk)
    module = newModule("jsnative", some(sourceURL))
  installJsHost(script, module)
  var gen = initCompiler(script, module, mainChunk, nil, nil)
  when compiles(gen.withStrictTypes(false)):
    discard gen.withStrictTypes(false)
  gen.allowExprResult = true
  try:
    gen.genScript(program, none(string))
  except Exception as e:
    # Exception (not just CatchableError): codegen defects become compile
    # errors, never process crashes.
    raise newException(CarneError, e.msg)
  var vmInstance = newVirtualMachine(VMPreferences(
    enableHotCodeDetection: false))
  try:
    let res = vmInstance.interpret(script, mainChunk)
    return (nativeCompletionText(res), 0)
  except Exception as e:
    # Exception (not just CatchableError): VM defects (e.g. a FieldDefect
    # from a dynamic-shape gap) become runtime errors, never process
    # crashes. Each run uses a fresh VM, so nothing is reused after abort.
    raise newException(CarneError, "runtime error: " & e.msg)

proc runNativeFileEx*(path: string,
    extraArgs: seq[string] = @[]): tuple[output: string, code: int] =
  let code =
    try:
      readFile(path)
    except IOError as e:
      raise newException(CarneError, e.msg)
  let argv = @["carne", path] & extraArgs
  runNativeCodeEx(code, sourceURL = path, argv = argv,
    baseDir = path)
