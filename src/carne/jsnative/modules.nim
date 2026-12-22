# Native vanjit CommonJS module loader.
#
# Resolves `require(...)` specs with the shared engine-neutral resolver,
# compiles each JS module as its own vanjit module, and evaluates it
# synchronously in one persistent runtime session. Modules are cached by
# canonical path, cycles see partial exports, and module init errors are
# thrown back into the requiring JS frame.

import std/[options, os, strutils, tables, unicode]

import powpow/loop

import ../pkg/resolve
import ../pkg/stdstore
import ../std/catalog

import vanjit/abi/value
import vanjit/abi/types
import vanjit/abi/instr
import vanjit/frontend/ast
import vanjit/frontend/symbols
import vanjit/ffi/client
import vanjit/ffi/loader
import ./parser
import ./hostapi
import ./classlib
import ./promises as jsPromises
import ./libsystem
import ./native_std_registry

type
  ValueFormatter* = proc (rt: Runtime, v: Value): string
  NativeRunResult* = object
    output*: string
    status*: int32
    uncaught*: string
    exitCode*: int

  NativeLoader = ref object
    script: Script
    session: RuntimeSession
    compat: bool
    stdHome: string
    process: ProcessState
    cache: Table[string, uint32]
    exportsKey: KeyId
    nameKey: KeyId
    messageKey: KeyId
    formatValue: ValueFormatter

proc isStringCellValue(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellString

proc decodeStringBytes(v: Value): string =
  result = ""
  if isStringCellValue(v):
    var i = 0
    let len = stringLength(v)
    while i < len:
      let u = stringUnitAt(v, i)
      if u >= 0xD800 and u <= 0xDBFF and i + 1 < len:
        let lo = stringUnitAt(v, i + 1)
        if lo >= 0xDC00 and lo <= 0xDFFF:
          result &= toUTF8(Rune(0x10000 + ((u - 0xD800) shl 10) +
            (lo - 0xDC00)))
          i += 2
          continue
      if u >= 0xD800 and u <= 0xDFFF:
        result &= toUTF8(Rune(0xFFFD))
      else:
        result &= toUTF8(Rune(u))
      inc i

proc stringBytes(rt: Runtime, v: Value): string =
  if isStringCellValue(v):
    return decodeStringBytes(flattenString(rt, v))
  ""

proc makeErrorNamed(loader: NativeLoader, rt: Runtime, name,
    msg: string): Value =
  let nameVal = hostStringValue(rt, name)
  let msgVal = hostStringValue(rt, msg)
  discard pushRoot(rt, nameVal)
  discard pushRoot(rt, msgVal)
  let obj = newObjectValue(rt)
  discard pushRoot(rt, obj)
  discard objectAddProperty(rt, obj, loader.nameKey, nameVal)
  discard objectAddProperty(rt, obj, loader.messageKey, msgVal)
  discard popRoot(rt)
  discard popRoot(rt)
  discard popRoot(rt)
  obj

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
  elif status notin {runDone, runReturn, runSuspended}:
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
  loader.process.executor(fn, args, undefinedValue())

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
  if res.status notin {runDone, runReturn}:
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
    if status in {runDone, runReturn}:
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
    if status notin {runDone, runReturn} or not isArrayValue(res) or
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
    if status in {runDone, runReturn}:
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
  of "__sysMath", "__sysJson", "__sysObject", "__sysArray",
      "__sysString", "__sysNumber", "__sysBoolean", "__sysConsole",
      "__sysProcess", "__sysPrint", "__sysUint8Array",
      "__sysUint8ClampedArray", "__sysArrayBuffer", "__sysRegExp",
      "__sysDataView", "__sysSetTimeout", "__sysSetInterval",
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
  if res.status notin {runDone, runReturn}:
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
    getProp(rt, p.sysExports, name)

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
    outValue[] = loader.moduleExports(module.id)
    return hostCallHandled
  loader.cache.del(key)
  if res.status == runUncaughtThrow:
    outValue[] = res.result
    return hostCallThrow
  loader.throwJs(outValue, "require: failed to execute \"" & spec & "\"")

proc requireStd(loader: NativeLoader, spec: string,
    outValue: ptr Value): cint =
  ensureNativeStdRegistered()
  let factory = findNativeStd(spec)
  if factory != nil:
    return loader.requireNativeStd(spec, factory, outValue)
  if isNativeStd(spec):
    return loader.throwJs(outValue, "require: \"" & spec &
      "\" is a native std module and is not available with --vanjit")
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
  loader.requireFile(spec, path, normalizedPath(path), outValue)

proc requireSpec(loader: NativeLoader, importerDir, spec: string,
    outValue: ptr Value): cint =
  if spec.startsWith("std/"):
    return loader.requireStd(spec, outValue)
  let res = resolveSpec(spec, importerDir, loader.compat)
  case res.kind
  of rkMissing:
    loader.throwJs(outValue, res.error)
  of rkAddon:
    loader.throwJs(outValue, "require: native addons are not supported with " &
      "--vanjit (\"" & spec & "\")")
  of rkJsFile:
    loader.requireFile(spec, res.path, res.cacheKey, outValue)

proc newNativeLoader(script: Script, ext: ExtensionProc, host: HostCallProc,
    resolve: HostResolveProc, intrinsic: pointer, compat: bool,
    stdHome: string, process: ProcessState,
    asyncMint: AsyncMintProc = nil,
    asyncSettle: AsyncSettleProc = nil,
    asyncSuspended: SuspendedProc = nil): NativeLoader =
  let home = if stdHome.len > 0: stdHome else: defaultStdHome()
  result = NativeLoader(
    script: script,
    compat: compat,
    stdHome: home,
    process: process,
    cache: initTable[string, uint32]())
  result.session = newRuntimeSession(script, ext, host, resolve, intrinsic,
    stringAddConcat = true, externalHookCtx = cast[pointer](process),
    asyncMint = asyncMint, asyncSettle = asyncSettle,
    asyncSuspended = asyncSuspended)
  if result.session == nil:
    return nil
  let sessionRef = result.session
  process.rt = result.session.rt
  process.executor = proc (fn: Value, args: seq[Value],
      thisValue: Value): tuple[result: Value, status: int32] =
    sessionRef.executeFunction(fn, args, thisValue)
  process.resumer = proc (handle: uint64, mode: int32, v: Value):
      tuple[result: Value, status: int32, handle: uint64] =
    sessionRef.resumeSuspended(handle, mode, v)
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

proc runJsModuleProgram*(code: string, sourceURL: string, baseDir: string,
    allowExprResult: bool, compat: bool, stdHome: string,
    formatValue: ValueFormatter, formatThrown: ValueFormatter,
    ext: ExtensionProc, host: HostCallProc,
    resolve: HostResolveProc, intrinsic: pointer,
    argv: seq[string] = @[],
    asyncMint: AsyncMintProc = nil,
    asyncSettle: AsyncSettleProc = nil,
    asyncSuspended: SuspendedProc = nil): NativeRunResult =
  ## Parse, compile, load, and execute a JS program with native CommonJS
  ## `require` support. Parse/compile errors raise; uncaught JS throws are
  ## reported in `uncaught` (formatted before the runtime is torn down).
  result.status = runError
  let script = newScript()
  let process = ProcessState(argv: argv)
  let loader = newNativeLoader(script, ext, host, resolve, intrinsic,
    compat, stdHome, process, asyncMint, asyncSettle, asyncSuspended)
  if loader == nil or loader.session == nil:
    raise newException(ValueError, "vanjit: failed to create runtime session")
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
        result.uncaught = formatThrown(rt, tThrown)
      elif tStatus notin {runDone, runReturn}:
        result.status = tStatus
      else:
        let (tracked, settled, rejected, topValue) =
          jsPromises.topLevelResult(process)
        if tracked and settled and rejected:
          result.status = runUncaughtThrow
          result.uncaught = formatThrown(rt, topValue)
        else:
          result.exitCode = process.exitCode
          if allowExprResult:
            if tracked and settled:
              result.output = formatValue(rt, topValue)
            else:
              result.output = formatValue(rt, res.result)
    elif res.status == runUncaughtThrow:
      result.uncaught = formatThrown(rt, res.result)
  finally:
    jsPromises.destroySuspendedTasks(process)
    closeRuntimeSession(session)
