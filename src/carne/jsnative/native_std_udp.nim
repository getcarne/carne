# Native std/udp provider for the vanjit JS engine.
#
# Async UDP sockets via powpow. Member bodies mirror
# `src/carne/std/udp.nim` (the JSC version): bind creates a server
# socket, connect a connected client socket, both borrowing the
# run's powpow loop and holding it alive until close. Messages
# arrive as {data} strings; bind callbacks receive (msg, rinfo),
# connect callbacks just (msg) by arity convention. Socket handles
# are JS objects built by the wrapper factory over internal host
# procs keyed by socket id.

import std/[math, tables]

import powpow/loop
from powpow/net/tcp import formatIp
import powpow/net/common
import powpow/net/udp

import vanjit/abi/value
import vanjit/abi/instr
from vanjit/frontend/symbols import paramDef, ttyAny, ttyFloat, ttyString
import vanjit/ffi/client

import ./nativebridge

when not defined(windows):
  import std/posix

  proc sockaddrPort(sa: Sockaddr_storage): int =
    ## Peer port of an IPv4/IPv6 sockaddr (family + port lead both
    ## layouts, so no full-struct cast is needed). 0 when unreadable.
    var p: uint16
    copyMem(addr p, cast[pointer](cast[int](unsafeAddr sa) + 2), 2)
    int(posix.ntohs(p))

  proc localPort(fd: SocketHandle): int =
    ## Bound local port of fd (for ephemeral binds). 0 on failure.
    var sa: Sockaddr_storage
    var len = SockLen(sizeof(sa))
    if getsockname(fd, cast[ptr SockAddr](addr sa), addr len) != 0:
      return 0
    sockaddrPort(sa)

type
  UdpEntry = object
    process: ProcessState
    sock: UdpSocket
    onMessage: Value
    connected: bool
    peerHost: string
    peerPort: int
    closing: bool
    closed: bool

var udpSockets {.threadvar.}: Table[int, UdpEntry]
var nextUdpId {.threadvar.}: int

proc ensureLoop(p: ProcessState): Loop =
  if p.loop == nil:
    p.loop = newLoop()
  p.loop

proc isFunctionValue(v: Value): bool =
  isCell(v) and kindOfCell(v) == cellFunction

proc cleanupSock(id: int) =
  ## Releases one pending slot and drops the entry (idempotent).
  if not udpSockets.hasKey(id):
    return
  var e = udpSockets[id]
  let p = e.process
  udpSockets.del(id)
  if not e.closed:
    e.closed = true
    decPendingWork(p)
  try:
    e.sock.close()
  except CatchableError:
    discard

proc udpDispatched(p: ProcessState, id: int; sender: Sockaddr_storage;
    data: openArray[byte]) =
  ## Shared receive path: builds {data} + {address, port} and fires
  ## onMessage(msg, rinfo).
  if not udpSockets.hasKey(id):
    return
  let e = udpSockets[id]
  if e.closing or not isFunctionValue(e.onMessage):
    return
  var s = newString(data.len)
  if data.len > 0:
    copyMem(addr s[0], unsafeAddr data[0], data.len)
  var address = ""
  var port = 0
  try:
    address = formatIp(sender)
    when not defined(windows):
      port = sockaddrPort(sender)
  except CatchableError:
    discard
  var msgT = initOrderedTable[string, HostValue]()
  msgT["data"] = hvString(s)
  var rinfoT = initOrderedTable[string, HostValue]()
  rinfoT["address"] = hvString(address)
  rinfoT["port"] = hvInt(int64(port))
  let rt = p.rt
  if rt == nil:
    return
  let msg = fromHostValue(rt, hvObject(msgT))
  discard pushRoot(rt, msg)
  let rinfo = fromHostValue(rt, hvObject(rinfoT))
  discard pushRoot(rt, rinfo)
  fireJsCallback(p, e.onMessage, @[msg, rinfo])
  discard popRoot(rt)
  discard popRoot(rt)

proc registerSock(p: ProcessState; sock: UdpSocket; fn: Value;
    connected: bool; peerHost: string; peerPort: int): int =
  inc nextUdpId
  result = nextUdpId
  udpSockets[result] = UdpEntry(process: p, sock: sock, onMessage: fn,
    connected: connected, peerHost: peerHost, peerPort: peerPort,
    closing: false, closed: false)
  inc p.pendingWork

proc sockInfo(id: int; address: string; port: int): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["id"] = hvInt(int64(id))
  obj["address"] = hvString(address)
  obj["port"] = hvInt(int64(port))
  hvObject(obj)

proc findEntry(id: int64; fname: string;
    outEntry: var UdpEntry): bool =
  ## Shared closed-socket gate for send/sendTo bodies.
  if not udpSockets.hasKey(int(id)):
    return false
  outEntry = udpSockets[int(id)]
  not (outEntry.closing or outEntry.closed or outEntry.sock == nil)

nativebridge.init proc(module: Module) =
  exportObject:

    module.registerFn udpBind(port: int64, hostOrFn: Value,
        onMessageFn ?: Value):
      ## udp.bind(port[, host], onMessage) -> socket info (internal)
      if port < 0 or port > 65535:
        return throwError(ctx, "bind: port must be 0..65535", exception)
      var host = "127.0.0.1"
      var fn = emptyValue()
      if isFunctionValue(onMessageFn):
        if not isStringValue(hostOrFn):
          return throwError(ctx,
            "type mismatch parameter: `host`. Got `" &
            valueTypeName(ctx, hostOrFn) & "`, expected `string`",
            exception, "TypeError")
        host = asString(ctx, hostOrFn)
        fn = onMessageFn
      elif isFunctionValue(hostOrFn):
        fn = hostOrFn
      elif isStringValue(hostOrFn):
        return throwError(ctx, "bind: onMessage is required", exception)
      else:
        return throwError(ctx, "bind: onMessage must be a function",
          exception)
      let p = module.ctx.process
      let rt2 = ctx
      inc nextUdpId
      let id = nextUdpId
      proc onRecv(sender: Sockaddr_storage;
          data: openArray[byte]) {.closure.} =
        udpDispatched(p, id, sender, data)
      var sock: UdpSocket
      try:
        sock = bindUdp(ensureLoop(p), host, int(port), onRecv)
      except CatchableError as e:
        return throwError(ctx, "bind: " & e.msg, exception)
      var actual = int(port)
      when not defined(windows):
        if actual == 0:
          actual = localPort(sock.fd)
      rootAsyncValue(p, rt2, fn)
      udpSockets[id] = UdpEntry(process: p, sock: sock, onMessage: fn,
        connected: false, peerHost: "", peerPort: 0, closing: false,
        closed: false)
      inc p.pendingWork
      toJS(ctx, sockInfo(id, host, actual))

    module.registerFn udpConnect(host: string, port: int64,
        onMessageFn ?: Value):
      ## udp.connect(host, port[, onMessage]) -> socket info (internal)
      if port < 1 or port > 65535:
        return throwError(ctx, "connect: port must be 1..65535", exception)
      var fn = emptyValue()
      if not (isEmpty(onMessageFn) or isUndefined(onMessageFn) or
          isNull(onMessageFn)):
        if not isFunctionValue(onMessageFn):
          return throwError(ctx, "connect: onMessage must be a function",
            exception)
        fn = onMessageFn
      let p = module.ctx.process
      let rt2 = ctx
      inc nextUdpId
      let id = nextUdpId
      proc onRecv(sender: Sockaddr_storage;
          data: openArray[byte]) {.closure.} =
        udpDispatched(p, id, sender, data)
      var sock: UdpSocket
      try:
        sock = connectUdp(ensureLoop(p), host, int(port), onRecv)
      except CatchableError as e:
        return throwError(ctx, "connect: " & e.msg, exception)
      if isFunctionValue(fn):
        rootAsyncValue(p, rt2, fn)
      udpSockets[id] = UdpEntry(process: p, sock: sock, onMessage: fn,
        connected: true, peerHost: host, peerPort: int(port),
        closing: false, closed: false)
      inc p.pendingWork
      toJS(ctx, sockInfo(id, host, int(port)))

    module.registerFn udpSendTo(id: int64, text: string, target: Value,
        portArg ?: float):
      ## sock.sendTo(text, rinfo) or sock.sendTo(text, host, port)
      var e: UdpEntry
      if not findEntry(id, "sendTo", e):
        return throwError(ctx, "sendTo: socket is closed", exception)
      var address = ""
      var port = 0
      if isCell(target) and kindOfCell(target) == cellObject:
        try:
          let snap = toHostValue(ctx, target)
          if snap.kind != hvObject or "address" notin snap.objVal or
              snap.objVal["address"].kind != hvString or
              snap.objVal["address"].strVal.len == 0:
            return throwError(ctx,
              "sendTo: target.address must be a non-empty string",
              exception)
          address = snap.objVal["address"].strVal
          if "port" notin snap.objVal:
            return throwError(ctx,
              "sendTo: target.port must be 1..65535", exception)
          let pv = snap.objVal["port"]
          case pv.kind
          of hvInt:
            port = int(pv.intVal)
          of hvFloat:
            if pv.floatVal != trunc(pv.floatVal):
              return throwError(ctx,
                "sendTo: target.port must be an integer 1..65535",
                exception)
            port = int(pv.floatVal)
          else:
            return throwError(ctx,
              "sendTo: target.port must be an integer 1..65535",
              exception)
          if port < 1 or port > 65535:
            return throwError(ctx, "sendTo: target.port must be 1..65535",
              exception)
        except CatchableError as ex:
          return throwError(ctx, "sendTo: " & ex.msg, exception)
      else:
        if not isStringValue(target) or asString(ctx, target).len == 0:
          return throwError(ctx,
            "sendTo: host must be a non-empty string", exception)
        address = asString(ctx, target)
        let pa = int(portArg)
        if pa < 1 or pa > 65535:
          return throwError(ctx, "sendTo: port must be 1..65535",
            exception)
        port = pa
      try:
        discard e.sock.sendTo(text, address, port)
      except CatchableError as err:
        return throwError(ctx, "sendTo: " & err.msg, exception)
      toJS(ctx, true)

    module.registerFn udpSend(id: int64, text: string):
      ## sock.send(text): connected sockets (connect) only.
      var e: UdpEntry
      if not findEntry(id, "send", e):
        return throwError(ctx, "send: socket is closed", exception)
      if not e.connected:
        return throwError(ctx, "send: socket is not connected, use sendTo",
          exception)
      try:
        discard e.sock.send(text)
      except CatchableError as err:
        return throwError(ctx, "send: " & err.msg, exception)
      toJS(ctx, true)

    module.registerFn udpClose(id: int64):
      ## sock.close(): final, idempotent.
      if udpSockets.hasKey(int(id)):
        var e = udpSockets[int(id)]
        e.closing = true
        udpSockets[int(id)] = e
        cleanupSock(int(id))
      toJS(ctx, true)

  # Socket handles are JS objects (closures over the socket id) built
  # here; the internal exports are deleted so the surface is exactly
  # {bind, connect} with handle methods.
  module.addWrapperLine("""
function __udpHandle(info) {
  const id = info.id;
  return {
    address: info.address, port: info.port,
    sendTo: function(text, target, port) { return __native_udpSendTo(id, text, target, port); },
    send: function(text) { return __native_udpSend(id, text); },
    close: function() { return __native_udpClose(id); }
  };
}
exports.bind = function(port, hostOrFn, onMessage) { return __udpHandle(__native_udpBind(port, hostOrFn, onMessage)); };
exports.connect = function(host, port, onMessage) { return __udpHandle(__native_udpConnect(host, port, onMessage)); };
""")
  for internal in ["udpBind", "udpConnect", "udpSendTo", "udpSend",
      "udpClose"]:
    module.addWrapperLine("delete exports." & internal & ";\n")
