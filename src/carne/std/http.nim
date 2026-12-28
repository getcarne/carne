# Native std/http provider for the vancode JS engine.
#
# Async HTTP client + server via powpow, mirroring
# `src/carne/std/http.nim` (the JSC version) through the native
# bridge. V1 subset deviations (loud where the JSC surface would
# silently differ):
#   - Client calls (fetch/get/post/...) return real Promises settled
#     from the powpow request callbacks; network failures reject,
#     synchronous setup failures throw (JSC parity).
#   - serve opts.workers > 1 spawns that many full runtimes
#     (main included) sharing one listen socket; each spawned
#     worker re-runs the whole program with process.isWorker set,
#     so driver code gates on it. close() on the main runtime
#     closes only its own listener; workers serve until process
#     exit (std/http workers are process-lifetime by design).
#   - Lazy req objects are eager snapshots (fields stay valid after
#     the handler returns, unlike JSC's recycled defaults).
#     `req.multipart` mirrors JSC: powpow auto-streams uploads to
#     tmpfiles; files read {field, filename, contentType, size,
#     path} and tmpfiles are removed right after the handler
#     returns (read or copy during handling).
#   - Handler `{file}` returns keep powpow serveFile/streamFile
#     semantics (ETag/Range/304 handled by powpow).

import std/[json, options, os, strutils, tables, times]
import std/httpcore except HttpMethod

import powpow/loop
import powpow/types
import powpow/net/tcp
import powpow/net/common
import powpow/proto/http
import powpow/proto/httpclient
import powpow/proto/httpserver
from powpow/net/tls import SslContext, newClientTlsContext
from pkg/mimedb import getMimeType, isExtension
import pkg/multipart

import vancode/abi/value
import vancode/abi/instr
from vancode/frontend/symbols import paramDef, ttyAny, ttyFloat, ttyString
import vancode/ffi/client

import ../bridge
import ../jsnative/promises as jsPromises

type
  FetchOpts = object
    meth: HttpMethod
    headers: seq[(string, string)]
    body: string
    timeoutMs: int

  ServerEntry = object
    process: ProcessState
    server: HttpServer
    handlerFn: Value
    port: int
    host: string

var httpServers {.threadvar.}: Table[pointer, ServerEntry]
var httpClientCache {.threadvar.}: tuple[process: ProcessState,
  client: HttpClientBase]

proc httpErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc ensureLoop(p: ProcessState): Loop =
  if p.loop == nil:
    p.loop = newLoop()
  p.loop

proc isFunctionValue(v: Value): bool =
  isCell(v) and kindOfCell(v) == cellFunction

proc methodFromString(s: string; name: string): HttpMethod =
  case s.toUpperAscii()
  of "GET": HttpGet
  of "POST": HttpPost
  of "PUT": HttpPut
  of "DELETE": HttpDelete
  of "HEAD": HttpHead
  of "OPTIONS": HttpOptions
  of "PATCH": HttpPatch
  else:
    raise newException(CatchableError, name & ": unknown method \"" & s & "\"")

proc methodToString(m: HttpMethod): string =
  case m
  of HttpGet: "GET"
  of HttpPost: "POST"
  of HttpPut: "PUT"
  of HttpDelete: "DELETE"
  of HttpHead: "HEAD"
  of HttpOptions: "OPTIONS"
  of HttpPatch: "PATCH"
  else: ($m)[4 .. ^1].toUpperAscii()

proc optField(opts: HostValue; key: string): HostValue =
  if opts.kind != hvObject or key notin opts.objVal:
    return hvUndefined()
  opts.objVal[key]

proc parseOpts(optsObj: HostValue; name: string;
    allowMethod, allowBody: bool): FetchOpts =
  ## Reads {method?, headers?, body?, timeoutMs?} lazily; absent and
  ## undefined fields both mean default. Raises with the full
  ## `name: ...` message (callers rethrow as-is).
  result = FetchOpts(meth: HttpGet, headers: @[], body: "", timeoutMs: -1)
  if optsObj.kind in {hvUndefined, hvNull}:
    return
  if optsObj.kind != hvObject:
    raise httpErr("type mismatch parameter: `optsObj`. Got `" &
      hostTypeName(optsObj) & "`, expected `object`")
  let m = optField(optsObj, "method")
  if m.kind != hvUndefined:
    if not allowMethod:
      raise httpErr(name & ": method is fixed here, use fetch for full control")
    if m.kind != hvString:
      raise httpErr(name & ": options.method must be a string")
    result.meth = methodFromString(m.strVal, name)
  let b = optField(optsObj, "body")
  if b.kind != hvUndefined:
    if not allowBody:
      raise httpErr(name & ": body is fixed here, use fetch for full control")
    if b.kind != hvString:
      raise httpErr(name & ": options.body must be a string")
    result.body = b.strVal
  let h = optField(optsObj, "headers")
  if h.kind != hvUndefined:
    if h.kind != hvObject:
      raise httpErr(name & ": options.headers must be an object")
    for k, hv in h.objVal.pairs:
      if hv.kind != hvString:
        raise httpErr(name & ": header \"" & k & "\" must be a string")
      result.headers.add((k, hv.strVal))
  let t = optField(optsObj, "timeoutMs")
  if t.kind != hvUndefined:
    case t.kind
    of hvInt: result.timeoutMs = int(t.intVal)
    of hvFloat: result.timeoutMs = int(t.floatVal)
    else:
      raise httpErr(name & ": options.timeoutMs must be a number")

proc clientFor(p: ProcessState; needTls: bool): HttpClientBase =
  ## One shared client (pool + TLS context) per run, created lazily.
  if httpClientCache.process == p and httpClientCache.client != nil:
    result = httpClientCache.client
    if needTls and result.tlsCtx == nil:
      try:
        result.tlsCtx = newClientTlsContext()
      except CatchableError:
        discard
    return result
  var tlsCtx: SslContext = nil
  if needTls:
    try:
      tlsCtx = newClientTlsContext()
    except CatchableError:
      tlsCtx = nil
  result = HttpClientBase(tlsCtx: tlsCtx, keepAlive: true, timeoutMs: 0,
    maxBodySize: DefaultMaxResponseBody, defaultHeaders: @[],
    pool: newHttpConnPool())
  httpClientCache = (p, result)

proc responseToHost(res: HttpClientResponse): HostValue =
  ## Client response -> HostValue (copied out: keepAlive parsers are
  ## reused by the next request on a pooled connection).
  var hdrs = initOrderedTable[string, HostValue]()
  for k, v in res.getHeaders().pairs:
    hdrs[k] = hvString(v)
  var obj = initOrderedTable[string, HostValue]()
  obj["status"] = hvInt(int64(res.getStatusCode()))
  obj["statusText"] = hvString(res.getStatusText())
  obj["headers"] = hvObject(hdrs)
  obj["body"] = hvString(sanitizeUTF8(res.getBodyString()))
  hvObject(obj)

proc fetchAsync(p: ProcessState; rt: Runtime; url: string;
    opts: FetchOpts; name: string): Value =
  ## Issues one async request and returns its promise (settled with
  ## the response object or an Error rejection). The request holds
  ## one pending-work slot until it settles. Synchronous setup
  ## failures raise CatchableError with the full `name: ...` message
  ## (callers turn them into JS throws, like the JSC original);
  ## network failures reject.
  let promise = jsPromises.newPendingPromise(p, rt)
  var done = false
  proc settleOk(res: HttpClientResponse) {.closure.} =
    if done:
      return
    done = true
    # Settle before releasing the pending slot (see tcp failDial).
    jsPromises.settlePromise(p, rt, promise, false,
      fromHostValue(rt, responseToHost(res)))
    decPendingWork(p)
  proc settleErr(msg: string) {.closure.} =
    if done:
      return
    done = true
    jsPromises.settlePromise(p, rt, promise, true,
      makeError(rt, "Error", name & ": " & msg))
    decPendingWork(p)
  let needTls = url.strip().toLowerAscii().startsWith("https:")
  let client = clientFor(p, needTls)
  let lp = ensureLoop(p)
  inc p.pendingWork
  try:
    if opts.body.len > 0:
      discard requestImpl(client, lp, opts.meth, url,
        opts.body.toOpenArrayByte(0, opts.body.high), opts.headers, "",
        opts.timeoutMs,
        onResponse = settleOk, onBodyData = nil, onError = settleErr)
    else:
      discard requestImpl(client, lp, opts.meth, url,
        [], opts.headers, "", opts.timeoutMs,
        onResponse = settleOk, onBodyData = nil, onError = settleErr)
  except CatchableError as e:
    done = true
    decPendingWork(p)
    raise httpErr(name & ": " & e.msg)
  promise

proc snap(s: string): string =
  ## Unconditional byte copy: powpow yields borrowed (`lent`) strings
  ## over pooled parser buffers, so aliasing past the request is
  ## unsafe.
  result = newString(s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc cachedEmptyStr(p: ProcessState): Value =
  ## The one empty-string cell for this run's runtime (permanently
  ## rooted): body/query/clientIp are empty on most requests, and
  ## allocating a fresh empty cell per field per request showed up
  ## in profiles. The cache lives on ProcessState so its lifetime
  ## matches the runtime exactly (no cross-runtime pointer reuse).
  if not p.httpStrInit:
    p.httpStrInit = true
    p.httpMethods = initTable[string, Value]()
    p.httpStrIntern = initTable[string, Value]()
    p.httpEmptyStr = newStringValue(p.rt, nil, 0)
    discard pushRoot(p.rt, p.httpEmptyStr)
  p.httpEmptyStr

proc methodCell(p: ProcessState, m: HttpMethod): Value =
  ## Interned method-name cell (`"GET"` and friends are the same cell
  ## for every request in this run; rooted for the run's lifetime).
  let name = methodToString(m)
  discard cachedEmptyStr(p) # initializes the cache for this run
  if name in p.httpMethods:
    return p.httpMethods[name]
  let v = newStringValue(p.rt, cast[ptr UncheckedArray[char]](addr name[0]),
    name.len)
  discard pushRoot(p.rt, v)
  p.httpMethods[name] = v
  v

const maxInternStrLen = 128
const maxInternEntries = 256

proc lentCell(p: ProcessState, s: string): Value =
  ## String cell copied directly from borrowed bytes (powpow lent
  ## strings stay valid for the synchronous dispatch; the cell owns
  ## its bytes afterwards). Short strings go through the run's
  ## bounded content-intern table first: header values, paths and
  ## peer addresses repeat across requests, and sharing one rooted
  ## cell per distinct short string removes most per-request string
  ## allocation (strings are immutable, so sharing is unobservable).
  if s.len == 0:
    return cachedEmptyStr(p)
  if s.len <= maxInternStrLen:
    discard cachedEmptyStr(p) # initializes the intern table
    if s in p.httpStrIntern:
      return p.httpStrIntern[s]
    let v = newStringValue(p.rt, cast[ptr UncheckedArray[char]](
      addr s[0]), s.len)
    if p.httpStrIntern.len < maxInternEntries:
      discard pushRoot(p.rt, v)
      p.httpStrIntern[s] = v
    return v
  newStringValue(p.rt, cast[ptr UncheckedArray[char]](addr s[0]), s.len)

proc setCell(rt: Runtime, obj: Value, key: string, val: Value) =
  discard pushRoot(rt, val)
  setPropValue(rt, obj, key, val)
  discard popRoot(rt)

proc buildReqValue(p: ProcessState; req: HttpRequest;
    res: HttpResponse): Value =
  ## Eager request snapshot ({method, path, query, url, headers, body,
  ## clientIp, multipart}) built directly as vancode cells: lent
  ## powpow strings copy once into cells (the HostValue round-trip
  ## copied them up to three times per request). The multipart
  ## subtree keeps the HostValue path (rare, complete uploads only).
  let rt = p.rt
  let hdrsObj = newObjectValue(rt)
  discard pushRoot(rt, hdrsObj)
  for k, v in req.getHeaders().pairs:
    setCell(rt, hdrsObj, k, lentCell(p, v))
  let mp =
    try: req.getMultipart()
    except CatchableError: nil
  var multiVal: Value
  if mp != nil and mp.isComplete():
    var multiFields = initOrderedTable[string, HostValue]()
    var multiFiles: seq[HostValue] = @[]
    for b in mp.boundaries():
      if b.fieldName.len == 0:
        continue
      if b.dataType == MultipartFile:
        var f = initOrderedTable[string, HostValue]()
        f["field"] = hvString(snap(b.fieldName))
        f["filename"] = hvString(snap(b.fileName))
        f["contentType"] = hvString(snap(b.fileType))
        f["size"] = hvInt(b.fileSize)
        f["path"] = hvString(snap(b.filePath))
        multiFiles.add(hvObject(f))
      else:
        let v = hvString(snap(b.value))
        if multiFields.hasKey(b.fieldName):
          let cur = multiFields[b.fieldName]
          if cur.kind == hvArray:
            var arr = cur.arrVal
            arr.add(v)
            multiFields[b.fieldName] = hvArray(arr)
          else:
            multiFields[b.fieldName] = hvArray(@[cur, v])
        else:
          multiFields[b.fieldName] = v
    var multi = initOrderedTable[string, HostValue]()
    multi["fields"] = hvObject(multiFields)
    multi["files"] = hvArray(multiFiles)
    multiVal = fromHostValue(rt, hvObject(multi))
  else:
    # No multipart payload: `null` instead of allocating an empty
    # {fields, files} subtree per request. Concarne's readers treat
    # null exactly like the empty shape (`raw.multipart || ...`).
    multiVal = nullValue()
  discard pushRoot(rt, multiVal) # root in both branches until set below
  let obj = newObjectValue(rt)
  discard pushRoot(rt, obj)
  setCell(rt, obj, "method", methodCell(p, req.getMethod()))
  setCell(rt, obj, "path", lentCell(p, req.getPath()))
  setCell(rt, obj, "query", lentCell(p, req.getQuery()))
  setCell(rt, obj, "url", lentCell(p, req.getUrl()))
  setCell(rt, obj, "headers", hdrsObj)
  let bodyBytes = req.getBody()
  if bodyBytes.len > 0:
    setCell(rt, obj, "body", newStringValue(rt,
      cast[ptr UncheckedArray[char]](addr bodyBytes[0]), bodyBytes.len))
  else:
    setCell(rt, obj, "body", cachedEmptyStr(p))
  var clientIp = ""
  try:
    clientIp = res.getClientIp()
  except CatchableError:
    clientIp = ""
  setCell(rt, obj, "clientIp", lentCell(p, clientIp))
  setCell(rt, obj, "multipart", multiVal)
  discard popRoot(rt) # multiVal
  discard popRoot(rt) # obj
  discard popRoot(rt) # hdrsObj
  obj

proc headerValues(hdrs: var seq[(string, string)]; k: string;
    v: HostValue): bool =
  ## Appends one header's value(s): strings once, arrays of strings as
  ## repeated headers (e.g. multiple Set-Cookie). False on anything else.
  case v.kind
  of hvString:
    hdrs.add((k, v.strVal))
    true
  of hvArray:
    for item in v.arrVal:
      if item.kind != hvString:
        return false
      hdrs.add((k, item.strVal))
    true
  else:
    false

proc hostToJsonNode(v: HostValue, depth: int): JsonNode =
  if depth > maxHostValueDepth:
    raise newException(CatchableError,
      "value is too deeply nested or circular")
  case v.kind
  of hvUndefined, hvBytes, hvOther:
    raise newException(CatchableError, "value is not JSON-serializable")
  of hvNull:
    result = newJNull()
  of hvBool:
    result = %v.boolVal
  of hvInt:
    result = %v.intVal
  of hvFloat:
    if v.floatVal != v.floatVal or v.floatVal == Inf or
        v.floatVal == -Inf:
      result = newJNull()
    else:
      result = %v.floatVal
  of hvString:
    result = %v.strVal
  of hvArray:
    result = newJArray()
    for item in v.arrVal:
      if item.kind in {hvUndefined, hvOther}:
        result.add(newJNull())
      else:
        result.add(hostToJsonNode(item, depth + 1))
  of hvObject:
    result = newJObject()
    for k, item in v.objVal.pairs:
      if item.kind in {hvUndefined, hvOther}:
        continue
      result[k] = hostToJsonNode(item, depth + 1)

const fileOwnedHeaders = ["content-type", "content-length",
  "content-range", "connection", "date"]

proc fileMimeType(path: string): string =
  ## Bare MIME for the file-serving paths (powpow convention).
  let ext = splitFile(path).ext
  if isExtension(ext):
    let m = getMimeType(ext)
    if m.isSome:
      return m.get()
  "application/octet-stream"

proc dispositionEncode(name: string): string =
  ## Percent-encodes a filename for RFC 5987 `filename*`.
  const attrChars = {'A'..'Z', 'a'..'z', '0'..'9', '!', '#', '$', '&',
    '+', '-', '.', '^', '_', '`', '|', '~'}
  for i in 0 ..< name.len:
    let b = name[i]
    if b in attrChars:
      result.add(b)
    else:
      result.add('%')
      result.add("0123456789ABCDEF"[ord(b) shr 4])
      result.add("0123456789ABCDEF"[ord(b) and 0xF])

proc fileDisposition(name: string): string =
  ## Content-Disposition for an attachment filename.
  var plain = name.len > 0
  for c in name:
    if ord(c) < 32 or ord(c) > 126 or c == '"' or c == ';' or c == '\\':
      plain = false
      break
  if plain:
    return "attachment; filename=\"" & name & "\""
  "attachment; filename=\"download\"; filename*=UTF-8''" &
    dispositionEncode(name)

proc serveFileReturn(p: ProcessState; req: HttpRequest;
    res: HttpResponse; snap: HostValue; headOnly: bool) =
  ## `{file: path, attachment?, stream?, headers?}` via powpow
  ## serveFile/streamFile (ETag/Range/304 owned by powpow).
  var attachName = ""
  if "attachment" in snap.objVal:
    let a = snap.objVal["attachment"]
    case a.kind
    of hvUndefined:
      discard
    of hvBool:
      if a.boolVal:
        attachName = extractFilename(snap.objVal["file"].strVal)
    of hvString:
      if a.strVal.len > 0:
        attachName = a.strVal
    else:
      res.sendError(Http500,
        "handler attachment must be a boolean or filename")
      return
  var chunk = 0
  if "stream" in snap.objVal:
    let s = snap.objVal["stream"]
    case s.kind
    of hvUndefined:
      discard
    of hvBool:
      if s.boolVal:
        chunk = DefaultChunkSize
    of hvInt:
      chunk = int(s.intVal)
    of hvFloat:
      let ci = int(s.floatVal)
      if float(ci) != s.floatVal or ci <= 0:
        res.sendError(Http500,
          "handler stream must be true or a chunk size")
        return
      chunk = ci
    else:
      res.sendError(Http500,
        "handler stream must be true or a chunk size")
      return
    if chunk < 0:
      res.sendError(Http500,
        "handler stream must be true or a chunk size")
      return
  var hdrs: seq[(string, string)] = @[]
  if "headers" in snap.objVal:
    let h = snap.objVal["headers"]
    if h.kind == hvObject:
      for k, v in h.objVal.pairs:
        if k.toLowerAscii() in fileOwnedHeaders:
          continue
        if not headerValues(hdrs, k, v):
          res.sendError(Http500, "handler header values must be strings")
          return
    elif h.kind != hvUndefined:
      res.sendError(Http500, "handler headers must be an object")
      return
  let path = snap.objVal["file"].strVal
  if headOnly:
    var size = -1'i64
    var mtime: times.Time
    try:
      size = getFileSize(path)
      mtime = getLastModificationTime(path)
    except OSError, IOError:
      discard
    if size < 0:
      res.status(Http404)
        .header("Content-Type", "text/plain; charset=utf-8")
        .send("File not found")
      return
    res.status(Http200)
    for (k, v) in hdrs:
      res.header(k, v)
    res.header("Content-Type", fileMimeType(path))
      .header("Accept-Ranges", "bytes")
      .header("ETag", "\"" & $size & "-" & $mtime.toUnix() & "\"")
      .header("Last-Modified",
        format(mtime, "ddd, dd MMM yyyy HH:mm:ss") & " GMT")
    if attachName.len > 0:
      res.header("Content-Disposition", fileDisposition(attachName))
    res.send("")
    return
  for (k, v) in hdrs:
    res.header(k, v)
  if attachName.len > 0:
    res.header("Content-Disposition", fileDisposition(attachName))
  if chunk > 0:
    res.streamFile(path, req, chunk)
  elif not res.serveFile(req, path):
    res.status(Http404)
      .header("Content-Type", "text/plain; charset=utf-8")
      .send("File not found")

proc serveReturn(p: ProcessState; req: HttpRequest; res: HttpResponse;
    ret: Value; headOnly: bool) =
  ## Handler return value -> wire response (mirrors the JSC
  ## httpOnRequest response paths, minus lazy-req machinery).
  let rt = p.rt
  if isEmpty(ret) or isUndefined(ret) or isNull(ret):
    res.status(Http200).send("")
    return
  if isStringValue(ret):
    res.status(Http200)
      .header("Content-Type", "text/plain; charset=utf-8")
      .send(if headOnly: "" else: asString(rt, ret))
    return
  # Object shapes read from a snapshot (binary byte-array bodies are
  # probed on the live value first, like the JSC fast path).
  if isObjectValue(ret):
    let fileV = getProp(rt, ret, "file")
    if not (isEmpty(fileV) or isUndefined(fileV)):
      if isStringValue(fileV) and asString(rt, fileV).len > 0:
        let snap = toHostValue(rt, ret)
        serveFileReturn(p, req, res, snap, headOnly)
        return
      res.sendError(Http500, "handler file must be a path string")
      return
  if isBool(ret) or isNumber(ret) or isArrayValue(ret):
    # Scalar/array returns serialize as JSON (generic JSC path).
    let snap = toHostValue(rt, ret)
    let node = hostToJsonNode(snap, 0)
    res.status(Http200).header("Content-Type", "application/json")
      .send(if headOnly: "" else: $node)
    return
  if not isObjectValue(ret):
    res.sendError(Http500, "handler returned non-serializable value")
    return
  # Lean live reads (no deep snapshot of the return object): fields
  # are read directly; only JSON-serialized bodies materialize a
  # HostValue subtree. Presence mirrors the snapshot semantics
  # (undefined-valued fields read as absent).
  var code = Http200
  let statusV = getProp(rt, ret, "status")
  if not isEmpty(statusV) and not isUndefined(statusV):
    if not isInt32(statusV) or asInt32(statusV) < 100 or
        asInt32(statusV) > 599:
      res.sendError(Http500, "handler status must be 100..599")
      return
    code = HttpCode(int(asInt32(statusV)))
  var hdrs: seq[(string, string)] = @[]
  let headersV = getProp(rt, ret, "headers")
  if not isEmpty(headersV) and not isUndefined(headersV):
    if not isObjectValue(headersV):
      res.sendError(Http500, "handler headers must be an object")
      return
    for (k, v) in propertyEntries(rt, headersV, true):
      if isStringValue(v):
        hdrs.add((k, asString(rt, v)))
      elif isArrayValue(v):
        for i in 0 ..< arrayLength(v):
          let item = arrayGet(v, i)
          if isStringValue(item):
            hdrs.add((k, asString(rt, item)))
          else:
            res.sendError(Http500,
              "handler header values must be strings")
            return
      else:
        res.sendError(Http500, "handler header values must be strings")
        return
  var body = ""
  var bodyBytes: seq[byte] = @[]
  var bodyIsBytes = false
  var bodyIsJson = false
  # Byte-array bodies (number arrays) go out binary, like the JSC
  # Uint8Array fast path (plain JS arrays take this path too in
  # the subset; document deviation from JSON-array bodies).
  let liveBody = getProp(rt, ret, "body")
  if not isEmpty(liveBody) and not isUndefined(liveBody):
    if isStringValue(liveBody):
      body = asString(rt, liveBody)
    elif isBytesValue(liveBody) or isArrayBufferValue(liveBody):
      let (okB, sB) = valueBytes(rt, liveBody)
      if okB:
        bodyBytes = @[]
        for ch in sB:
          bodyBytes.add(byte(uint8(ch)))
        bodyIsBytes = true
    elif isArrayValue(liveBody):
      var okBin = true
      for i in 0 ..< arrayLength(liveBody):
        let item = arrayGet(liveBody, i)
        if isInt32(item) or isDouble(item):
          bodyBytes.add(byte(int64(toNumberValue(item)) and 0xFF))
        else:
          okBin = false
          break
      if okBin:
        bodyIsBytes = true
      else:
        body = $hostToJsonNode(toHostValue(rt, liveBody), 0)
        bodyIsJson = true
    elif isNull(liveBody):
      discard
    else:
      body = $hostToJsonNode(toHostValue(rt, liveBody), 0)
      bodyIsJson = true
  if headOnly or code in {Http101, Http204, Http205, Http304}:
    body = ""
    bodyBytes = @[]
    bodyIsJson = false
    bodyIsBytes = false
  var hasContentType = false
  for (k, v) in hdrs:
    if k.toLowerAscii() == "content-type":
      hasContentType = true
      break
  if not hasContentType and (body.len > 0 or bodyBytes.len > 0):
    hdrs.add(("Content-Type",
      if bodyIsJson: "application/json"
      elif bodyIsBytes: "application/octet-stream"
      else: "text/plain; charset=utf-8"))
  res.status(code)
  for (k, v) in hdrs:
    res.header(k, v)
  if bodyIsBytes:
    res.send(bodyBytes)
  else:
    res.send(body)

proc httpOnRequest(req: HttpRequest; res: HttpResponse) {.gcsafe.} =
  ## powpow dispatch on the loop thread (the JS thread).
  {.cast(gcsafe).}:
    let srvKey = cast[pointer](res.server)
    if not httpServers.hasKey(srvKey):
      res.sendError(Http500, "server closed")
      return
    let e = httpServers[srvKey]
    let p = e.process
    let headOnly = req.getMethod() == HttpHead
    let reqVal = buildReqValue(p, req, res)
    if isEmpty(reqVal):
      res.sendError(Http500, "out of memory")
      return
    let rt = p.rt
    discard pushRoot(rt, reqVal)
    var argArr: array[1, Value]
    argArr[0] = reqVal
    let (ret, status) = p.executor(e.handlerFn,
      cast[ptr UncheckedArray[Value]](unsafeAddr argArr[0]), 1,
      undefinedValue())
    discard popRoot(rt)
    # The handler ran: multipart uploads streamed to tmpfiles during
    # parsing; drop them now (handed-out paths stay valid only while
    # the handler runs). Non-multipart requests carry no streamer.
    try:
      if req.streamer != nil:
        req.streamer.cleanup()
    except CatchableError:
      discard
    if status == runUncaughtThrow:
      if not p.hasAsyncThrown and not p.hasTimerThrown:
        p.hasAsyncThrown = true
        p.firstAsyncThrown = ret
      res.sendError(Http500, "handler threw")
      return
    if not isRunOk(status):
      if p.timerRunError == 0:
        p.timerRunError = status
      res.sendError(Http500, "handler threw")
      if p.loop != nil:
        p.loop.stop()
      return
    if p.exitRequested:
      return
    try:
      serveReturn(p, req, res, ret, headOnly)
    except CatchableError:
      try:
        res.sendError(Http500, "handler threw")
      except CatchableError:
        discard

proc serveOptNum(opts: HostValue; name, key: string;
    allowZero: bool): int =
  ## One numeric serve opt, -1 when absent/undefined.
  let f = optField(opts, key)
  if f.kind == hvUndefined:
    return -1
  var v = -1
  case f.kind
  of hvInt: v = int(f.intVal)
  of hvFloat: v = int(f.floatVal)
  else:
    raise httpErr(name & ": opts." & key & " must be a number")
  if v < 0 or (v == 0 and not allowZero):
    raise httpErr(name & ": opts." & key &
      (if allowZero: " must be >= 0" else: " must be positive"))
  v

proc serveOptBool(opts: HostValue; name, key: string): tuple[present: bool, v: bool] =
  ## One boolean serve opt; absent/undefined means not present.
  let f = optField(opts, key)
  if f.kind == hvUndefined:
    return (false, false)
  if f.kind != hvBool:
    raise httpErr(name & ": opts." & key & " must be a boolean")
  (true, f.boolVal)

proc parseServeOpts(opts: HostValue; name: string): HttpSettings =
  ## Reads the serve knobs into a powpow `HttpSettings` starting from
  ## `defaultHttpSettings()` (the const defaults, so absent opts keep
  ## powpow behavior): numeric timeouts/caps, `compressEnabled` and
  ## `proxyProtocol` booleans, `compressLevel` 0..9. Garbage types
  ## raise with the full `name: ...` message.
  result = defaultHttpSettings()
  let ka = serveOptNum(opts, name, "keepAliveMs", true)
  if ka >= 0:
    result.keepAliveMs = ka
  let rt = serveOptNum(opts, name, "readTimeoutMs", true)
  if rt >= 0:
    result.readTimeoutMs = rt
  let sw = serveOptNum(opts, name, "timeoutSweepMs", true)
  if sw >= 0:
    result.timeoutSweepMs = sw
  let ws = serveOptNum(opts, name, "wsIdleTimeoutMs", true)
  if ws >= 0:
    result.wsIdleTimeoutMs = ws
  let mb = serveOptNum(opts, name, "maxBodySize", false)
  if mb >= 0:
    result.maxBodySize = int64(mb)
  let msb = serveOptNum(opts, name, "maxStreamBodySize", true)
  if msb >= 0:
    result.maxStreamBodySize = int64(msb)
  let minb = serveOptNum(opts, name, "minStreamBodySize", true)
  if minb >= 0:
    result.minStreamBodySize = int64(minb)
  let mf = serveOptNum(opts, name, "maxFileSize", true)
  if mf >= 0:
    result.maxFileSize = int64(mf)
  let mfd = serveOptNum(opts, name, "maxFieldSize", true)
  if mfd >= 0:
    result.maxFieldSize = int64(mfd)
  let mc = serveOptNum(opts, name, "maxConnections", true)
  if mc >= 0:
    result.maxConnections = mc
  let mp = serveOptNum(opts, name, "maxPipelineDepth", true)
  if mp >= 0:
    result.maxPipelineDepth = mp
  let ce = serveOptBool(opts, name, "compressEnabled")
  if ce.present:
    result.compressEnabled = ce.v
  let cml = serveOptNum(opts, name, "compressMinLen", true)
  if cml >= 0:
    result.compressMinLen = cml
  let cl = serveOptNum(opts, name, "compressLevel", true)
  if cl >= 0:
    if cl > 9:
      raise httpErr(name & ": opts.compressLevel must be 0..9")
    result.compressLevel = cl
  let pp = serveOptBool(opts, name, "proxyProtocol")
  if pp.present:
    result.proxyProtocol = pp.v

proc serveOptWorkers(opts: HostValue; name: string): int =
  ## Reads opts.workers (1..64, default 1): total serving runtimes
  ## including the main one.
  let f = optField(opts, "workers")
  if f.kind == hvUndefined:
    return 1
  var v = -1
  case f.kind
  of hvInt: v = int(f.intVal)
  of hvFloat: v = int(f.floatVal)
  else:
    raise httpErr(name & ": opts.workers must be a number")
  if v < 1 or v > 64:
    raise httpErr(name & ": opts.workers must be 1..64")
  v

proc closeServerEntry(e: ServerEntry) =
  httpServers.del(cast[pointer](e.server))
  decPendingWork(e.process)
  try:
    e.server.close()
  except CatchableError:
    discard

bridge.init proc(module: bridge.Module) =
  exportObject:

    module.registerFn fetch(url: string, optsObj ?: HostValue):
      ## http.fetch(url[, {method, headers, body, timeoutMs}])
      ##   -> Promise<{status, statusText, headers, body}>
      var o: FetchOpts
      try:
        o = parseOpts(optsObj, "fetch", true, true)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        fetchAsync(module.ctx.process, ctx, url, o, "fetch")
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn get(url: string, optsObj ?: HostValue):
      ## http.get(url[, {headers, timeoutMs}]) -> response object
      var o: FetchOpts
      try:
        o = parseOpts(optsObj, "get", false, false)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        fetchAsync(module.ctx.process, ctx, url, o, "get")
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn post(url: string, body: string,
        optsObj ?: HostValue):
      ## http.post(url, body[, {headers, timeoutMs}]) -> response object
      var o: FetchOpts
      try:
        o = parseOpts(optsObj, "post", false, false)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      o.meth = HttpPost
      o.body = body
      try:
        fetchAsync(module.ctx.process, ctx, url, o, "post")
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn put(url: string, body: string,
        optsObj ?: HostValue):
      ## http.put(url, body[, {headers, timeoutMs}]) -> response object
      var o: FetchOpts
      try:
        o = parseOpts(optsObj, "put", false, false)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      o.meth = HttpPut
      o.body = body
      try:
        fetchAsync(module.ctx.process, ctx, url, o, "put")
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn patch(url: string, body: string,
        optsObj ?: HostValue):
      ## http.patch(url, body[, {headers, timeoutMs}]) -> response object
      var o: FetchOpts
      try:
        o = parseOpts(optsObj, "patch", false, false)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      o.meth = HttpPatch
      o.body = body
      try:
        fetchAsync(module.ctx.process, ctx, url, o, "patch")
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn delete(url: string, optsObj ?: HostValue):
      ## http.delete(url[, {headers, timeoutMs}]) -> response object
      var o: FetchOpts
      try:
        o = parseOpts(optsObj, "delete", false, false)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      o.meth = HttpDelete
      try:
        fetchAsync(module.ctx.process, ctx, url, o, "delete")
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn head(url: string, optsObj ?: HostValue):
      ## http.head(url[, {headers, timeoutMs}]) -> response object
      ## (body is always "")
      var o: FetchOpts
      try:
        o = parseOpts(optsObj, "head", false, false)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      o.meth = HttpHead
      try:
        fetchAsync(module.ctx.process, ctx, url, o, "head")
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn options(url: string, optsObj ?: HostValue):
      ## http.options(url[, {headers, timeoutMs}]) -> response object
      var o: FetchOpts
      try:
        o = parseOpts(optsObj, "options", false, false)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      o.meth = HttpOptions
      try:
        fetchAsync(module.ctx.process, ctx, url, o, "options")
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn serve(port: int64, second: Value,
        third ?: Value, handler ?: Value):
      ## http.serve(port[, host][, opts], handler) -> {port, host}
      ## opts are powpow HttpSettings knobs (timeouts, body caps,
      ## compression, PROXY protocol) plus `workers` (1..64); absent
      ## opts keep the powpow const defaults.
      if port < 1 or port > 65535:
        return throwError(ctx, "serve: port must be 1..65535", exception)
      let portNum = int(port)
      var host = "127.0.0.1"
      var sopts: HttpSettings
      var haveOpts = false
      var workerCount = 1
      var handlerV = emptyValue()
      proc typeMismatch(rt: Runtime, exception: ptr Value;
          field, got, want, docBlock: string): Value =
        throwError(rt,
          "type mismatch parameter: `" & field & "`. Got `" & got &
          "`, expected `" & want & "`" &
          (if docBlock.len > 0: "\n" & docBlock else: ""),
          exception, "TypeError")
      if isFunctionValue(handler):
        if not isStringValue(second):
          return typeMismatch(ctx, exception, "host",
            valueTypeName(ctx, second), "string", docBlock)
        host = asString(ctx, second)
        if not isObjectValue(third):
          return typeMismatch(ctx, exception, "opts",
            valueTypeName(ctx, third), "object", docBlock)
        try:
          sopts = parseServeOpts(toHostValue(ctx, third), "serve")
          workerCount = serveOptWorkers(toHostValue(ctx, third), "serve")
        except CatchableError as e:
          return throwError(ctx, e.msg, exception)
        haveOpts = true
        handlerV = handler
      elif isFunctionValue(third):
        if isStringValue(second):
          host = asString(ctx, second)
        elif isObjectValue(second):
          try:
            sopts = parseServeOpts(toHostValue(ctx, second), "serve")
            workerCount = serveOptWorkers(toHostValue(ctx, second),
              "serve")
          except CatchableError as e:
            return throwError(ctx, e.msg, exception)
          haveOpts = true
        else:
          return typeMismatch(ctx, exception, "hostOrOpts",
            valueTypeName(ctx, second), "string|object", docBlock)
        handlerV = third
      elif isFunctionValue(second):
        handlerV = second
      else:
        return typeMismatch(ctx, exception, "handler",
          valueTypeName(ctx, second), "function", docBlock)
      let p = module.ctx.process
      let rt2 = ctx
      # Multi-worker serving: the main runtime adopts one shared
      # listen socket and spawns workerCount-1 threads that each
      # re-run the whole program on a fresh runtime (their serve
      # adopts the same fd). Workers never spawn further workers.
      let spawnWorkers = workerCount > 1 and not jsWorkerMode.active
      if spawnWorkers and httpWorkerSpawner == nil:
        return throwError(ctx,
          "serve: opts.workers > 1 is not available in this embedding",
          exception)
      rootAsyncValue(p, rt2, handlerV)
      let lp = ensureLoop(p)
      var server = newHttpServer(lp, populate = false)
      if haveOpts:
        server.applySettings(sopts)
      server.handler = httpOnRequest
      try:
        if jsWorkerMode.active:
          server.adoptListenFd(SocketHandle(jsWorkerMode.listenFd))
        elif spawnWorkers:
          let fd = createListenSocket(host, portNum)
          server.adoptListenFd(fd)
          httpWorkerSpawner(p, cint(fd), workerCount - 1)
        else:
          server.listen(host, portNum)
      except CatchableError as e:
        try:
          server.close()
        except CatchableError:
          discard
        return throwError(ctx, "serve: " & e.msg, exception)
      httpServers[cast[pointer](server)] = ServerEntry(process: p,
        server: server, handlerFn: handlerV, port: portNum, host: host)
      inc p.pendingWork
      var info = initOrderedTable[string, HostValue]()
      info["port"] = hvInt(int64(portNum))
      info["host"] = hvString(host)
      toJS(ctx, hvObject(info))

    module.registerFn close(port: int64):
      ## http.close(port) -> bool
      if port < 1 or port > 65535:
        return throwError(ctx, "close: port must be 1..65535", exception)
      let portNum = int(port)
      var target: ServerEntry
      var found = false
      for e in httpServers.values:
        if e.port == portNum:
          target = e
          found = true
          break
      if not found:
        return throwError(ctx, "close: no server on port " & $portNum,
          exception)
      try:
        closeServerEntry(target)
      except CatchableError as err:
        return throwError(ctx, "close: " & err.msg, exception)
      toJS(ctx, true)
