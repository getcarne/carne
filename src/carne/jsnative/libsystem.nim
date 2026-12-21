# Carne native JS: system library (tim `loadLibrary` shape).
#
# Single entry point for building the `jsnative` module. Mirrors
# tim's `engine/stdlib/libsystem.loadLibrary` step for step:
# - `newModule("jsnative", ...)` like `newModule("system", ...)`
# - `initSystemTypes` / `initSystemOps` (same calls tim makes)
# - host surface via section registrars plus the table-driven
#   `registerJsBuiltins` loop below (ForeignProc bodies stay in
#   `host.nim`; registration order lives here, following the classlib
#   table: base, operators, patterns, globals, mutators, builtins,
#   classes, builtin objects). JIT fast bridges register here too,
#   with the bridge bodies exported from `host`.
# - builtin class objects on the user-class metadata shape
#   (`name/cid/base/ctor/__new/methods/statics`, via
#   `host.registerBuiltinClassObjects`): the registry section of
#   `classlib` carries the identity half (cids, bases, ctor kinds).
# - class-table coverage: every impl the `classlib` registry names must
#   resolve in the finished module (the table is the single source of
#   truth for the JS-visible surface, so a missing registration fails
#   every native run loudly instead of degrading to `undefined`)
# - `classlib.validateRegistry` (static table consistency: cids,
#   bases, arities, callback separation)

import ./wires
import std/[options, tables, random]
import pkg/vancode/interpreter/[chunk, sym]
import pkg/vancode/interpreter/stdlib/syslib
import pkg/vancode/interpreter/jit/[jit_values, compiler_bridge]
import ./host
import ./classlib
import ./loader
import ./nativestd

proc regBuiltin(script: Script, module: Module, seen: var seq[string],
    implName: string, params: openArray[string], ret: TypeKind) =
  ## Register one class-table impl (skips twins already registered).
  if implName in seen:
    return
  seen.add(implName)
  var ps: seq[TempParamDef] = @[]
  for p in params:
    ps.add(paramDef(p, ttyAny))
  script.addProc(module, implName, ps, ret, impl = builtinImpl(implName))

proc registerJsBuiltins*(script: Script, module: Module) =
  ## Register every class-table builtin from its row: host params and
  ## the exact declared return type come straight from the table, the
  ## body from `host.builtinImpl`. Twins share one registration (first
  ## row wins; later duplicates are skipped, never re-registered).
  var done: seq[string] = @[]
  for c in JsBuiltinClasses:
    for s in c.statics:
      if s.kind != skConst:
        regBuiltin(script, module, done, s.impl, s.params, s.retTy)
    for m in c.members:
      regBuiltin(script, module, done, m.impl, m.params, m.retTy)

proc loadLibrary*(script: Script, sourceURL: string,
    argv: seq[string] = @[], reqState: NativeRequireState = nil): Module =
  ## Create and initialize the `jsnative` module (tim `loadLibrary`
  ## shape). `sourceURL` names the entry script; `argv` is captured
  ## per run for `process.argv`. `reqState` is the per-run require
  ## state (created here when nil); the runtime passes its own so it
  ## can attach the VM before interpret. Native std registrars run
  ## before `registerJsRequire` snapshots the host surface.
  ## Raises `CatchableError` when the class table names an impl the
  ## module does not register.
  let state = if reqState != nil: reqState
    else: newNativeRequireState("", argv)
  state.argv = argv
  result = newModule("jsnative", some(sourceURL))
  result.initSystemTypes()
  script.initSystemOps(result)
  randomize()
  registerJsBase(script, result, argv)
  registerJsOperators(script, result)
  registerJsGlobals(script, result)
  registerJsBuiltins(script, result)
  registerJsClasses(script, result)
  registerBuiltinClassObjects(script, result)
  registerNativeStd(script, result, state)
  registerJsRequire(script, result, state)
  validateRegistry()
  for impl in hostImplNames():
    # Registration keys are `lowerName`d by `newProc`, so the check
    # normalizes the same way instead of guessing case.
    if not result.functions.hasKey(lowerName(impl)):
      raise newException(CatchableError,
        "jsnative: class table impl not registered: " & impl)
