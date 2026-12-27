# Native std/tcp provider for the vancode JS engine.
#
# Async TCP client + server via powpow, mirroring the JSC version
# through the native bridge. connect() returns a real Promise for
# the handle (settled on open/error, JSC parity).
# TLS: serve opts {certFile?, keyFile?} (both required together,
# PEM; handshake starts on accept, writes before it completes
# buffer). connect opts {tls?, serverName?, rejectUnauthorized?}
# (default serverName is the host, rejectUnauthorized defaults to
# true; per-run shared client context, system CAs).
# Handles are JS objects built by the wrapper factory (`__tcpHandle`
# kept exported for the accept path to construct server handles);
# entries are keyed by conn pointer with a JS-visible id counter.

import std/[monotimes, tables, times]

import powpow/loop
import powpow/net/common
import powpow/net/tcp
import powpow/net/tls

import vancode/abi/value
import vancode/abi/instr
from vancode/frontend/symbols import paramDef, ttyAny, ttyFloat, ttyString
import vancode/ffi/client

import ../bridge
import ../jsnative/promises as jsPromises

when not defined(windows):
  import std/posix

  proc sockaddrPort(sa: Sockaddr_storage): int =
    ## Peer port of an IPv4/IPv6 sockaddr (family + port lead both
    ## layouts, so no full-struct cast is needed). 0 when unreadable.
    var p: uint16
    copyMem(addr p, cast[pointer](cast[int](unsafeAddr sa) + 2), 2)
    int(posix.ntohs(p))

type
  TcpConnEntry = object
    process: ProcessState
    conn: Connection
    handle: Value
    id: int
    remoteAddress: string
    remotePort: int
    onOpen, onData, onClose, onError: Value
    serverKey: pointer
    closing: bool
    closed: bool
    openOk: bool
    tlsWait: bool
      ## TLS handshake in flight; the poll timer opens the conn
      ## (resolves `pendingPromise`, fires onOpen) or fails it.
    timerId: TimerId
    since: MonoTime
    pendingPromise: Value
      ## Client connect promise awaiting handshake completion
      ## (empty for plain and server-side conns).

  TcpServerEntry = object
    process: ProcessState
    server: TcpServer
    onOpen, onData, onClose, onError: Value
    tlsCtx: SslContext
    port: int
    host: string
    moduleId: uint32

  TcpDial = ref object
    process: ProcessState
    onOpen, onData, onClose, onError: Value
    host: string
    port: int
    connId: int
    moduleId: uint32
    tls: bool
    serverName: string
    verify: bool
    settled: bool
    promise: Value
      ## Connect promise settled with the handle (open) or an Error
      ## rejection (pre-open failure), like the JSC version.

var tcpConns {.threadvar.}: Table[pointer, TcpConnEntry]
var tcpServers {.threadvar.}: Table[pointer, TcpServerEntry]
var tcpTlsClient {.threadvar.}: Table[pointer, SslContext]
var tcpTlsClientNoVerify {.threadvar.}: Table[pointer, SslContext]

const
  TlsPollMs = 25
  TlsHandshakeTimeoutMs = 10_000
var tcpClosing {.threadvar.}: seq[TcpServer]
var tcpFireDepth {.threadvar.}: int
var nextConnId {.threadvar.}: int
var tcpFactoryCache {.threadvar.}: tuple[process: ProcessState,
  factory: Value]

proc ensureLoop(p: ProcessState): Loop =
  if p.loop == nil:
    p.loop = newLoop()
  p.loop

proc tlsClientCtx(p: ProcessState; verify: bool): SslContext =
  ## The run's shared client TLS context, created lazily. nil when
  ## OpenSSL init fails. Verified and unverified contexts are cached
  ## separately (keyed by the run's ProcessState).
  let key = cast[pointer](p)
  if verify:
    if tcpTlsClient.hasKey(key):
      return tcpTlsClient[key]
    try:
      result = newClientTlsContext(true)
    except CatchableError:
      result = nil
    tcpTlsClient[key] = result
  else:
    if tcpTlsClientNoVerify.hasKey(key):
      return tcpTlsClientNoVerify[key]
    try:
      result = newClientTlsContext(false)
    except CatchableError:
      result = nil
    tcpTlsClientNoVerify[key] = result

proc isFunctionValue(v: Value): bool =
  isCell(v) and kindOfCell(v) == cellFunction

proc tcpErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc fireTcpCb(p: ProcessState, fn: Value, args: seq[Value]) =
  ## User-callback invocation tracking callback depth (tcp.close
  ## inside a callback defers the listener close a turn).
  inc tcpFireDepth
  try:
    fireJsCallback(p, fn, args)
  finally:
    dec tcpFireDepth

proc cleanupConn(key: pointer) =
  ## Releases one pending slot and drops the entry (idempotent).
  if not tcpConns.hasKey(key):
    return
  var e = tcpConns[key]
  let p = e.process
  tcpConns.del(key)
  if not e.closed:
    e.closed = true
    decPendingWork(p)

proc findConnById(id: int): pointer =
  for k, e in tcpConns.pairs:
    if e.id == id:
      return k
  nil

proc tcpFactory(p: ProcessState, moduleId: uint32): Value =
  ## The wrapper-source `__tcpHandle` factory for this run's module,
  ## cached per process (rooted on first lookup).
  if tcpFactoryCache.process == p and
      not isEmpty(tcpFactoryCache.factory):
    return tcpFactoryCache.factory
  let rt = p.rt
  let modObj = moduleNamespace(rt, uint64(moduleId))
  let exportsObj = getProp(rt, modObj, "exports")
  let f = getProp(rt, exportsObj, "__tcpHandle")
  tcpFactoryCache = (p, f)
  if not isEmpty(f):
    rootAsyncValue(p, rt, f)
  f

proc makeHandle(p: ProcessState, moduleId: uint32, id: int;
    address: string; port: int): Value =
  ## Builds a JS conn handle via the wrapper factory. Empty on any
  ## failure (callers record the uncaught error, like JSC).
  let rt = p.rt
  let factory = tcpFactory(p, moduleId)
  if isEmpty(factory) or p.executor == nil:
    return emptyValue()
  let addrV = hostStringValue(rt, address)
  discard pushRoot(rt, addrV)
  var argArr: array[3, Value]
  argArr[0] = int32Value(int32(id))
  argArr[1] = addrV
  argArr[2] = int32Value(int32(port))
  let (handle, status) = p.executor(factory,
    cast[ptr UncheckedArray[Value]](unsafeAddr argArr[0]), 3,
    undefinedValue())
  discard popRoot(rt)
  if not isRunOk(status) or isEmpty(handle):
    return emptyValue()
  handle

proc insertConnHandle(p: ProcessState; conn: Connection;
    address: string; port: int; serverKey: pointer;
    onOpen, onData, onClose, onError: Value;
    moduleId: uint32; connId: int): Value =
  ## Builds the handle, roots everything and registers the entry.
  ## The pending slot is owned by the caller (dial slot for clients,
  ## an extra inc for accepted server conns). Empty on failure.
  let handle = makeHandle(p, moduleId, connId, address, port)
  if isEmpty(handle):
    if not p.hasAsyncThrown and not p.hasTimerThrown:
      p.hasAsyncThrown = true
      p.firstAsyncThrown = makeError(p.rt, "Error",
        "tcp: could not create connection handle")
    try:
      conn.close()
    except CatchableError:
      discard
    return emptyValue()
  rootAsyncValue(p, p.rt, handle)
  let key = cast[pointer](conn)
  tcpConns[key] = TcpConnEntry(process: p, conn: conn, handle: handle,
    id: connId, remoteAddress: address, remotePort: port,
    onOpen: onOpen, onData: onData, onClose: onClose, onError: onError,
    serverKey: serverKey, closing: false, closed: false, openOk: true)
  handle

proc tcpOnData(conn: Connection; data: openArray[byte]) {.gcsafe.} =
  ## powpow dispatch: loop thread is the JS thread (borrowed loop).
  {.cast(gcsafe).}:
    let key = cast[pointer](conn)
    if not tcpConns.hasKey(key):
      return
    let e = tcpConns[key]
    if e.closing or not isFunctionValue(e.onData):
      return
    var s = newString(data.len)
    if data.len > 0:
      copyMem(addr s[0], unsafeAddr data[0], data.len)
    let rt = e.process.rt
    let msg = hostStringValue(rt, s)
    discard pushRoot(rt, msg)
    if e.serverKey == nil:
      fireTcpCb(e.process, e.onData, @[msg])
    else:
      fireTcpCb(e.process, e.onData, @[e.handle, msg])
    discard popRoot(rt)

proc tcpOnClose(conn: Connection) {.gcsafe.} =
  {.cast(gcsafe).}:
    let key = cast[pointer](conn)
    if not tcpConns.hasKey(key):
      return
    let ne = tcpConns[key]
    let wasClosing = ne.closing
    let p = ne.process
    if not isEmpty(ne.pendingPromise):
      # Closed before the TLS handshake opened: reject the connect
      # promise (settle before releasing the slot, like failDial)
      # instead of firing onClose.
      jsPromises.settlePromise(p, p.rt, ne.pendingPromise, true,
        makeError(p.rt, "Error",
          "connect: connection closed before open"))
      cleanupConn(key)
      return
    cleanupConn(key)
    if wasClosing:
      return
    if ne.serverKey == nil:
      fireTcpCb(p, ne.onClose, @[])
    else:
      fireTcpCb(p, ne.onClose, @[ne.handle])

proc failDial(d: TcpDial; msg: string) =
  ## Terminal pre-open failure on the async path. The dial took one
  ## pending slot up front; it is released here, the connect promise
  ## rejects (JSC: "connect: " prefix), and onError fires when given
  ## (the rejection carries the failure otherwise).
  if d.settled:
    return
  d.settled = true
  let p = d.process
  if not isEmpty(d.promise):
    # Settle before releasing the pending slot: queueing the resume
    # microtask first keeps `maybeStopLoop` from stranding it.
    jsPromises.settlePromise(p, p.rt, d.promise, true,
      makeError(p.rt, "Error", "connect: " & msg))
  decPendingWork(p)
  if isFunctionValue(d.onError):
    var evT = initOrderedTable[string, HostValue]()
    evT["message"] = hvString(msg)
    let ev = fromHostValue(p.rt, hvObject(evT))
    discard pushRoot(p.rt, ev)
    fireTcpCb(p, d.onError, @[ev])
    discard popRoot(p.rt)
  elif isEmpty(d.promise) and not p.hasTimerThrown and
      not p.hasAsyncThrown:
    p.hasAsyncThrown = true
    p.firstAsyncThrown = makeError(p.rt, "Error", "tcp: " & msg)

proc tlsPollFired(key: pointer) =
  ## One poll turn for a TLS handshake (client dial or accepted
  ## server conn). Success opens the connection (resolves the dial
  ## promise and fires onOpen); terminal failure settles it the
  ## same way a refused dial does. powpow never reports handshake
  ## failure through onClose, so without this the slot would leak
  ## and the run would hang. A close-before-open lands in
  ## tcpOnClose instead, which drops the entry this poll then
  ## no-ops on.
  if not tcpConns.hasKey(key):
    return
  var e = tcpConns[key]
  if not e.tlsWait:
    return
  e.timerId = TimerId(0)
  tcpConns[key] = e
  if isTlsActive(e.conn):
    let promise = e.pendingPromise
    var ne2 = tcpConns[key]
    ne2.tlsWait = false
    ne2.openOk = true
    ne2.pendingPromise = emptyValue()
    tcpConns[key] = ne2
    if not isEmpty(promise):
      jsPromises.settlePromise(e.process, e.process.rt, promise, false,
        e.handle)
    if e.serverKey == nil:
      fireTcpCb(e.process, e.onOpen, @[])
    else:
      fireTcpCb(e.process, e.onOpen, @[e.handle])
    return
  let ms = int(inMilliseconds(getMonoTime() - e.since))
  if e.conn.state == Closed or ms >= TlsHandshakeTimeoutMs:
    let msg =
      if e.conn.state == Closed: "tls handshake failed"
      else: "tls handshake timed out after " & $TlsHandshakeTimeoutMs & "ms"
    let p = e.process
    let promise = e.pendingPromise
    let oe = e.onError
    let sk = e.serverKey
    let h = e.handle
    var ne2 = tcpConns[key]
    ne2.pendingPromise = emptyValue()
    tcpConns[key] = ne2
    if not isEmpty(promise):
      jsPromises.settlePromise(p, p.rt, promise, true,
        makeError(p.rt, "Error", "connect: " & msg))
    if isFunctionValue(oe):
      var evT = initOrderedTable[string, HostValue]()
      evT["message"] = hvString(msg)
      let ev = fromHostValue(p.rt, hvObject(evT))
      discard pushRoot(p.rt, ev)
      if sk == nil:
        fireTcpCb(p, oe, @[ev])
      else:
        fireTcpCb(p, oe, @[h, ev])
      discard popRoot(p.rt)
    cleanupConn(key)
    try:
      e.conn.close()
    except CatchableError:
      discard
    return
  var ne2 = tcpConns[key]
  ne2.timerId = ensureLoop(e.process).addTimer(TlsPollMs) do (id: int):
    discard id
    tlsPollFired(key)
  tcpConns[key] = ne2

proc armTlsPoll(key: pointer) =
  ## Starts handshake polling for a freshly wrapped TLS connection.
  if not tcpConns.hasKey(key):
    return
  var e = tcpConns[key]
  e.tlsWait = true
  e.since = getMonoTime()
  e.timerId = ensureLoop(e.process).addTimer(TlsPollMs) do (id: int):
    discard id
    tlsPollFired(key)
  tcpConns[key] = e

proc readHandlers(rt: Runtime, handlersObj: Value, name: string;
    onOpen, onData, onClose, onError: var Value) =
  ## Reads optional {onOpen?, onData?, onClose?, onError?} handler
  ## fns from a raw object. Raises CatchableError with bare messages.
  onOpen = emptyValue()
  onData = emptyValue()
  onClose = emptyValue()
  onError = emptyValue()
  if isEmpty(handlersObj) or isUndefined(handlersObj) or
      isNull(handlersObj):
    return
  if not isObjectValue(handlersObj):
    raise tcpErr("type mismatch parameter: `handlers`. Got `" &
      valueTypeName(rt, handlersObj) & "`, expected `object`")
  proc one(key: string): Value =
    let f = getProp(rt, handlersObj, key)
    if isEmpty(f) or isUndefined(f):
      return emptyValue()
    if not isFunctionValue(f):
      raise tcpErr(name & ": handlers." & key &
        " is not a function, got " & valueTypeName(rt, f))
    f
  onOpen = one("onOpen")
  onData = one("onData")
  onClose = one("onClose")
  onError = one("onError")

proc rootHandlers(p: ProcessState, rt: Runtime;
    fns: varargs[Value]) =
  for f in fns:
    if isFunctionValue(f):
      rootAsyncValue(p, rt, f)

proc queueServerClose(p: ProcessState; server: TcpServer) =
  ## Finishes a tcp.close(port) whose caller sits inside a user
  ## callback: the close runs on the next loop turn.
  tcpClosing.add(server)
  let srv = server
  discard p.ensureLoop().addTimer(1) do (id: int):
    discard id
    var idx = -1
    for i in 0 ..< tcpClosing.len:
      if tcpClosing[i] == srv:
        idx = i
        break
    if idx >= 0:
      tcpClosing.del(idx)
      try:
        srv.close()
      except CatchableError:
        discard

bridge.init proc(module: bridge.Module) =
  exportObject:

    module.registerFn tcpServe(port: int64, hostOrHandlers: Value,
        handlers ?: Value):
      ## tcp.serve(port[, host], {onData?, ...handlers, certFile?, keyFile?}) -> {port, host}
      if port < 1 or port > 65535:
        return throwError(ctx, "serve: port must be 1..65535", exception)
      let portNum = int(port)
      var host = "127.0.0.1"
      var handlersObj = emptyValue()
      if isFunctionValue(handlers) or
          (isEmpty(handlers) or isUndefined(handlers) or
           isNull(handlers)):
        # 2-arg form: handlers object is the second argument, unless
        # the third slot already carries a handlers object.
        if isObjectValue(handlers):
          return throwError(ctx,
            "type mismatch parameter: `host`. Got `object`, " &
            "expected `string`", exception, "TypeError")
        handlersObj = hostOrHandlers
      else:
        if not isStringValue(hostOrHandlers):
          return throwError(ctx,
            "type mismatch parameter: `host`. Got `" &
            valueTypeName(ctx, hostOrHandlers) &
            "`, expected `string`", exception, "TypeError")
        host = asString(ctx, hostOrHandlers)
        handlersObj = handlers
      var onOpen, onData, onClose, onError: Value
      try:
        readHandlers(ctx, handlersObj, "serve", onOpen, onData, onClose,
          onError)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      var certFile, keyFile = ""
      if isObjectValue(handlersObj):
        for key in ["certFile", "keyFile"]:
          let f = getProp(ctx, handlersObj, key)
          if isEmpty(f) or isUndefined(f):
            continue
          if not isStringValue(f):
            return throwError(ctx,
              "serve: options." & key & " must be a string", exception)
          if key == "certFile":
            certFile = asString(ctx, f)
          else:
            keyFile = asString(ctx, f)
      if (certFile.len == 0) != (keyFile.len == 0):
        return throwError(ctx,
          "serve: options.certFile and options.keyFile are required " &
          "together", exception)
      var serverTls: SslContext = nil
      if certFile.len > 0:
        try:
          serverTls = newServerTlsContext(certFile, keyFile)
        except CatchableError as e:
          return throwError(ctx, "serve: " & e.msg, exception)
      let p = module.ctx.process
      let rt2 = ctx
      rootHandlers(p, rt2, onOpen, onData, onClose, onError)
      let moduleId = module.ctx.module.id
      var tcell: TcpServer = nil
      let lp = ensureLoop(p)
      tcell = newTcpServer(lp, tcpOnData,
        onAccept = proc(conn: Connection) {.closure, gcsafe.} =
          {.cast(gcsafe).}:
            let sk = cast[pointer](tcell)
            if not tcpServers.hasKey(sk):
              try:
                conn.close()
              except CatchableError:
                discard
              return
            let se = tcpServers[sk]
            if se.tlsCtx != nil:
              try:
                wrapTls(conn, se.tlsCtx)
              except CatchableError as e:
                try:
                  conn.close()
                except CatchableError:
                  discard
                if isFunctionValue(se.onError):
                  var evT = initOrderedTable[string, HostValue]()
                  evT["message"] =
                    hvString("tls handshake failed: " & e.msg)
                  let ev = fromHostValue(p.rt, hvObject(evT))
                  discard pushRoot(p.rt, ev)
                  fireTcpCb(p, se.onError, @[ev])
                  discard popRoot(p.rt)
                return
            var address = ""
            var peerPort = 0
            try:
              address = conn.getClientIp()
              when not defined(windows):
                peerPort = sockaddrPort(conn.getClientSockAddr())
            except CatchableError:
              discard
            inc nextConnId
            let handle = insertConnHandle(p, conn, address, peerPort,
              sk, se.onOpen, se.onData, se.onClose, se.onError,
              se.moduleId, nextConnId)
            if isEmpty(handle):
              return
            inc p.pendingWork
            if se.tlsCtx != nil:
              # Handshake completes asynchronously; the poll opens
              # the connection (fires onOpen) or drops it on failure.
              armTlsPoll(cast[pointer](conn))
            else:
              fireTcpCb(p, se.onOpen, @[handle]),
        onClose = tcpOnClose)
      let tserver = tcell
      let skey = cast[pointer](tserver)
      tcpServers[skey] = TcpServerEntry(process: p, server: tserver,
        onOpen: onOpen, onData: onData, onClose: onClose,
        onError: onError, tlsCtx: serverTls, port: portNum, host: host,
        moduleId: moduleId)
      try:
        tserver.listen(host, portNum)
      except CatchableError as e:
        tcpServers.del(skey)
        try:
          tserver.close()
        except CatchableError:
          discard
        return throwError(ctx, "serve: " & e.msg, exception)
      inc p.pendingWork
      var info = initOrderedTable[string, HostValue]()
      info["port"] = hvInt(int64(portNum))
      info["host"] = hvString(host)
      toJS(ctx, hvObject(info))

    module.registerFn tcpConnect(host: string, port: int64,
        optsObj ?: Value):
      ## tcp.connect(host, port[, {tls?, serverName?, rejectUnauthorized?, ...handlers}])
      ##   -> Promise<conn>
      if port < 1 or port > 65535:
        return throwError(ctx, "connect: port must be 1..65535",
          exception)
      let portNum = int(port)
      var onOpen, onData, onClose, onError: Value
      try:
        readHandlers(ctx, optsObj, "connect", onOpen, onData, onClose,
          onError)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      var useTls = false
      var serverName = host
      var verify = true
      if isObjectValue(optsObj):
        let t = getProp(ctx, optsObj, "tls")
        if not isEmpty(t) and not isUndefined(t):
          if not isBool(t):
            return throwError(ctx,
              "connect: options.tls must be a boolean", exception)
          useTls = asBool(t)
        let sn = getProp(ctx, optsObj, "serverName")
        if not isEmpty(sn) and not isUndefined(sn):
          if not isStringValue(sn):
            return throwError(ctx,
              "connect: options.serverName must be a string", exception)
          serverName = asString(ctx, sn)
        let ru = getProp(ctx, optsObj, "rejectUnauthorized")
        if not isEmpty(ru) and not isUndefined(ru):
          if not isBool(ru):
            return throwError(ctx,
              "connect: options.rejectUnauthorized must be a boolean",
              exception)
          verify = asBool(ru)
      if useTls and serverName.len == 0:
        return throwError(ctx,
          "connect: options.serverName must not be empty", exception)
      let p = module.ctx.process
      let rt2 = ctx
      rootHandlers(p, rt2, onOpen, onData, onClose, onError)
      inc nextConnId
      let dial = TcpDial(process: p, onOpen: onOpen, onData: onData,
        onClose: onClose, onError: onError, host: host, port: portNum,
        connId: nextConnId, moduleId: module.ctx.module.id,
        tls: useTls, serverName: serverName, verify: verify,
        settled: false,
        promise: jsPromises.newPendingPromise(p, rt2))
      inc p.pendingWork
      let lp = ensureLoop(p)
      try:
        lp.connect(host, portNum,
          onConnect = proc(conn: Connection) {.closure, gcsafe.} =
            {.cast(gcsafe).}:
              if dial.settled:
                try:
                  conn.close()
                except CatchableError:
                  discard
                return
              dial.settled = true
              if dial.tls:
                let tlsCtx = tlsClientCtx(p, dial.verify)
                if tlsCtx == nil:
                  # Pre-open failure: re-arm failDial (its settled
                  # guard was consumed by arriving here).
                  dial.settled = false
                  failDial(dial, "tls needs a TLS context" &
                    " (OpenSSL init failed)")
                  try:
                    conn.close()
                  except CatchableError:
                    discard
                  return
                try:
                  wrapTls(conn, tlsCtx, dial.serverName)
                except CatchableError as e:
                  dial.settled = false
                  failDial(dial, e.msg)
                  try:
                    conn.close()
                  except CatchableError:
                    discard
                  return
              let handle = insertConnHandle(p, conn, dial.host,
                dial.port, nil, dial.onOpen, dial.onData, dial.onClose,
                dial.onError, dial.moduleId, dial.connId)
              if isEmpty(handle):
                if not isEmpty(dial.promise):
                  jsPromises.settlePromise(p, p.rt, dial.promise, true,
                    makeError(p.rt, "Error",
                      "tcp: could not create connection handle"))
                decPendingWork(p)
                return
              if dial.tls:
                # Handshake completes asynchronously; the poll
                # resolves the promise (fires onOpen) or rejects
                # it on failure.
                let ckey = cast[pointer](conn)
                var ne = tcpConns[ckey]
                ne.pendingPromise = dial.promise
                tcpConns[ckey] = ne
                if not isEmpty(dial.promise):
                  rootAsyncValue(p, p.rt, dial.promise)
                armTlsPoll(ckey)
              else:
                if not isEmpty(dial.promise):
                  jsPromises.settlePromise(p, p.rt, dial.promise, false,
                    handle)
                fireTcpCb(p, dial.onOpen, @[]),
          onData = tcpOnData,
          onClose = tcpOnClose,
          onError = proc(err: string) {.closure, gcsafe.} =
            {.cast(gcsafe).}:
              failDial(dial, err))
      except CatchableError as e:
        decPendingWork(p)
        return throwError(ctx, "connect: " & e.msg, exception)
      dial.promise

    module.registerFn tcpWrite(id: int64, text: string):
      ## conn.write(text)
      let key = findConnById(int(id))
      if key == nil:
        return throwError(ctx, "write: connection is closed", exception)
      let e = tcpConns[key]
      if e.closing or e.closed or e.conn == nil or not e.openOk:
        return throwError(ctx, "write: connection is closed", exception)
      try:
        discard e.conn.send(text)
      except CatchableError as err:
        return throwError(ctx, "write: " & err.msg, exception)
      toJS(ctx, true)

    module.registerFn tcpCloseConn(id: int64):
      ## conn.close(): final, idempotent.
      let key = findConnById(int(id))
      if key == nil:
        return toJS(ctx, true)
      var e = tcpConns[key]
      e.closing = true
      tcpConns[key] = e
      let conn = e.conn
      let promise = e.pendingPromise
      let p = e.process
      if not isEmpty(promise):
        jsPromises.settlePromise(p, p.rt, promise, true,
          makeError(p.rt, "Error",
            "connect: connection closed before open"))
      cleanupConn(key)
      try:
        conn.close()
      except CatchableError:
        discard
      toJS(ctx, true)

    module.registerFn tcpCloseServer(port: int64):
      ## tcp.close(port) -> bool
      if port < 1 or port > 65535:
        return throwError(ctx, "close: port must be 1..65535", exception)
      let portNum = int(port)
      var skey: pointer = nil
      var found = false
      for k, se in tcpServers.pairs:
        if se.port == portNum:
          skey = k
          found = true
          break
      if not found:
        return throwError(ctx, "close: no server on port " & $portNum,
          exception)
      let se = tcpServers[skey]
      let p = se.process
      var dead: seq[pointer] = @[]
      for k, e in tcpConns.pairs:
        if e.serverKey == skey:
          dead.add(k)
      for k in dead:
        cleanupConn(k)
      tcpServers.del(skey)
      decPendingWork(p)
      if tcpFireDepth > 0:
        queueServerClose(p, se.server)
        return toJS(ctx, true)
      try:
        se.server.close()
      except CatchableError as err:
        return throwError(ctx, "close: " & err.msg, exception)
      toJS(ctx, true)

  # Handles are JS objects (closures over the conn id) built by the
  # factory below; server accepts construct them through the same
  # factory (looked up by the provider at accept time).
  module.addWrapperLine("""
function __tcpHandle(id, address, port) {
  return {
    remoteAddress: address, remotePort: port,
    write: function(text) { return __native_tcpWrite(id, text); },
    close: function() { return __native_tcpCloseConn(id); }
  };
}
exports.__tcpHandle = __tcpHandle;
exports.serve = function(port, hostOrHandlers, handlers) { return __native_tcpServe(port, hostOrHandlers, handlers); };
exports.connect = function(host, port, opts) { return __native_tcpConnect(host, port, opts); };
exports.close = function(port) { return __native_tcpCloseServer(port); };
""")
  for internal in ["tcpServe", "tcpConnect", "tcpWrite", "tcpCloseConn",
      "tcpCloseServer"]:
    module.addWrapperLine("delete exports." & internal & ";\n")
