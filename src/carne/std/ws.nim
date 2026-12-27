# Native std/ws provider for the vancode JS engine.
#
# WebSocket client + server via powpow, mirroring
# `src/carne/std/ws.nim` (the JSC version) through the native
# bridge. connect() returns a real Promise for the handle (settled
# on open/pre-open failure like the JSC version); connectSync blocks
# on the loop and throws on failure. Deviations (documented):
#   - Handshake failures with a promise reject carrying
#     "connect: ..." like JSC; the run's uncaught error is recorded
#     only when there is no promise and no onError (JSC rule).
#   - wss:// serving is out of scope (like JSC v1); wss:// clients
#     use a per-run shared TLS context with system CAs.
# Handles are JS objects built by the wrapper factory over
# internal host procs keyed by conn id; the bound handle is
# registered back into the entry (wsBindHandle) so server-side
# callback arguments are identical to the user-held object.

import std/[monotimes, strutils, tables, times]

import powpow/proto/ws
import powpow/loop
from powpow/net/tls import SslContext, newClientTlsContext

import vancode/abi/value
import vancode/abi/instr
from vancode/frontend/symbols import paramDef, ttyAny, ttyFloat, ttyString
import vancode/ffi/client

import ../bridge
import ../jsnative/promises as jsPromises

const
  DefaultWsTimeoutMs = 10_000
  WsSyncSliceMs = 25

type
  SyncState = ref object
    done: bool
    ok: bool
    msg: string

  ConnEntry = object
    process: ProcessState
    ws: WsConnection
    handle: Value
    id: int
    onOpen, onMessage, onClose, onError: Value
    serverKey: pointer
    closing: bool
    closed: bool
    openOk: bool
    sync: SyncState
    promise: Value
      ## Client connect promise (empty for server conns and
      ## connectSync dials); settled at the JSC points.

  ServerEntry = object
    process: ProcessState
    server: WsServer
    onOpen, onMessage, onClose, onError: Value
    port: int
    host: string
    moduleId: uint32

  WsConnectOpts = object
    headers: seq[(string, string)]
    protocols: seq[string]
    timeoutMs: int
    pingIntervalMs: int
    idleTimeoutMs: int
    maxFrameSize: int

var wsConns {.threadvar.}: Table[pointer, ConnEntry]
var wsServers {.threadvar.}: Table[pointer, ServerEntry]
var wsTlsCtxs {.threadvar.}: Table[pointer, SslContext]
var wsFireDepth {.threadvar.}: int
var wsClosing {.threadvar.}: seq[WsServer]
var nextWsConnId {.threadvar.}: int
var wsFactoryCache {.threadvar.}: tuple[process: ProcessState,
  factory: Value]

proc wsErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc ensureLoop(p: ProcessState): Loop =
  if p.loop == nil:
    p.loop = newLoop()
  p.loop

proc isFunctionValue(v: Value): bool =
  isCell(v) and kindOfCell(v) == cellFunction

proc tlsCtxFor(p: ProcessState): SslContext =
  ## The run's shared client TLS context, created lazily.
  let key = cast[pointer](p)
  if wsTlsCtxs.hasKey(key):
    return wsTlsCtxs[key]
  try:
    result = newClientTlsContext()
  except CatchableError:
    result = nil
  wsTlsCtxs[key] = result

proc fireWsCb(p: ProcessState, fn: Value, args: seq[Value]) =
  inc wsFireDepth
  try:
    fireJsCallback(p, fn, args)
  finally:
    dec wsFireDepth

proc cleanupConn(key: pointer) =
  ## Releases one pending slot and drops the entry (idempotent).
  if not wsConns.hasKey(key):
    return
  var e = wsConns[key]
  let p = e.process
  wsConns.del(key)
  if not e.closed:
    e.closed = true
    decPendingWork(p)

proc findConnById(id: int): pointer =
  for k, e in wsConns.pairs:
    if e.id == id:
      return k
  nil

proc recordAsyncThrown(p: ProcessState, msg: string) =
  if not p.hasAsyncThrown and not p.hasTimerThrown:
    p.hasAsyncThrown = true
    p.firstAsyncThrown = makeError(p.rt, "Error", msg)

proc failAsync(key: pointer; msg: string) =
  ## Terminal pre-open failure: releases the slot, keeps the entry
  ## so send/close report "closed", notifies sync waiters.
  if not wsConns.hasKey(key):
    return
  var e = wsConns[key]
  if e.sync != nil and not e.sync.done:
    e.sync.done = true
    e.sync.ok = false
    e.sync.msg = msg
  let wasClosed = e.closed
  let promise = e.promise
  e.promise = emptyValue()
  e.closed = true
  wsConns[key] = e
  if not isEmpty(promise):
    # Settle before releasing the pending slot (see tcp failDial).
    jsPromises.settlePromise(e.process, e.process.rt, promise, true,
      makeError(e.process.rt, "Error", "connect: " & msg))
  if not wasClosed:
    decPendingWork(e.process)

proc msgObject(p: ProcessState; data: openArray[byte];
    isBinary: bool): Value =
  var s = newString(data.len)
  if data.len > 0:
    copyMem(addr s[0], unsafeAddr data[0], data.len)
  var t = initOrderedTable[string, HostValue]()
  t["data"] = hvString(s)
  t["isBinary"] = hvBool(isBinary)
  fromHostValue(p.rt, hvObject(t))

proc evObject(p: ProcessState; code: int; reason: string): Value =
  var t = initOrderedTable[string, HostValue]()
  t["code"] = hvInt(int64(code))
  t["reason"] = hvString(reason)
  fromHostValue(p.rt, hvObject(t))

proc errObject(p: ProcessState; msg: string): Value =
  var t = initOrderedTable[string, HostValue]()
  t["message"] = hvString(msg)
  fromHostValue(p.rt, hvObject(t))

proc wsOnOpen(ws: WsConnection) {.gcsafe.} =
  ## powpow dispatch: loop thread is the JS thread (borrowed loop).
  {.cast(gcsafe).}:
    let key = cast[pointer](ws)
    if not wsConns.hasKey(key):
      try:
        ws.closeWs(1000, "")
      except CatchableError:
        discard
      return
    var e = wsConns[key]
    let p = e.process
    if e.closing:
      let promise = e.promise
      let syncSt = e.sync
      if not (syncSt != nil and not syncSt.done) and
          not isEmpty(promise):
        # Settle before cleanup releases the pending slot.
        jsPromises.settlePromise(p, p.rt, promise, true,
          makeError(p.rt, "Error", "connect: connection closed"))
      cleanupConn(key)
      try:
        ws.closeWs(1000, "")
      except CatchableError:
        discard
      if syncSt != nil and not syncSt.done:
        syncSt.done = true
        syncSt.ok = false
        syncSt.msg = "connection closed"
      return
    if e.sync != nil and not e.sync.done:
      e.sync.done = true
      e.sync.ok = true
    e.openOk = true
    wsConns[key] = e
    if e.serverKey == nil and not isEmpty(e.promise):
      jsPromises.settlePromise(p, p.rt, e.promise, false, e.handle)
    if e.serverKey == nil:
      fireWsCb(p, e.onOpen, @[])
    else:
      fireWsCb(p, e.onOpen, @[e.handle])

proc wsOnMessage(ws: WsConnection; kind: WsFrameKind;
    data: openArray[byte]) {.gcsafe.} =
  ## Only complete text/binary messages arrive here: powpow
  ## reassembles fragments, auto-pongs pings and answers closes.
  {.cast(gcsafe).}:
    let key = cast[pointer](ws)
    if not wsConns.hasKey(key):
      return
    let e = wsConns[key]
    if e.closing or not isFunctionValue(e.onMessage):
      return
    let p = e.process
    let rt = p.rt
    let msg = msgObject(p, data, kind == wsBinary)
    discard pushRoot(rt, msg)
    if e.serverKey == nil:
      fireWsCb(p, e.onMessage, @[msg])
    else:
      fireWsCb(p, e.onMessage, @[e.handle, msg])
    discard popRoot(rt)

proc wsOnClose(ws: WsConnection; code: int; reason: string) {.gcsafe.} =
  {.cast(gcsafe).}:
    let key = cast[pointer](ws)
    if not wsConns.hasKey(key):
      return
    var ne = wsConns[key]
    let wasClosing = ne.closing
    let sync = ne.sync
    let p = ne.process
    if not wasClosing and (sync == nil or sync.done) and
        ne.serverKey == nil and not isEmpty(ne.promise):
      # Settle before cleanup releases the pending slot.
      jsPromises.settlePromise(p, p.rt, ne.promise, true,
        makeError(p.rt, "Error",
          "connect: connection closed before open"))
    cleanupConn(key)
    if sync != nil and not sync.done:
      sync.done = true
      sync.ok = false
      sync.msg = "connection closed before open"
      return
    if wasClosing:
      return
    let rt = p.rt
    let ev = evObject(p, code, reason)
    discard pushRoot(rt, ev)
    if ne.serverKey == nil:
      fireWsCb(p, ne.onClose, @[ev])
    else:
      fireWsCb(p, ne.onClose, @[ne.handle, ev])
    discard popRoot(rt)

proc wsOnError(ws: WsConnection; err: string) {.gcsafe.} =
  {.cast(gcsafe).}:
    let key = cast[pointer](ws)
    if not wsConns.hasKey(key):
      return
    var e = wsConns[key]
    let p = e.process
    if e.closing:
      let promise = e.promise
      let syncSt = e.sync
      if not (syncSt != nil and not syncSt.done) and
          not isEmpty(promise):
        # Settle before cleanup releases the pending slot.
        jsPromises.settlePromise(p, p.rt, promise, true,
          makeError(p.rt, "Error", "connect: " & err))
      cleanupConn(key)
      if syncSt != nil and not syncSt.done:
        syncSt.done = true
        syncSt.ok = false
        syncSt.msg = err
      return
    if not ws.isEstablished():
      # Pre-open failure (DNS, TCP refused, bad handshake): terminal.
      let sync = e.sync
      let errFn = e.onError
      let sk = e.serverKey
      let handle = e.handle
      failAsync(key, err)
      if sync != nil:
        return
      if isFunctionValue(errFn):
        let rt = p.rt
        let ev = errObject(p, err)
        discard pushRoot(rt, ev)
        if sk == nil:
          fireWsCb(p, errFn, @[ev])
        else:
          fireWsCb(p, errFn, @[handle, ev])
        discard popRoot(rt)
      elif isEmpty(e.promise):
        # No promise and no handler: nowhere else to report (with a
        # promise, the rejection carries it, like JSC).
        recordAsyncThrown(p, "ws: " & err)
      return
    # Post-open transport error: report, keep the conn (close follows).
    if isFunctionValue(e.onError):
      let rt = p.rt
      let ev = errObject(p, err)
      discard pushRoot(rt, ev)
      if e.serverKey == nil:
        fireWsCb(p, e.onError, @[ev])
      else:
        fireWsCb(p, e.onError, @[e.handle, ev])
      discard popRoot(rt)
    else:
      recordAsyncThrown(p, "ws: " & err)

proc readHandlers(rt: Runtime, handlersObj: Value, name: string;
    onOpen, onMessage, onClose, onError: var Value) =
  ## Reads optional {onOpen?, onMessage?, onClose?, onError?} handler
  ## fns from a raw object. Raises CatchableError with bare messages.
  onOpen = emptyValue()
  onMessage = emptyValue()
  onClose = emptyValue()
  onError = emptyValue()
  if isEmpty(handlersObj) or isUndefined(handlersObj) or
      isNull(handlersObj):
    return
  if not isObjectValue(handlersObj):
    raise wsErr("type mismatch parameter: `handlers`. Got `" &
      valueTypeName(rt, handlersObj) & "`, expected `object`")
  proc one(key: string): Value =
    let f = getProp(rt, handlersObj, key)
    if isEmpty(f) or isUndefined(f):
      return emptyValue()
    if not isFunctionValue(f):
      raise wsErr(name & ": handlers." & key &
        " is not a function, got " & valueTypeName(rt, f))
    f
  onOpen = one("onOpen")
  onMessage = one("onMessage")
  onClose = one("onClose")
  onError = one("onError")

proc rootHandlers(p: ProcessState, rt: Runtime;
    fns: varargs[Value]) =
  for f in fns:
    if isFunctionValue(f):
      rootAsyncValue(p, rt, f)

proc wsFactory(p: ProcessState, moduleId: uint32): Value =
  ## The wrapper-source `__wsHandle` factory for this run's module.
  if wsFactoryCache.process == p and
      not isEmpty(wsFactoryCache.factory):
    return wsFactoryCache.factory
  let rt = p.rt
  let modObj = moduleNamespace(rt, uint64(moduleId))
  let exportsObj = getProp(rt, modObj, "exports")
  let f = getProp(rt, exportsObj, "__wsHandle")
  wsFactoryCache = (p, f)
  if not isEmpty(f):
    rootAsyncValue(p, rt, f)
  f

proc makeHandle(p: ProcessState, moduleId: uint32, id: int): Value =
  ## Builds a JS conn handle via the wrapper factory (which also
  ## binds it into the entry through wsBindHandle). Empty on failure.
  let rt = p.rt
  let factory = wsFactory(p, moduleId)
  if isEmpty(factory) or p.executor == nil:
    return emptyValue()
  var infoT = initOrderedTable[string, HostValue]()
  infoT["id"] = hvInt(int64(id))
  let infoV = fromHostValue(rt, hvObject(infoT))
  discard pushRoot(rt, infoV)
  var argArr: array[1, Value]
  argArr[0] = infoV
  let (handle, status) = p.executor(factory,
    cast[ptr UncheckedArray[Value]](unsafeAddr argArr[0]), 1,
    undefinedValue())
  discard popRoot(rt)
  if not isRunOk(status) or isEmpty(handle):
    return emptyValue()
  handle

proc insertConn(p: ProcessState; ws: WsConnection;
    serverKey: pointer; onOpen, onMessage, onClose, onError: Value;
    sync: SyncState; moduleId: uint32;
    connId: int; promise: Value = emptyValue()): Value =
  ## Registers the entry and builds its handle. The pending slot is
  ## held by the caller for client dials; server conns ride the
  ## server slot (no inc here, matching the JSC serve path).
  let handle = makeHandle(p, moduleId, connId)
  if isEmpty(handle):
    recordAsyncThrown(p, "ws: could not create connection handle")
    try:
      ws.closeWs(1011, "")
    except CatchableError:
      discard
    return emptyValue()
  rootAsyncValue(p, p.rt, handle)
  wsConns[cast[pointer](ws)] = ConnEntry(process: p, ws: ws,
    handle: handle, id: connId, onOpen: onOpen, onMessage: onMessage,
    onClose: onClose, onError: onError, serverKey: serverKey,
    closing: false, closed: false, openOk: serverKey != nil,
    sync: sync, promise: promise)
  handle

proc defaultConnectOpts(): WsConnectOpts =
  WsConnectOpts(headers: @[], protocols: @[],
    timeoutMs: DefaultWsTimeoutMs, pingIntervalMs: 0, idleTimeoutMs: 0,
    maxFrameSize: DefaultMaxFrameSize)

proc connectOptNum(opts: HostValue; name, key: string;
    defaultVal: int; allowZero: bool): int =
  ## One numeric connect opt, `defaultVal` when absent/undefined.
  if opts.kind != hvObject or key notin opts.objVal:
    return defaultVal
  let f = opts.objVal[key]
  if f.kind == hvUndefined:
    return defaultVal
  var v = defaultVal
  case f.kind
  of hvInt: v = int(f.intVal)
  of hvFloat: v = int(f.floatVal)
  else:
    raise wsErr(name & ": options." & key & " must be a number")
  if v < 0 or (v == 0 and not allowZero):
    raise wsErr(name & ": options." & key &
      (if allowZero: " must be >= 0" else: " must be positive"))
  v

proc parseConnectOpts(opts: HostValue; name: string): WsConnectOpts =
  ## Reads {headers?, protocols?, timeoutMs?, pingIntervalMs?,
  ## idleTimeoutMs?, maxFrameSize?} (handlers are read separately).
  result = defaultConnectOpts()
  if opts.kind in {hvUndefined, hvNull}:
    return
  if opts.kind != hvObject:
    raise wsErr("type mismatch parameter: `optsObj`. Got `" &
      hostTypeName(opts) & "`, expected `object`")
  result.timeoutMs = connectOptNum(opts, name, "timeoutMs",
    DefaultWsTimeoutMs, false)
  result.pingIntervalMs = connectOptNum(opts, name, "pingIntervalMs",
    0, true)
  result.idleTimeoutMs = connectOptNum(opts, name, "idleTimeoutMs",
    0, true)
  result.maxFrameSize = connectOptNum(opts, name, "maxFrameSize",
    DefaultMaxFrameSize, false)
  if "headers" in opts.objVal:
    let h = opts.objVal["headers"]
    if h.kind != hvUndefined:
      if h.kind != hvObject:
        raise wsErr(name & ": options.headers must be an object")
      for k, hv in h.objVal.pairs:
        if hv.kind != hvString:
          raise wsErr(name & ": header \"" & k & "\" must be a string")
        result.headers.add((k, hv.strVal))
  if "protocols" in opts.objVal:
    let pp = opts.objVal["protocols"]
    if pp.kind != hvUndefined:
      if pp.kind != hvArray:
        raise wsErr(name &
          ": options.protocols must be an array of strings")
      for item in pp.arrVal:
        if item.kind != hvString:
          raise wsErr(name &
            ": options.protocols must be an array of strings")
        let proto = item.strVal.strip()
        if proto.len > 0:
          result.protocols.add(proto)

proc parseWsTarget(url: string; name: string): tuple[host: string,
    port: int, path: string, tls: bool] =
  ## Splits a ws:// or wss:// URL; raises on anything else.
  try:
    let t = parseWsUrl(url)
    (t.host, t.port, t.path, t.tls)
  except WsError as e:
    raise wsErr(name & ": " & e.msg)

proc startClient(p: ProcessState; rt: Runtime; url: string;
    name: string; onOpen, onMessage, onClose, onError: Value;
    sync: SyncState; copts: WsConnectOpts;
    moduleId: uint32): tuple[info: HostValue, promise: Value] =
  ## Shared connect core: parses the URL, arms connectWs on the
  ## run's loop, registers the entry. Returns the handle info
  ## {id} for the JS factory plus the connect promise (empty for
  ## sync dials). Raises on sync setup failure.
  let (host, port, path, tls) = parseWsTarget(url, name)
  var tlsCtx: SslContext = nil
  if tls:
    tlsCtx = tlsCtxFor(p)
    if tlsCtx == nil:
      raise wsErr(name &
        ": wss:// needs a TLS context (OpenSSL init failed)")
  let lp = ensureLoop(p)
  var ws: WsConnection
  try:
    ws = connectWs(lp, host, port, path, host, onOpen = wsOnOpen,
      onMessage = wsOnMessage, onClose = wsOnClose, onError = wsOnError,
      maxFrameSize = copts.maxFrameSize,
      handshakeTimeoutMs = copts.timeoutMs, tlsCtx = tlsCtx,
      extraHeaders = copts.headers, protocols = copts.protocols,
      pingIntervalMs = copts.pingIntervalMs,
      idleTimeoutMs = copts.idleTimeoutMs)
  except CatchableError as e:
    raise wsErr(name & ": " & e.msg)
  inc nextWsConnId
  let connId = nextWsConnId
  rootHandlers(p, rt, onOpen, onMessage, onClose, onError)
  var promise = emptyValue()
  if sync == nil:
    promise = jsPromises.newPendingPromise(p, rt)
  let handle = insertConn(p, ws, nil, onOpen, onMessage, onClose,
    onError, sync, moduleId, connId, promise)
  if isEmpty(handle):
    raise wsErr(name & ": could not create connection handle")
  inc p.pendingWork
  var info = initOrderedTable[string, HostValue]()
  info["id"] = hvInt(int64(connId))
  (hvObject(info), promise)

proc queueServerClose(p: ProcessState; server: WsServer) =
  ## Finishes a ws.close(port) whose caller sits inside a user
  ## callback: the close runs on the next loop turn.
  wsClosing.add(server)
  let srv = server
  discard ensureLoop(p).addTimer(1) do (id: int):
    discard id
    var idx = -1
    for i in 0 ..< wsClosing.len:
      if wsClosing[i] == srv:
        idx = i
        break
    if idx >= 0:
      wsClosing.del(idx)
      try:
        srv.close()
      except CatchableError:
        discard

bridge.init proc(module: bridge.Module) =
  exportObject:

    module.registerFn wsServe(port: int64, hostOrHandlers: Value,
        handlers ?: Value):
      ## ws.serve(port[, host], handlers) -> {port, host} (internal)
      if port < 1 or port > 65535:
        return throwError(ctx, "serve: port must be 1..65535", exception)
      let portNum = int(port)
      var host = "127.0.0.1"
      var handlersObj = emptyValue()
      if isObjectValue(handlers):
        if not isStringValue(hostOrHandlers):
          return throwError(ctx,
            "type mismatch parameter: `host`. Got `" &
            valueTypeName(ctx, hostOrHandlers) &
            "`, expected `string`", exception, "TypeError")
        host = asString(ctx, hostOrHandlers)
        handlersObj = handlers
      elif isObjectValue(hostOrHandlers):
        handlersObj = hostOrHandlers
      else:
        return throwError(ctx,
          "type mismatch parameter: `handlers`. Got `" &
          valueTypeName(ctx, hostOrHandlers) &
          "`, expected `object`", exception, "TypeError")
      var onOpen, onMessage, onClose, onError: Value
      try:
        readHandlers(ctx, handlersObj, "serve", onOpen, onMessage,
          onClose, onError)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      let p = module.ctx.process
      let rt2 = ctx
      rootHandlers(p, rt2, onOpen, onMessage, onClose, onError)
      let moduleId = module.ctx.module.id
      let lp = ensureLoop(p)
      var wss = newWsServer(lp)
      let sk = cast[pointer](wss)
      wss.onOpen(proc(ws: WsConnection) {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          if not wsServers.hasKey(sk):
            try:
              ws.closeWs(1000, "")
            except CatchableError:
              discard
            return
          let se = wsServers[sk]
          inc nextWsConnId
          let handle = insertConn(p, ws, sk, se.onOpen, se.onMessage,
            se.onClose, se.onError, nil, se.moduleId, nextWsConnId)
          if isEmpty(handle):
            return
          wsOnOpen(ws))
      wss.onMessage(proc(ws: WsConnection; kind: WsFrameKind;
          data: openArray[byte]) {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          wsOnMessage(ws, kind, data))
      wss.onClose(proc(ws: WsConnection; code: int;
          reason: string) {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          wsOnClose(ws, code, reason))
      wss.onError(proc(ws: WsConnection; err: string) {.closure,
          gcsafe.} =
        {.cast(gcsafe).}:
          wsOnError(ws, err))
      wsServers[sk] = ServerEntry(process: p, server: wss,
        onOpen: onOpen, onMessage: onMessage, onClose: onClose,
        onError: onError, port: portNum, host: host,
        moduleId: moduleId)
      try:
        wss.listen(host, portNum)
      except CatchableError as e:
        wsServers.del(sk)
        try:
          wss.close()
        except CatchableError:
          discard
        return throwError(ctx, "serve: " & e.msg, exception)
      inc p.pendingWork
      var info = initOrderedTable[string, HostValue]()
      info["port"] = hvInt(int64(portNum))
      info["host"] = hvString(host)
      toJS(ctx, hvObject(info))

    module.registerFn wsConnect(url: string, handlersObj ?: Value):
      ## ws.connect(url[, handlers]) -> Promise<conn>
      var onOpen, onMessage, onClose, onError: Value
      try:
        readHandlers(ctx, handlersObj, "connect", onOpen, onMessage,
          onClose, onError)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      var copts: WsConnectOpts
      try:
        copts = parseConnectOpts(toHostValue(ctx, handlersObj),
          "connect")
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        startClient(module.ctx.process, ctx, url, "connect",
          onOpen, onMessage, onClose, onError, nil, copts,
          module.ctx.module.id).promise
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn wsConnectSync(url: string, optsObj ?: Value):
      ## ws.connectSync(url[, opts]) -> established conn (internal)
      var copts = defaultConnectOpts()
      var onOpen, onMessage, onClose, onError: Value
      try:
        copts = parseConnectOpts(toHostValue(ctx, optsObj),
          "connectSync")
        readHandlers(ctx, optsObj, "connectSync", onOpen, onMessage,
          onClose, onError)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      let timeoutMs = copts.timeoutMs
      let st = SyncState(done: false, ok: false, msg: "")
      var info: HostValue
      try:
        info = startClient(module.ctx.process, ctx, url, "connectSync",
          onOpen, onMessage, onClose, onError, st, copts,
          module.ctx.module.id).info
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      let p = module.ctx.process
      let lp = ensureLoop(p)
      let t0 = getMonoTime()
      while not st.done:
        if p.exitRequested:
          st.done = true
          st.ok = false
          st.msg = "aborted"
          break
        let elapsed = int(inMilliseconds(getMonoTime() - t0))
        if elapsed >= timeoutMs:
          break
        lp.poll(min(WsSyncSliceMs, timeoutMs - elapsed))
      if st.ok:
        return toJS(ctx, info)
      var msg = st.msg
      if msg == "":
        msg = "timed out after " & $timeoutMs & "ms"
      let ckey = findConnById(int(info.objVal["id"].intVal))
      if ckey != nil:
        var ne = wsConns[ckey]
        ne.closing = true
        wsConns[ckey] = ne
        if ne.ws != nil and ne.ws.conn != nil:
          try:
            ne.ws.closeWs(1000, "")
          except CatchableError:
            discard
        cleanupConn(ckey)
      return throwError(ctx, "connectSync: " & msg, exception)

    module.registerFn wsSend(id: int64, text: string,
        optsObj ?: Value):
      ## conn.send(text[, {binary}])
      let key = findConnById(int(id))
      if key == nil:
        return throwError(ctx, "send: connection is closed", exception)
      let e = wsConns[key]
      if e.closing or e.closed or e.ws == nil or not e.openOk:
        return throwError(ctx, "send: connection is closed", exception)
      var binary = false
      if isObjectValue(optsObj):
        let snap = toHostValue(ctx, optsObj)
        if "binary" in snap.objVal:
          let b = snap.objVal["binary"]
          if b.kind == hvBool:
            binary = b.boolVal
          elif b.kind != hvUndefined:
            return throwError(ctx,
              "send: options.binary must be a boolean", exception)
      try:
        if binary:
          if text.len > 0:
            e.ws.sendBinary(text.toOpenArrayByte(0, text.high))
          else:
            e.ws.sendBinary([])
        else:
          e.ws.sendMessage(text)
      except CatchableError as err:
        return throwError(ctx, "send: " & err.msg, exception)
      toJS(ctx, true)

    module.registerFn wsPing(id: int64, data ?: string):
      ## conn.ping([data])
      let key = findConnById(int(id))
      if key == nil:
        return throwError(ctx, "ping: connection is closed", exception)
      let e = wsConns[key]
      if e.closing or e.closed or e.ws == nil or not e.openOk:
        return throwError(ctx, "ping: connection is closed", exception)
      try:
        if data.len > 0:
          e.ws.sendPing(data.toOpenArrayByte(0, data.high))
        else:
          e.ws.sendPing()
      except CatchableError as err:
        return throwError(ctx, "ping: " & err.msg, exception)
      toJS(ctx, true)

    module.registerFn wsProtocol(id: int64):
      ## conn.protocol()
      let key = findConnById(int(id))
      if key == nil:
        return throwError(ctx, "protocol: connection is closed",
          exception)
      let e = wsConns[key]
      if e.ws == nil:
        return throwError(ctx, "protocol: connection is closed",
          exception)
      var proto = ""
      try:
        proto = e.ws.getProtocol()
      except CatchableError as err:
        return throwError(ctx, "protocol: " & err.msg, exception)
      toJS(ctx, proto)

    module.registerFn wsCloseConn(id: int64,
        code: default(int64, 1000), reason ?: string):
      ## conn.close([code[, reason]])
      let key = findConnById(int(id))
      if key == nil:
        return toJS(ctx, true)
      var e = wsConns[key]
      if code < 1000 or code > 4999:
        return throwError(ctx, "close: code must be 1000..4999",
          exception)
      let codeNum = int(code)
      if e.ws == nil or e.ws.conn == nil:
        # Nothing on the wire yet: release now (late loop events
        # find no entry and shut down safely).
        e.closing = true
        wsConns[key] = e
        cleanupConn(key)
        return toJS(ctx, true)
      e.closing = true
      wsConns[key] = e
      try:
        e.ws.closeWs(codeNum, reason)
      except CatchableError:
        discard
      toJS(ctx, true)

    module.registerFn wsBindHandle(id: int64, handle: Value):
      ## Internal: JS factory registers its handle object per entry.
      let key = findConnById(int(id))
      if key != nil:
        var e = wsConns[key]
        e.handle = handle
        wsConns[key] = e
        rootAsyncValue(module.ctx.process, ctx, handle)
      undefinedValue()

    module.registerFn wsCloseServer(port: int64):
      ## ws.close(port) -> bool (internal)
      if port < 1 or port > 65535:
        return throwError(ctx, "close: port must be 1..65535", exception)
      let portNum = int(port)
      var skey: pointer = nil
      var found = false
      for k, se in wsServers.pairs:
        if se.port == portNum:
          skey = k
          found = true
          break
      if not found:
        return throwError(ctx, "close: no server on port " & $portNum,
          exception)
      let se = wsServers[skey]
      let p = se.process
      var dead: seq[pointer] = @[]
      for k, e in wsConns.pairs:
        if e.serverKey == skey:
          dead.add(k)
      for k in dead:
        cleanupConn(k)
      wsServers.del(skey)
      decPendingWork(p)
      if wsFireDepth > 0:
        queueServerClose(p, se.server)
        return toJS(ctx, true)
      try:
        se.server.close()
      except CatchableError as err:
        return throwError(ctx, "close: " & err.msg, exception)
      toJS(ctx, true)

  # Conn handles are JS objects (closures over the conn id) built by
  # the factory below; it also binds the handle into the entry.
  module.addWrapperLine("""
function __wsHandle(info) {
  const id = info.id;
  const h = {
    send: function(text, opts) { return __native_wsSend(id, text, opts); },
    ping: function(data) { return __native_wsPing(id, data); },
    protocol: function() { return __native_wsProtocol(id); },
    close: function(code, reason) { return __native_wsCloseConn(id, code, reason); }
  };
  __native_wsBindHandle(id, h);
  return h;
}
exports.__wsHandle = __wsHandle;
exports.serve = function(port, hostOrHandlers, handlers) { return __native_wsServe(port, hostOrHandlers, handlers); };
exports.connect = function(url, handlers) { return __native_wsConnect(url, handlers); };
exports.connectSync = function(url, opts) { return __wsHandle(__native_wsConnectSync(url, opts)); };
exports.close = function(port) { return __native_wsCloseServer(port); };
""")
  for internal in ["wsServe", "wsConnect", "wsConnectSync", "wsSend",
      "wsPing", "wsProtocol", "wsCloseConn", "wsBindHandle",
      "wsCloseServer"]:
    module.addWrapperLine("delete exports." & internal & ";\n")
