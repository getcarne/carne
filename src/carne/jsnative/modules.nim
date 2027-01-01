# Native vancode CommonJS module loader.
#
# Resolves `require(...)` specs with the shared engine-neutral resolver,
# compiles each JS module as its own vancode module, and evaluates it
# synchronously in one persistent runtime session. Modules are cached by
# canonical path, cycles see partial exports, and module init errors are
# thrown back into the requiring JS frame.

import std/[dynlib, options, os, strutils, tables, unicode]

import powpow/loop

when defined(features.carne.stdlib):
  # Full-runtime resolution: pkg store (pkgman/datpkgr), JS std store,
  # CLI version string, native addon loader deps, and the native std
  # providers. Engine-only embeds get relative-file resolution below.
  import pkg/pluginkit
  import pkg/semver
  import ../pkg/resolve
  import ../pkg/stdstore
  import ../cli
  import ../std/all

# Pure native-std name list (no deps); used for error classification
# in both build flavors.
import ../std/catalog

import vancode/abi/value
import vancode/abi/types
import vancode/abi/instr
import vancode/frontend/ast
import vancode/frontend/symbols
import vancode/ffi/client
import vancode/ffi/loader
import ./parser
import ./hostapi
import ./classlib
import ./promises as jsPromises
import ./libsystem

when not defined(features.carne.stdlib):
  ## Engine-only module resolution: relative JS files only (x, x.js,
  ## x/index.js in the importer's directory). No pkg store, no compat
  ## bare specs, no JS std store; native addons classify so the
  ## require path can reject them with a clear message.
  type
    ResolvedKind = enum rkJsFile, rkAddon, rkMissing
    ResolvedModule = object
      kind: ResolvedKind
      path: string
      cacheKey: string
      error: string

  proc normalizedPath(p: string): string =
    try:
      expandFilename(p)
    except OSError:
      p

  proc looksEsm(code: string): bool =
    ## Mirror of pkg/resolve.looksEsm (line-anchored import/export
    ## heuristic; kept local so the engine does not import the pkg
    ## manager for one predicate).
    for line in code.splitLines():
      let t = line.strip()
      if t.startsWith("//"):
        continue
      for kw in ["import", "export"]:
        if t.startsWith(kw):
          if t.len == kw.len:
            return true
          if t[kw.len] in {' ', '\t', '{', '*', '"', '\''}:
            return true
    false

  proc resolveSpec(spec, importerDir: string,
      compat: bool = false): ResolvedModule =
    discard compat
    if spec.startsWith("./") or spec.startsWith("../") or
        spec == "." or spec == "..":
      if importerDir.len == 0:
        return ResolvedModule(kind: rkMissing, error:
          "require: relative import \"" & spec &
          "\" outside a package (only pkg files can use ./...)")
      let joined = normalizedPath(importerDir / spec)
      for cand in [joined & ".addon", joined & ".node",
          joined & ".so", joined & ".dylib"]:
        if fileExists(cand):
          return ResolvedModule(kind: rkAddon, path: cand,
            cacheKey: normalizedPath(cand))
      for cand in [joined, joined & ".js", joined / "index.js"]:
        if fileExists(cand):
          return ResolvedModule(kind: rkJsFile, path: cand,
            cacheKey: normalizedPath(cand))
      return ResolvedModule(kind: rkMissing,
        error: "require: cannot find \"" & spec & "\"")
    ResolvedModule(kind: rkMissing,
      error: "require: unknown module \"" & spec & "\"")

type
  ValueFormatter* = proc (rt: Runtime, v: Value): string
  NativeRunResult* = object
    output*: string
    status*: int32
    uncaught*: string
    exitCode*: int
    loopCreated*: bool
    printed*: string
      ## Captured console output (same lines written to stdout).

  NativeLoader = ref object
    script: Script
    session: RuntimeSession
    compat: bool
    stdHome: string
    process: ProcessState
    cache: Table[string, uint32]
    addonCache: Table[string, Value]
    exportsKey: KeyId
    nameKey: KeyId
    messageKey: KeyId
    formatValue: ValueFormatter

proc isStringCellValue(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellString

proc stringBytes(rt: Runtime, v: Value): string =
  if isStringCellValue(v):
    return decodeStringBytes(rt, v)
  ""

proc makeErrorNamed(loader: NativeLoader, rt: Runtime, name,
    msg: string): Value =
  discard loader
  makeJsErrorValue(rt, name, msg)

proc makeError(loader: NativeLoader, msg: string): Value =
  loader.makeErrorNamed(loader.session.rt, "Error", msg)

proc makeErrorCtorProc(loader: NativeLoader,
    ctorName: string): HostProcImpl =
  ## One Error-family factory closure (per-name cell: a loop-local
  ## capture would share the last name across all constructors).
  result = proc (rt: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    let r = cast[Runtime](rt)
    let msg = if argc > 0 and args != nil and loader.formatValue != nil:
      loader.formatValue(r, args[0])
    else:
      ""
    outValue[] = loader.makeErrorNamed(r, ctorName, msg)
    hostCallHandled

proc declareErrorCtors(loader: NativeLoader, module: Module) =
  ## Register the Error-family constructors (`Error`, `TypeError`, ...)
  ## as host procs on a module: plain calls (and parser-lowered
  ## `new Error(...)`) build `{message, name}` objects.
  for ctor in classlib.JsErrorCtors:
    discard loader.script.addProc(module, ctor,
      @[paramDef("message", ttyAny)], ttyAny,
      loader.makeErrorCtorProc(ctor))

proc timerArgTypeName(v: Value): string =
  ## JS type name for timer arg errors (loader-local snapshot).
  if isEmpty(v) or isUndefined(v): "undefined"
  elif isNull(v): "null"
  elif isBool(v): "boolean"
  elif isInt32(v) or isDouble(v): "number"
  elif isStringValue(v): "string"
  elif isArrayValue(v): "array"
  elif isObjectValue(v): "object"
  elif isCell(v) and kindOfCell(v) == cellFunction: "function"
  else: "value"

proc timerDelayMs(loader: NativeLoader, rt: Runtime,
    args: ptr UncheckedArray[Value],
    argc: int32, idx: int, fname: string,
    outValue: ptr Value): tuple[ok: bool, ms: int64] =
  ## Optional delay arg shared by setTimeout/setInterval: absent,
  ## nullish or NaN mean 0, negatives clamp to 0 (JSC parity).
  if idx >= int(argc) or args == nil or isEmpty(args[idx]) or
      isUndefined(args[idx]) or isNull(args[idx]):
    return (true, 0'i64)
  let v = args[idx]
  if not isNumber(v):
    outValue[] = loader.makeErrorNamed(rt, "TypeError", fname &
      ": expected number for 'delay', got " & timerArgTypeName(v))
    return (false, 0'i64)
  let d = toNumberValue(v)
  if d != d:
    return (true, 0'i64)
  let ms = int64(d)
  (true, if ms < 0: 0'i64 else: ms)

proc ensureLoop(loader: NativeLoader): Loop =
  ## Creates the run's powpow loop on first timer schedule (pure-sync
  ## runs never pay for the event backend, mirroring the JSC lazy
  ## loop contract in bridge.ensureLoop).
  if loader.process.loop == nil:
    loader.process.loop = newLoop()
  loader.process.loop

proc fireTimer(loader: NativeLoader, jsId: int) =
  ## Runs one timer callback on the powpow loop thread (this thread)
  ## via the session's out-of-VM execute path.
  let p = loader.process
  let idx = p.findTimer(jsId)
  if idx < 0 or p.timers[idx].cancelled:
    return
  let entry = p.timers[idx]
  let (res, status) = loader.session.executeFunction(entry.fn,
    entry.args, undefinedValue())
  if p.exitRequested:
    if p.loop != nil:
      p.loop.stop()
    return
  if status == runUncaughtThrow:
    if not p.hasTimerThrown:
      p.hasTimerThrown = true
      p.firstTimerThrown = res
  elif not isRunOkOrSuspended(status):
    p.timerRunError = status
    if p.loop != nil:
      p.loop.stop()
    return
  if entry.intervalMs == 0:
    let idx2 = p.findTimer(jsId)
    if idx2 >= 0:
      p.timers[idx2].cancelled = true
      p.consumeTimerPending(idx2)

proc cancelTimerById(loader: NativeLoader, id: int) =
  ## clearTimeout/clearInterval body: powpow cancel + pending drop.
  let p = loader.process
  let idx = p.findTimer(id)
  if idx < 0 or p.timers[idx].cancelled:
    return
  p.timers[idx].cancelled = true
  if p.loop != nil and p.timers[idx].loopId != 0:
    p.loop.cancelTimer(TimerId(p.timers[idx].loopId))
  p.consumeTimerPending(idx)

proc makeTimerProc(loader: NativeLoader, isInterval: bool): HostProcImpl =
  ## setTimeout/setInterval host impl (`__timerSetTimeout` etc):
  ## (fn, delay, argsArray) with exact arity from the parser desugar.
  result = proc (rt: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    let r = cast[Runtime](rt)
    let fname = if isInterval: "setInterval" else: "setTimeout"
    if argc < 1 or args == nil or not isCell(args[0]) or
        kindOfCell(args[0]) != cellFunction:
      outValue[] = loader.makeErrorNamed(r, "TypeError",
        "type mismatch parameter: `fn`. Got `" &
        (if argc > 0 and args != nil: timerArgTypeName(args[0])
         else: "undefined") &
        "`, expected `function`")
      return hostCallThrow
    let (ok, ms) = loader.timerDelayMs(r, args, argc, 1, fname, outValue)
    if not ok:
      return hostCallThrow
    var rest: seq[Value] = @[]
    if argc >= 3 and args != nil and isArrayValue(args[2]):
      for i in 0 ..< arrayLength(args[2]):
        rest.add(arrayGet(args[2], i))
    let id = scheduleTimer(loader.process, r, args[0], rest, ms,
      isInterval)
    let lp = loader.ensureLoop()
    let powId = if isInterval:
        lp.addInterval(int(ms), proc(powId: int) =
          discard powId
          loader.fireTimer(id))
      else:
        lp.addTimer(int(ms), proc(powId: int) =
          discard powId
          loader.fireTimer(id))
    let idx = loader.process.findTimer(id)
    if idx >= 0:
      loader.process.timers[idx].loopId = int64(powId)
    outValue[] = int32Value(int32(id))
    hostCallHandled

proc makeTimerClearProc(loader: NativeLoader): HostProcImpl =
  ## clearTimeout/clearInterval host impl (`__timerClear`).
  result = proc (rt: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    discard rt
    if argc >= 1 and args != nil and isNumber(args[0]):
      loader.cancelTimerById(int(toNumberValue(args[0])))
    outValue[] = undefinedValue()
    hostCallHandled

proc declareTimers(loader: NativeLoader, module: Module) =
  ## Register the timer host procs on a module (parser desugars
  ## `setTimeout(...)` etc. to these fixed-arity names).
  discard loader.script.addProc(module, "__timerSetTimeout",
    @[paramDef("fn", ttyAny), paramDef("delay", ttyFloat),
      paramDef("args", ttyAny)], ttyAny, loader.makeTimerProc(false))
  discard loader.script.addProc(module, "__timerSetInterval",
    @[paramDef("fn", ttyAny), paramDef("delay", ttyFloat),
      paramDef("args", ttyAny)], ttyAny, loader.makeTimerProc(true))
  discard loader.script.addProc(module, "__timerClear",
    @[paramDef("id", ttyAny)], ttyAny, loader.makeTimerClearProc())

proc promiseParamsFor(name: string): seq[TempParamDef] =
  ## Fixed-arity parameter shapes for the internal promise host
  ## procs (factory module and per-module globals alike).
  case name
  of "__promiseThen", "__promiseSettle":
    @[paramDef("a", ttyAny), paramDef("b", ttyAny),
      paramDef("c", ttyAny)]
  of "__promiseCtorObj":
    @[]
  else:
    @[paramDef("a", ttyAny)]

proc makeSleepProc(loader: NativeLoader): HostProcImpl =
  ## `sleep(ms)` global (parser-desugared): a promise resolved by a
  ## one-shot timer, like the JSC timers module. Delay validation
  ## and clamping share the timer path (NaN/negative mean 0).
  result = proc (rt: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    let r = cast[Runtime](rt)
    if argc < 1 or args == nil or
        (not isNumber(args[0]) and
          (isEmpty(args[0]) or isNullOrUndefined(args[0]))):
      outValue[] = loader.makeErrorNamed(r, "TypeError",
        "sleep: expected 1 argument(s), got 0")
      return hostCallThrow
    let (ok, ms) = loader.timerDelayMs(r, args, argc, 0, "sleep",
      outValue)
    if not ok:
      return hostCallThrow
    let (obj, resolveFn, _) =
      jsPromises.promiseDeferred(loader.process, r)
    let id = scheduleTimer(loader.process, r, resolveFn,
      [undefinedValue()], ms, false)
    let lp = loader.ensureLoop()
    let powId = lp.addTimer(if ms == 0: 0 else: int(ms),
      proc (powId: int) =
        discard powId
        loader.fireTimer(id))
    let idx = loader.process.findTimer(id)
    if idx >= 0:
      loader.process.timers[idx].loopId = int64(powId)
    outValue[] = obj
    hostCallHandled

proc cellSleep(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `sleep(ms)` global cell: boxed loader closure behind `ctx`.
  let boxed = cast[ClosureBox](ctx)
  if boxed == nil or boxed.impl == nil:
    return hostCallUnhandled
  boxed.impl(cast[pointer](rt), args, argc, outValue)

proc declarePromiseGlobals(loader: NativeLoader, module: Module) =
  ## Register the promise host procs on a module: `__promiseNew`
  ## (parser-lowered `new Promise`), `__promiseCtorObj` (the
  ## `Promise` identifier), and `__sleep`.
  for (name, impl) in jsPromises.makePromiseHostProcs(loader.process):
    if name in ["__promiseNew", "__promiseCtorObj"]:
      discard loader.script.addProc(module, name,
        promiseParamsFor(name), ttyAny, impl)
  discard loader.script.addProc(module, "__sleep",
    @[paramDef("delay", ttyAny)], ttyAny, loader.makeSleepProc())

proc throwJs(loader: NativeLoader, outValue: ptr Value,
    msg: string): cint =
  outValue[] = loader.makeError(msg)
  hostCallThrow

proc moduleExports(loader: NativeLoader, moduleId: uint32): Value =
  let rt = loader.session.rt
  let moduleObj = moduleNamespace(rt, uint64(moduleId))
  if isCell(moduleObj) and kindOfCell(moduleObj) == cellObject:
    let found = objectLookup(rt, moduleObj, loader.exportsKey)
    if found.found:
      return found.value
  undefinedValue()

proc setupModuleObjects(loader: NativeLoader, moduleId: uint32,
    moduleSlot, exportsSlot: int32) =
  let rt = loader.session.rt
  let exportsObj = newObjectValue(rt)
  discard pushRoot(rt, exportsObj)
  let moduleObj = newObjectValue(rt)
  discard pushRoot(rt, moduleObj)
  discard objectAddProperty(rt, moduleObj, loader.exportsKey, exportsObj)
  discard setModuleNamespace(rt, uint64(moduleId), moduleObj)
  discard moduleSetGlobal(rt, uint64(moduleId), int(moduleSlot), moduleObj)
  discard moduleSetGlobal(rt, uint64(moduleId), int(exportsSlot), exportsObj)
  discard popRoot(rt)
  discard popRoot(rt)

proc callFactoryFn(loader: NativeLoader, rt: Runtime, fn: Value,
    args: seq[Value]): tuple[result: Value, status: int32] =
  ## Calls a promise-factory function mid-run (reentrant) or between
  ## segments (executor), mirroring `promises.callJsValue`.
  if isEmpty(fn):
    return (emptyValue(), runError)
  if currentExecContext(rt) != nil:
    return callJsFunction(rt, fn, args, undefinedValue())
  loader.process.executor(fn,
    if args.len > 0: cast[ptr UncheckedArray[Value]](addr args[0]) else: nil, int32(args.len),
    undefinedValue())

proc ensurePromiseFactory(loader: NativeLoader): bool =
  ## Compiles the internal promise factory module on first use and
  ## caches its exports on the process (rooted). The factory JS
  ## builds promise objects and resolver closures over the host
  ## procs in `promises.makePromiseHostProcs`.
  let p = loader.process
  if not isEmpty(p.promiseFactoryExports):
    return true
  let module = newModule("carne-promise-factory",
    some("<promise-factory>"))
  discard registerModule(loader.script, module)
  discard loader.script.declareGlobal(module, "module", ttyAny)
  discard loader.script.declareGlobal(module, "exports", ttyAny)
  let moduleSlot = globalSlotOf(module, "module")
  let exportsSlot = globalSlotOf(module, "exports")
  for (name, impl) in jsPromises.makePromiseHostProcs(p):
    discard loader.script.addProc(module, name,
      promiseParamsFor(name), ttyAny, impl)
  var program: Ast
  try:
    program = parseJsToVanCode(jsPromises.promiseFactorySource,
      "<promise-factory>")
  except JsParseError:
    return false
  var loaded: SessionModule
  try:
    loaded = loader.session.compileAndLoadModule(module, program)
  except CatchableError:
    return false
  loader.setupModuleObjects(module.id, moduleSlot, exportsSlot)
  let res = loader.session.executeModule(loaded)
  if not isRunOk(res.status):
    return false
  p.promiseFactoryExports = loader.moduleExports(module.id)
  if isEmpty(p.promiseFactoryExports):
    return false
  rootAsyncValue(p, loader.session.rt, p.promiseFactoryExports)
  true

proc installPromiseClosures(loader: NativeLoader) =
  ## Wires the ProcessState factory closures (`makePromiseObject`
  ## etc.) to the lazily compiled factory module.
  let p = loader.process
  let loaderRef = loader
  p.makePromiseObject = proc (rt: Runtime, id: int): Value =
    if not loaderRef.ensurePromiseFactory():
      return emptyValue()
    let fn = getProp(rt, p.promiseFactoryExports, "__makePromise")
    if isEmpty(fn) or not isCell(fn) or kindOfCell(fn) != cellFunction:
      return emptyValue()
    let (res, status) = loaderRef.callFactoryFn(rt, fn,
      @[int32Value(int32(id))])
    if isRunOk(status):
      res
    else:
      emptyValue()
  p.makePromiseResolvers = proc (rt: Runtime, id: int):
      tuple[resolve: Value, reject: Value] =
    if not loaderRef.ensurePromiseFactory():
      return (emptyValue(), emptyValue())
    let fn = getProp(rt, p.promiseFactoryExports, "__makeResolvers")
    if isEmpty(fn) or not isCell(fn) or kindOfCell(fn) != cellFunction:
      return (emptyValue(), emptyValue())
    let (res, status) = loaderRef.callFactoryFn(rt, fn,
      @[int32Value(int32(id))])
    if not isRunOk(status) or not isArrayValue(res) or
        arrayLength(res) < 2:
      return (emptyValue(), emptyValue())
    (arrayGet(res, 0), arrayGet(res, 1))
  p.makePromiseCtor = proc (rt: Runtime): Value =
    if not loaderRef.ensurePromiseFactory():
      return emptyValue()
    let fn = getProp(rt, p.promiseFactoryExports, "__makeCtor")
    if isEmpty(fn) or not isCell(fn) or kindOfCell(fn) != cellFunction:
      return emptyValue()
    let (res, status) = loaderRef.callFactoryFn(rt, fn, @[])
    if isRunOk(status):
      res
    else:
      emptyValue()

proc sysParamsFor(name: string): seq[TempParamDef] =
  ## Fixed-arity parameter shapes for the libsystem global procs.
  case name
  of "__sysParseInt":
    @[paramDef("v", ttyAny), paramDef("radix", ttyAny)]
  of "__sysRegExpLit":
    @[paramDef("pat", ttyAny), paramDef("flags", ttyAny)]
  of "__sysPackRest":
    @[paramDef("arr", ttyAny), paramDef("from", ttyAny)]
  of "__sysTaggedParts":
    @[paramDef("cooked", ttyAny), paramDef("raw", ttyAny)]
  of "__sysYieldStarThrow", "__sysYieldStarReturn", "__sysObjSetProto":
    @[paramDef("it", ttyAny), paramDef("v", ttyAny)]
  of "__sysGenResumeInfo":
    @[]
  of "__sysGenCreate", "__sysGenCreateM", "__sysGenCreateA",
      "__sysGenCreateMA":
    @[paramDef("fn", ttyAny), paramDef("this", ttyAny),
      paramDef("args", ttyAny)]
  of "jsPrivGet", "jsPrivIn":
    @[paramDef("o", ttyAny), paramDef("m", ttyAny), paramDef("k", ttyAny)]
  of "jsPrivSet":
    @[paramDef("o", ttyAny), paramDef("m", ttyAny), paramDef("k", ttyAny),
      paramDef("v", ttyAny)]
  of "__sysMath", "__sysJson", "__sysObject", "__sysArray",
      "__sysString", "__sysNumber", "__sysBoolean", "__sysConsole",
      "__sysProcess", "__sysGlobalThis", "__sysPrint", "__sysUint8Array",
      "__sysUint8ClampedArray", "__sysArrayBuffer", "__sysRegExp",
      "__sysDataView", "__sysDate", "__sysSetTimeout", "__sysSetInterval",
      "__sysClearTimeout", "__sysClearInterval", "__sysUndefined":
    @[]
  else:
    @[paramDef("v", ttyAny)]

proc declareSystemGlobals(loader: NativeLoader, module: Module) =
  ## Register the libsystem accessor/conversion host procs on a
  ## module (parser desugars `Math`/`JSON`/... identifier uses and
  ## the parseInt-family calls to these names).
  for (name, impl) in libsystem.makeSysGlobalProcs(loader.process):
    discard loader.script.addProc(module, name, sysParamsFor(name),
      ttyAny, impl)
  # Global conversion functions under their real names as ordinary
  # global variable bindings holding host cells (single-binding JS
  # semantics: user declarations shadow the binding; the __sys*
  # registrations above remain for internal/system-module use).
  let grt = loader.session.rt
  if grt != nil:
    # The runtime module may not exist yet on require paths (it is
    # created by compileAndLoadModule later); create/grow it after
    # declaring so the cell writes below stick (later growth
    # preserves values).
    var convSyms: seq[tuple[name: string, slot: int32]] = @[]
    for gname in ["parseInt", "parseFloat", "isNaN", "isFinite",
        "encodeURI", "encodeURIComponent", "decodeURI",
        "decodeURIComponent"]:
      let sym = loader.script.declareGlobal(module, gname, ttyAny)
      if sym != nil:
        convSyms.add((gname, sym.varSlot))
    var timerSyms: seq[tuple[name: string, slot: int32]] = @[]
    for (gname, expName) in [("setTimeout", "SetTimeout"),
        ("setInterval", "SetInterval"), ("clearTimeout", "ClearTimeout"),
        ("clearInterval", "ClearInterval")]:
      let sym = loader.script.declareGlobal(module, gname, ttyAny)
      if sym != nil:
        timerSyms.add((expName, sym.varSlot))
    var singSyms: seq[tuple[name: string, slot: int32]] = @[]
    for gname in ["Math", "JSON", "Object", "Array", "String", "Number",
        "Boolean", "console", "process", "globalThis", "Uint8Array",
        "Uint8ClampedArray", "ArrayBuffer", "RegExp", "DataView", "Date",
        "BigInt", "Set", "Map", "Promise", "print", "sleep", "Function"]:
      let sym = loader.script.declareGlobal(module, gname, ttyAny)
      if sym != nil:
        singSyms.add((gname, sym.varSlot))
    discard createModule(grt, uint64(module.id), module.globalCount)
    for (gname, slot) in convSyms:
      let cell = libsystem.conversionCell(loader.process, grt, gname)
      if not isEmpty(cell):
        discard moduleSetGlobal(grt, uint64(module.id), int(slot), cell)
    # Timer globals hold the system module's wrapper functions
    # (which pack rest args themselves and call __timer* host
    # procs); skipped while the system module itself loads.
    if loader.process.sysObject != nil:
      for (expName, slot) in timerSyms:
        let cell = loader.process.sysObject(grt, expName)
        if not isEmpty(cell):
          discard moduleSetGlobal(grt, uint64(module.id), int(slot), cell)
      # Singleton globals (Math, console, Date, ...): ordinary
      # global bindings initialized from the system module exports
      # (skipped while the system module itself loads, mirroring
      # the accessor procs' empty-value behavior).
      for (gname, slot) in singSyms:
        var cell = emptyValue()
        case gname
        of "Date":
          cell = libsystem.buildDateSingleton(loader.process, grt)
        of "Number":
          cell = libsystem.buildNumberSingleton(loader.process, grt)
        of "String":
          cell = libsystem.buildStringSingleton(loader.process, grt)
        of "Boolean":
          cell = libsystem.buildBooleanSingleton(loader.process, grt)
        of "Object":
          cell = libsystem.buildObjectSingleton(loader.process, grt)
        of "Function":
          cell = libsystem.buildFunctionSingleton(loader.process, grt)
        of "BigInt":
          cell = libsystem.buildBigIntSingleton(loader.process, grt)
        of "Set":
          cell = libsystem.buildSetSingleton(loader.process, grt)
        of "Map":
          cell = libsystem.buildMapSingleton(loader.process, grt)
        of "Promise":
          if not loader.process.sysLoading and
              loader.ensurePromiseFactory():
            if isEmpty(loader.process.promiseCtorObj) and
                loader.process.makePromiseCtor != nil:
              loader.process.promiseCtorObj =
                loader.process.makePromiseCtor(grt)
              rootAsyncValue(loader.process, grt,
                loader.process.promiseCtorObj)
            cell = loader.process.promiseCtorObj
        of "print":
          let consoleObj = loader.process.sysObject(grt, "Console")
          if isObjectValue(consoleObj):
            cell = getProp(grt, consoleObj, "log")
        of "sleep":
          let boxed = ClosureBox(impl: loader.makeSleepProc())
          loader.process.closureBoxes.add(boxed)
          cell = newHostFunctionValue(grt, cast[pointer](boxed),
            cast[pointer](cellSleep))
          if not isEmpty(cell):
            fnPropSet(loader.process, grt, cell, "name",
              newStringValueZ(grt, "sleep".cstring))
            fnPropSet(loader.process, grt, cell, "length",
              int32Value(1))
        else:
          let expName = case gname
            of "console": "Console"
            of "process": "Process"
            of "globalThis": "GlobalThis"
            else: gname
          let singleton = loader.process.sysObject(grt, expName)
          cell = singleton
        if not isEmpty(cell):
          discard moduleSetGlobal(grt, uint64(module.id), int(slot), cell)
  discard loader.script.addProc(module, "jsGetMethod",
    @[paramDef("recv", ttyAny), paramDef("key", ttyAny)], ttyAny,
    libsystem.makeJsGetMethodProc(loader.process))
  if module.name != "carne-system":
    # Builtin statics as direct host procs (the parser desugars
    # `Math.floor(x)`, `Object.keys(x)`, etc. to these names; the
    # system module keeps the bridge-registered originals for its
    # wrapper JS).
    proc registerStatics(procs: seq[tuple[name: string, arity: int,
        impl: HostProcImpl]]) =
      for (mname, arity, impl) in procs:
        var params: seq[TempParamDef] = @[]
        for i in 0 ..< arity:
          params.add(paramDef("a" & $i, ttyAny))
        discard loader.script.addProc(module, mname, params, ttyAny, impl)
    registerStatics(libsystem.makeSysMathProcs(loader.process))
    registerStatics(libsystem.makeSysJsonProcs(loader.process))
    registerStatics(libsystem.makeSysObjectProcs(loader.process))
    registerStatics(libsystem.makeSysArrayProcs(loader.process))
    registerStatics(libsystem.makeSysStringProcs(loader.process))
    registerStatics(libsystem.makeSysNumberProcs(loader.process))

proc ensureSystemModule(loader: NativeLoader): bool =
  ## Compiles the internal libsystem module on first use and caches
  ## its exports on the process (rooted). The system module's own
  ## globals are declared too (its Number.parseInt wrapper forwards
  ## to `__sysParseInt`).
  let p = loader.process
  if not isEmpty(p.sysExports):
    return true
  if p.sysLoading:
    return false
  p.sysLoading = true
  defer: p.sysLoading = false
  let module = newModule("carne-system", some("<carne-system>"))
  discard registerModule(loader.script, module)
  discard loader.script.declareGlobal(module, "module", ttyAny)
  discard loader.script.declareGlobal(module, "exports", ttyAny)
  let moduleSlot = globalSlotOf(module, "module")
  let exportsSlot = globalSlotOf(module, "exports")
  loader.declareSystemGlobals(module)
  discard loader.script.addProc(module, "__native_callProto",
    @[paramDef("impl", ttyAny), paramDef("recv", ttyAny),
      paramDef("args", ttyAny)], ttyAny,
    libsystem.makeCallProtoProc(p))
  discard loader.script.addProc(module, "__native_sysConsoleLog",
    @[paramDef("args", ttyAny), paramDef("kind", ttyAny)], ttyAny,
    libsystem.makeSysConsoleLogProc(p))
  discard loader.script.addProc(module, "__native_newArray",
    @[paramDef("args", ttyAny)], ttyAny, libsystem.makeArrayCtorProc(p))
  discard loader.script.addProc(module, "__native_newRegExp",
    @[paramDef("args", ttyAny)], ttyAny, libsystem.makeRegExpCtorProc(p))
  discard loader.script.addProc(module, "__native_newDataView",
    @[paramDef("args", ttyAny)], ttyAny, libsystem.makeDataViewCtorProc(p))
  discard loader.script.addProc(module, "__native_callFn",
    @[paramDef("fn", ttyAny), paramDef("thisArg", ttyAny),
      paramDef("args", ttyAny)], ttyAny, libsystem.makeCallFnProc(p))
  loader.declareTimers(module)
  for (pname, pimpl) in libsystem.makeTypedArrayProcs(p):
    discard loader.script.addProc(module, pname,
      if pname == "__native_newArrayBuffer":
        @[paramDef("n", ttyAny)]
      else:
        @[paramDef("args", ttyAny)], ttyAny, pimpl)
  for (pname, pimpl) in libsystem.makeSysProcessProcs(p):
    discard loader.script.addProc(module, pname,
      if pname == "__native_sysProcessExit":
        @[paramDef("code", ttyAny)]
      else:
        @[], ttyAny, pimpl)
  let ctx = NativeStdContext(script: loader.script, module: module,
    rt: loader.session.rt, process: p)
  var source: string
  try:
    source = libsystem.install(ctx)
  except CatchableError:
    return false
  var program: Ast
  try:
    program = parseJsToVanCode(source, "<carne-system>")
  except JsParseError:
    return false
  var loaded: SessionModule
  try:
    loaded = loader.session.compileAndLoadModule(module, program)
  except CatchableError:
    return false
  loader.setupModuleObjects(module.id, moduleSlot, exportsSlot)
  let res = loader.session.executeModule(loaded)
  if not isRunOk(res.status):
    return false
  p.sysExports = loader.moduleExports(module.id)
  if isEmpty(p.sysExports):
    return false
  rootAsyncValue(p, loader.session.rt, p.sysExports)
  true

proc installSystemClosures(loader: NativeLoader) =
  ## Wires the ProcessState libsystem accessor (`sysObject`) to the
  ## lazily compiled system module.
  let p = loader.process
  let loaderRef = loader
  p.sysObject = proc (rt: Runtime, name: string): Value =
    if not loaderRef.ensureSystemModule():
      return emptyValue()
    result = getProp(rt, p.sysExports, name)
    if name in ["Math", "JSON", "Object", "Array", "String", "Number"] and
        not p.sysPatched:
      # Replace the JS wrapper functions on the builtin singletons
      # with direct host cells (one-time; direct calls desugar to
      # host procs in the parser, value-position uses land here).
      p.sysPatched = true
      libsystem.patchMathCells(p, rt, getProp(rt, p.sysExports, "Math"))
      for other in ["JSON", "Object", "Array", "String", "Number"]:
        libsystem.patchSysCells(p, rt, getProp(rt, p.sysExports, other),
          other)

proc requireSpec(loader: NativeLoader, importerDir, spec: string,
    outValue: ptr Value): cint

proc requireHostProc(loader: NativeLoader, importerDir: string): HostProcImpl =
  result = proc (rt: pointer, args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    discard rt
    if loader == nil or loader.session == nil or outValue == nil:
      return hostCallUnhandled
    if argc != 1 or args == nil or not isStringCellValue(args[0]):
      return loader.throwJs(outValue, "require: expected a string specifier")
    let spec = stringBytes(loader.session.rt, args[0])
    loader.requireSpec(importerDir, spec, outValue)

proc dynamicImportHostProc(loader: NativeLoader,
    importerDir: string): HostProcImpl =
  ## `import(spec)`: load through the sync CommonJS loader, wrap the
  ## exports in a module namespace object (`default` plus named own
  ## keys of object exports), and resolve a promise with it. Load
  ## failures reject the promise with the loader error (matching
  ## `import()` async-throw semantics); only a missing runtime is a
  ## synchronous unhandled result. Function exports contribute only
  ## `default` (no own-key enumeration for function values yet).
  result = proc (rt: pointer, args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    if loader == nil or loader.session == nil or outValue == nil:
      return hostCallUnhandled
    let runtime = loader.session.rt
    let promise = jsPromises.newPendingPromise(loader.process, runtime)
    proc rejectWith(errVal: Value): cint =
      jsPromises.settlePromise(loader.process, runtime, promise, true,
        errVal)
      outValue[] = promise
      hostCallHandled
    if argc < 1 or args == nil or not isStringCellValue(args[0]):
      var errVal = emptyValue()
      discard loader.throwJs(addr errVal,
        "import: expected a string specifier")
      return rejectWith(errVal)
    let spec = stringBytes(runtime, args[0])
    var exportsVal = emptyValue()
    var status = hostCallHandled
    try:
      status = loader.requireSpec(importerDir, spec, addr exportsVal)
    except CatchableError as e:
      # Specifier resolution raises for some malformed specs (e.g.
      # `./...` outside a package); `import()` surfaces those as
      # rejections like any other load failure.
      return rejectWith(loader.makeError(e.msg))
    if status != hostCallHandled:
      return rejectWith(exportsVal)
    # Namespace object: named own keys first, `default` (the whole
    # exports value) last, like Node's CJS interop.
    let ns = newObjectValue(runtime)
    discard pushRoot(runtime, ns)
    discard pushRoot(runtime, exportsVal)
    for (key, val) in propertyEntries(runtime, exportsVal):
      setProp(runtime, ns, key, val)
    setProp(runtime, ns, "default", exportsVal)
    discard popRoot(runtime)
    discard popRoot(runtime)
    jsPromises.settlePromise(loader.process, runtime, promise, false, ns)
    outValue[] = promise
    hostCallHandled

proc requireFile(loader: NativeLoader, spec, path, cacheKey: string,
    outValue: ptr Value): cint =
  let key = if cacheKey.len > 0: cacheKey else: normalizedPath(path)
  if key in loader.cache:
    outValue[] = loader.moduleExports(loader.cache[key])
    return hostCallHandled
  var code: string
  try:
    code = readFile(path)
  except IOError as e:
    return loader.throwJs(outValue,
      "require: cannot read \"" & spec & "\": " & e.msg)
  if looksEsm(code):
    return loader.throwJs(outValue, "require: pkg \"" & spec &
      "\" uses ESM (import/export) - only CommonJS is supported")
  loader.process.sources[path] = code
  var program: Ast
  try:
    program = parseJsToVanCode(code, path)
  except JsParseError as e:
    return loader.throwJs(outValue, "require: failed to load \"" & spec &
      "\": " & path & ":" & $e.ln & ":" & $e.col & ": " & e.msg)

  let module = newModule(path.extractFilename, some(path))
  discard registerModule(loader.script, module)
  discard loader.script.declareGlobal(module, "module", ttyAny)
  discard loader.script.declareGlobal(module, "exports", ttyAny)
  let moduleSlot = globalSlotOf(module, "module")
  let exportsSlot = globalSlotOf(module, "exports")
  let importerDir = path.parentDir()
  loader.script.addProc(module, "require",
    @[paramDef("spec", ttyString)], ttyAny,
    requireHostProc(loader, importerDir))
  loader.script.addProc(module, "__sysDynamicImport",
    @[paramDef("spec", ttyString), paramDef("options", ttyAny)], ttyAny,
    dynamicImportHostProc(loader, importerDir))
  loader.declareErrorCtors(module)
  loader.declareTimers(module)
  loader.declarePromiseGlobals(module)
  loader.declareSystemGlobals(module)

  var loaded: SessionModule
  try:
    loaded = loader.session.compileAndLoadModule(module, program)
  except CatchableError as e:
    return loader.throwJs(outValue, "require: failed to compile \"" & spec &
      "\": " & e.msg)

  loader.setupModuleObjects(module.id, moduleSlot, exportsSlot)
  loader.cache[key] = module.id
  let res = loader.session.executeModule(loaded)
  if res.status == runReturn or res.status == runDone:
    outValue[] = loader.moduleExports(module.id)
    return hostCallHandled
  loader.cache.del(key)
  if res.status == runUncaughtThrow:
    outValue[] = res.result
    return hostCallThrow
  loader.throwJs(outValue, "require: failed to execute \"" & spec & "\"")

proc patchProviderCells(loader: NativeLoader, module: Module,
    exports: Value) =
  ## Replace bridge wrapper functions on a native std provider's
  ## exports object with direct host cells: calls skip the wrapper
  ## JS frame, while `hostCellCall` enforces the wrappers' arity
  ## errors verbatim. Only exports with recorded bridge arity
  ## metadata are patched (classes and hand-written JS helpers
  ## keep their wrapper values).
  let rt = loader.session.rt
  let p = loader.process
  if rt == nil or p == nil or isEmpty(exports) or
      not isObjectValue(exports):
    return
  for (prop, val) in ownObjectEntries(rt, exports):
    if isEmpty(val) or not isCell(val) or kindOfCell(val) != cellFunction:
      continue
    let meta = p.providerArity.getOrDefault($module.id & "/" & prop,
      (minA: -1, maxA: -1))
    if meta.minA < 0:
      continue
    var impl: HostProcImpl = nil
    for hp in loader.script.hostProcs:
      if hp.moduleId == module.id and hp.name == "__native_" & prop:
        impl = hp.impl
    if impl == nil:
      continue
    let boxed = HostCellBox(impl: impl, fname: prop, minA: meta.minA,
      maxA: meta.maxA)
    p.providerCellBoxes.add(boxed)
    let cell = newHostFunctionValue(rt, cast[pointer](boxed),
      cast[pointer](hostCellCall))
    if isEmpty(cell):
      continue
    setProp(rt, exports, prop, cell)
    fnPropSet(p, rt, cell, "name", newStringValueZ(rt, prop.cstring))
    fnPropSet(p, rt, cell, "length", int32Value(int32(meta.minA)))

proc requireNativeStd(loader: NativeLoader, spec: string,
    factory: NativeStdFactory, outValue: ptr Value): cint =
  let key = "native:" & spec
  if key in loader.cache:
    outValue[] = loader.moduleExports(loader.cache[key])
    return hostCallHandled
  let module = newModule(spec, some(key))
  discard registerModule(loader.script, module)
  discard loader.script.declareGlobal(module, "module", ttyAny)
  discard loader.script.declareGlobal(module, "exports", ttyAny)
  let moduleSlot = globalSlotOf(module, "module")
  let exportsSlot = globalSlotOf(module, "exports")
  loader.declareErrorCtors(module)
  loader.declareTimers(module)
  loader.declarePromiseGlobals(module)
  loader.declareSystemGlobals(module)
  let ctx = NativeStdContext(script: loader.script, module: module,
    rt: loader.session.rt, process: loader.process)
  var source: string
  try:
    source = factory(ctx)
  except CatchableError as e:
    return loader.throwJs(outValue, "require: failed to initialize \"" &
      spec & "\": " & e.msg)
  var program: Ast
  try:
    program = parseJsToVanCode(source, "<" & spec & ">")
  except JsParseError as e:
    return loader.throwJs(outValue, "require: failed to load \"" & spec &
      "\": " & e.msg)
  var loaded: SessionModule
  try:
    loaded = loader.session.compileAndLoadModule(module, program)
  except CatchableError as e:
    return loader.throwJs(outValue, "require: failed to compile \"" & spec &
      "\": " & e.msg)
  loader.setupModuleObjects(module.id, moduleSlot, exportsSlot)
  loader.cache[key] = module.id
  let res = loader.session.executeModule(loaded)
  if res.status == runReturn or res.status == runDone:
    let exportsVal = loader.moduleExports(module.id)
    loader.patchProviderCells(module, exportsVal)
    outValue[] = exportsVal
    return hostCallHandled
  loader.cache.del(key)
  if res.status == runUncaughtThrow:
    outValue[] = res.result
    return hostCallThrow
  loader.throwJs(outValue, "require: failed to execute \"" & spec & "\"")

proc requireStd(loader: NativeLoader, spec: string,
    outValue: ptr Value): cint =
  when defined(features.carne.stdlib):
    ensureNativeStdRegistered()
  let factory = findNativeStd(spec)
  if factory != nil:
    return loader.requireNativeStd(spec, factory, outValue)
  when defined(features.carne.stdlib):
    if isNativeStd(spec):
      return loader.throwJs(outValue, "require: \"" & spec &
        "\" is a native std module but is not registered")
    let name = spec["std/".len .. ^1]
    if name.len == 0 or name.find("..") >= 0 or '/' in name or '\\' in name or
        '\0' in name:
      return loader.throwJs(outValue, "require: unknown module \"" & spec & "\"")
    let path = stdJsFile(name, loader.stdHome)
    if not fileExists(path):
      if isKnownJs(name, loader.stdHome):
        return loader.throwJs(outValue, "require: \"" & spec &
          "\" is not installed (run `carne std init`)")
      return loader.throwJs(outValue, "require: unknown module \"" & spec & "\"")
    return loader.requireFile(spec, path, normalizedPath(path), outValue)
  else:
    # Engine-only: no JS std store. Native providers registered by the
    # embedder via hostapi.registerNativeStd still resolve above.
    loader.throwJs(outValue, "require: unknown module \"" & spec &
      "\" (std modules require the full carne build)")

when defined(features.carne.stdlib):
  # --- Native addons (pluginkit libraries built against carne/api/addon) --

  type
    AddonInitFn = proc (rt: pointer, exportsBits: uint64): cint {.cdecl.}
    AddonVersionFn = proc (): cstring {.cdecl.}
    PluginInitFn = proc (): cint {.cdecl.}
    PluginManifestFn = proc (outManifest: pointer): cint {.cdecl.}

  var addonLibs = initTable[string, LibHandle]()
  var addonInitFns = initTable[string, AddonInitFn]()
    ## Process-wide library cache: dlopen + plugin_init run once per
    ## library (its Nim runtime starts once); every session gets a
    ## fresh exports object from `carne_addon_init`. Never unloaded.

  proc hostCarneMajor(): int =
    ## Major of the running binary's version (carne.nimble, via cli).
    try:
      parseVersion(versionStr).major
    except CatchableError:
      -1

  proc requireAddon(loader: NativeLoader, spec, path, cacheKey: string,
      outValue: ptr Value): cint =
    ## Loads (once per process) and initializes a native addon,
    ## returning its per-session exports object.
    let rt = loader.session.rt
    let key = if cacheKey.len > 0: cacheKey else: normalizedPath(path)
    if key in loader.addonCache:
      outValue[] = loader.addonCache[key]
      return hostCallHandled
    var real = ""
    try:
      real = expandFilename(path)
    except OSError as e:
      return loader.throwJs(outValue,
        "require: cannot read \"" & spec & "\": " & e.msg)
    if not fileExists(real):
      return loader.throwJs(outValue,
        "require: cannot read \"" & spec & "\"")
    if real notin addonLibs:
      let lib = loadLib(real)
      if lib == nil:
        return loader.throwJs(outValue,
          "require: could not load addon \"" & spec & "\"")
      let getManifest = cast[PluginManifestFn](
        lib.symAddr("plugin_get_manifest"))
      let pluginInit = cast[PluginInitFn](lib.symAddr("plugin_init"))
      let addonInit = cast[AddonInitFn](
        lib.symAddr("carne_addon_init"))
      let addonVersion = cast[AddonVersionFn](
        lib.symAddr("carne_addon_carne_version"))
      if getManifest == nil or pluginInit == nil or addonInit == nil or
          addonVersion == nil:
        unloadLib(lib)
        return loader.throwJs(outValue, "require: addon \"" & spec &
          "\" is not a carne addon (built with carne/api/addon?)")
      var mf: PluginManifest
      if getManifest(addr mf) != 0:
        unloadLib(lib)
        return loader.throwJs(outValue, "require: addon \"" & spec &
          "\" manifest read failed")
      if mf.abiVersion != PluginAbiVersion:
        unloadLib(lib)
        return loader.throwJs(outValue, "require: addon \"" & spec &
          "\" ABI mismatch (expected " & $PluginAbiVersion & ", got " &
          $mf.abiVersion & ")")
      let built = $addonVersion()
      var builtMajor = -1
      var builtMinor = -1
      try:
        let v = parseVersion(built)
        builtMajor = v.major
        builtMinor = v.minor
      except CatchableError:
        discard
      let running = hostCarneMajor()
      if builtMajor < 0 or builtMajor != running:
        unloadLib(lib)
        return loader.throwJs(outValue, "require: addon \"" & spec &
          "\" built for carne " & built & ", running " & versionStr &
          " (major mismatch)")
      try:
        if parseVersion(versionStr).minor != builtMinor:
          stderr.writeLine("Warning: addon \"" & spec &
            "\" built for carne " & built & ", running " & versionStr &
            " (minor drift)")
      except CatchableError:
        discard
      if pluginInit() != 0:
        unloadLib(lib)
        return loader.throwJs(outValue,
          "require: failed to initialize \"" & spec & "\"")
      addonLibs[real] = lib
      addonInitFns[real] = addonInit
    let exportsObj = newObjectValue(rt)
    discard pushRoot(rt, exportsObj)
    if addonInitFns[real](cast[pointer](rt), bitsOf(exportsObj)) != 0:
      return loader.throwJs(outValue,
        "require: failed to initialize \"" & spec & "\"")
    loader.addonCache[key] = exportsObj
    outValue[] = exportsObj
    hostCallHandled
else:
  proc requireAddon(loader: NativeLoader, spec, path, cacheKey: string,
      outValue: ptr Value): cint =
    discard cacheKey
    loader.throwJs(outValue, "require: native addons (\"" & spec &
      "\") require the full carne build")

proc requireSpec(loader: NativeLoader, importerDir, spec: string,
    outValue: ptr Value): cint =
  if spec.startsWith("std/"):
    return loader.requireStd(spec, outValue)
  let res = resolveSpec(spec, importerDir, loader.compat)
  case res.kind
  of rkMissing:
    loader.throwJs(outValue, res.error)
  of rkAddon:
    loader.requireAddon(spec, res.path, res.cacheKey, outValue)
  of rkJsFile:
    loader.requireFile(spec, res.path, res.cacheKey, outValue)

proc newNativeLoader(script: Script, ext: ExtensionProc, host: HostCallProc,
    resolve: HostResolveProc, intrinsic: pointer, compat: bool,
    stdHome: string, process: ProcessState,
    asyncMint: AsyncMintProc = nil,
    asyncSettle: AsyncSettleProc = nil,
    asyncSuspended: SuspendedProc = nil,
    resolve2: HostResolveProc2 = nil): NativeLoader =
  when defined(features.carne.stdlib):
    let home = if stdHome.len > 0: stdHome else: defaultStdHome()
  else:
    let home = stdHome
  result = NativeLoader(
    script: script,
    compat: compat,
    stdHome: home,
    process: process,
    cache: initTable[string, uint32](),
    addonCache: initTable[string, Value]())
  result.session = newRuntimeSession(script, ext, host, resolve, intrinsic,
    stringAddConcat = true, resolve2 = resolve2,
    externalHookCtx = cast[pointer](process),
    asyncMint = asyncMint, asyncSettle = asyncSettle,
    asyncSuspended = asyncSuspended)
  if result.session == nil:
    return nil
  let sessionRef = result.session
  process.rt = result.session.rt
  # Bind the JS `this` identifier to the generic entry-this
  # custom op (register-once per runtime; workers boot through
  # this same path and register on their own runtimes).
  discard registerCustomOp(result.session.rt, "this", ckEntryThis)
  discard registerCustomOp(result.session.rt, "new.target", ckEntryCallee)
  process.executor = proc (fn: Value, args: ptr UncheckedArray[Value],
      argc: int32, thisValue: Value):
        tuple[result: Value, status: int32] =
    sessionRef.executeFunctionPtr(fn, args, argc, thisValue)
  process.resumer = proc (handle: uint64, mode: int32, v: Value):
      tuple[result: Value, status: int32, handle: uint64] =
    sessionRef.resumeSuspended(handle, mode, v)
  process.starter = proc (fn: Value, args: seq[Value], thisValue: Value):
      tuple[result: Value, status: int32, handle: uint64] =
    sessionRef.executeFunctionSuspended(fn, args, thisValue)
  process.destroyer = proc (handle: uint64) =
    sessionRef.destroySuspended(handle)
  result.installPromiseClosures()
  result.installSystemClosures()
  let rt = result.session.rt
  result.exportsKey = internKeyZ(rt, "exports".cstring)
  result.nameKey = internKeyZ(rt, "name".cstring)
  result.messageKey = internKeyZ(rt, "message".cstring)

proc drainTimers(loader: NativeLoader): tuple[status: int32,
    thrown: Value] =
  ## Drives the powpow loop until no timers remain (JSC parity: a
  ## throwing callback records the first uncaught value but later
  ## timers still fire; `process.exit` stops the loop via
  ## `fireTimer`). Intervals repeat inside powpow until cleared.
  let p = loader.process
  if p.loop != nil and (p.pendingTimers > 0 or p.pendingWork > 0 or
      p.pendingMicrotasks > 0):
    p.loop.run()
  if p.exitRequested:
    return (runDone, emptyValue())
  if p.timerRunError != 0:
    return (p.timerRunError, emptyValue())
  if p.hasTimerThrown:
    return (runUncaughtThrow, p.firstTimerThrown)
  if p.hasAsyncThrown:
    return (runUncaughtThrow, p.firstAsyncThrown)
  (runDone, emptyValue())

type
  HttpWorkerSpawn = object
    ## Raw cross-thread launch bundle for one std/http worker:
    ## plain allocations only (no GC references crossing threads);
    ## the worker converts the cstrings to local strings at boot
    ## and never frees them (process-lifetime leaks by design).
    fd: cint
    code: cstring
    sourceURL: cstring
    baseDir: cstring
    stdHome: cstring
    argvData: cstring ## NUL-joined argv entries, empty-string terminated
    compat: bool
    formatValue: ValueFormatter
    formatThrown: ValueFormatter
    ext: ExtensionProc
    host: HostCallProc
    resolve: HostResolveProc
    intrinsic: pointer
    asyncMint: AsyncMintProc
    asyncSettle: AsyncSettleProc
    asyncSuspended: SuspendedProc
    resolve2: HostResolveProc2

proc spawnHttpWorkers(p: ProcessState; fd: cint; count: int) {.gcsafe.}
  ## Forward declaration (implementation after `runJsModuleProgram`).

proc attachThrowContext(p: ProcessState, rt: Runtime, thrown: Value,
    formatted: string): string =
  ## Prepend Node-style source context (`path:ln`, source line, caret)
  ## to a formatted uncaught throw when the engine recorded where the
  ## error was raised and the source text is still available.
  let loc = throwLocOf(rt, thrown)
  if not loc.found or loc.ln <= 0 or loc.path notin p.sources:
    return formatted
  loc.path & ":" & $loc.ln & "\n" &
    lineContext(p.sources[loc.path], loc.ln, loc.col) &
    "\n\n" & formatted

proc runJsModuleProgram*(code: string, sourceURL: string, baseDir: string,
    allowExprResult: bool, compat: bool, stdHome: string,
    formatValue: ValueFormatter, formatThrown: ValueFormatter,
    ext: ExtensionProc, host: HostCallProc,
    resolve: HostResolveProc, intrinsic: pointer,
    argv: seq[string] = @[],
    asyncMint: AsyncMintProc = nil,
    asyncSettle: AsyncSettleProc = nil,
    asyncSuspended: SuspendedProc = nil,
    resolve2: HostResolveProc2 = nil): NativeRunResult =
  ## Parse, compile, load, and execute a JS program with native CommonJS
  ## `require` support. Parse/compile errors raise; uncaught JS throws are
  ## reported in `uncaught` (formatted before the runtime is torn down).
  result.status = runError
  httpWorkerSpawner = spawnHttpWorkers
  let script = newScript()
  let process = ProcessState(argv: argv, script: script)
  # Launch descriptor for std/http workers (serve(workers > 1)
  # re-runs this exact program on fresh runtimes in new threads).
  process.isWorkerProcess = jsWorkerMode.active
  process.workerCode = code
  process.workerSourceURL = sourceURL
  process.workerBaseDir = baseDir
  process.workerStdHome = stdHome
  process.workerArgv = argv
  process.workerCompat = compat
  process.workerFormatValue = formatValue
  process.workerFormatThrown = formatThrown
  process.workerExt = ext
  process.workerHost = host
  process.workerResolve = resolve
  process.workerIntrinsic = intrinsic
  process.workerAsyncMint = asyncMint
  process.workerAsyncSettle = asyncSettle
  process.workerAsyncSuspended = asyncSuspended
  process.workerResolve2 = resolve2
  process.sources[sourceURL] = code
  clearThrowLocs()
  let loader = newNativeLoader(script, ext, host, resolve, intrinsic,
    compat, stdHome, process, asyncMint, asyncSettle, asyncSuspended,
    resolve2 = resolve2)
  if loader == nil or loader.session == nil:
    raise newException(ValueError, "vancode: failed to create runtime session")
  let session = loader.session
  try:
    let program = parseJsToVanCode(code, sourceURL, allowTLA = true)
    let entry = newModule(sourceURL.extractFilename, some(sourceURL))
    discard registerModule(script, entry)
    discard script.declareGlobal(entry, "module", ttyAny)
    discard script.declareGlobal(entry, "exports", ttyAny)
    let moduleSlot = globalSlotOf(entry, "module")
    let exportsSlot = globalSlotOf(entry, "exports")
    script.addProc(entry, "require", @[paramDef("spec", ttyString)], ttyAny,
      requireHostProc(loader, baseDir))
    script.addProc(entry, "__sysDynamicImport",
      @[paramDef("spec", ttyString), paramDef("options", ttyAny)], ttyAny,
      dynamicImportHostProc(loader, baseDir))
    loader.formatValue = formatValue
    loader.declareErrorCtors(entry)
    loader.declareTimers(entry)
    loader.declarePromiseGlobals(entry)
    loader.declareSystemGlobals(entry)
    let loaded = session.compileAndLoadModule(entry, program)
    loader.setupModuleObjects(entry.id, moduleSlot, exportsSlot)
    let res = session.executeModule(loaded)
    result.status = res.status
    let rt = session.rt
    if process.exitRequested:
      result.status = runDone
      result.exitCode = process.exitCode
      result.output = ""
    elif res.status == runReturn or res.status == runDone:
      # Completion as a promise (top-level await wrap or a trailing
      # promise expression): track its settlement like the JSC
      # runtime's top-level promise capture.
      if jsPromises.isPromiseValue(process, res.result):
        jsPromises.trackTopLevel(process, res.result)
      # Drain pending timers (JSC drains the loop after the script).
      let (tStatus, tThrown) = loader.drainTimers()
      if process.exitRequested:
        result.status = runDone
        result.exitCode = process.exitCode
        result.output = ""
      elif tStatus == runUncaughtThrow:
        result.status = runUncaughtThrow
        result.uncaught = attachThrowContext(process, rt, tThrown,
          formatThrown(rt, tThrown))
      elif not isRunOk(tStatus):
        result.status = tStatus
      else:
        let (tracked, settled, rejected, topValue) =
          jsPromises.topLevelResult(process)
        if tracked and settled and rejected:
          result.status = runUncaughtThrow
          result.uncaught = attachThrowContext(process, rt, topValue,
            formatThrown(rt, topValue))
        else:
          result.exitCode = process.exitCode
          if allowExprResult:
            if tracked and settled:
              result.output = formatValue(rt, topValue)
            elif isEmpty(res.result) or isUndefined(res.result):
              # JSC eval completion: a bare undefined completion reads
              # as "" (a settled promise's undefined reads "undefined"
              # via the tracked branch above).
              result.output = ""
            else:
              result.output = formatValue(rt, res.result)
    elif res.status == runUncaughtThrow:
      result.uncaught = attachThrowContext(process, rt, res.result,
        formatThrown(rt, res.result))
  finally:
    result.loopCreated = process.loop != nil
    result.printed = process.printBuffer
    jsPromises.destroySuspendedTasks(process)
    closeRuntimeSession(session)

# --- std/http worker spawning -------------------------------------------
#
# serve(workers > 1) on the main runtime spawns `count` threads; each
# re-runs the whole program (launch descriptor stashed on its
# ProcessState by runJsModuleProgram) on a fresh runtime with
# jsWorkerMode set, so its serve() adopts the shared listen fd
# instead of binding. The descriptor procs are the stateless
# module-level hooks the caller passed in; strings cross threads as
# raw cstring copies (ARC thread-local heaps must not share refs).

proc copyCStringRaw(s: string): cstring =
  result = cast[cstring](alloc0(s.len + 1))
  if s.len > 0:
    copyMem(result, unsafeAddr s[0], s.len)

proc joinArgvRaw(argv: seq[string]): cstring =
  var total = 1
  for a in argv:
    total += a.len + 1
  result = cast[cstring](alloc0(total))
  var off = 0
  for a in argv:
    if a.len > 0:
      copyMem(cast[pointer](cast[int](result) + off), unsafeAddr a[0],
        a.len)
    off += a.len + 1

proc splitArgvRaw(data: cstring): seq[string] =
  result = @[]
  if data == nil:
    return
  var p = cast[int](data)
  while cast[ptr char](p)[] != '\0':
    let s = $cast[cstring](p)
    result.add(s)
    p += s.len + 1

proc httpWorkerThreadMain(spawn: ptr HttpWorkerSpawn) {.thread.} =
  {.cast(gcsafe).}:
    jsWorkerMode.active = true
    jsWorkerMode.listenFd = spawn.fd
    try:
      discard runJsModuleProgram($spawn.code, $spawn.sourceURL,
        $spawn.baseDir, false, spawn.compat, $spawn.stdHome,
        spawn.formatValue, spawn.formatThrown, spawn.ext, spawn.host,
        spawn.resolve, spawn.intrinsic, splitArgvRaw(spawn.argvData),
        spawn.asyncMint, spawn.asyncSettle, spawn.asyncSuspended,
        spawn.resolve2)
    except Exception as e:
      stderr.writeLine("http worker failed: " & e.msg)
    jsWorkerMode.active = false

proc spawnHttpWorkers(p: ProcessState; fd: cint; count: int) {.gcsafe.} =
  {.cast(gcsafe).}:
    # Thread objects live in one fixed raw array for the process
    # lifetime: Nim stores the thread param inside the Thread
    # object and the OS thread reads it from that address, so the
    # storage must never move or be freed (seq realloc/destroy
    # corrupts the param the worker wakes up with).
    let threads = cast[ptr UncheckedArray[Thread[ptr HttpWorkerSpawn]]](
      alloc0(max(count, 1) * sizeof(Thread[ptr HttpWorkerSpawn])))
    for i in 0 ..< count:
      let spawn = cast[ptr HttpWorkerSpawn](
        alloc0(sizeof(HttpWorkerSpawn)))
      spawn.fd = fd
      spawn.code = copyCStringRaw(p.workerCode)
      spawn.sourceURL = copyCStringRaw(p.workerSourceURL)
      spawn.baseDir = copyCStringRaw(p.workerBaseDir)
      spawn.stdHome = copyCStringRaw(p.workerStdHome)
      spawn.argvData = joinArgvRaw(p.workerArgv)
      spawn.compat = p.workerCompat
      spawn.formatValue = p.workerFormatValue
      spawn.formatThrown = p.workerFormatThrown
      spawn.ext = p.workerExt
      spawn.host = p.workerHost
      spawn.resolve = p.workerResolve
      spawn.intrinsic = p.workerIntrinsic
      spawn.asyncMint = p.workerAsyncMint
      spawn.asyncSettle = p.workerAsyncSettle
      spawn.asyncSuspended = p.workerAsyncSuspended
      spawn.resolve2 = p.workerResolve2
      createThread(threads[int(i)], httpWorkerThreadMain, spawn)
      # Threads and spawns intentionally leaked: workers serve for
      # the process lifetime and die with it.
