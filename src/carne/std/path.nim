# Native std/path provider for the vancode JS engine.
#
# Pure Nim parsing/formatting over openparser/path plus vancode value
# bindings. No JavaScriptCore types are used; members are declared
# through the native bridge macros.

import std/[math, options, strutils, tables]

import pkg/openparser/path

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

# Memoized normalize/join results (pure functions of their text
# input; build and server workloads repeat the same paths). Cleared
# wholesale at the cap.
var normalizeCache = initTable[string, string]()
var joinCache = initTable[string, string]()

proc cachePut(t: var Table[string, string], k: string, v: string) =
  if t.len >= 8192:
    t.clear()
  t[k] = v

proc stringArrayValue(rt: Runtime, xs: seq[string]): Value =
  result = newArrayValue(rt, xs.len)
  discard pushRoot(rt, result)
  for s in xs:
    let sv = hostStringValue(rt, s)
    discard pushRoot(rt, sv)
    arrayPush(result, sv)
    discard popRoot(rt)
  discard popRoot(rt)

proc queryArrayValue(rt: Runtime, query: seq[QueryParam]): Value =
  result = newArrayValue(rt, query.len)
  discard pushRoot(rt, result)
  for param in query:
    let qobj = newObjectValue(rt)
    discard pushRoot(rt, qobj)
    setStringProp(rt, qobj, "key", param.key)
    setStringProp(rt, qobj, "value", param.value)
    arrayPush(result, qobj)
    discard popRoot(rt)
  discard popRoot(rt)

proc pathToValue(rt: Runtime, p: Path): Value =
  let obj = newObjectValue(rt)
  discard pushRoot(rt, obj)
  setStringProp(rt, obj, "kind", ($p.kind)[2 .. ^1].toLowerAscii())
  if p.isLocal:
    if p.drive.isSome:
      setStringProp(rt, obj, "drive", p.drive.get())
    setBoolProp(rt, obj, "absolute", p.isAbsolute)
    let segs = stringArrayValue(rt, p.segments)
    discard pushRoot(rt, segs)
    setProp(rt, obj, "segments", segs)
    discard popRoot(rt)
    if p.localExt.isSome:
      setStringProp(rt, obj, "ext", p.localExt.get())
  else:
    setStringProp(rt, obj, "scheme", p.scheme)
    if p.auth.isSome:
      let a = p.auth.get()
      setStringProp(rt, obj, "user", a.user)
      if a.password.isSome:
        setStringProp(rt, obj, "password", a.password.get())
    setStringProp(rt, obj, "host", p.host)
    if p.port.isSome:
      setIntProp(rt, obj, "port", int32(p.port.get()))
    setStringProp(rt, obj, "path", p.path)
    let segs = stringArrayValue(rt, p.pathSegments)
    discard pushRoot(rt, segs)
    setProp(rt, obj, "segments", segs)
    discard popRoot(rt)
    let q = queryArrayValue(rt, p.query)
    discard pushRoot(rt, q)
    setProp(rt, obj, "query", q)
    discard popRoot(rt)
    if p.fragment.isSome:
      setStringProp(rt, obj, "fragment", p.fragment.get())
    if p.ext.isSome:
      setStringProp(rt, obj, "ext", p.ext.get())
  discard popRoot(rt)
  obj

proc typeName(v: Value): string =
  if isUndefined(v) or isEmpty(v): "undefined"
  elif isNull(v): "null"
  elif isBool(v): "boolean"
  elif isNumber(v): "number"
  elif isStringValue(v): "string"
  elif isArrayValue(v): "array"
  elif isObjectValue(v): "object"
  else: "unknown"

proc reqStrProp(rt: Runtime, v: Value, key: string): string =
  let pv = getProp(rt, v, key)
  if isNullOrUndefined(pv):
    raise newException(CatchableError, "missing \"" & key & "\"")
  if not isStringValue(pv):
    raise newException(CatchableError, "\"" & key & "\" must be a string, got " &
      typeName(pv))
  latinStringCopy(rt, pv)

proc optStrProp(rt: Runtime, v: Value, key: string): Option[string] =
  let pv = getProp(rt, v, key)
  if isNullOrUndefined(pv):
    return none(string)
  if isStringValue(pv):
    return some(latinStringCopy(rt, pv))
  raise newException(CatchableError, "\"" & key & "\" must be a string, got " &
    typeName(pv))

proc optBoolProp(rt: Runtime, v: Value, key: string; dflt = false): bool =
  let pv = getProp(rt, v, key)
  if isNullOrUndefined(pv):
    return dflt
  if isBool(pv):
    return toBoolValue(pv)
  raise newException(CatchableError, "\"" & key & "\" must be a boolean, got " &
    typeName(pv))

proc optIntProp(rt: Runtime, v: Value, key: string): Option[int] =
  let pv = getProp(rt, v, key)
  if isNullOrUndefined(pv):
    return none(int)
  if isInt32(pv) or isDouble(pv):
    let d = toNumberValue(pv)
    if d == trunc(d) and d >= -9007199254740991.0 and d <= 9007199254740991.0:
      return some(int(d))
    raise newException(CatchableError, "\"" & key &
      "\" must be an integer, got non-integral number")
  raise newException(CatchableError, "\"" & key &
    "\" must be a number, got " & typeName(pv))

proc reqStrArrayProp(rt: Runtime, v: Value, key: string): seq[string] =
  let pv = getProp(rt, v, key)
  if isNullOrUndefined(pv):
    raise newException(CatchableError, "missing \"" & key & "\"")
  if not isArrayValue(pv):
    raise newException(CatchableError, "\"" & key & "\" must be an array, got " &
      typeName(pv))
  for i in 0 ..< arrayLength(pv):
    let item = arrayGet(pv, i)
    if not isStringValue(item):
      raise newException(CatchableError, "\"" & key &
        "\" entries must be strings, got " & typeName(item))
    result.add(latinStringCopy(rt, item))

proc readQuery(rt: Runtime, v: Value): seq[QueryParam] =
  let qv = getProp(rt, v, "query")
  if isNullOrUndefined(qv):
    return @[]
  if not isArrayValue(qv):
    raise newException(CatchableError, "\"query\" must be an array, got " &
      typeName(qv))
  for i in 0 ..< arrayLength(qv):
    let item = arrayGet(qv, i)
    if not isObjectValue(item):
      raise newException(CatchableError,
        "\"query\" entries must be {key, value} objects")
    let k = getProp(rt, item, "key")
    let val = getProp(rt, item, "value")
    if not isStringValue(k) or not isStringValue(val):
      raise newException(CatchableError,
        "\"query\" entries must be {key, value} strings")
    result.add((key: latinStringCopy(rt, k), value: latinStringCopy(rt, val)))

proc pathKindFromString(s: string): PathKind =
  case s
  of "local": pkLocal
  of "web": pkWeb
  of "ssh": pkSSH
  of "git": pkGit
  of "ftp": pkFTP
  of "sftp": pkSFTP
  of "mail": pkMail
  of "unknown": pkUnknown
  else:
    raise newException(CatchableError, "unknown kind \"" & s & "\"")

proc splitLocalSegments(p: string): seq[string] =
  result = @[]
  for seg in p.split('/'):
    if seg.len > 0:
      result.add(seg)

proc jsToPath(rt: Runtime, v: Value): Path =
  if not isObjectValue(v):
    raise newException(CatchableError, "expected object, got " & typeName(v))
  let kind = reqStrProp(rt, v, "kind")
  let k = pathKindFromString(kind)
  if k == pkLocal:
    let absolute = optBoolProp(rt, v, "absolute")
    let segs = if hasProp(rt, v, "segments"):
      reqStrArrayProp(rt, v, "segments")
    else:
      @[]
    let drive = optStrProp(rt, v, "drive")
    result = Path(raw: "", kind: pkLocal, isLocal: true, drive: drive,
      isAbsolute: absolute, segments: segs, localExt: none(string))
  else:
    let scheme = reqStrProp(rt, v, "scheme")
    let user = optStrProp(rt, v, "user")
    var auth = none(AuthInfo)
    if user.isSome:
      auth = some(AuthInfo(user: user.get(), password: optStrProp(rt, v,
        "password")))
    elif hasProp(rt, v, "password"):
      let pw = getProp(rt, v, "password")
      if not isNullOrUndefined(pw):
        raise newException(CatchableError, "\"password\" needs \"user\"")
    let host = reqStrProp(rt, v, "host")
    let port = optIntProp(rt, v, "port")
    var pathStr = ""
    if hasProp(rt, v, "path"):
      let pf = getProp(rt, v, "path")
      if isStringValue(pf):
        pathStr = latinStringCopy(rt, pf)
      elif not isNullOrUndefined(pf):
        raise newException(CatchableError,
          "\"path\" must be a string, got " & typeName(pf))
    result = Path(raw: "", kind: k, isLocal: false, scheme: scheme,
      auth: auth, host: host, port: port, path: pathStr,
      pathSegments: splitLocalSegments(pathStr), query: readQuery(rt, v),
      fragment: optStrProp(rt, v, "fragment"), ext: none(string))

proc resolveDotSegments(segs: seq[string]; absolute: bool): seq[string] =
  result = @[]
  for s in segs:
    if s == "" or s == ".":
      continue
    if s == "..":
      if result.len > 0 and result[^1] != "..":
        discard result.pop()
      elif not absolute:
        result.add("..")
      continue
    result.add(s)

proc normalizeLocalParts(drive: Option[string]; absolute: bool;
    segs: seq[string]): string =
  let norm = resolveDotSegments(segs, absolute)
  result = ""
  if drive.isSome:
    result &= drive.get() & ":"
  if absolute:
    result &= "/"
  result &= norm.join("/")

proc normalizeLocalText(text: string): string =
  var p = text.replace('\\', '/')
  var drive = none(string)
  if p.len >= 2 and p[1] == ':' and p[0].isAlphaAscii():
    drive = some($p[0])
    p = p[2 .. ^1]
  let absolute = p.startsWith('/')
  normalizeLocalParts(drive, absolute, splitLocalSegments(p))

proc normalizeParsedPath(p: Path): string =
  if p.isLocal:
    normalizeLocalParts(p.drive, p.isAbsolute,
      resolveDotSegments(p.segments, p.isAbsolute))
  else:
    var q = p
    q.pathSegments = resolveDotSegments(p.pathSegments, true)
    q.path = "/" & q.pathSegments.join("/")
    if p.path.len == 0:
      q.path = ""
    elif p.path == "/":
      q.path = "/"
    elif not p.path.startsWith('/') and q.path.startsWith('/'):
      q.path = q.path[1 .. ^1]
    $q

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(text: string):
      ## path.parse(text) -> object
      try:
        pathToValue(ctx, parsePath(text))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn format(value: Value):
      ## path.format(value) -> string
      if not isObjectValue(value):
        return throwError(ctx, "format: expected object, got " &
          typeName(value), exception, "TypeError")
      try:
        latinStringValue(ctx, $jsToPath(ctx, value))
      except CatchableError as e:
        return throwError(ctx, "format: " & e.msg, exception, "TypeError")

    module.registerFn join(parts: Value):
      ## path.join(parts) -> string
      if not isArrayValue(parts):
        return throwError(ctx, "join: expected array, got " &
          typeName(parts), exception, "TypeError")
      var raw: seq[string] = @[]
      for i in 0 ..< arrayLength(parts):
        let item = arrayGet(parts, i)
        if not isStringValue(item):
          return throwError(ctx, "join: entries must be strings, got " &
            typeName(item), exception, "TypeError")
        raw.add(latinStringCopy(ctx, item))
      let joined = raw.join("/")
      if joinCache.hasKey(joined):
        return latinStringValue(ctx, joinCache[joined])
      let r = normalizeLocalText(joined)
      cachePut(joinCache, joined, r)
      latinStringValue(ctx, r)

    module.registerFn normalize(text: string):
      ## path.normalize(text) -> string
      if normalizeCache.hasKey(text):
        return latinStringValue(ctx, normalizeCache[text])
      try:
        let r = normalizeParsedPath(parsePath(text))
        cachePut(normalizeCache, text, r)
        latinStringValue(ctx, r)
      except CatchableError as e:
        return throwError(ctx, "normalize: " & e.msg, exception)
