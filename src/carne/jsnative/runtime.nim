# Carne native JS runtime: parse (jsnative/parser) -> codegen -> VM.
#
# Mirrors `src/carne/runtime.nim:233` `runCodeEx` shape:
# `runNativeCodeEx(code, sourceURL, argv, baseDir) -> (output, code)`.
# Raises `bridge.CarneError` on parse/compile/runtime failure.
#
# Phase 0 limits (experimental):
# - sync only, no timers, no top-level await
# - `require` is a libsystem foreign function (jsnative/loader):
#   relative + pkg JS files, the JS std store, and the native std
#   subset in jsnative/nativestd all load; async std modules and
#   .addon binaries fail with clear errors
# - `console.log`/`print` via `echo(toStr(...))`; output goes to stdout,
#   inline completion is the last statement's display string ("" for nil);
#   file runs discard it (`allowExprResult=false`, dfkup `runFile` parity)
# - gradual typing ON (`-d:features.vancode.gradualTypes` + strictTypes=false) so
#   undeclared names degrade to `any` instead of hard compile errors.
#   NOTE: caseSensitive stays OFF in Phase 0. VanCode `newProc`/`addProc`
#   lowercases host names (`toStr` -> `tostr`) while case-sensitive
#   lookups keep spelling, so `toStr` becomes unresolvable with
#   `withCaseSensitive()`. Keep insensitive until `addProc` forwards
#   the flag (then re-enable for true JS `Foo` vs `foo` semantics).

import std/options
import std/os
import ./wires
import pkg/vancode/interpreter/[ast, codegen, chunk, sym, value, vm]
when defined(features.vancode.jit):
  import pkg/vancode/interpreter/jit/jit
import ../bridge
import ./parser
import ./host
import ./libsystem
import ./loader

proc nativeCompletionText*(v: Value): string =
  ## JS-style completion text: "" for nil (matches the JSC engine, whose
  ## completion value for `undefined` is ""), display formatting otherwise.
  if v == nil or v.typeId == tyNil:
    return ""
  jsToDisplayString(v)

proc runNativeCodeEx*(code: string, sourceURL = "script.js",
    argv: seq[string] = @[], baseDir = "",
    allowExprResult = true, jit = false,
    stackTrace = false): tuple[output: string, code: int] =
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
    reqState = newNativeRequireState(baseDir, argv)
    module = loadLibrary(script, sourceURL, argv, reqState)
  var gen = initCompiler(script, module, mainChunk, nil, nil)
  when compiles(gen.withStrictTypes(false)):
    discard gen.withStrictTypes(false)
  # dfkup parity (`src/dfkup.nim:exec`): file runs discard the trailing
  # completion value (`false`), inline eval keeps it (`true`, the
  # default here so `runCodeEx` tests keep asserting completions).
  gen.allowExprResult = allowExprResult
  try:
    gen.genScript(program, none(string))
  except Exception as e:
    # Exception (not just CatchableError): codegen defects become compile
    # errors, never process crashes.
    raise newException(CarneError, e.msg)
  # JIT via dynasm (vancode): hot loops/traces and recursive-arithmetic
  # procs compile to native code. Compiled in when `-d:features.vancode.jit`
  # is set (see `src/carne.nims`); activated per-run by the `jit` flag
  # (the CLI always enables it; dfkup `exec` parity for the wiring).
  # Without either, this is plain interpretation.
  let jitOn =
    when defined(features.vancode.jit):
      # Auto-guard: programs with loop shapes the trace JIT cannot take
      # (early `return` inside a loop) fall back to the exact interpreter,
      # flag or no flag.
      var unsafeShapes = false
      for n in program.nodes:
        if jitUnsafe(n, false):
          unsafeShapes = true
          break
      jit and not unsafeShapes
    else: false
  var vmInstance = newVirtualMachine(VMPreferences(
    enableHotCodeDetection: jitOn, captureStackTraces: stackTrace))
  # Converted engine defects arrive as `{message, name}` Error objects
  # (named by the engine's suggestion), so `catch (e)` sees JS-shaped
  # values for host and shape defects alike. Total: string fallback.
  vmInstance.onDefectValue = proc (name, msg: string): Value =
    try:
      jsErrorValue(if name.len > 0: name else: "Error", msg)
    except CatchableError:
      initValue(msg)
  # Caught Error objects grow a `stack` property from the routed trace
  # (opt-in via `stackTrace`, like the uncaught suffix). The hook reads
  # the just-captured `vm.lastTrace` for each routing; rethrows keep
  # the first site (the helper skips objects that already have one).
  if stackTrace:
    vmInstance.onRoutedError = proc (v: Value) =
      try:
        discard jsAttachStack(v, vmInstance.lastTrace)
      except CatchableError:
        discard
  when defined(features.vancode.jit):
    if jitOn:
      installJit(vmInstance)
  # dfkup parity: warm the opcode cache, then run the guarded
  # dynamic-fib detector: strict syntactic shape plus a runtime
  # int+range guard with an exact generic fallback, so behavior never
  # diverges (unlike a bare shape match, which would be unsound for
  # non-fib shapes). Our dynamic dispatch hides the static int opcodes,
  # so only the guarded dynamic detector can fire usefully here.
  vmInstance.prewarmScriptOps(script)
  when defined(features.vancode.jit):
    if jitOn:
      detectRecursiveAndCompile(vmInstance, true)
      # Eager method compilation for looping procs: the call-count
      # trigger (hotProcThreshold) never fires for procs called
      # from a trace-compiled main loop (bridge callbacks interpret
      # per call) nor for single-call procs, so hot helper loops
      # stayed interpreted. Fail-open per proc: a nil compile
      # keeps exact interpretation.
      when not defined(features.vancode.registerVm):
        # Stack-only: the register frontend's detectRecursiveAndCompile
        # already compiles every native proc whole-proc.
        if vmInstance.jit.compileProcHook != nil:
          for p in script.procs:
            if p.kind == pkNative and p.chunk != nil and
                p.jitForeign == nil:
              try:
                let co = vmInstance.getCachedOps(p.chunk)
                if co != nil and opcJumpBack in co.opcodes:
                  let fn = vmInstance.jit.compileProcHook(
                    cast[pointer](vmInstance), cast[pointer](p))
                  if fn != nil:
                    p.jitForeign = fn
              except Exception:
                discard
  # Attach the VM for reentrant module loading (libsystem require
  # interprets wrapper chunks on this VM); cleared on every exit path.
  reqState.vm = vmInstance
  try:
    let res = vmInstance.interpret(script, mainChunk)
    reqState.vm = nil
    return (nativeCompletionText(res), 0)
  except NativeExit as e:
    # process.exit(code): a clean run termination, not an error.
    reqState.vm = nil
    return ("", e.code)
  except Exception as e:
    reqState.vm = nil
    # Exception (not just CatchableError): VM defects (e.g. a FieldDefect
    # from a dynamic-shape gap) become runtime errors, never process
    # crashes. Each run uses a fresh VM, so nothing is reused after abort.
    raise newException(CarneError, "runtime error: " & e.msg)

proc runNativeFileEx*(path: string,
    extraArgs: seq[string] = @[], jit = false,
    stackTrace = false): tuple[output: string, code: int] =
  let code =
    try:
      readFile(path)
    except IOError as e:
      raise newException(CarneError, e.msg)
  let argv = @["carne", path] & extraArgs
  # File runs discard completions (dfkup `runFile` parity + JSC parity:
  # `carne run` only prints console output, never the trailing value).
  runNativeCodeEx(code, sourceURL = path, argv = argv,
    baseDir = path.absolutePath.parentDir(), allowExprResult = false,
    jit = jit, stackTrace = stackTrace)
