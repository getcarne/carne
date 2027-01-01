# Native std-module binding helpers for the vancode JS engine.
#
# This layer is deliberately free of JavaScriptCore types. Native std
# providers register host procs on a vancode module and return a small JS
# wrapper that exposes them as CommonJS exports. Values are vancode ABI
# values; helpers below cover the sync object/array/string surface needed
# by the first migrated modules.

import std/[math, monotimes, options, strutils, tables, times, unicode]

import powpow/loop

import vancode/abi/value
import vancode/abi/types
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client
import pkg/openparser/json as ojson
import ../private/bigints

type
  JsTimer* = object
    ## One pending timer (see `scheduleTimer`). `fn`/`args` values are
    ## additionally held by the rooted `ProcessState.timerRoot` array
    ## so the backend GC cannot collect/move them while pending.
    id*: int
    dueMonoMs*: int64
    intervalMs*: int64
      ## 0 = one-shot; >0 = repeating interval in ms.
    fn*: Value
    args*: seq[Value]
    cancelled*: bool
    loopId*: int64
      ## Powpow timer id (0 = not registered with the loop yet).
    counted*: bool
      ## This entry currently holds one pending-work count.

  PromiseStateKind* = enum
    psPending, psFulfilled, psRejected

  ReactionKind* = enum
    prThen, prResume, prAdopt, prAll, prRace, prAllSettled, prAny

  PromiseReaction* = object
    kind*: ReactionKind
    onFulfilled*: Value
      ## `prThen` handler (any value; non-functions pass through).
    onRejected*: Value
    derivedId*: int
      ## Promise the reaction settles (`prThen`/`prAdopt`) or the
      ## combinator output (`prAll`/`prRace`/`prAllSettled`/`prAny`).
    taskHandle*: uint64
      ## `prResume`: parked exec-context handle to resume.
    asyncPromiseId*: int
      ## `prResume`: promise minted for the suspended async call.
    index*: int
      ## Combinator element index (prAll/prAllSettled/prAny).
    allState*: PromiseAllState
      ## Shared combinator bookkeeping (never pooled/freed early).

  PromiseAllState* = ref object
    ## Bookkeeping for Promise.all/race/allSettled/any. One heap
    ## record per combinator call; stale reactions after the output
    ## settles observe `done` and no-op.
    remaining*: int
    results*: seq[Value]
    rejectedFlags*: seq[bool]
    errors*: seq[Value]
    anyRemaining*: int
    done*: bool

  PromiseEntry* = object
    id*: int
    state*: PromiseStateKind
    value*: Value
      ## Fulfillment value or rejection reason once settled.
    promiseValue*: Value
      ## The JS promise object for this entry (rooted for the run).
    reactions*: seq[PromiseReaction]
    hadReaction*: bool
      ## Any reaction ever attached (incl. internal adoption);
      ## rejected entries with none are unhandled at drain end.

  SuspendedTask* = object
    promiseId*: int
      ## Async-call promise this parked root settles (0 = safeguard
      ## for a suspend without a minted promise).
    promise*: Value

  HostFastBox* = ref object
    ## Boxes a registered host-proc closure for ctx-carrying fast
    ## entries (stable address for backend inline caches).
    impl*: HostProcImpl

  HostCellBox* = ref object
    ## Boxes a bridge host proc for a direct host-function cell on a
    ## provider exports object (stable address for the run).
    impl*: HostProcImpl
    fname*: string
    minA*: int
    maxA*: int

  HostMethodBox* = ref object
    ## Context for a shared unbound prototype-method cell: the
    ## builtin impl name to dispatch to with the call's `this`.
    p*: ProcessState
    implName*: string
    jsName*: string

  ProcessState* = ref object
    ## Per-run process state shared by the JS adapter (`process.*`) and
    ## native std providers (`std/env`, `std/os`).
    script*: Script
      ## The run's frontend script (set by the loader; the intrinsic
      ## classifier resolves host ids to registered proc names here).
    hostFastBoxes*: Table[int32, HostFastBox]
      ## Host-id → boxed closure for ctx-carrying fast entries.
    providerArity*: Table[string, tuple[minA: int, maxA: int]]
      ## Bridge arity metadata per provider export (key moduleId/fname),
      ## recorded at registration for direct-cell patching.
    providerCellBoxes*: seq[HostCellBox]
      ## Roots direct-cell boxes for the run.
    methodKeyCache*: Table[uint64, tuple[key: KeyId, name: string]]
      ## Dynamic method-key cache (string-cell bits to interned key
      ## plus decoded name) for jsGetMethod dispatch.
    unboundMethodCache*: Table[string, Value]
      ## Shared unbound prototype-method cells per builtin impl name.
    unboundMethodBoxes*: seq[HostMethodBox]
      ## Roots unbound-method boxes for the run (cells hold raw ctx
      ## pointers to them; the cache alone would not keep them alive).
    sysPatched*: bool
      ## Guards the one-time builtin-singleton direct-cell patch.
    httpEmptyStr*: Value
      ## Interned empty-string cell for std/http request building
      ## (rooted on the run's runtime at first use; empty bits until
      ## initialized, paired with `httpStrInit`).
    httpStrInit*: bool
      ## Whether `httpEmptyStr`/`httpMethods` are initialized for
      ## this run's runtime.
    httpMethods*: Table[string, Value]
      ## Interned HTTP method-name cells for std/http (rooted for
      ## the run's lifetime).
    httpStrIntern*: Table[string, Value]
      ## Bounded content interning for short std/http request
      ## strings (header values, path, url, query, clientIp):
      ## repeated short strings share one rooted cell per run.
      ## Capped (see std/http) so distinct-value floods cannot grow
      ## it without bound.
    isWorkerProcess*: bool
      ## True when this run is a spawned std/http worker (see
      ## `jsWorkerMode`): the full program re-runs per worker and
      ## driver code gates on `process.isWorker`.
    workerCode*: string
    workerSourceURL*: string
    workerBaseDir*: string
    workerStdHome*: string
    workerArgv*: seq[string]
    workerCompat*: bool
      ## Launch descriptor for std/http workers: everything needed
      ## to re-run this program on a fresh runtime in a worker
      ## thread (stashed by `runJsModuleProgram` from its params;
      ## the proc fields are the stateless module-level hooks the
      ## caller passed in).
    workerFormatValue*: proc(rt: Runtime, v: Value): string
    workerFormatThrown*: proc(rt: Runtime, v: Value): string
    workerExt*: ExtensionProc
    workerHost*: HostCallProc
    workerResolve*: HostResolveProc
    workerIntrinsic*: pointer
    workerAsyncMint*: AsyncMintProc
    workerAsyncSettle*: AsyncSettleProc
    workerAsyncSuspended*: SuspendedProc
    workerResolve2*: HostResolveProc2
    dateCtor*: Value
      ## Lazily built `Date` singleton constructor cell (host cell);
      ## empty until first `__sysDate()` access.
    dateProto*: Value
      ## The Date singleton's prototype object (instance brand).
    numberCtor*: Value
      ## Lazily built `Number` singleton constructor cell.
    numberProto*: Value
      ## The Number singleton's prototype object (instance brand).
    stringCtor*: Value
      ## Lazily built `String` singleton constructor cell.
    stringProto*: Value
      ## The String singleton's prototype object (instance brand).
    booleanCtor*: Value
      ## Lazily built `Boolean` singleton constructor cell.
    booleanProto*: Value
      ## The Boolean singleton's prototype object (instance brand).
    objectCtor*: Value
      ## Lazily built `Object` singleton constructor cell.
    objectProto*: Value
      ## The Object singleton's prototype object.
    functionCtor*: Value
      ## Lazily built `Function` singleton constructor cell.
    functionProto*: Value
      ## The Function singleton's prototype object (Function.prototype).
    printBuffer*: string
      ## Captured console output lines (capped), surfaced on the
      ## run result for embedders (test262 $DONE markers).
    sources*: Table[string, string]
      ## Source texts by sourceURL, recorded by the loader as modules
      ## compile; used to render source context for uncaught errors.
    genResumeStack*: seq[tuple[obj: Value, mode: int32, val: Value]]
      ## Generator-drive resume stack ((genObj, mode, sent) per live
      ## synchronous drive, innermost last) for `yield*` forwarding.
    bigIntCtor*: Value
      ## Lazily built `BigInt` singleton constructor cell; empty until
      ## first `BigInt` global initialization.
    bigIntProto*: Value
      ## The BigInt singleton's prototype object (new-detection brand).
    setCtor*: Value
      ## Lazily built `Set` singleton constructor cell.
    setProto*: Value
      ## The Set singleton's prototype object (instance brand).
    mapCtor*: Value
      ## Lazily built `Map` singleton constructor cell.
    mapProto*: Value
      ## The Map singleton's prototype object (instance brand).
    iterProto*: Value
      ## Shared iterator prototype object (next/@@iterator cells).
    genProto*: Value
      ## Generator prototype object (next/return/throw cells).
    closureBoxes*: seq[ClosureBox]
      ## Roots ClosureBox values behind raw hostCtx pointers.
    argv*: seq[string]
    exitCode*: int
    exitRequested*: bool
    timers*: seq[JsTimer]
    nextTimerId*: int
    timerRoot*: Value
      ## Rooted vancode array holding [fn, args] entry arrays (one per
      ## scheduled timer, kept for the run's lifetime).
    loop*: Loop
      ## Powpow event loop, created lazily on first timer schedule.
    pendingTimers*: int
      ## Live timer count (one-shots until fired/cleared, intervals
      ## until cleared); the drain stops the loop when it hits 0.
    firstTimerThrown*: Value
    hasTimerThrown*: bool
    timerRunError*: int32
      ## First infrastructure run status from a timer callback
      ## (0 = none); aborts the drain when set.
    pendingWork*: int
      ## Live async handles (sockets, watchers) holding the loop
      ## alive, counted alongside `pendingTimers`.
    firstAsyncThrown*: Value
    hasAsyncThrown*: bool
      ## First uncaught throw from a non-timer async callback
      ## (sockets, watchers), recorded without stopping other work.
    executor*: JsExecutor
      ## Out-of-VM JS caller installed by the loader
      ## (`session.executeFunction`); nil outside a run.
    rt*: Runtime
      ## Session runtime (set by the loader) for materializing
      ## callback arguments from async providers.
    pendingMicrotasks*: int
      ## Promise reactions / VM resumes queued on the loop's
      ## microtask queue. Keeps the drain alive until they run
      ## (powpow batches microtask drains per turn, so queued work
      ## must not be stranded by a stop).
    promises*: Table[int, PromiseEntry]
    promiseByBits*: Table[uint64, int]
    nextPromiseId*: int
    suspendedTasks*: Table[uint64, SuspendedTask]
      ## Parked async roots keyed by exec-context pointer bits,
      ## registered by the backend `onSuspended` hook.
    promiseCtorObj*: Value
      ## The run's `Promise` constructor object (factory-built,
      ## rooted); empty until first use.
    promiseFactoryExports*: Value
      ## Exports object of the internal promise factory module.
    makePromiseObject*: proc (rt: Runtime, id: int): Value {.closure.}
      ## Builds the JS promise object for `id` via the factory
      ## module (installed by the loader, lazy compile).
    makePromiseResolvers*: proc (rt: Runtime, id: int):
      tuple[resolve: Value, reject: Value] {.closure.}
    makePromiseCtor*: proc (rt: Runtime): Value {.closure.}
    resumer*: JsResumer
      ## Resume driver for parked roots (installed by the loader).
    starter*: JsStarter
      ## Suspended-start driver for generator bodies (installed by
      ## the loader): first segment plus the parked handle.
    yieldedValues*: Table[uint64, Value]
      ## Latest yielded value per parked generator handle (written
      ## by the yield hook, consumed by the generator driver).
    genByHandle*: Table[uint64, Value]
      ## Parked async-generator object by context handle (resume
      ## hook lookup).
    genResumeHook*: proc (p: ProcessState, rt: Runtime, handle: uint64,
        result: Value, status: int32) {.closure.}
      ## Called by the promise resumer after each segment of a
      ## parked async generator (installed by libsystem lazily).
    destroyer*: proc (handle: uint64) {.closure.}
      ## Parked-root teardown (installed by the loader).
    topPromiseId*: int
      ## Entry-script top-level-await promise id (0 = none). Marked
      ## handled for unhandled-rejection accounting.
    sysExports*: Value
      ## Exports object of the internal libsystem module (Math/JSON/
      ## Object/... singletons), rooted; empty until first use.
    sysObject*: proc (rt: Runtime, name: string): Value {.closure.}
      ## Returns the libsystem singleton `name` for this run
      ## (installed by the loader, lazy compile).
    sysLoading*: bool
      ## Re-entrancy guard while the system module compiles/executes
      ## (its own source must never resolve singletons mid-load).
    fnProps*: Table[string, Value]
      ## Function-cell property side table (key: fn bits + name):
      ## function cells have no own-property storage in the heap
      ## layout, so `F.prototype` and expando props live here.
    fnPropsReady*: bool
    fnAccessors*: Table[string, tuple[get: Value, set: Value]]
      ## Function-cell accessor side table (key: fn bits + name):
      ## defineProperty accessors on function cells, which have no
      ## heap object storage; invoked by the adapter read/write
      ## paths ahead of the data side table.
    fnAccessorsReady*: bool
    arrProps*: Table[string, Value]
      ## Array-cell expando side table (key: array bits + name):
      ## array cells have no property storage, so props like a
      ## match array's `index`/`input` live here.
    arrPropsReady*: bool
    arrAccessors*: Table[string, tuple[get: Value, set: Value]]
      ## Array-cell accessor side table (key: array bits + name),
      ## mirroring `fnAccessors` for function cells.
    arrAccessorsReady*: bool

  ClosureBox* = ref object
    ## Rooted box keeping a host-proc closure alive behind a raw
    ## hostCtx pointer (sleep global cell; see modules.nim).
    impl*: HostProcImpl

  NativeStdContext* = object
    script*: Script
    module*: Module
    rt*: Runtime
    process*: ProcessState

  NativeStdFactory* = proc (ctx: NativeStdContext): string {.closure.}

  JsExecutor* = proc (fn: Value, args: ptr UncheckedArray[Value],
    argc: int32, thisValue: Value):
      tuple[result: Value, status: int32] {.closure.}
    ## Out-of-VM JS invocation used by async providers (sockets,
    ## watchers) from powpow callbacks. Installed per run by the
    ## loader; nil when no session is live.

  JsResumer* = proc (handle: uint64, mode: int32, v: Value):
    tuple[result: Value, status: int32, handle: uint64] {.closure.}
    ## Resume driver for parked async roots: `mode` 0 delivers the
    ## awaited value, 1 unwinds it as the rejection, 2 unwinds it
    ## as a generator return completion. Installed per run by the
    ## loader (`session.resumeSuspended`).

  JsStarter* = proc (fn: Value, args: seq[Value], thisValue: Value):
    tuple[result: Value, status: int32, handle: uint64] {.closure.}
    ## Suspended-start driver: runs a function value's first segment
    ## and reports the parked handle when it suspends (generator
    ## bodies). Installed per run by the loader
    ## (`session.executeFunctionSuspended`).

  HostThrow* = ref object of CatchableError
    ## Raised to throw a JS value from a native body/helper; the
    ## generated adapter (or `callJsFunctionOrThrow` callers)
    ## converts it to a JS throw with the carried value.
    value*: Value

var jsWorkerMode* {.threadvar.}: tuple[active: bool, listenFd: cint]
  ## Set only on spawned std/http worker threads before they re-run
  ## the program: `runJsModuleProgram` stamps it onto the new
  ## `ProcessState.isWorkerProcess`, and std/http's serve adopts
  ## `listenFd` (the shared listen socket) instead of binding.

var httpWorkerSpawner* {.global.}:
  proc(p: ProcessState, fd: cint, count: int) {.closure, gcsafe.}
  ## Installed by modules.nim at run start; std/http calls it from
  ## serve(workers > 1) to spawn `count` worker threads re-running
  ## the program described by the ProcessState launch descriptor.
  ## Nil in embeddings that never ran a program (serve then rejects
  ## workers > 1).

proc isStringValue*(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellString

proc isArrayValue*(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellArray

proc isObjectValue*(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellObject

proc decodeStringBytes*(rt: Runtime, v: Value): string {.inline.} =
  ## Flat UTF-8 decode of a string cell in one backend pass
  ## (surrogates become U+FFFD; ropes flattened backend-side).
  if isStringValue(v):
    stringCopyUtf8(rt, v)
  else:
    ""

proc asString*(rt: Runtime, v: Value): string =
  ## Flat UTF-8 text of a string value (one backend copy pass).
  decodeStringBytes(rt, v)

proc latinStringCopy*(rt: Runtime, v: Value): string =
  ## ASCII fast path for `asString` (now the only path; kept name).
  asString(rt, v)

proc latinStringValue*(rt: Runtime, s: string): Value =
  ## ASCII fast path for `hostStringValue`: direct byte-string cell
  ## when every byte is ASCII, full encode otherwise.
  if s.len == 0:
    return newStringValue(rt, nil, 0)
  for c in s:
    if ord(c) >= 128:
      return hostStringValue(rt, s)
  newStringValue(rt, cast[ptr UncheckedArray[char]](addr s[0]), s.len)

type
  HostValueKind* = enum
    hvUndefined
    hvNull
    hvBool
    hvInt
    hvFloat
    hvString
    hvArray
    hvObject
    hvBytes
      ## Uint8Array/ArrayBuffer snapshot (raw bytes in `strVal`).
    hvOther

  HostValue* = object
    ## JSC-free snapshot of a vancode value, used by native std providers.
    case kind*: HostValueKind
    of hvBool:
      boolVal*: bool
    of hvInt:
      intVal*: int64
    of hvFloat:
      floatVal*: float64
    of hvString, hvBytes:
      strVal*: string
    of hvArray:
      arrVal*: seq[HostValue]
    of hvObject:
      objVal*: OrderedTable[string, HostValue]
    else:
      discard

const maxHostValueDepth* = 64
const maxHostValueArrayLen* = 100_000

proc hvUndefined*(): HostValue {.inline.} =
  HostValue(kind: hvUndefined)
proc hvNull*(): HostValue {.inline.} = HostValue(kind: hvNull)
proc hvBool*(b: bool): HostValue {.inline.} =
  HostValue(kind: hvBool, boolVal: b)
proc hvInt*(i: int64): HostValue {.inline.} =
  HostValue(kind: hvInt, intVal: i)
proc hvFloat*(f: float64): HostValue {.inline.} =
  HostValue(kind: hvFloat, floatVal: f)
proc hvString*(s: string): HostValue {.inline.} =
  HostValue(kind: hvString, strVal: s)
proc hvArray*(xs: seq[HostValue]): HostValue {.inline.} =
  HostValue(kind: hvArray, arrVal: xs)
proc hvObject*(xs: OrderedTable[string, HostValue]): HostValue {.inline.} =
  HostValue(kind: hvObject, objVal: xs)
proc hvBytes*(s: string): HostValue {.inline.} =
  HostValue(kind: hvBytes, strVal: s)

proc hostTypeName*(v: HostValue): string =
  case v.kind
  of hvUndefined: "undefined"
  of hvNull: "null"
  of hvBool: "boolean"
  of hvInt, hvFloat: "number"
  of hvString: "string"
  of hvArray: "array"
  of hvObject: "object"
  of hvBytes: "Uint8Array"
  of hvOther: "value"

proc toHostValue*(rt: Runtime, v: Value,
    depth = 0): HostValue =
  ## Snapshot a vancode value into plain Nim data. Raises CatchableError on
  ## excessive depth/size. Functions and other exotic cells become hvOther.
  if depth > maxHostValueDepth:
    raise newException(CatchableError,
      "value is too deeply nested or circular")
  if isEmpty(v) or isUndefined(v):
    return hvUndefined()
  if isNull(v):
    return hvNull()
  if isBool(v):
    return hvBool(asBool(v))
  if isInt32(v):
    return hvInt(int64(asInt32(v)))
  if isDouble(v):
    let d = asDouble(v)
    if d == d and d == trunc(d) and abs(d) <= 9007199254740991.0:
      return hvInt(int64(d))
    return hvFloat(d)
  if isStringValue(v):
    return hvString(asString(rt, v))
  if isBytesValue(v):
    return hvBytes(bytesToString(v))
  if isArrayBufferValue(v):
    let view = newUint8ArrayValue(rt, v, 0, arrayBufferLength(v))
    return hvBytes(bytesToString(view))
  if isArrayValue(v):
    let n = arrayLength(v)
    if n > maxHostValueArrayLen:
      raise newException(CatchableError, "array is too large")
    var xs = newSeq[HostValue](n)
    for i in 0 ..< n:
      xs[i] = toHostValue(rt, arrayGet(v, i), depth + 1)
    return hvArray(xs)
  if isObjectValue(v):
    var obj = initOrderedTable[string, HostValue]()
    let shapeId = objectShapeId(v)
    let n = shapeKeyCount(rt, shapeId)
    for i in 0 ..< n:
      let key = shapeKeyAt(rt, shapeId, i)
      obj[keyCopyBytes(rt, key)] = toHostValue(rt, objectGet(v, i),
        depth + 1)
    return hvObject(obj)
  HostValue(kind: hvOther)

proc fromHostValue*(rt: Runtime, hv: HostValue): Value =
  ## Materialize plain Nim data as vancode values. Intermediate containers
  ## are rooted while children allocate.
  case hv.kind
  of hvUndefined:
    undefinedValue()
  of hvNull:
    nullValue()
  of hvBool:
    boolValue(hv.boolVal)
  of hvInt:
    if hv.intVal >= int64(low(int32)) and hv.intVal <= int64(high(int32)):
      int32Value(int32(hv.intVal))
    else:
      doubleValue(float64(hv.intVal))
  of hvFloat:
    doubleValue(hv.floatVal)
  of hvString:
    hostStringValue(rt, hv.strVal)
  of hvArray:
    let arr = newArrayValue(rt, hv.arrVal.len)
    discard pushRoot(rt, arr)
    for item in hv.arrVal:
      let iv = fromHostValue(rt, item)
      discard pushRoot(rt, iv)
      arrayPush(arr, iv)
      discard popRoot(rt)
    discard popRoot(rt)
    arr
  of hvObject:
    let obj = newObjectValue(rt)
    discard pushRoot(rt, obj)
    for k, item in hv.objVal.pairs:
      let key = internKeyZ(rt, k.cstring)
      let iv = fromHostValue(rt, item)
      discard pushRoot(rt, iv)
      discard objectAddProperty(rt, obj, key, iv)
      discard popRoot(rt)
    discard popRoot(rt)
    obj
  of hvBytes:
    uint8ArrayFromString(rt, hv.strVal)
  of hvOther:
    undefinedValue()

proc argHostValue*(rt: Runtime, args: ptr UncheckedArray[Value],
    argc: int32, idx: int): HostValue {.inline.} =
  if idx >= int(argc) or args == nil:
    return hvUndefined()
  toHostValue(rt, args[idx])

var nativeFactories = initTable[string, NativeStdFactory]()

proc registerNativeStd*(spec: string, factory: NativeStdFactory) =
  ## Register a native std module provider. Called from the native std
  ## registry at startup.
  nativeFactories[spec] = factory

proc findNativeStd*(spec: string): NativeStdFactory {.inline.} =
  nativeFactories.getOrDefault(spec)

proc jsString*(rt: Runtime, s: string): Value {.inline.} =
  hostStringValue(rt, s)

proc jsInt*(v: int32): Value {.inline.} =
  int32Value(v)

proc jsNumber*(v: float64): Value {.inline.} =
  doubleValue(v)

proc jsBool*(v: bool): Value {.inline.} =
  boolValue(v)

proc jsUndefined*(): Value {.inline.} =
  undefinedValue()

proc jsNull*(): Value {.inline.} =
  nullValue()

proc toNumberValue*(v: Value): float64 {.inline.} =
  if isInt32(v) or isDouble(v):
    asNumber(v)
  elif isBool(v):
    if asBool(v): 1.0 else: 0.0
  else:
    0.0

proc toIntValue*(v: Value): int {.inline.} =
  if isInt32(v):
    int(asInt32(v))
  elif isDouble(v):
    let d = asDouble(v)
    if d == d and d == trunc(d): int(d) else: 0
  else:
    0

proc toBoolValue*(v: Value): bool {.inline.} =
  if isBool(v): asBool(v)
  elif isNullOrUndefined(v): false
  elif isNumber(v): toNumberValue(v) != 0.0 and toNumberValue(v) == toNumberValue(v)
  else: true

proc getProp*(rt: Runtime, obj: Value, name: string): Value =
  if not isObjectValue(obj):
    return undefinedValue()
  let key = internKeyZ(rt, name.cstring)
  let found = objectLookup(rt, obj, key)
  if found.found: found.value else: undefinedValue()

proc hasProp*(rt: Runtime, obj: Value, name: string): bool =
  if not isObjectValue(obj):
    return false
  let key = internKeyZ(rt, name.cstring)
  objectLookup(rt, obj, key).found

proc setProp*(rt: Runtime, obj: Value, name: string, value: Value) =
  if isObjectValue(obj):
    let key = internKeyZ(rt, name.cstring)
    discard objectAddProperty(rt, obj, key, value)

proc setStringProp*(rt: Runtime, obj: Value, name, s: string) =
  ## `obj` must already be rooted by the caller. The string value is rooted
  ## while the property transition/intern allocates.
  let v = hostStringValue(rt, s)
  discard pushRoot(rt, v)
  let key = internKeyZ(rt, name.cstring)
  discard objectAddProperty(rt, obj, key, v)
  discard popRoot(rt)

proc setIntProp*(rt: Runtime, obj: Value, name: string, v: int32) =
  setProp(rt, obj, name, int32Value(v))

proc setBoolProp*(rt: Runtime, obj: Value, name: string, v: bool) =
  setProp(rt, obj, name, boolValue(v))

proc setNumberProp*(rt: Runtime, obj: Value, name: string, v: float64) =
  setProp(rt, obj, name, doubleValue(v))

proc jsArray*(rt: Runtime, values: openArray[Value]): Value =
  ## Create an array from values that are already rooted by the caller.
  result = newArrayValue(rt, values.len)
  for v in values:
    arrayPush(result, v)

proc formatJsNumber*(d: float64): string =
  if d != d:
    return "NaN"
  if d == Inf:
    return "Infinity"
  if d == -Inf:
    return "-Infinity"
  if d == 0.0:
    return "0"
  if d == trunc(d) and abs(d) <= 9007199254740991.0:
    return $int64(d)
  result = $d

# --- BigInt (host layer over the Nim `bigints` package) -------------------
# No BigInt cell kind in the core: values are plain objects carrying a
# hidden canonical-decimal string slot (the Date brand pattern in
# libsystem). The vendored package (vendor/bigints) does the
# arithmetic; JS truncating division uses its `divmodTrunc`.
# Forgery through the hidden key is a known deviation, as with Date.

proc bigIntKey(rt: Runtime): KeyId =
  ## Hidden own-property key holding the canonical decimal digits.
  let s = "\x01carneBigInt"
  internKey(rt, cast[ptr UncheckedArray[char]](addr s[0]), s.len)

proc bigIntDecOf*(rt: Runtime, obj: Value): tuple[found: bool, dec: string] =
  ## Canonical decimal digits carried by a BigInt-branded object.
  if not isObjectValue(obj):
    return (false, "")
  let found = objectLookupOwn(rt, obj, bigIntKey(rt))
  if found.found and isCell(found.value) and
      kindOfCell(found.value) == cellString:
    (true, asString(rt, found.value))
  else:
    (false, "")

proc isBigIntValue*(rt: Runtime, obj: Value): bool {.inline.} =
  ## Whether `obj` carries BigInt digits (the brand check).
  bigIntDecOf(rt, obj).found

proc setBigIntDec*(rt: Runtime, obj: Value, dec: string) =
  ## Stamp the BigInt brand slot (canonical decimal digits).
  let key = bigIntKey(rt)
  discard objectAddProperty(rt, obj, key, hostStringValue(rt, dec))
  discard objectSetSlotHidden(rt, obj, key, true)

proc newBigIntValue*(rt: Runtime, dec: string,
    proto: Value = emptyValue()): Value =
  ## Mint a BigInt-branded object holding canonical decimal digits
  ## (produced by `parseBigIntText` or the package `toString`). When
  ## `proto` is given it becomes the shape prototype (BigInt.prototype,
  ## carrying toString/valueOf for method dispatch).
  result = if isObjectValue(proto): newObjectWithPrototype(rt, proto)
    else: newObjectValue(rt)
  discard pushRoot(rt, result)
  let sv = newStringValueZ(rt, dec.cstring)
  discard pushRoot(rt, sv)
  let key = bigIntKey(rt)
  discard objectAddProperty(rt, result, key, sv)
  discard objectSetSlotHidden(rt, result, key, true)
  discard popRoot(rt)
  discard popRoot(rt)

proc parseBigIntText*(s: string): tuple[ok: bool, dec: string] =
  ## JS StringToBigInt text (also the literal form): trimmed, optional
  ## sign, `0x`/`0b`/`0o` prefixes; empty text is zero. Separators are
  ## rejected (literal text arrives pre-stripped by the lexer).
  var t = s.strip()
  if t.len == 0:
    return (true, "0")
  if '_' in t:
    return (false, "")
  var neg = false
  var rest = t
  if rest[0] == '-':
    neg = true
    rest = rest[1 ..< rest.len]
  elif rest[0] == '+':
    rest = rest[1 ..< rest.len]
  if rest.len == 0:
    return (false, "")
  var base: range[2..36] = 10
  var digits = rest
  if rest.len > 2 and rest[0] == '0' and rest[1] in {'x', 'X'}:
    base = 16
    digits = rest[2 ..< rest.len]
  elif rest.len > 2 and rest[0] == '0' and rest[1] in {'b', 'B'}:
    base = 2
    digits = rest[2 ..< rest.len]
  elif rest.len > 2 and rest[0] == '0' and rest[1] in {'o', 'O'}:
    base = 8
    digits = rest[2 ..< rest.len]
  if digits.len == 0:
    return (false, "")
  let parsed = tryInitBigInt(digits, base)
  if parsed.isNone:
    return (false, "")
  var v = parsed.get
  if neg:
    v = -v
  (true, toString(v))

proc jsTypeofValue*(rt: Runtime, v: Value): Value =
  let name =
    if isBigIntValue(rt, v):
      "bigint"
    elif v == emptyValue() or isUndefined(v):
      "undefined"
    elif isNull(v):
      "object"
    elif isBool(v):
      "boolean"
    elif isNumber(v):
      "number"
    elif isCell(v) and kindOfCell(v) == cellString:
      "string"
    elif isCell(v) and kindOfCell(v) == cellFunction:
      "function"
    else:
      "object"
  newStringValueZ(rt, name.cstring)

proc jsToNumberValue*(v: Value): float64 =
  if isInt32(v) or isDouble(v):
    return asNumber(v)
  if isBool(v):
    return if asBool(v): 1.0 else: 0.0
  if isNull(v):
    return 0.0
  if isUndefined(v) or isEmpty(v):
    return 0.0 / 0.0
  if isCell(v) and kindOfCell(v) == cellString:
    # No runtime handle here (callers pass only the value): decode
    # with a local per-unit loop instead of the bulk backend copy.
    var raw = newStringOfCap(stringLength(v))
    block:
      var i = 0
      let n = stringLength(v)
      while i < n:
        let u = stringUnitAt(v, i)
        if u >= 0xD800 and u <= 0xDBFF and i + 1 < n:
          let lo = stringUnitAt(v, i + 1)
          if lo >= 0xDC00 and lo <= 0xDFFF:
            raw.add(toUTF8(Rune(0x10000 + ((u - 0xD800) shl 10) +
              (lo - 0xDC00))))
            i += 2
            continue
        if u >= 0 and u < 128:
          raw.add(char(u))
        elif u < 0 or (u >= 0xD800 and u <= 0xDFFF):
          raw.add(toUTF8(Rune(0xFFFD)))
        else:
          raw.add(toUTF8(Rune(u)))
        inc i
    let s = raw.strip()
    if s.len == 0:
      return 0.0
    if s == "Infinity" or s == "+Infinity":
      return Inf
    if s == "-Infinity":
      return -Inf
    if s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X'):
      var n = 0.0
      for i in 2 ..< s.len:
        let c = s[i]
        var digit = 0.0
        if c >= '0' and c <= '9':
          digit = float64(ord(c) - ord('0'))
        elif c >= 'a' and c <= 'f':
          digit = float64(ord(c) - ord('a') + 10)
        elif c >= 'A' and c <= 'F':
          digit = float64(ord(c) - ord('A') + 10)
        else:
          return 0.0 / 0.0
        n = n * 16.0 + digit
      return n
    try:
      return parseFloat(s)
    except CatchableError:
      return 0.0 / 0.0
  0.0 / 0.0

proc jsToNumberWithBigInt*(rt: Runtime, v: Value): float64 =
  ## JS ToNumber with BigInt operands converted by value (the plain
  ## `jsToNumberValue` sees branded objects as NaN).
  let (foundBig, decBig) = bigIntDecOf(rt, v)
  if foundBig:
    # Correctly rounded conversion (vendored bigints `toFloat`);
    # replaces the old parseFloat-plus-length-heuristic path. A
    # forged brand slot holding invalid digits reads as NaN.
    let parsed = tryInitBigInt(decBig)
    if parsed.isSome:
      return toFloat(parsed.get)
    return 0.0 / 0.0
  jsToNumberValue(v)

proc toUint8Value*(v: Value): uint8 =
  ## JS ToUint8: ToNumber, truncate toward zero, modulo 256.
  ## NaN and infinities become 0.
  let d = jsToNumberValue(v)
  if d != d or d == Inf or d == -Inf:
    return 0
  let rem = d - trunc(d / 256.0) * 256.0
  result = uint8(int64(trunc(rem)) mod 256)
  if result < 0:
    result = uint8(int64(result) + 256)

proc toClampedByte*(v: Value): uint8 =
  ## JS ToUint8Clamp: NaN is 0, otherwise round half to even and
  ## clamp into 0..255.
  let d = jsToNumberValue(v)
  if d != d or d <= 0.0:
    return 0
  if d >= 255.0:
    return 255
  let f = floor(d)
  let frac = d - f
  let r = if frac < 0.5: f
    elif frac > 0.5: f + 1.0
    else: (if f == trunc(f / 2.0) * 2.0: f else: f + 1.0)
  uint8(int64(r))

proc storeByteAt*(view: Value, idx: int, src: Value) =
  ## Store `src` into a typed array view with its wrap/clamp rule.
  if bytesClamped(view):
    bytesSet(view, idx, toClampedByte(src))
  else:
    bytesSet(view, idx, toUint8Value(src))

proc bytesValue*(rt: Runtime, s: string, clamped: bool = false): Value =
  ## Mint a typed array owning a copy of the host bytes.
  uint8ArrayFromString(rt, s, clamped)

proc valueBytes*(rt: Runtime, v: Value): tuple[ok: bool, s: string] =
  ## Host bytes for string / typed array / ArrayBuffer / plain
  ## number array values (the binary stopgap shape). `ok` is false
  ## for anything else.
  if isStringValue(v):
    return (true, asString(rt, v))
  if isBytesValue(v):
    return (true, bytesToString(v))
  if isArrayBufferValue(v):
    let view = newUint8ArrayValue(rt, v, 0, arrayBufferLength(v))
    return (true, bytesToString(view))
  if isArrayValue(v):
    result = (true, newString(arrayLength(v)))
    for i in 0 ..< arrayLength(v):
      let elem = arrayGet(v, i)
      result.s[i] = char(toUint8Value(
        if isEmpty(elem) or isDeleted(elem): undefinedValue() else: elem))
    return
  (false, "")

const
  rxFlagGlobal* = 1'u8
  rxFlagIgnoreCase* = 2'u8
  rxFlagMultiline* = 4'u8
  rxFlagDotAll* = 8'u8
  rxFlagSticky* = 16'u8
  rxFlagUnicode* = 32'u8
  rxFlagHasIndices* = 64'u8
  rxFlagUnicodeSets* = 128'u8

proc regExpFlagsString*(bits: int): string =
  ## Canonical JS flag order: d g i m s u v y.
  if (bits and int(rxFlagHasIndices)) != 0: result.add('d')
  if (bits and int(rxFlagGlobal)) != 0: result.add('g')
  if (bits and int(rxFlagIgnoreCase)) != 0: result.add('i')
  if (bits and int(rxFlagMultiline)) != 0: result.add('m')
  if (bits and int(rxFlagDotAll)) != 0: result.add('s')
  if (bits and int(rxFlagUnicode)) != 0: result.add('u')
  if (bits and int(rxFlagUnicodeSets)) != 0: result.add('v')
  if (bits and int(rxFlagSticky)) != 0: result.add('y')

proc parseRegExpFlags*(s: string): tuple[ok: bool, bits: int,
    msg: string] =
  ## Validate a JS flag string (d g i m s u v y; no duplicates).
  result = (true, 0, "")
  var seen: set[char] = {}
  for c in s:
    if c in seen:
      return (false, 0, "duplicate regular expression flag")
    seen.incl(c)
    case c
    of 'd': result.bits = result.bits or int(rxFlagHasIndices)
    of 'g': result.bits = result.bits or int(rxFlagGlobal)
    of 'i': result.bits = result.bits or int(rxFlagIgnoreCase)
    of 'm': result.bits = result.bits or int(rxFlagMultiline)
    of 's': result.bits = result.bits or int(rxFlagDotAll)
    of 'u': result.bits = result.bits or int(rxFlagUnicode)
    of 'v': result.bits = result.bits or int(rxFlagUnicodeSets)
    of 'y': result.bits = result.bits or int(rxFlagSticky)
    else:
      return (false, 0, "invalid regular expression flag")
  if 'u' in seen and 'v' in seen:
    return (false, 0, "unicode and unicode-set flags are mutually exclusive")

proc jsToStringValue*(rt: Runtime, v: Value): Value =
  if isCell(v) and kindOfCell(v) == cellString:
    return v
  block:
    let (foundBig, decBig) = bigIntDecOf(rt, v)
    if foundBig:
      return hostStringValue(rt, decBig)
  if isUndefined(v) or isEmpty(v):
    return newStringValueZ(rt, "undefined")
  if isNull(v):
    return newStringValueZ(rt, "null")
  if isBool(v):
    return hostStringValue(rt, if asBool(v): "true" else: "false")
  if isInt32(v):
    return hostStringValue(rt, $asInt32(v))
  if isDouble(v):
    return newStringValueZ(rt, formatJsNumber(asDouble(v)).cstring)
  if isDataViewValue(v):
    return newStringValueZ(rt, "[object DataView]")
  if isRegExpValue(v):
    return hostStringValue(rt, "/" &
      asString(rt, regexPattern(v)) & "/" &
      regExpFlagsString(regexFlags(v)))
  if isBytesValue(v):
    var parts: seq[string] = @[]
    for i in 0 ..< bytesLength(v):
      parts.add($bytesGet(v, i))
    return hostStringValue(rt, parts.join(","))
  if isArrayBufferValue(v):
    return newStringValueZ(rt, "[object ArrayBuffer]")
  if isCell(v) and kindOfCell(v) == cellArray:
    var parts: seq[string] = @[]
    for i in 0 ..< arrayLength(v):
      let elem = arrayGet(v, i)
      if isEmpty(elem) or isUndefined(elem) or isNull(elem):
        parts.add("")
      else:
        parts.add(asString(rt, jsToStringValue(rt, elem)))
    return hostStringValue(rt, parts.join(","))
  newStringValueZ(rt, "[object Object]")

proc jsDisplayString*(rt: Runtime, v: Value): string =
  asString(rt, jsToStringValue(rt, v))

proc isStringCellValue*(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellString

proc jsStrictEqValue*(a, b: Value): bool =
  # Strict equality by encoding: numbers by value, strings by
  # content, everything else by bits. The parser distinguishes the
  # `null` and `undefined` literals (nkNil vs __sysUndefined), so
  # no nil-family conflation is needed here; loose equality still
  # treats null == undefined via jsLooseEqValue.
  if (isEmpty(a) or isUndefined(a)) and (isEmpty(b) or isUndefined(b)):
    return true
  if isNumber(a) and isNumber(b):
    return asNumber(a) == asNumber(b)
  if isCell(a) and isCell(b) and kindOfCell(a) == cellString and
      kindOfCell(b) == cellString:
    return stringEquals(a, b)
  if isCell(a) != isCell(b):
    return false
  uint64(a) == uint64(b)

proc jsLooseEqValue*(a, b: Value): bool =
  if jsStrictEqValue(a, b):
    return true
  let aNullish = isNull(a) or isUndefined(a) or isEmpty(a)
  let bNullish = isNull(b) or isUndefined(b) or isEmpty(b)
  if aNullish or bNullish:
    return aNullish and bNullish
  if isNumber(a) and (isStringCellValue(b) or isBool(b)):
    return asNumber(a) == jsToNumberValue(b)
  if isNumber(b) and (isStringCellValue(a) or isBool(a)):
    return jsToNumberValue(a) == asNumber(b)
  if isBool(a) and isBool(b):
    return asBool(a) == asBool(b)
  false

proc jsAddValues*(rt: Runtime, a, b: Value): Value =
  let aIsObj = isCell(a) and kindOfCell(a) in {cellArray, cellObject}
  let bIsObj = isCell(b) and kindOfCell(b) in {cellArray, cellObject}
  if isStringCellValue(a) and isStringCellValue(b):
    return stringConcat(rt, a, b)
  if isStringCellValue(a) or isStringCellValue(b) or aIsObj or bIsObj:
    let left = jsToStringValue(rt, a)
    discard pushRoot(rt, left)
    let right = jsToStringValue(rt, b)
    discard pushRoot(rt, right)
    result = stringConcat(rt, left, right)
    discard popRoot(rt)
    discard popRoot(rt)
    return result
  doubleValue(jsToNumberValue(a) + jsToNumberValue(b))

proc jsToInt32Value*(v: Value): int32 =
  let d = jsToNumberValue(v)
  if d != d or d == 0.0 or d == Inf or d == -Inf:
    return 0
  let t = d - trunc(d / 4294967296.0) * 4294967296.0
  let r = int64(t) and 0xffffffff'i64
  cast[int32](uint32(r))

proc jsArithValues*(op: OpcodeId, a, b: Value): Value =
  let fa = jsToNumberValue(a)
  let fb = jsToNumberValue(b)
  result = doubleValue(case op
    of opSubNumber: fa - fb
    of opMulNumber: fa * fb
    of opDivNumber: fa / fb
    of opModNumber:
      if fb == 0.0: 0.0 / 0.0 else: fa - trunc(fa / fb) * fb
    else: fa)

proc cmpNimStr*(a, b: string): int =
  let n = min(a.len, b.len)
  for i in 0 ..< n:
    if a[i] < b[i]:
      return -1
    if a[i] > b[i]:
      return 1
  if a.len < b.len: -1 elif a.len > b.len: 1 else: 0

proc toIntIndex*(v: Value): int =
  let d = jsToNumberValue(v)
  if d != d:
    return 0
  int(d)

proc makeJsErrorValue*(rt: Runtime, name, msg: string): Value

type
  ErrorCtorTag = ref object
    name: string

var errorCtorCacheRt {.threadvar.}: pointer
var errorCtorCache {.threadvar.}: Table[string, Value]
var errorCtorTags {.threadvar.}: seq[ErrorCtorTag]

proc errorCtorHostFn(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Error-family constructor cell body (index-tagged via ctx tag):
  ## `Error("msg")` / `new Error("msg")` build the standard object
  ## with `constructor` pointing back at this singleton cell.
  discard thisValue
  let tag = cast[ErrorCtorTag](ctx)
  var msg = ""
  if argc > 0 and args != nil:
    msg = asString(rt, jsToStringValue(rt, args[0]))
  outValue[] = makeJsErrorValue(rt, tag.name, msg)
  hostCallHandled

proc errorCtorCellValid(rt: Runtime, cell: Value, name: string): bool =
  ## Validate a cached error-ctor cell against the CURRENT runtime:
  ## the threadvar cache is keyed by runtime pointer, and a freed
  ## runtime's address can be recycled by a fresh one. A genuine
  ## entry is a function cell whose host entry is our ctor proc
  ## and whose context tag is the kept-alive tag for this name.
  discard rt
  if not isCell(cell) or kindOfCell(cell) != cellFunction:
    return false
  let prec = cast[ptr FunctionCellPrefix](asCell(cell))
  if prec.hostFn != cast[pointer](errorCtorHostFn):
    return false
  for tag in errorCtorTags:
    if tag.name == name and prec.hostCtx == cast[pointer](tag):
      return true
  false

proc errorCtorValue*(rt: Runtime, name: string): Value =
  ## The singleton constructor cell for an Error-family name in
  ## this runtime (created lazily, permanently rooted). Identical
  ## object every time, so `e.constructor === TypeError` holds.
  if rt == nil:
    return emptyValue()
  if errorCtorCacheRt != cast[pointer](rt):
    errorCtorCacheRt = cast[pointer](rt)
    errorCtorCache = initTable[string, Value]()
    errorCtorTags = @[]
  if name in errorCtorCache and
      errorCtorCellValid(rt, errorCtorCache[name], name):
    return errorCtorCache[name]
  let tag = ErrorCtorTag(name: name)
  errorCtorTags.add(tag)
  let cell = newHostFunctionValue(rt, cast[pointer](tag),
    cast[pointer](errorCtorHostFn))
  if isEmpty(cell):
    return emptyValue()
  discard pushRoot(rt, cell)
  errorCtorCache[name] = cell
  cell

proc hostFnIntrinsic*(rt: Runtime, cell: Value): tuple[name: string, len: int] =
  ## Intrinsic `name`/`length` fallback for the error-ctor host
  ## cells (validated members of the singleton cache only).
  if rt == nil or errorCtorCacheRt != cast[pointer](rt):
    return ("", -1)
  for name, cached in errorCtorCache.pairs:
    if cached == cell and errorCtorCellValid(rt, cell, name):
      return (name, 1)
  ("", -1)

proc makeJsErrorValue*(rt: Runtime, name, msg: string): Value =
  let ctorVal = errorCtorValue(rt, name)
  let nameVal = hostStringValue(rt, name)
  discard pushRoot(rt, nameVal)
  let msgVal = hostStringValue(rt, msg)
  discard pushRoot(rt, msgVal)
  let ctorObj = if isEmpty(ctorVal): newObjectValue(rt) else: ctorVal
  if isEmpty(ctorVal):
    discard pushRoot(rt, ctorObj)
  let nameKey = internKeyZ(rt, "name".cstring)
  let msgKey = internKeyZ(rt, "message".cstring)
  let ctorKey = internKeyZ(rt, "constructor".cstring)
  if isEmpty(ctorVal):
    discard objectAddProperty(rt, ctorObj, nameKey, nameVal)
  let obj = newObjectValue(rt)
  discard pushRoot(rt, obj)
  discard objectAddProperty(rt, obj, nameKey, nameVal)
  discard objectAddProperty(rt, obj, msgKey, msgVal)
  discard objectAddProperty(rt, obj, ctorKey, ctorObj)
  discard popRoot(rt)
  if isEmpty(ctorVal):
    discard popRoot(rt)
  discard popRoot(rt)
  discard popRoot(rt)
  obj

var throwLocs* {.threadvar.}:
  Table[tuple[rt, val: uint64], tuple[path: string, ln, col: int]]
  ## Source locations captured when engine-raised errors are minted
  ## (`throwJsError`), keyed by (runtime, error cell bits). Read by
  ## the module loader when formatting an uncaught throw so the
  ## report can carry Node-style source context; invisible to JS.
  ## Cleared at run start (threadvar: worker threads stay separate).

proc clearThrowLocs*() =
  if throwLocs.len > 0:
    throwLocs.clear()

proc recordThrowLoc*(rt: Runtime, v: Value, path: string, ln, col: int) =
  ## Remember the source location an engine-raised error came from.
  if rt == nil or ln <= 0 or isEmpty(v):
    return
  throwLocs[(cast[uint64](cast[pointer](rt)), bitsOf(v))] = (path, ln, col)

proc recordThrowLocAt*(rt: Runtime, ctxPtr: pointer, pc: int, v: Value) =
  ## Record `v`'s location from an execution context at instruction
  ## `pc` (the extension hook knows the exact site; host threads may
  ## only have the context's current pc).
  if ctxPtr == nil:
    return
  let (ln, col) = contextLocAt(ctxPtr, pc)
  if ln > 0:
    recordThrowLoc(rt, v, contextSourcePath(ctxPtr), ln, col)

proc recordCurrentThrowLoc*(rt: Runtime, v: Value) =
  ## Record `v`'s location from the innermost active context, if any.
  if rt == nil:
    return
  let ctx = currentExecContext(rt)
  if ctx != nil:
    recordThrowLocAt(rt, ctx, contextPc(ctx), v)

proc throwLocOf*(rt: Runtime, v: Value):
    tuple[path: string, ln, col: int, found: bool] =
  ## The captured source location for an engine-raised error value.
  if rt == nil or isEmpty(v):
    return ("", 0, 0, false)
  let key = (cast[uint64](cast[pointer](rt)), bitsOf(v))
  if key in throwLocs:
    let loc = throwLocs[key]
    return (loc.path, loc.ln, loc.col, true)
  ("", 0, 0, false)

proc throwJsError*(rt: Runtime, outValue: ptr Value, name, msg: string): cint =
  outValue[] = makeJsErrorValue(rt, name, msg)
  recordCurrentThrowLoc(rt, outValue[])
  hostCallThrow

proc jsBigIntBinary*(rt: Runtime, proto: Value, op: OpcodeId, a, b: Value,
    outValue: ptr Value): cint =
  ## BigInt binary dispatch for the adapter's arithmetic/bitwise cases.
  ## Returns 0 when neither operand is BigInt (caller falls back to the
  ## generic conversion), 1 with the minted result in `outValue`, or
  ## hostCallThrow with a JS error value for mixing/zero errors.
  let (aFound, aDec) = bigIntDecOf(rt, a)
  let (bFound, bDec) = bigIntDecOf(rt, b)
  if not aFound and not bFound:
    return 0
  if op == opUShr:
    return throwJsError(rt, outValue, "TypeError",
      "BigInt does not support unsigned right shift")
  if not aFound or not bFound:
    return throwJsError(rt, outValue, "TypeError",
      "Cannot mix BigInt and other types, use explicit conversions")
  let x = initBigInt(aDec)
  let y = initBigInt(bDec)
  let zero = initBigInt(0'i64)
  let mint = proc (dec: string): Value {.closure.} =
    newBigIntValue(rt, dec, proto)
  case op
  of opAddNumber:
    outValue[] = mint(toString(x + y))
  of opSubNumber:
    outValue[] = mint(toString(x - y))
  of opMulNumber:
    outValue[] = mint(toString(x * y))
  of opDivNumber, opModNumber:
    if y == zero:
      return throwJsError(rt, outValue, "RangeError", "Division by zero")
    # JS division truncates toward zero (vendored `divmodTrunc`).
    let (tq, tr) = divmodTrunc(x, y)
    if op == opDivNumber:
      outValue[] = mint(toString(tq))
    else:
      outValue[] = mint(toString(tr))
  of opBitAnd:
    outValue[] = mint(toString(x and y))
  of opBitOr:
    outValue[] = mint(toString(x or y))
  of opBitXor:
    outValue[] = mint(toString(x xor y))
  of opShl, opShr:
    let cnt = toInt[int64](y)
    if cnt.isNone:
      # Astronomical counts: right shift saturates to zero or -1 by
      # sign; left shift is rejected rather than allocating forever.
      if op == opShr:
        outValue[] = mint(if x < zero: "-1" else: "0")
        return 1
      return throwJsError(rt, outValue, "RangeError",
        "BigInt shift count too large")
    if cnt.get < 0:
      return throwJsError(rt, outValue, "RangeError",
        "BigInt shift count cannot be negative")
    if op == opShl:
      if cnt.get > 10_000_000:
        return throwJsError(rt, outValue, "RangeError",
          "BigInt shift count too large")
      outValue[] = mint(toString(x shl int(cnt.get)))
    else:
      outValue[] = mint(toString(x shr int(cnt.get)))
  else:
    return 0
  1

proc jsBigIntUnary*(rt: Runtime, proto: Value, op: OpcodeId, a: Value,
    outValue: ptr Value): cint =
  ## BigInt unary dispatch (`-x`, `~x`); 0 = not BigInt, fall back.
  let (foundBig, decBig) = bigIntDecOf(rt, a)
  if not foundBig:
    return 0
  let x = initBigInt(decBig)
  let mint = proc (dec: string): Value {.closure.} =
    newBigIntValue(rt, dec, proto)
  case op
  of opNegNumber:
    outValue[] = mint(toString(-x))
  of opBitNot:
    outValue[] = mint(toString(not x))
  else:
    return 0
  1

proc jsBigIntPow*(rt: Runtime, proto: Value, a, b: Value,
    outValue: ptr Value): cint =
  ## `a ** b` for BigInt operands; same return protocol as jsBigIntBinary.
  let (aFound, aDec) = bigIntDecOf(rt, a)
  let (bFound, bDec) = bigIntDecOf(rt, b)
  if not aFound and not bFound:
    return 0
  if not aFound or not bFound:
    return throwJsError(rt, outValue, "TypeError",
      "Cannot mix BigInt and other types, use explicit conversions")
  let exp = toInt[int64](initBigInt(bDec))
  if exp.isNone or exp.get < 0:
    return throwJsError(rt, outValue, "RangeError",
      "Exponent must be positive")
  if exp.get > 10_000_000:
    return throwJsError(rt, outValue, "RangeError", "Exponent too large")
  outValue[] = newBigIntValue(rt,
    toString(pow(initBigInt(aDec), Natural(exp.get))), proto)
  1

proc bigIntCompareOperand*(rt: Runtime, v: Value):
    tuple[ok: bool, x: BigInt, fx: float64, isFloat: bool] =
  ## Comparison operand conversion: BigInt passes through, integral
  ## in-int64-range numbers convert exactly, other numbers ride the
  ## float path, strings parse per StringToBigInt, bools become 0/1.
  ## `ok` is false for incomparable operands (NaN, infinities,
  ## unparseable strings, objects): relational results are all false.
  let (foundBig, decBig) = bigIntDecOf(rt, v)
  if foundBig:
    return (true, initBigInt(decBig), 0.0, false)
  if isBool(v):
    return (true, initBigInt(if asBool(v): 1'i64 else: 0'i64), 0.0, false)
  if isNumber(v):
    let f = asNumber(v)
    if f != f or f == Inf or f == -Inf:
      return (false, initBigInt(0'i64), 0.0, false)
    if f == trunc(f) and f >= -9223372036854775808.0 and
        f < 9223372036854775808.0:
      return (true, initBigInt(int64(f)), 0.0, false)
    return (true, initBigInt(0'i64), f, true)
  if isCell(v) and kindOfCell(v) == cellString:
    let (okParse, decStr) = parseBigIntText(asString(rt, v))
    if okParse:
      return (true, initBigInt(decStr), 0.0, false)
  (false, initBigInt(0'i64), 0.0, false)

proc jsBigIntCompare*(rt: Runtime, a, b: Value):
    tuple[handled: bool, cmp: int, unordered: bool] =
  ## Relational comparison when either operand is BigInt. Mixed
  ## non-integral/huge numbers compare by float value (documented
  ## precision caveat for huge mixed comparisons).
  let (aFound, _) = bigIntDecOf(rt, a)
  let (bFound, _) = bigIntDecOf(rt, b)
  if not aFound and not bFound:
    return (false, 0, false)
  let oa = bigIntCompareOperand(rt, a)
  let ob = bigIntCompareOperand(rt, b)
  if not oa.ok or not ob.ok:
    return (true, 0, true)
  if oa.isFloat or ob.isFloat:
    let fa = if oa.isFloat: oa.fx else: jsToNumberWithBigInt(rt, a)
    let fb = if ob.isFloat: ob.fx else: jsToNumberWithBigInt(rt, b)
    return (true, if fa < fb: -1 elif fa > fb: 1 else: 0, false)
  (true, if oa.x < ob.x: -1 elif ob.x < oa.x: 1 else: 0, false)

proc jsBigIntLooseEq*(rt: Runtime, a, b: Value):
    tuple[handled: bool, eq: bool] =
  ## Loose equality with a BigInt operand: mathematical comparison
  ## against numbers, StringToBigInt against strings, false against
  ## null/undefined/objects. Unordered comparisons are unequal.
  let (handled, cmp, unordered) = jsBigIntCompare(rt, a, b)
  (handled, handled and not unordered and cmp == 0)

proc jsBigIntStrictEq*(rt: Runtime, a, b: Value):
    tuple[handled: bool, eq: bool] =
  ## Strict equality with a BigInt operand: both sides BigInt compare
  ## by canonical decimal value; cross-type is false.
  let (aFound, aDec) = bigIntDecOf(rt, a)
  let (bFound, bDec) = bigIntDecOf(rt, b)
  if not aFound and not bFound:
    return (false, false)
  (true, aFound and bFound and aDec == bDec)

proc keyString*(rt: Runtime, key: KeyId): string =
  let n = keyLength(rt, key)
  result = newString(n)
  for i in 0 ..< n:
    result[i] = keyByteAt(rt, key, i)

proc ownObjectEntries*(rt: Runtime, obj: Value,
    invokeAccessors: bool = false,
    throwOut: ptr Value = nil): seq[(string, Value)] =
  ## Own enumerable property pairs in shape order. Hidden slots
  ## (shape kind bit 1, the JS non-enumerable attribute) are
  ## skipped. Accessor slots: with `invokeAccessors` the getter runs
  ## (values/entries/assign/spread/JSON semantics), without it the
  ## raw descriptor cell rides along as a placeholder that key-only
  ## callers must not read as a value. A throwing getter writes the
  ## thrown value to `throwOut` (when given) and stops enumeration
  ## at the entries collected so far; without `throwOut` it yields
  ## undefined for that slot (JSON path deviation: its converter
  ## has no throw channel for the thrown value itself).
  result = @[]
  if not (isCell(obj) and kindOfCell(obj) == cellObject):
    return
  let shapeId = objectShapeId(obj)
  let n = min(shapeKeyCount(rt, shapeId), objectSlotCount(obj))
  for i in 0 ..< n:
    let kind = shapeSlotKind(rt, shapeId, i)
    if (kind and 2) != 0:
      continue
    var v = objectGet(obj, i)
    if invokeAccessors and ((kind and 1) != 0 or
        (isCell(v) and kindOfCell(v) == cellAccessor)):
      let desc = objectAccessorOwn(rt, obj, shapeKeyAt(rt, shapeId, i))
      if desc.code == 2 and not isUndefined(desc.get) and
          not isEmpty(desc.get):
        let (res, st) = callFunction(rt, desc.get, @[], obj)
        if st == runUncaughtThrow and throwOut != nil:
          throwOut[] = res
          return result
        v = if isRunOk(st): res else: undefinedValue()
      else:
        v = undefinedValue()
    if isEmpty(v) or isDeleted(v) or isUndefined(v):
      continue
    result.add((keyString(rt, shapeKeyAt(rt, shapeId, i)), v))

proc propertyEntries*(rt: Runtime, src: Value,
    invokeAccessors: bool = false,
    throwOut: ptr Value = nil): seq[(string, Value)] =
  result = @[]
  if not isCell(src):
    return
  case kindOfCell(src)
  of cellObject:
    result = ownObjectEntries(rt, src, invokeAccessors, throwOut)
  of cellArray:
    for i in 0 ..< arrayLength(src):
      let v = arrayGet(src, i)
      if not isEmpty(v) and not isDeleted(v):
        result.add(($i, v))
  of cellString:
    let flat = flattenString(rt, src)
    let n = stringLength(flat)
    for i in 0 ..< n:
      result.add(($i, stringChar(rt, stringUnitAt(flat, i))))
  of cellUint8Array:
    for i in 0 ..< bytesLength(src):
      result.add(($i, int32Value(int32(bytesGet(src, i)))))
  else:
    discard

proc stringUnitsOf*(rt: Runtime, v: Value): seq[int32] =
  let flat = flattenString(rt, v)
  let n = stringLength(flat)
  result = newSeq[int32](n)
  for i in 0 ..< n:
    result[i] = stringUnitAt(flat, i)

proc appendUtf8(s: var string, cp: int32) =
  if cp < 0x80:
    s.add(chr(cp))
  elif cp < 0x800:
    s.add(chr(0xC0 or (cp shr 6)))
    s.add(chr(0x80 or (cp and 0x3F)))
  elif cp < 0x10000:
    s.add(chr(0xE0 or (cp shr 12)))
    s.add(chr(0x80 or ((cp shr 6) and 0x3F)))
    s.add(chr(0x80 or (cp and 0x3F)))
  else:
    s.add(chr(0xF0 or (cp shr 18)))
    s.add(chr(0x80 or ((cp shr 12) and 0x3F)))
    s.add(chr(0x80 or ((cp shr 6) and 0x3F)))
    s.add(chr(0x80 or (cp and 0x3F)))

proc stringToWtf8*(rt: Runtime, v: Value): string =
  ## UTF-8 encoding of a JS string's code units where lone
  ## surrogates encode as their 3-byte CESU-8 form instead of
  ## U+FFFD, so JSON serialization can escape them (`\uXXXX`)
  ## like JS. Valid surrogate pairs encode as one code point.
  let units = stringUnitsOf(rt, v)
  result = newStringOfCap(units.len * 2)
  var i = 0
  while i < units.len:
    let u = units[i]
    if u >= 0xD800 and u <= 0xDBFF and i + 1 < units.len and
        units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF:
      result.appendUtf8(0x10000 + ((u - 0xD800) shl 10) +
        (units[i + 1] - 0xDC00))
      i += 2
    else:
      result.appendUtf8(u)
      inc i

proc stringFromUnits*(rt: Runtime, units: openArray[int32]): Value =
  if units.len == 0:
    return hostStringValue(rt, "")
  var u16 = newSeq[uint16](units.len)
  for i, u in units:
    u16[i] = uint16(uint32(u) and 0xFFFF'u32)
  newStringUtf16(rt, cast[ptr UncheckedArray[uint16]](addr u16[0]), u16.len)

proc resolveSliceIndex*(i, n: int): int =
  if i < 0:
    max(0, n + i)
  else:
    min(i, n)

proc parseIndexKey*(key: string): int =
  if key.len == 0:
    return -1
  if key.len > 1 and key[0] == '0':
    return -1
  var n: int64 = 0
  for c in key:
    if c < '0' or c > '9':
      return -1
    n = n * 10 + int64(ord(c) - ord('0'))
    if n > int64(high(int32)):
      return -1
  int(n)

proc setPropValue*(rt: Runtime, obj: Value, key: string, val: Value) =
  let k = internKeyZ(rt, key.cstring)
  discard objectAddProperty(rt, obj, k, val)

proc valueToJsonNode*(rt: Runtime, v: Value, stack: var seq[uint64],
    depth: int, throwOut: ptr Value = nil): JsonNode =
  ## JSON conversion; a throwing getter writes the thrown value to
  ## `throwOut` (when given) and stops (nil node), so callers with
  ## an exception channel surface the real throw like JS.
  if depth > 512:
    raise newException(CatchableError, "maximum nesting depth exceeded")
  if isBigIntValue(rt, v):
    raise newException(CatchableError,
      "Do not know how to serialize a BigInt")
  if isEmpty(v) or isUndefined(v):
    return nil
  if isNull(v):
    return newJNull()
  if isBool(v):
    return newJBool(asBool(v))
  if isInt32(v):
    return newJInt(int64(asInt32(v)))
  if isDouble(v):
    let d = asDouble(v)
    if d != d or d == Inf or d == -Inf:
      return newJNull()
    if d == trunc(d) and abs(d) <= 9007199254740991.0:
      return newJInt(int64(d))
    return newJFloat(d)
  if isCell(v) and kindOfCell(v) == cellString:
    return newJString(stringToWtf8(rt, v))
  if isCell(v) and kindOfCell(v) == cellArray:
    let id = uint64(v)
    if id in stack:
      raise newException(CatchableError, "Converting circular structure to JSON")
    stack.add(id)
    result = newJArray()
    for i in 0 ..< arrayLength(v):
      let node = valueToJsonNode(rt, arrayGet(v, i), stack, depth + 1,
        throwOut)
      if throwOut != nil and not isEmpty(throwOut[]):
        discard stack.pop()
        return nil
      if node == nil:
        result.add(newJNull())
      else:
        result.add(node)
    discard stack.pop()
    return
  if isDataViewValue(v) or isRegExpValue(v):
    return newJObject()
  if isBytesValue(v):
    result = newJObject()
    for i in 0 ..< bytesLength(v):
      result[$i] = newJInt(int64(bytesGet(v, i)))
    return
  if isArrayBufferValue(v):
    return newJObject()
  if isCell(v) and kindOfCell(v) == cellObject:
    let id = uint64(v)
    if id in stack:
      raise newException(CatchableError, "Converting circular structure to JSON")
    stack.add(id)
    result = newJObject()
    for entry in ownObjectEntries(rt, v, true, throwOut):
      if throwOut != nil and not isEmpty(throwOut[]):
        discard stack.pop()
        return nil
      let node = valueToJsonNode(rt, entry[1], stack, depth + 1,
        throwOut)
      if throwOut != nil and not isEmpty(throwOut[]):
        discard stack.pop()
        return nil
      if node != nil:
        result[entry[0]] = node
    discard stack.pop()
    return
  nil

proc jsonNodeToValue*(rt: Runtime, n: JsonNode): Value =
  if n == nil or n.kind == JNull:
    return nullValue()
  case n.kind
  of JNull:
    nullValue()
  of JBool:
    boolValue(n.bval)
  of JInt:
    if n.num >= int64(low(int32)) and n.num <= int64(high(int32)):
      int32Value(int32(n.num))
    else:
      doubleValue(float64(n.num))
  of JFloat:
    doubleValue(n.fnum)
  of JString:
    hostStringValue(rt, n.str)
  of JArray:
    let arr = newArrayValue(rt, n.elems.len)
    discard pushRoot(rt, arr)
    for item in n.elems:
      let iv = jsonNodeToValue(rt, item)
      discard pushRoot(rt, iv)
      arrayPush(arr, iv)
      discard popRoot(rt)
    discard popRoot(rt)
    arr
  of JObject:
    let obj = newObjectValue(rt)
    discard pushRoot(rt, obj)
    for k, item in n.pairs:
      let iv = jsonNodeToValue(rt, item)
      discard pushRoot(rt, iv)
      let key = internKeyZ(rt, k.cstring)
      discard objectAddProperty(rt, obj, key, iv)
      discard popRoot(rt)
    discard popRoot(rt)
    obj

proc valueStringArg*(rt: Runtime, v: Value): string =
  if isStringCellValue(v):
    asString(rt, v)
  else:
    jsDisplayString(rt, v)

proc indexInArray*(rt: Runtime, arr, needle: Value, startIdx: int,
    backwards: bool): int =
  discard rt
  let n = arrayLength(arr)
  if backwards:
    var i = if startIdx < 0: n - 1 else: min(startIdx, n - 1)
    while i >= 0:
      if jsStrictEqValue(arrayGet(arr, i), needle):
        return i
      dec i
  else:
    var i = max(0, startIdx)
    while i < n:
      if jsStrictEqValue(arrayGet(arr, i), needle):
        return i
      inc i
  -1

proc findInString*(hay, needle: string, start: int, backwards: bool): int =
  if needle.len == 0:
    if backwards:
      return clamp(start, 0, hay.len)
    return clamp(start, 0, hay.len)
  if backwards:
    var i = min(start, hay.len - needle.len)
    while i >= 0:
      if hay[i ..< i + needle.len] == needle:
        return i
      dec i
  else:
    var i = max(0, start)
    while i + needle.len <= hay.len:
      if hay[i ..< i + needle.len] == needle:
        return i
      inc i
  -1

proc makeError*(rt: Runtime, name, msg: string): Value =
  makeJsErrorValue(rt, name, msg)

proc rootAsyncValue*(p: ProcessState, rt: Runtime, v: Value)

proc ensureFnProps(p: ProcessState) =
  if not p.fnPropsReady:
    p.fnProps = initTable[string, Value]()
    p.fnPropsReady = true

proc fnPropKey(fn: Value, key: string): string {.inline.} =
  $bitsOf(fn) & "\0" & key

proc fnPropGet*(p: ProcessState, fn: Value,
    key: string): tuple[found: bool, v: Value] =
  ## Function-cell property read (see `ProcessState.fnProps`).
  if p == nil or not p.fnPropsReady:
    return (false, emptyValue())
  let k = fnPropKey(fn, key)
  if p.fnProps.hasKey(k):
    (true, p.fnProps[k])
  else:
    (false, emptyValue())

proc fnPropSet*(p: ProcessState, rt: Runtime, fn: Value, key: string,
    v: Value) =
  ## Function-cell property write; the value is rooted for the run.
  if p == nil:
    return
  ensureFnProps(p)
  p.fnProps[fnPropKey(fn, key)] = v
  if rt != nil and not isEmpty(v):
    rootAsyncValue(p, rt, v)

proc fnPropClear*(p: ProcessState, fn: Value, key: string): bool =
  ## Remove a function-cell data property (accessor conversion).
  if p == nil or not p.fnPropsReady:
    return false
  let k = fnPropKey(fn, key)
  if p.fnProps.hasKey(k):
    p.fnProps.del(k)
    true
  else:
    false

proc ensureFnAccessors(p: ProcessState) =
  if not p.fnAccessorsReady:
    p.fnAccessors = initTable[string, tuple[get: Value, set: Value]]()
    p.fnAccessorsReady = true

proc fnAccessorGet*(p: ProcessState, fn: Value,
    key: string): tuple[found: bool, get: Value, set: Value] =
  ## Function-cell accessor descriptor read.
  if p == nil or not p.fnAccessorsReady:
    return (false, emptyValue(), emptyValue())
  let k = fnPropKey(fn, key)
  if p.fnAccessors.hasKey(k):
    let d = p.fnAccessors[k]
    (true, d.get, d.set)
  else:
    (false, emptyValue(), emptyValue())

proc fnAccessorSet*(p: ProcessState, rt: Runtime, fn: Value, key: string,
    getter: Value, setter: Value) =
  ## Function-cell accessor write; sides rooted for the run.
  if p == nil:
    return
  ensureFnAccessors(p)
  p.fnAccessors[fnPropKey(fn, key)] = (getter, setter)
  if rt != nil:
    if not isEmpty(getter):
      rootAsyncValue(p, rt, getter)
    if not isEmpty(setter):
      rootAsyncValue(p, rt, setter)

proc fnAccessorClear*(p: ProcessState, fn: Value, key: string): bool =
  ## Remove a function-cell accessor (data conversion).
  if p == nil or not p.fnAccessorsReady:
    return false
  let k = fnPropKey(fn, key)
  if p.fnAccessors.hasKey(k):
    p.fnAccessors.del(k)
    true
  else:
    false

proc fnPrototype*(p: ProcessState, rt: Runtime, fn: Value,
    create: bool): Value =
  ## The function's `.prototype` object from the side table,
  ## auto-created on request (JS functions always have one);
  ## undefined when absent and not created.
  let (found, v) = fnPropGet(p, fn, "prototype")
  if found:
    return v
  if not create or p == nil or rt == nil:
    return undefinedValue()
  let obj = newObjectValue(rt)
  discard pushRoot(rt, obj)
  # JS installs a `constructor` backref on the prototype object;
  # without it instances read `.constructor` as undefined (which
  # breaks e.g. assert.throws identity checks on user errors).
  setProp(rt, obj, "constructor", fn)
  discard popRoot(rt)
  fnPropSet(p, rt, fn, "prototype", obj)
  obj

proc arrPropGet*(p: ProcessState, arr: Value,
    key: string): tuple[found: bool, v: Value] =
  ## Array-cell expando read (see `ProcessState.arrProps`).
  if p == nil or not p.arrPropsReady:
    return (false, emptyValue())
  let k = $bitsOf(arr) & "\0" & key
  if p.arrProps.hasKey(k):
    (true, p.arrProps[k])
  else:
    (false, emptyValue())

proc arrPropSet*(p: ProcessState, rt: Runtime, arr: Value, key: string,
    v: Value) =
  ## Array-cell expando write; the value is rooted for the run.
  if p == nil:
    return
  if not p.arrPropsReady:
    p.arrProps = initTable[string, Value]()
    p.arrPropsReady = true
  p.arrProps[$bitsOf(arr) & "\0" & key] = v
  if rt != nil and not isEmpty(v):
    rootAsyncValue(p, rt, v)

proc arrPropClear*(p: ProcessState, arr: Value, key: string): bool =
  ## Remove an array-cell expando (accessor conversion).
  if p == nil or not p.arrPropsReady:
    return false
  let k = $bitsOf(arr) & "\0" & key
  if p.arrProps.hasKey(k):
    p.arrProps.del(k)
    true
  else:
    false

proc ensureArrAccessors(p: ProcessState) =
  if not p.arrAccessorsReady:
    p.arrAccessors = initTable[string, tuple[get: Value, set: Value]]()
    p.arrAccessorsReady = true

proc arrAccessorGet*(p: ProcessState, arr: Value,
    key: string): tuple[found: bool, get: Value, set: Value] =
  ## Array-cell accessor descriptor read.
  if p == nil or not p.arrAccessorsReady:
    return (false, emptyValue(), emptyValue())
  let k = $bitsOf(arr) & "\0" & key
  if p.arrAccessors.hasKey(k):
    let d = p.arrAccessors[k]
    (true, d.get, d.set)
  else:
    (false, emptyValue(), emptyValue())

proc arrAccessorSet*(p: ProcessState, rt: Runtime, arr: Value, key: string,
    getter: Value, setter: Value) =
  ## Array-cell accessor write; sides rooted for the run.
  if p == nil:
    return
  ensureArrAccessors(p)
  p.arrAccessors[$bitsOf(arr) & "\0" & key] = (getter, setter)
  if rt != nil:
    if not isEmpty(getter):
      rootAsyncValue(p, rt, getter)
    if not isEmpty(setter):
      rootAsyncValue(p, rt, setter)

proc arrAccessorClear*(p: ProcessState, arr: Value, key: string): bool =
  ## Remove an array-cell accessor (data conversion).
  if p == nil or not p.arrAccessorsReady:
    return false
  let k = $bitsOf(arr) & "\0" & key
  if p.arrAccessors.hasKey(k):
    p.arrAccessors.del(k)
    true
  else:
    false

proc throwError*(rt: Runtime, outValue: ptr Value, msg: string,
    name = "Error"): cint =
  outValue[] = makeError(rt, name, msg)
  hostCallThrow

proc throwTypeError*(rt: Runtime, outValue: ptr Value, msg: string): cint =
  throwError(rt, outValue, msg, "TypeError")

var monoStartThread {.threadvar.}: MonoTime
var monoStartSet {.threadvar.}: bool

proc monoMsNow*(): int64 =
  ## Monotonic milliseconds for timer scheduling (epoch = first call
  ## on this thread; only differences are used).
  if not monoStartSet:
    monoStartThread = getMonoTime()
    monoStartSet = true
  (getMonoTime() - monoStartThread).inMilliseconds

proc ensureTimerRoot*(p: ProcessState, rt: Runtime) =
  ## Lazily create + permanently root the timer holder array.
  if isEmpty(p.timerRoot):
    p.timerRoot = newArrayValue(rt, 0)
    discard pushRoot(rt, p.timerRoot)

proc scheduleTimer*(p: ProcessState, rt: Runtime, fn: Value,
    args: openArray[Value], delayMs: int64, isInterval: bool): int =
  ## Registers a timer due `delayMs` from now; returns its id.
  ## `fn`/`args` are kept alive via the rooted holder array.
  ensureTimerRoot(p, rt)
  inc p.nextTimerId
  let id = p.nextTimerId
  let entryArr = newArrayValue(rt, 2)
  discard pushRoot(rt, entryArr)
  let argsArr = newArrayValue(rt, args.len)
  discard pushRoot(rt, argsArr)
  arrayPush(entryArr, fn)
  for a in args:
    arrayPush(argsArr, a)
  arrayPush(entryArr, argsArr)
  arrayPush(p.timerRoot, entryArr)
  discard popRoot(rt)
  discard popRoot(rt)
  let interval = if isInterval: max(delayMs, 1'i64) else: 0'i64
  p.timers.add(JsTimer(id: id, dueMonoMs: monoMsNow() + delayMs,
    intervalMs: interval, fn: fn, args: @args, cancelled: false,
    loopId: 0, counted: true))
  inc p.pendingTimers
  id

proc findTimer*(p: ProcessState, id: int): int =
  ## Index of timer `id` in `p.timers`, or -1.
  for i, t in p.timers:
    if t.id == id:
      return i
  -1

proc maybeStopLoop*(p: ProcessState)

proc consumeTimerPending*(p: ProcessState, idx: int) =
  ## Drops one pending count for entry `idx` (idempotent) and stops
  ## the powpow loop when the last timer goes away.
  if idx >= 0 and idx < p.timers.len and p.timers[idx].counted:
    p.timers[idx].counted = false
    if p.pendingTimers > 0:
      dec p.pendingTimers
    maybeStopLoop(p)

proc cancelTimer*(p: ProcessState, id: int) =
  ## Marks a timer cancelled (unknown ids are no-ops). Powpow
  ## cancellation + pending bookkeeping live in the loader wrapper.
  for t in p.timers.mitems:
    if t.id == id:
      t.cancelled = true

proc maybeStopLoop*(p: ProcessState) =
  ## Stops the powpow loop once no timers, async handles, or queued
  ## microtasks remain.
  if p.loop != nil and p.pendingTimers <= 0 and p.pendingWork <= 0 and
      p.pendingMicrotasks <= 0:
    p.loop.stop()

proc decPendingWork*(p: ProcessState) =
  ## Drops one async-handle pending count (stops loop at zero).
  if p.pendingWork > 0:
    dec p.pendingWork
  maybeStopLoop(p)

proc rootAsyncValue*(p: ProcessState, rt: Runtime, v: Value) =
  ## Keeps an async callback/handle value alive for the run via the
  ## rooted holder array (same root as timer entries).
  ensureTimerRoot(p, rt)
  arrayPush(p.timerRoot, v)

proc fireJsCallback*(p: ProcessState, fn: Value, args: openArray[Value],
    thisValue: Value = emptyValue()) =
  ## Fires one async JS callback out-of-VM (powpow callbacks, watcher
  ## events). Throws are recorded (first wins) without stopping
  ## other work; infrastructure failures abort the drain via
  ## `timerRunError`. No-op when no executor is installed.
  if p.executor == nil or isEmpty(fn):
    return
  let (res, status) = p.executor(fn,
    if args.len > 0: cast[ptr UncheckedArray[Value]](addr args[0]) else: nil, int32(args.len), thisValue)
  if p.exitRequested:
    if p.loop != nil:
      p.loop.stop()
    return
  if status == runUncaughtThrow:
    if not p.hasAsyncThrown and not p.hasTimerThrown:
      p.hasAsyncThrown = true
      p.firstAsyncThrown = res
  elif not isRunOkOrSuspended(status):
    if p.timerRunError == 0:
      p.timerRunError = status
    if p.loop != nil:
      p.loop.stop()

proc callJsFunction*(rt: Runtime, fn: Value,
    args: openArray[Value], thisValue: Value = emptyValue(),
    maxSteps: int64 = 0,
    isNewTarget: bool = false): tuple[result: Value, status: int32] =
  ## Invoke a JS function value reentrantly from a host proc running
  ## on `rt` (backend `callFunctionValue` via the current-context
  ## threadvar). `args` beyond the callee's parameter count are
  ## dropped (JS semantics). On `runUncaughtThrow` the result holds
  ## the thrown value.
  callFunction(rt, fn, args, thisValue, maxSteps, isNewTarget)

proc callJsFunctionOrThrow*(rt: Runtime, fn: Value,
    args: openArray[Value], thisValue: Value = emptyValue()): Value =
  ## `callJsFunction` that raises `HostThrow` on an uncaught JS
  ## throw (adapter converts to a JS throw) and CatchableError on
  ## other run failures (adapter converts to Error).
  let (res, status) = callJsFunction(rt, fn, args, thisValue)
  if status == runUncaughtThrow:
    let e = new(HostThrow)
    e.value = res
    raise e
  if status == runSuspended:
    # Async JS callback: res is its (pending) promise; the parked
    # root was registered with the run's suspended-task table.
    return res
  if not isRunOk(status):
    raise newException(CatchableError,
      "callJsFunction: run status " & $status)
  res

proc addNativeProc*(ctx: NativeStdContext, name: string,
    params: seq[TempParamDef], impl: HostProcImpl): Sym {.discardable.} =
  ## Register a host proc on the native std module. The wrapper JS source
  ## calls it by `name`; codegen emits a direct host call.
  ctx.script.addProc(ctx.module, name, params, ttyAny, impl)

proc recordProviderArity*(ctx: NativeStdContext, fname: string,
    minA, maxA: int) =
  ## Record a bridge member's arity range (keyed moduleId/fname) so
  ## the loader can patch provider exports with direct host cells
  ## that enforce the same arity errors as the JS wrappers.
  if ctx.process == nil or ctx.module == nil:
    return
  ctx.process.providerArity[$ctx.module.id & "/" & fname] = (minA, maxA)

proc hostCellCall*(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Direct host-cell entry for a bridge provider function: enforces
  ## the wrapper's arity errors verbatim, then calls the impl.
  discard thisValue
  if ctx == nil or outValue == nil:
    return hostCallUnhandled
  let boxed = cast[HostCellBox](ctx)
  if boxed == nil or boxed.impl == nil:
    return hostCallUnhandled
  let n = int(argc)
  if n < boxed.minA or n > boxed.maxA:
    let expected = if boxed.minA == boxed.maxA: $boxed.minA
      else: $boxed.minA & "-" & $boxed.maxA
    let msg = if n < boxed.minA:
      boxed.fname & ": expected " & expected & " argument(s), got " & $n
    else:
      boxed.fname & ": expected " & expected &
        " argument(s), got more than " & $boxed.maxA
    outValue[] = makeJsErrorValue(rt, "TypeError", msg)
    return hostCallThrow
  boxed.impl(cast[pointer](rt), args, argc, outValue)
