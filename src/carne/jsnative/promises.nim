# Promise machinery for the vancode JS engine.
#
# JS-visible promises are plain objects built by a small internal
# factory module (compiled lazily by the loader); all state lives in
# host tables on `ProcessState`. Settlement queues reactions on the
# powpow loop's microtask queue, never inline, so continuations and
# parked VM resumes always run as microtasks on the loop thread -
# the same discipline as powpow/asyncio futures (`callSoon` wired to
# `Loop.nextTick`).
#
# Awaited operands register a `prResume` reaction: when the operand
# settles, the reaction resumes the parked exec context through the
# loader-installed `ProcessState.resumer` (backend `resumeSuspended`),
# delivering the value or unwinding the rejection into its handler
# stack. Async-function promises are minted and settled by the
# backend async hooks (see vancode_adapter), which land here.

import std/tables

import powpow/loop

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ./hostapi

proc isFunctionValue(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellFunction

proc ensureTables(p: ProcessState) =
  if p.nextPromiseId == 0:
    p.promises = initTable[int, PromiseEntry]()
    p.promiseByBits = initTable[uint64, int]()
    p.suspendedTasks = initTable[uint64, SuspendedTask]()
    p.yieldedValues = initTable[uint64, Value]()
    p.genByHandle = initTable[uint64, Value]()
    p.nextPromiseId = 1

proc callJsValue(p: ProcessState, rt: Runtime, fn: Value,
    args: seq[Value], thisValue: Value): tuple[result: Value,
    status: int32] =
  ## Calls a JS function from promise machinery, mid-run or between
  ## segments: reentrant `callFunctionValue` while a VM run is
  ## active on this thread, the loader executor otherwise. Async
  ## callees report their promise (status `runSuspended` when the
  ## first segment parked; the task is already registered).
  if isEmpty(fn) or p.executor == nil:
    return (emptyValue(), runError)
  if rt != nil and currentExecContext(rt) != nil:
    return callFunction(rt, fn, args, thisValue)
  p.executor(fn, if args.len > 0: cast[ptr UncheckedArray[Value]](addr args[0]) else: nil,
    int32(args.len), thisValue)

proc ensureLoopP(p: ProcessState): Loop =
  if p.loop == nil:
    p.loop = newLoop()
  p.loop

proc recordThrown(p: ProcessState, v: Value) =
  ## First-wins uncaught recording (same slot family as timers/IO).
  if not p.hasAsyncThrown and not p.hasTimerThrown:
    p.hasAsyncThrown = true
    p.firstAsyncThrown = v

proc noteInfra(p: ProcessState, status: int32) =
  ## Infrastructure run failure (not a JS throw): aborts the drain.
  if p.timerRunError == 0:
    p.timerRunError = status
  if p.loop != nil:
    p.loop.stop()

proc entryByValue*(p: ProcessState, v: Value): tuple[id: int, ok: bool] =
  ## Promise entry id for a JS promise object value.
  ensureTables(p)
  if isEmpty(v) or not isCell(v):
    return (0, false)
  let id = p.promiseByBits.getOrDefault(bitsOf(v), 0)
  (id, id != 0 and p.promises.hasKey(id))

proc isPromiseValue*(p: ProcessState, v: Value): bool {.inline.} =
  p.entryByValue(v).ok

proc createEntry(p: ProcessState, rt: Runtime): tuple[id: int,
    obj: Value] =
  ## One pending promise: host entry + factory-built JS object,
  ## bound by value bits and rooted for the run.
  ensureTables(p)
  let id = p.nextPromiseId
  inc p.nextPromiseId
  var obj = emptyValue()
  if p.makePromiseObject != nil:
    obj = p.makePromiseObject(rt, id)
  if isEmpty(obj):
    obj = newObjectValue(rt)
  let entry = PromiseEntry(id: id, state: psPending,
    value: emptyValue(), promiseValue: obj, reactions: @[],
    hadReaction: false)
  p.promises[id] = entry
  p.promiseByBits[bitsOf(obj)] = id
  rootAsyncValue(p, rt, obj)
  (id, obj)

proc execReaction(p: ProcessState, sourceId: int,
    state: PromiseStateKind, value: Value, reaction: PromiseReaction)

proc queueReaction(p: ProcessState, sourceId: int,
    state: PromiseStateKind, value: Value, reaction: PromiseReaction) =
  ## Schedules one reaction as a loop microtask. Every reaction
  ## execution goes through here so ordering matches JS microtask
  ## semantics relative to timers and IO turns.
  inc p.pendingMicrotasks
  let lp = ensureLoopP(p)
  lp.nextTick(proc() {.closure.} =
    if p.pendingMicrotasks > 0:
      dec p.pendingMicrotasks
    execReaction(p, sourceId, state, value, reaction)
    maybeStopLoop(p))

proc settleById(p: ProcessState, rt: Runtime, id: int,
    rejected: bool, v: Value) =
  ## Settles `id` (idempotent) and queues its reactions.
  ensureTables(p)
  if not p.promises.hasKey(id):
    return
  var entry = p.promises[id]
  if entry.state != psPending:
    return
  entry.state = if rejected: psRejected else: psFulfilled
  entry.value = v
  if rt != nil and not isEmpty(v):
    # The settled value is referenced only from this host table
    # until its reactions run; root it so a collection in between
    # cannot sweep it.
    rootAsyncValue(p, rt, v)
  let reactions = entry.reactions
  entry.reactions = @[]
  p.promises[id] = entry
  for r in reactions:
    queueReaction(p, id, entry.state, entry.value, r)

proc addReaction(p: ProcessState, rt: Runtime, sourceId: int,
    reaction: PromiseReaction) =
  ## Attaches a reaction; on an already-settled source it queues
  ## immediately (still as a microtask, never inline).
  ensureTables(p)
  if not p.promises.hasKey(sourceId):
    return
  var entry = p.promises[sourceId]
  entry.hadReaction = true
  if entry.state == psPending:
    entry.reactions.add(reaction)
    p.promises[sourceId] = entry
    return
  p.promises[sourceId] = entry
  queueReaction(p, sourceId, entry.state, entry.value, reaction)

proc thenableFn(rt: Runtime, v: Value): Value =
  ## The `then` method of a thenable (objects and functions), or an
  ## empty/undefined value when `v` is not thenable.
  if isObjectValue(v) or isFunctionValue(v):
    return getProp(rt, v, "then")
  undefinedValue()

proc invokeThenable(p: ProcessState, rt: Runtime, targetId: int,
    v: Value, thenFn: Value) =
  ## Drives a foreign thenable into the trampoline entry `targetId`
  ## by calling its `then` with internal resolver closures.
  if p.makePromiseResolvers == nil or p.executor == nil:
    settleById(p, rt, targetId, true,
      makeError(rt, "Error", "promise: thenable adoption unavailable"))
    return
  let (resolveFn, rejectFn) = p.makePromiseResolvers(rt, targetId)
  discard pushRoot(rt, resolveFn)
  discard pushRoot(rt, rejectFn)
  discard pushRoot(rt, thenFn)
  discard pushRoot(rt, v)
  let (res, status) = callJsValue(p, rt, thenFn,
    @[resolveFn, rejectFn], v)
  discard popRoot(rt)
  discard popRoot(rt)
  discard popRoot(rt)
  discard popRoot(rt)
  if status == runUncaughtThrow:
    settleById(p, rt, targetId, true, res)
  elif not isRunOkOrSuspended(status):
    noteInfra(p, status)
    settleById(p, rt, targetId, true,
      makeError(rt, "Error", "promise: thenable invocation failed"))

proc adoptInto(p: ProcessState, rt: Runtime, targetId: int, v: Value) =
  ## `Promise.resolve(targetId's promise, v)` core: host promises and
  ## thenables are adopted, everything else fulfills directly.
  let (srcId, isHost) = p.entryByValue(v)
  if isHost:
    if srcId == targetId:
      settleById(p, rt, targetId, true,
        makeError(rt, "TypeError",
          "Promise cannot resolve to itself"))
      return
    addReaction(p, rt, srcId,
      PromiseReaction(kind: prAdopt, derivedId: targetId))
    return
  let thenFn = thenableFn(rt, v)
  if isFunctionValue(thenFn):
    let (trampId, _) = createEntry(p, rt)
    addReaction(p, rt, trampId,
      PromiseReaction(kind: prAdopt, derivedId: targetId))
    invokeThenable(p, rt, trampId, v, thenFn)
    return
  settleById(p, rt, targetId, false, v)

proc buildArray(rt: Runtime, elems: openArray[Value]): Value =
  result = newArrayValue(rt, elems.len)
  discard pushRoot(rt, result)
  var roots = 0
  for e in elems:
    discard pushRoot(rt, e)
    inc roots
  for e in elems:
    arrayPush(result, e)
  for _ in 0 ..< roots:
    discard popRoot(rt)
  discard popRoot(rt)

proc buildStatusObject(rt: Runtime, rejected: bool, v: Value): Value =
  result = newObjectValue(rt)
  discard pushRoot(rt, result)
  discard pushRoot(rt, v)
  setProp(rt, result, "status",
    hostStringValue(rt, if rejected: "rejected" else: "fulfilled"))
  setProp(rt, result, if rejected: "reason" else: "value", v)
  discard popRoot(rt)
  discard popRoot(rt)

proc buildAggregateError(rt: Runtime, errors: openArray[Value]): Value =
  result = makeError(rt, "AggregateError", "All promises were rejected")
  discard pushRoot(rt, result)
  setProp(rt, result, "errors", buildArray(rt, errors))
  discard popRoot(rt)

proc doResume(p: ProcessState, rt: Runtime,
    reaction: PromiseReaction, state: PromiseStateKind, value: Value) =
  ## Resumes one parked async root with its awaited settlement.
  let handle = reaction.taskHandle
  if handle == 0:
    return
  ensureTables(p)
  if handle notin p.suspendedTasks:
    return # already resumed or torn down: double-resume is a no-op
  let task = p.suspendedTasks[handle]
  p.suspendedTasks.del(handle)
  if p.resumer == nil:
    noteInfra(p, runError)
    return
  discard pushRoot(rt, value)
  if not isEmpty(task.promise):
    discard pushRoot(rt, task.promise)
    let (res, status, newHandle) = p.resumer(handle,
      if state == psRejected: 1'i32 else: 0'i32, value)
    discard popRoot(rt)
    if status == runSuspended:
      # The onSuspended hook normally re-registered the task during
      # the segment; restore it defensively under its (same) handle.
      let key = if newHandle != 0: newHandle else: handle
      if key notin p.suspendedTasks:
        p.suspendedTasks[key] = SuspendedTask(
          promiseId: reaction.asyncPromiseId, promise: task.promise)
    elif not isRunOkOrThrow(status):
      noteInfra(p, status)
    if p.genResumeHook != nil:
      p.genResumeHook(p, rt, handle, res, status)
    discard res
  else:
    discard popRoot(rt)
    let (res, status, _) = p.resumer(handle,
      if state == psRejected: 1'i32 else: 0'i32, value)
    if status == runSuspended:
      recordThrown(p, makeError(rt, "Error",
        "vancode: await outside async function"))
    elif not isRunOkOrThrow(status):
      noteInfra(p, status)
    if p.genResumeHook != nil:
      p.genResumeHook(p, rt, handle, res, status)
    discard res

proc execReaction(p: ProcessState, sourceId: int,
    state: PromiseStateKind, value: Value, reaction: PromiseReaction) =
  discard sourceId
  let rt = p.rt
  if rt == nil:
    return
  let rejected = state == psRejected
  case reaction.kind
  of prThen:
    let handler = if rejected: reaction.onRejected
      else: reaction.onFulfilled
    if not isFunctionValue(handler) or p.executor == nil:
      settleById(p, rt, reaction.derivedId, rejected, value)
      return
    discard pushRoot(rt, value)
    let (res, status) = callJsValue(p, rt, handler, @[value],
      undefinedValue())
    discard popRoot(rt)
    if status == runUncaughtThrow:
      settleById(p, rt, reaction.derivedId, true, res)
    elif isRunOkOrSuspended(status):
      adoptInto(p, rt, reaction.derivedId, res)
    else:
      noteInfra(p, status)
      settleById(p, rt, reaction.derivedId, true,
        makeError(rt, "Error", "promise: handler invocation failed"))
  of prAdopt:
    settleById(p, rt, reaction.derivedId, rejected, value)
  of prResume:
    doResume(p, rt, reaction, state, value)
  of prAll:
    let st = reaction.allState
    if st == nil or st.done:
      return
    if rejected:
      st.done = true
      settleById(p, rt, reaction.derivedId, true, value)
      return
    st.results[reaction.index] = value
    dec st.remaining
    if st.remaining == 0:
      st.done = true
      settleById(p, rt, reaction.derivedId, false,
        buildArray(rt, st.results))
  of prRace:
    let st = reaction.allState
    if st == nil or st.done:
      return
    st.done = true
    settleById(p, rt, reaction.derivedId, rejected, value)
  of prAllSettled:
    let st = reaction.allState
    if st == nil or st.done:
      return
    st.results[reaction.index] = buildStatusObject(rt, rejected, value)
    st.rejectedFlags[reaction.index] = rejected
    dec st.remaining
    if st.remaining == 0:
      st.done = true
      settleById(p, rt, reaction.derivedId, false,
        buildArray(rt, st.results))
  of prAny:
    let st = reaction.allState
    if st == nil or st.done:
      return
    if not rejected:
      st.done = true
      settleById(p, rt, reaction.derivedId, false, value)
      return
    st.errors[reaction.index] = value
    dec st.anyRemaining
    if st.anyRemaining == 0:
      st.done = true
      settleById(p, rt, reaction.derivedId, true,
        buildAggregateError(rt, st.errors))

proc attachCombinatorElem(p: ProcessState, rt: Runtime, elem: Value,
    kind: ReactionKind, derivedId: int, index: int,
    st: PromiseAllState) =
  ## Subscribes one combinator input (host promise, thenable, or
  ## plain value via an already-settled temp entry) to the shared
  ## combinator bookkeeping.
  let reaction = PromiseReaction(kind: kind, derivedId: derivedId,
    index: index, allState: st)
  let (srcId, isHost) = p.entryByValue(elem)
  if isHost:
    addReaction(p, rt, srcId, reaction)
    return
  let thenFn = thenableFn(rt, elem)
  if isFunctionValue(thenFn):
    let (trampId, _) = createEntry(p, rt)
    addReaction(p, rt, trampId, reaction)
    invokeThenable(p, rt, trampId, elem, thenFn)
    return
  let (tmpId, _) = createEntry(p, rt)
  settleById(p, rt, tmpId, false, elem)
  addReaction(p, rt, tmpId, reaction)

proc combinatorImpl(p: ProcessState, rt: Runtime, arr: Value,
    kind: ReactionKind, name: string): Value =
  ## Promise.all/race/allSettled/any over an array (the only iterable
  ## this subset materializes; non-arrays reject with a TypeError).
  let (derivedId, obj) = createEntry(p, rt)
  if not isArrayValue(arr):
    settleById(p, rt, derivedId, true,
      makeError(rt, "TypeError",
        "Promise." & name & ": argument is not iterable"))
    return obj
  let n = arrayLength(arr)
  let st = PromiseAllState(remaining: n, anyRemaining: n,
    results: newSeq[Value](n), rejectedFlags: newSeq[bool](n),
    errors: newSeq[Value](n), done: false)
  discard pushRoot(rt, arr)
  for i in 0 ..< n:
    attachCombinatorElem(p, rt, arrayGet(arr, i), kind, derivedId, i, st)
  discard popRoot(rt)
  if n == 0:
    case kind
    of prAll, prAllSettled:
      settleById(p, rt, derivedId, false, buildArray(rt, []))
    of prAny:
      st.done = true
      settleById(p, rt, derivedId, true,
        buildAggregateError(rt, []))
    of prRace:
      discard # an empty race stays pending forever (spec)
    else:
      discard
  obj

# --- Public surface used by the adapter, loader, and providers -----

proc mintAsyncPromise*(p: ProcessState, rt: Runtime,
    outValue: ptr Value): cint =
  ## Backend `asyncMint` hook body: one pending promise per async
  ## call. Zero (loud `runError` in the VM) when the factory module
  ## is unavailable.
  if p == nil or rt == nil or p.makePromiseObject == nil:
    return 0
  let (_, obj) = createEntry(p, rt)
  outValue[] = obj
  1

proc settlePromise*(p: ProcessState, rt: Runtime, promise: Value,
    rejected: bool, v: Value) =
  ## Backend `asyncSettle` hook body and the provider-facing setter:
  ## resolves/rejects the promise object `promise` (no-op for values
  ## that are not tracked promises).
  if p == nil or rt == nil:
    return
  let (id, ok) = p.entryByValue(promise)
  if ok:
    settleById(p, rt, id, rejected, v)

proc registerSuspendedTask*(p: ProcessState, rt: Runtime,
    ctxPtr: pointer) =
  ## Backend `onSuspended` hook body: records the parked root under
  ## its pointer-bits handle so the matching `prResume` reaction can
  ## find it. Roots without a minted promise (await outside an async
  ## function; the parser rejects these) are kept for teardown and
  ## recorded loudly.
  if p == nil or ctxPtr == nil:
    return
  ensureTables(p)
  let handle = cast[uint64](ctxPtr)
  let promise = contextAsyncPromise(ctxPtr)
  if isEmpty(promise):
    p.suspendedTasks[handle] = SuspendedTask(promiseId: 0,
      promise: emptyValue())
    if rt != nil and handle notin p.yieldedValues:
      # Generator parks (jsOpYield) have no minted promise by design;
      # only true await-outside-async roots are loud here.
      recordThrown(p, makeError(rt, "Error",
        "vancode: await outside async function"))
    return
  let (id, _) = p.entryByValue(promise)
  p.suspendedTasks[handle] = SuspendedTask(promiseId: id,
    promise: promise)
  if rt != nil:
    rootAsyncValue(p, rt, promise)

proc awaitOperand*(p: ProcessState, rt: Runtime, ctxPtr: pointer,
    operand: Value, dstSlot: int32) =
  ## Adapter `jsOpAwait` body: registers the VM-resume reaction on
  ## the operand (host promise directly, foreign thenable through a
  ## trampoline, plain value through a settled temp entry), then
  ## parks the context. Resumption always happens later, as a
  ## microtask, even for already-settled operands (spec ordering).
  if p == nil or ctxPtr == nil:
    return
  ensureTables(p)
  let asyncPromise = contextAsyncPromise(ctxPtr)
  let (asyncId, _) = p.entryByValue(asyncPromise)
  let reaction = PromiseReaction(kind: prResume,
    taskHandle: cast[uint64](ctxPtr), asyncPromiseId: asyncId)
  let (srcId, isHost) = p.entryByValue(operand)
  if isHost:
    addReaction(p, rt, srcId, reaction)
  else:
    let thenFn = thenableFn(rt, operand)
    if isFunctionValue(thenFn):
      let (trampId, _) = createEntry(p, rt)
      addReaction(p, rt, trampId, reaction)
      invokeThenable(p, rt, trampId, operand, thenFn)
    else:
      let (tmpId, _) = createEntry(p, rt)
      settleById(p, rt, tmpId, false, operand)
      addReaction(p, rt, tmpId, reaction)
  discard suspendContext(ctxPtr, dstSlot)

proc yieldOperand*(p: ProcessState, rt: Runtime, ctxPtr: pointer,
    value: Value, dstSlot: int32) =
  ## Adapter `jsOpYield` body: park the yielded value for the
  ## synchronous generator driver, root it for the run, then suspend
  ## the context (resume delivers the sent value into `dstSlot`).
  if p == nil or ctxPtr == nil:
    return
  ensureTables(p)
  p.yieldedValues[cast[uint64](ctxPtr)] = value
  rootAsyncValue(p, rt, value)
  discard suspendContext(ctxPtr, dstSlot)

proc promiseResolve*(p: ProcessState, rt: Runtime, v: Value): Value =
  ## `Promise.resolve(v)` semantics.
  let (_, isHost) = p.entryByValue(v)
  if isHost:
    return v
  let (id, obj) = createEntry(p, rt)
  adoptInto(p, rt, id, v)
  obj

proc promiseReject*(p: ProcessState, rt: Runtime, v: Value): Value =
  ## `Promise.reject(v)` semantics.
  let (id, obj) = createEntry(p, rt)
  settleById(p, rt, id, true, v)
  obj

proc promiseNew*(p: ProcessState, rt: Runtime,
    executorFn: Value): Value =
  ## `new Promise(executor)` semantics (parser lowers `new` here).
  let (id, obj) = createEntry(p, rt)
  if not isFunctionValue(executorFn):
    settleById(p, rt, id, true,
      makeError(rt, "TypeError", "Promise resolver is not a function"))
    return obj
  if p.makePromiseResolvers == nil or p.executor == nil:
    settleById(p, rt, id, true,
      makeError(rt, "Error", "promise: executor unavailable"))
    return obj
  let (resolveFn, rejectFn) = p.makePromiseResolvers(rt, id)
  discard pushRoot(rt, resolveFn)
  discard pushRoot(rt, rejectFn)
  discard pushRoot(rt, executorFn)
  let (res, status) = callJsValue(p, rt, executorFn,
    @[resolveFn, rejectFn], undefinedValue())
  discard popRoot(rt)
  discard popRoot(rt)
  discard popRoot(rt)
  if status == runUncaughtThrow:
    settleById(p, rt, id, true, res)
  elif not isRunOkOrSuspended(status):
    noteInfra(p, status)
    settleById(p, rt, id, true,
      makeError(rt, "Error", "Promise executor failed"))
  # runSuspended (async executor): resolvers captured by the parked
  # frame settle this promise later; its own promise is ignored.
  obj

proc newPendingPromise*(p: ProcessState, rt: Runtime): Value =
  ## A fresh pending promise object (providers settle it later via
  ## `settlePromise`).
  let (_, obj) = createEntry(p, rt)
  obj

proc promiseDeferred*(p: ProcessState, rt: Runtime):
    tuple[obj: Value, resolve: Value, reject: Value] =
  ## A pending promise plus its resolver closures, for providers
  ## that settle from host events (timers, sockets, query workers).
  let (id, obj) = createEntry(p, rt)
  if p.makePromiseResolvers == nil:
    return (obj, emptyValue(), emptyValue())
  let (resolveFn, rejectFn) = p.makePromiseResolvers(rt, id)
  (obj, resolveFn, rejectFn)

proc trackTopLevel*(p: ProcessState, promise: Value) =
  ## Marks the entry-script top-level-await promise (handled for
  ## unhandled-rejection accounting; read back via `topLevelResult`).
  let (id, ok) = p.entryByValue(promise)
  if not ok:
    return
  p.topPromiseId = id
  var entry = p.promises[id]
  entry.hadReaction = true
  p.promises[id] = entry

proc topLevelResult*(p: ProcessState): tuple[tracked: bool,
    settled: bool, rejected: bool, value: Value] =
  ## Settlement snapshot of the top-level-await promise, if any.
  if p == nil or p.topPromiseId == 0 or
      not p.promises.hasKey(p.topPromiseId):
    return (false, false, false, emptyValue())
  let entry = p.promises[p.topPromiseId]
  (true, entry.state != psPending, entry.state == psRejected,
    entry.value)

# Unhandled rejections are silent, matching JavaScriptCore (the JSC
# runtime surfaces only provider-recorded uncaught errors and the
# entry completion promise, handled in the loader). Providers that
# need loud failures record them through `recordThrown` themselves.

proc destroySuspendedTasks*(p: ProcessState) =
  ## Teardown: releases every parked root still registered (async
  ## tasks abandoned at loop stop, e.g. forever-pending awaits).
  if p == nil or p.destroyer == nil:
    return
  ensureTables(p)
  for handle in p.suspendedTasks.keys:
    p.destroyer(handle)
  p.suspendedTasks.clear()

# --- Host procs for the factory module --------------------------------
# The factory JS (below) is the only JS that runs for promises; it
# calls these internal procs by module-global name. Impls are plain
# closures over the run's ProcessState (one per loader run).

proc idArg(args: ptr UncheckedArray[Value], argc: int32,
    idx: int): int =
  if args == nil or idx >= int(argc):
    return 0
  let v = args[idx]
  if isInt32(v):
    return int(asInt32(v))
  if isDouble(v):
    return int(asDouble(v))
  0

proc makePromiseHostProcs*(p: ProcessState): seq[tuple[name: string,
    impl: HostProcImpl]] =
  ## Internal procs declared on the factory module (and, for
  ## `__promiseNew`/`__promiseCtorObj`, on every user module).
  result = @[]

  result.add(("__promiseThen", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let id = idArg(args, argc, 0)
    let onF = if argc > 1 and args != nil: args[1] else: emptyValue()
    let onR = if argc > 2 and args != nil: args[2] else: emptyValue()
    let (derivedId, _) = createEntry(p, rt)
    addReaction(p, rt, id, PromiseReaction(kind: prThen,
      onFulfilled: onF, onRejected: onR,
      derivedId: derivedId))
    outValue[] = int32Value(int32(derivedId))
    hostCallHandled))

  result.add(("__promiseSettle", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let id = idArg(args, argc, 0)
    let v = if argc > 1 and args != nil: args[1] else: emptyValue()
    let rejected = idArg(args, argc, 2) != 0
    if rejected:
      settleById(p, rt, id, true, v)
    else:
      adoptInto(p, rt, id, v)
    outValue[] = undefinedValue()
    hostCallHandled))

  result.add(("__promiseResolve", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let v = if argc > 0 and args != nil: args[0] else: undefinedValue()
    outValue[] = promiseResolve(p, rt, v)
    hostCallHandled))

  result.add(("__promiseReject", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let v = if argc > 0 and args != nil: args[0] else: undefinedValue()
    outValue[] = promiseReject(p, rt, v)
    hostCallHandled))

  result.add(("__promiseAll", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let a = if argc > 0 and args != nil: args[0] else: emptyValue()
    outValue[] = combinatorImpl(p, rt, a, prAll, "all")
    hostCallHandled))

  result.add(("__promiseRace", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let a = if argc > 0 and args != nil: args[0] else: emptyValue()
    outValue[] = combinatorImpl(p, rt, a, prRace, "race")
    hostCallHandled))

  result.add(("__promiseAllSettled", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let a = if argc > 0 and args != nil: args[0] else: emptyValue()
    outValue[] = combinatorImpl(p, rt, a, prAllSettled, "allSettled")
    hostCallHandled))

  result.add(("__promiseAny", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let a = if argc > 0 and args != nil: args[0] else: emptyValue()
    outValue[] = combinatorImpl(p, rt, a, prAny, "any")
    hostCallHandled))

  result.add(("__promiseNew", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let exec = if argc > 0 and args != nil: args[0] else: emptyValue()
    outValue[] = promiseNew(p, rt, exec)
    hostCallHandled))

  result.add(("__promiseCtorObj", proc (rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint =
    discard args
    discard argc
    let rt = cast[Runtime](rtPtr)
    if isEmpty(p.promiseCtorObj):
      if p.makePromiseCtor != nil:
        p.promiseCtorObj = p.makePromiseCtor(rt)
      if isEmpty(p.promiseCtorObj):
        p.promiseCtorObj = newObjectValue(rt)
      rootAsyncValue(p, rt, p.promiseCtorObj)
    outValue[] = p.promiseCtorObj
    hostCallHandled))

const promiseFactorySource* = """
function __makePromise(id) {
  var p = {};
  p.then = function(onF, onR) {
    return __makePromise(__promiseThen(id, onF, onR));
  };
  p.catch = function(onR) {
    return p.then(undefined, onR);
  };
  p.finally = function(cb) {
    return p.then(function(v) {
      var r = cb();
      return __promiseResolve(r).then(function() { return v; });
    }, function(e) {
      var r = cb();
      return __promiseResolve(r).then(function() { throw e; });
    });
  };
  return p;
}
function __makeResolvers(id) {
  return [function(v) { __promiseSettle(id, v, 0); },
          function(e) { __promiseSettle(id, e, 1); }];
}
function __makeCtor() {
  var C = {};
  C.resolve = function(v) { return __promiseResolve(v); };
  C.reject = function(e) { return __promiseReject(e); };
  C.all = function(a) { return __promiseAll(a); };
  C.race = function(a) { return __promiseRace(a); };
  C.allSettled = function(a) { return __promiseAllSettled(a); };
  C.any = function(a) { return __promiseAny(a); };
  return C;
}
exports.__makePromise = __makePromise;
exports.__makeResolvers = __makeResolvers;
exports.__makeCtor = __makeCtor;
"""
