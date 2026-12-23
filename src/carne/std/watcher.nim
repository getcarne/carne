# Native std/watcher provider for the vancode JS engine.
#
# File watching via powpow fswatch, mirroring
# `src/carne/std/watcher.nim` (the JSC version) through the native
# bridge. watch holds the run's powpow loop alive until close;
# watchOnce blocks, pumping the same loop until the first event
# batch or timeout. Handles are JS objects built by the wrapper
# factory over internal host procs keyed by watcher id.

import std/[monotimes, tables, times]

import powpow/loop
import powpow/fswatch

import vancode/abi/value
import vancode/abi/instr
from vancode/frontend/symbols import paramDef, ttyAny, ttyFloat, ttyString
import vancode/ffi/client

import ../bridge

const
  WatchDefaultTimeoutMs = 10_000
  WatchSyncSliceMs = 25

type
  WatchSync = ref object
    done: bool
    events: seq[string]

  WatchEntry = object
    process: ProcessState
    watcher: FileWatcher
    id: int
    onEvent: Value
    sync: WatchSync
    closing: bool
    closed: bool

var watchers {.threadvar.}: Table[pointer, WatchEntry]
var nextWatchId {.threadvar.}: int

proc ensureLoop(p: ProcessState): Loop =
  if p.loop == nil:
    p.loop = newLoop()
  p.loop

proc isFunctionValue(v: Value): bool =
  isCell(v) and kindOfCell(v) == cellFunction

proc cleanupWatch(key: pointer) =
  if not watchers.hasKey(key):
    return
  var e = watchers[key]
  let p = e.process
  watchers.del(key)
  if not e.closed:
    e.closed = true
    decPendingWork(p)

proc findWatchById(id: int): pointer =
  for k, e in watchers.pairs:
    if e.id == id:
      return k
  nil

proc eventNames(events: set[FileSystemEvent]): seq[string] =
  result = @[]
  if fseModified in events: result.add("modified")
  if fseCreated in events: result.add("created")
  if fseDeleted in events: result.add("deleted")
  if fseRenamed in events: result.add("renamed")
  if fseAttrib in events: result.add("attrib")
  if fseLinkCount in events: result.add("linkCount")
  if fseRevoke in events: result.add("revoke")

proc watcherDispatched(key: pointer; events: set[FileSystemEvent]) =
  if key == nil or not watchers.hasKey(key):
    return
  var e = watchers[key]
  if e.closing:
    return
  let names = eventNames(events)
  if names.len == 0:
    return
  if e.sync != nil:
    e.sync.done = true
    e.sync.events = names
    watchers[key] = e
    return
  if not isFunctionValue(e.onEvent):
    return
  let p = e.process
  let rt = p.rt
  var vals: seq[HostValue] = @[]
  for n in names:
    vals.add(hvString(n))
  let arr = fromHostValue(rt, hvArray(vals))
  discard pushRoot(rt, arr)
  fireJsCallback(p, e.onEvent, @[arr])
  discard popRoot(rt)

bridge.init proc(module: bridge.Module) =
  exportObject:

    module.registerFn watcherWatch(path: string, onEvent: Value):
      ## watcher.watch(path, onEvent) -> {close(), path} info (internal)
      if not isFunctionValue(onEvent):
        return throwError(ctx, "watch: onEvent must be a function",
          exception)
      if path.len == 0:
        return throwError(ctx, "watch: path must not be empty", exception)
      let p = module.ctx.process
      let rt2 = ctx
      inc nextWatchId
      let id = nextWatchId
      proc cb(w: FileWatcher;
          events: set[FileSystemEvent]) {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          watcherDispatched(cast[pointer](w), events)
      var w: FileWatcher
      try:
        w = newFileWatcher(ensureLoop(p), path, cb)
      except CatchableError as e:
        return throwError(ctx, "watch: " & e.msg, exception)
      if w == nil:
        return throwError(ctx, "watch: could not watch " & path,
          exception)
      rootAsyncValue(p, rt2, onEvent)
      watchers[cast[pointer](w)] = WatchEntry(process: p, watcher: w,
        id: id, onEvent: onEvent, sync: nil, closing: false,
        closed: false)
      inc p.pendingWork
      var info = initOrderedTable[string, HostValue]()
      info["id"] = hvInt(int64(id))
      info["path"] = hvString(path)
      toJS(ctx, hvObject(info))

    module.registerFn watcherWatchOnce(path: string,
        timeoutMs: default(int64, WatchDefaultTimeoutMs)):
      ## watcher.watchOnce(path[, timeoutMs]) -> string[] (blocks)
      if path.len == 0:
        return throwError(ctx, "watchOnce: path must not be empty",
          exception)
      if timeoutMs <= 0:
        return throwError(ctx, "watchOnce: timeoutMs must be positive",
          exception)
      let p = module.ctx.process
      let st = WatchSync(done: false, events: @[])
      proc cb(w: FileWatcher;
          events: set[FileSystemEvent]) {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          watcherDispatched(cast[pointer](w), events)
      var w: FileWatcher
      try:
        w = newFileWatcher(ensureLoop(p), path, cb)
      except CatchableError as e:
        return throwError(ctx, "watchOnce: " & e.msg, exception)
      if w == nil:
        return throwError(ctx, "watchOnce: could not watch " & path,
          exception)
      let key = cast[pointer](w)
      watchers[key] = WatchEntry(process: p, watcher: w, id: 0,
        onEvent: emptyValue(), sync: st, closing: false, closed: false)
      inc p.pendingWork
      let lp = ensureLoop(p)
      let t0 = getMonoTime()
      while not st.done:
        if p.exitRequested:
          break
        let elapsed = int(inMilliseconds(getMonoTime() - t0))
        if elapsed >= timeoutMs:
          break
        lp.poll(min(WatchSyncSliceMs, int(timeoutMs) - elapsed))
      let got = st.events
      if watchers.hasKey(key):
        var e = watchers[key]
        e.closing = true
        watchers[key] = e
      cleanupWatch(key)
      try:
        w.close()
      except CatchableError:
        discard
      if got.len == 0:
        return throwError(ctx,
          "watchOnce: timed out after " & $timeoutMs & "ms", exception)
      var vals: seq[HostValue] = @[]
      for n in got:
        vals.add(hvString(n))
      toJS(ctx, hvArray(vals))

    module.registerFn watcherClose(id: int64):
      ## w.close(): final, idempotent.
      let key = findWatchById(int(id))
      if key == nil:
        return toJS(ctx, true)
      var e = watchers[key]
      e.closing = true
      watchers[key] = e
      let w = e.watcher
      cleanupWatch(key)
      try:
        w.close()
      except CatchableError:
        discard
      toJS(ctx, true)

  # Watch handles are JS objects (closures over the watcher id);
  # watch/watchOnce keep their JSC names, the handle factory and
  # close proc stay internal.
  module.addWrapperLine("""
function __watchHandle(info) {
  const id = info.id;
  return {
    path: info.path,
    close: function() { return __native_watcherClose(id); }
  };
}
exports.watch = function(path, onEvent) { return __watchHandle(__native_watcherWatch(path, onEvent)); };
exports.watchOnce = function(path, timeoutMs) { return __native_watcherWatchOnce(path, timeoutMs); };
""")
  for internal in ["watcherWatch", "watcherClose", "watcherWatchOnce"]:
    module.addWrapperLine("delete exports." & internal & ";\n")
