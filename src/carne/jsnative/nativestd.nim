# Carne native JS: native Nim std registrars (libsystem level).
#
# Counterparts of the JSC modules in src/carne/std/*.nim for the sync,
# dependency-light subset: each registrar adds mangled foreign procs
# to the root module at loadLibrary time and installs a namespace
# builder (`NativeStdBuilder`) that loader.nativeRequire dispatches
# `std/<name>` to. Namespace fields are tyProc values referencing the
# registered procs (procScript = root chunk file, resolved by the VM
# through vm.importedModules / script.scripts), so `ns.foo(args)` goes
# through the normal indirect-call path.
#
# Error shapes mirror the JSC bridge contract: strict argument types
# throw the JSDoc-first-free form `fname: type mismatch parameter:
# \`pname\`. Got \`kind\`, expected \`want\`` (bridge throwTypeMismatch
# without a doc block), validation errors carry the `fname:` prefix.
# Host procs raise CatchableError; the VM converts to JS Errors.
#
# Covered: std/nanoid, std/uuid, std/env, std/path. Everything else
# (async network/db/watcher, JSC-only bridges) is not registered yet
# and native require reports it as an unknown module.

import ./wires
import std/[math, options, os, strutils, tables]
import pkg/vancode/interpreter/[chunk, sym, value, vm]
import pkg/vancode/interpreter/stdlib/[syslib, utils]
import pkg/openparser/json as ojson
import pkg/openparser/[dotenv, nanoid, path, uuid]
import ./host
import ./loader

type
  JsonNode = ojson.JsonNode

proc mismatch(fname, pname, actual, want: string): ref CatchableError =
  newException(CatchableError, fname &
    ": type mismatch parameter: `" & pname & "`. Got `" & actual &
    "`, expected `" & want & "`")

proc kindAt(args: StackView; argc, i: int): string =
  if i >= argc: "undefined" else: jsKindName(args[i])

proc reqStrArg(args: StackView; argc, i: int; fname, pname: string): string =
  if i >= argc or args[i] == nil or args[i].typeId != tyString or
      args[i].stringVal == nil:
    raise mismatch(fname, pname, kindAt(args, argc, i), "string")
  strFlat(args[i])

proc optStrArg(args: StackView; argc, i: int; fname, pname,
    dflt: string): string =
  if not argGiven(args, argc, i):
    return dflt
  reqStrArg(args, argc, i, fname, pname)

proc reqIntArg(args: StackView; argc, i: int; fname, pname: string): int64 =
  if i >= argc or args[i] == nil:
    raise mismatch(fname, pname, kindAt(args, argc, i), "integer")
  let v = args[i]
  case v.typeId
  of tyInt:
    result = v.intVal
  of tyFloat:
    if v.floatVal == trunc(v.floatVal) and
        v.floatVal >= -9007199254740991.0 and
        v.floatVal <= 9007199254740991.0:
      result = int64(v.floatVal)
    else:
      raise mismatch(fname, pname, "number", "integer")
  else:
    raise mismatch(fname, pname, jsKindName(v), "integer")

proc optIntArg(args: StackView; argc, i: int; fname, pname: string;
    dflt: int64): int64 =
  if not argGiven(args, argc, i):
    return dflt
  reqIntArg(args, argc, i, fname, pname)

proc optBoolArg(args: StackView; argc, i: int; fname, pname: string;
    dflt: bool): bool =
  if not argGiven(args, argc, i):
    return dflt
  let v = args[i]
  if v.typeId != tyBool:
    raise mismatch(fname, pname, jsKindName(v), "boolean")
  v.boolVal

proc shiftedForeign(impl: ForeignProc): ForeignProc =
  ## Drops the receiver slot: namespace calls bind the last
  ## paramCount registers, so registering a leading `recv` param
  ## keeps optional user args aligned even at zero arguments
  ## (otherwise `ns.nanoid()` binds the receiver as `size`).
  result = proc (args: StackView; argc: int): Value =
    if argc <= 1:
      impl(nil, 0)
    else:
      impl(cast[StackView](cast[uint](args) + uint(sizeof(Value))),
        argc - 1)

proc reg(state: NativeRequireState; script: Script; module: Module;
    internal: string; params: seq[TempParamDef]; impl: ForeignProc) =
  ## Registers one mangled foreign proc and records its id. addProc
  ## appends exactly one proc when impl != nil, so the pre-call length
  ## is the new proc's id. A leading receiver param is prepended
  ## (see shiftedForeign).
  let pid = script.procs.len
  var full = @[paramDef("recv", ttyAny)]
  full.add(params)
  script.addProc(module, internal, full, ttyAny,
    impl = shiftedForeign(impl))
  state.stdPids[internal] = pid

proc newNs(): Value =
  initObject(tyObjectStorage, 0)

proc nsPut(ns: Value; key: string; val: Value) =
  discard optSetWrite(ns, initValue(key), val)

proc fnVal(state: NativeRequireState; internal: string): Value =
  initValue(state.stdPids[internal], state.rootFile)

# --- std/nanoid (openparser/nanoid) ------------------------------------

proc nanoidImpl(args: StackView; argc: int): Value =
  let size = optIntArg(args, argc, 0, "nanoid", "size",
    defaultSize.int64).int
  if size <= 0 or size > 1024:
    raise newException(CatchableError,
      "nanoid: size must be 1..1024, got " & $size)
  try:
    result = initValue(nanoid(size))
  except CatchableError as e:
    raise newException(CatchableError, "nanoid: " & e.msg)

proc customAlphabetImpl(args: StackView; argc: int): Value =
  let alphabet = reqStrArg(args, argc, 0, "customAlphabet", "alphabet")
  let size = optIntArg(args, argc, 1, "customAlphabet", "size",
    defaultSize.int64).int
  if size <= 0 or size > 1024:
    raise newException(CatchableError,
      "customAlphabet: size must be 1..1024, got " & $size)
  try:
    result = initValue(customAlphabet(alphabet, size))
  except CatchableError as e:
    raise newException(CatchableError, "customAlphabet: " & e.msg)

proc nanoidNonSecureImpl(args: StackView; argc: int): Value =
  let size = optIntArg(args, argc, 0, "nanoidNonSecure", "size",
    defaultSize.int64).int
  if size <= 0 or size > 1024:
    raise newException(CatchableError,
      "nanoidNonSecure: size must be 1..1024, got " & $size)
  try:
    result = initValue(nanoidNonSecure(size))
  except CatchableError as e:
    raise newException(CatchableError, "nanoidNonSecure: " & e.msg)

proc buildNanoidNs(state: NativeRequireState): Value =
  result = newNs()
  nsPut(result, "nanoid", fnVal(state, "__std_nanoid_nanoid"))
  nsPut(result, "customAlphabet", fnVal(state, "__std_nanoid_custom"))
  nsPut(result, "nanoidNonSecure",
    fnVal(state, "__std_nanoid_nonsecure"))
  nsPut(result, "urlAlphabet", initValue(urlAlphabet))
  nsPut(result, "defaultSize", initValue(defaultSize.int64))

# --- std/uuid (openparser/uuid) ----------------------------------------

proc variantName(v: UuidVariant): string =
  case v
  of variantNCS: "ncs"
  of variantRFC4122: "rfc4122"
  of variantMicrosoft: "microsoft"
  of variantFuture: "future"

proc uuidV2Impl(fname: string): ForeignProc =
  result = proc (args: StackView; argc: int): Value =
    let domain = reqIntArg(args, argc, 0, fname, "domain")
    let localId = reqIntArg(args, argc, 1, fname, "localId")
    if domain < 0 or domain > 255:
      raise newException(CatchableError,
        fname & ": domain out of range (0..255)")
    if localId < 0 or localId > 0xFFFFFFFF:
      raise newException(CatchableError,
        fname & ": localId out of range (0..4294967295)")
    try:
      result = initValue($newUuidV2(byte(domain), uint32(localId)))
    except CatchableError as e:
      raise newException(CatchableError, fname & ": " & e.msg)

proc uuidV3Impl(fname: string): ForeignProc =
  result = proc (args: StackView; argc: int): Value =
    let namespace = reqStrArg(args, argc, 0, fname, "namespace")
    let name = reqStrArg(args, argc, 1, fname, "name")
    try:
      result = initValue($newUuidV3(parseUuid(namespace), name))
    except CatchableError as e:
      raise newException(CatchableError, fname & ": " & e.msg)

proc uuidV5Impl(fname: string): ForeignProc =
  result = proc (args: StackView; argc: int): Value =
    let namespace = reqStrArg(args, argc, 0, fname, "namespace")
    let name = reqStrArg(args, argc, 1, fname, "name")
    try:
      result = initValue($newUuidV5(parseUuid(namespace), name))
    except CatchableError as e:
      raise newException(CatchableError, fname & ": " & e.msg)

proc uuidV8Impl(fname: string): ForeignProc =
  result = proc (args: StackView; argc: int): Value =
    let data = reqStrArg(args, argc, 0, fname, "data")
    try:
      result = initValue($newUuidV8(parseUuid(data).bytes))
    except CatchableError as e:
      raise newException(CatchableError, fname & ": " & e.msg)

proc uuidGenImpl(fname: string; gen: proc(): Uuid {.closure.}): ForeignProc =
  result = proc (args: StackView; argc: int): Value =
    try:
      result = initValue($gen())
    except CatchableError as e:
      raise newException(CatchableError, fname & ": " & e.msg)

proc uuidParseImpl(fname: string): ForeignProc =
  result = proc (args: StackView; argc: int): Value =
    let s = reqStrArg(args, argc, 0, fname, "s")
    try:
      result = initValue($parseUuid(s))
    except CatchableError as e:
      raise newException(CatchableError, fname & ": " & e.msg)

proc buildUuidNs(state: NativeRequireState): Value =
  result = newNs()
  for (name, f) in [("uuid1", "uuid1"), ("v1", "uuid1"),
      ("uuid4", "uuid4"), ("v4", "uuid4"),
      ("uuid6", "uuid6"), ("v6", "uuid6"),
      ("uuid7", "uuid7"), ("v7", "uuid7")]:
    nsPut(result, name, fnVal(state, "__std_uuid_" & f))
  nsPut(result, "uuid2", fnVal(state, "__std_uuid_uuid2"))
  nsPut(result, "v2", fnVal(state, "__std_uuid_v2"))
  nsPut(result, "uuid3", fnVal(state, "__std_uuid_uuid3"))
  nsPut(result, "v3", fnVal(state, "__std_uuid_v3"))
  nsPut(result, "uuid5", fnVal(state, "__std_uuid_uuid5"))
  nsPut(result, "v5", fnVal(state, "__std_uuid_v5"))
  nsPut(result, "uuid8", fnVal(state, "__std_uuid_uuid8"))
  nsPut(result, "v8", fnVal(state, "__std_uuid_v8"))
  nsPut(result, "parse", fnVal(state, "__std_uuid_parse"))
  nsPut(result, "isValid", fnVal(state, "__std_uuid_isvalid"))
  nsPut(result, "version", fnVal(state, "__std_uuid_version"))
  nsPut(result, "variant", fnVal(state, "__std_uuid_variant"))
  nsPut(result, "isNil", fnVal(state, "__std_uuid_isnil"))
  nsPut(result, "NIL", initValue($nilUuid()))
  nsPut(result, "NAMESPACE_DNS", initValue($nsDNS))
  nsPut(result, "NAMESPACE_URL", initValue($nsURL))
  nsPut(result, "NAMESPACE_OID", initValue($nsOID))
  nsPut(result, "NAMESPACE_X500", initValue($nsX500))

# --- std/env ------------------------------------------------------------

proc envArgsImpl(argv: seq[string]): ForeignProc =
  let argvCopy = argv
  result = proc (args: StackView; argc: int): Value =
    result = initArray(argvCopy.len)
    for i, s in argvCopy:
      result.objectVal.fields[i] = initValue(s).toStorage()
    arrKindRecompute(result.objectVal)

proc envGetEnvImpl(args: StackView; argc: int): Value =
  let key = reqStrArg(args, argc, 0, "getEnv", "key")
  if not existsEnv(key):
    return nil
  initValue(getEnv(key))

proc envPutEnvImpl(args: StackView; argc: int): Value =
  let key = reqStrArg(args, argc, 0, "putEnv", "key")
  let value = reqStrArg(args, argc, 1, "putEnv", "value")
  try:
    putEnv(key, value)
  except CatchableError as e:
    raise newException(CatchableError, "putEnv: " & e.msg)
  nil

proc envDelEnvImpl(args: StackView; argc: int): Value =
  let key = reqStrArg(args, argc, 0, "delEnv", "key")
  try:
    delEnv(key)
  except CatchableError as e:
    raise newException(CatchableError, "delEnv: " & e.msg)
  nil

proc envHasEnvImpl(args: StackView; argc: int): Value =
  initValue(existsEnv(reqStrArg(args, argc, 0, "hasEnv", "key")))

proc envParseImpl(args: StackView; argc: int): Value =
  let text = reqStrArg(args, argc, 0, "parse", "text")
  try:
    var local = initTable[string, string]()
    var cmdCache = initTable[string, string]()
    result = newNs()
    for e in parseEnv(text):
      let v = if e.expand: expandValue(e.value, local, cmdCache)
        else: e.value
      local[e.key] = v
      nsPut(result, e.key, initValue(v))
  except CatchableError as e:
    raise newException(CatchableError, "parse: " & e.msg)

proc envLoadImpl(args: StackView; argc: int): Value =
  let path = optStrArg(args, argc, 0, "load", "path", ".env")
  let ovr = optBoolArg(args, argc, 1, "load", "override", false)
  try:
    loadDotenv(path, ovr)
  except CatchableError as e:
    raise newException(CatchableError, "load: " & e.msg)
  nil

proc envCwdImpl(args: StackView; argc: int): Value =
  try:
    result = initValue(getCurrentDir())
  except OSError as e:
    raise newException(CatchableError, "cwd: " & e.msg)

proc jsonKindName(n: JsonNode): string =
  if n == nil:
    return "undefined"
  case n.kind
  of ojson.JNull: "null"
  of ojson.JBool: "boolean"
  of ojson.JInt, ojson.JFloat: "number"
  of ojson.JString: "string"
  of ojson.JArray: "array"
  of ojson.JObject: "object"

proc envStringifyImpl(args: StackView; argc: int): Value =
  if argc < 1:
    raise mismatch("stringify", "value", "undefined", "object")
  let node = jsValueToJson(args[0])
  if node == nil or node.kind != ojson.JObject:
    raise newException(CatchableError, "stringify: expected object, got " &
      jsonKindName(node))
  try:
    var lines: seq[string] = @[]
    for k, v in node.pairs:
      if k.len == 0:
        raise newException(CatchableError, "stringify: empty key")
      var valid = (k[0].isAlphaAscii or k[0] == '_')
      for c in k:
        if not (c.isAlphaNumeric or c == '_'):
          valid = false
          break
      if not valid:
        raise newException(CatchableError,
          "stringify: invalid key \"" & k & "\"")
      var s: string
      case v.kind
      of ojson.JString: s = v.getStr()
      of ojson.JInt: s = $v.getBiggestInt()
      of ojson.JFloat:
        let f = v.getFloat()
        if f == trunc(f) and abs(f) < 9007199254740991.0:
          s = $(int64(f))
        else:
          s = $f
      of ojson.JBool: s = if v.getBool(): "true" else: "false"
      of ojson.JNull: s = ""
      else:
        raise newException(CatchableError,
          "stringify: value for \"" & k & "\" must be a scalar, got " &
          jsonKindName(v))
      var bare = s.len > 0
      for c in s:
        if not (c.isAlphaNumeric or c in {'_', '.', '/', '-', ':', '@'}):
          bare = false
          break
      if bare:
        lines.add(k & "=" & s)
      else:
        var q = newStringOfCap(s.len + 2)
        q.add('"')
        for c in s:
          case c
          of '"': q.add("\\\"")
          of '\\': q.add("\\\\")
          of '\n': q.add("\\n")
          of '\r': q.add("\\r")
          of '\t': q.add("\\t")
          of '$': q.add("\\$")
          else: q.add(c)
        q.add('"')
        lines.add(k & "=" & q)
    result = initValue(lines.join("\n") &
      (if lines.len > 0: "\n" else: ""))
  except CatchableError as e:
    if e.msg.startsWith("stringify: "):
      raise
    raise newException(CatchableError, "stringify: " & e.msg)

proc envExitImpl(args: StackView; argc: int): Value =
  var code = 0
  if argGiven(args, argc, 0):
    let n = reqIntArg(args, argc, 0, "exit", "code")
    code = if n < 0 or n > 255: 1 else: n.int
  raise (ref NativeExit)(code: code, msg: "exit(" & $code & ")")

proc buildEnvNs(state: NativeRequireState): Value =
  result = newNs()
  nsPut(result, "args", fnVal(state, "__std_env_args"))
  nsPut(result, "getEnv", fnVal(state, "__std_env_getenv"))
  nsPut(result, "putEnv", fnVal(state, "__std_env_putenv"))
  nsPut(result, "delEnv", fnVal(state, "__std_env_delenv"))
  nsPut(result, "hasEnv", fnVal(state, "__std_env_hasenv"))
  nsPut(result, "parse", fnVal(state, "__std_env_parse"))
  nsPut(result, "load", fnVal(state, "__std_env_load"))
  nsPut(result, "cwd", fnVal(state, "__std_env_cwd"))
  nsPut(result, "stringify", fnVal(state, "__std_env_stringify"))
  nsPut(result, "exit", fnVal(state, "__std_env_exit"))

# --- std/path (openparser/path) -----------------------------------------
# Conversion logic mirrors src/carne/std/path.nim (pathToJS /
# nimValueToPath) over the JsonNode funnel.

proc splitLocalSegments(p: string): seq[string] =
  result = @[]
  for seg in p.split('/'):
    if seg.len > 0:
      result.add(seg)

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

proc pathToJson(p: Path): JsonNode =
  result = ojson.newJObject()
  result["kind"] = % (($p.kind)[2 .. ^1].toLowerAscii())
  if p.isLocal:
    if p.drive.isSome:
      result["drive"] = % p.drive.get()
    result["absolute"] = % p.isAbsolute
    var segs = ojson.newJArray()
    for s in p.segments:
      segs.add(%s)
    result["segments"] = segs
    if p.localExt.isSome:
      result["ext"] = % p.localExt.get()
  else:
    result["scheme"] = % p.scheme
    if p.auth.isSome:
      let a = p.auth.get()
      result["user"] = % a.user
      if a.password.isSome:
        result["password"] = % a.password.get()
    result["host"] = % p.host
    if p.port.isSome:
      result["port"] = % p.port.get()
    result["path"] = % p.path
    var segs = ojson.newJArray()
    for s in p.pathSegments:
      segs.add(%s)
    result["segments"] = segs
    var q = ojson.newJArray()
    for param in p.query:
      let qo = ojson.newJObject()
      qo["key"] = % param.key
      qo["value"] = % param.value
      q.add(qo)
    result["query"] = q
    if p.fragment.isSome:
      result["fragment"] = % p.fragment.get()
    if p.ext.isSome:
      result["ext"] = % p.ext.get()

proc jReqStr(n: JsonNode; key: string): string =
  if not n.hasKey(key):
    raise newException(CatchableError, "missing \"" & key & "\"")
  let f = n[key]
  if f.kind != ojson.JString:
    raise newException(CatchableError, "\"" & key &
      "\" must be a string, got " & jsonKindName(f))
  f.getStr()

proc jOptStr(n: JsonNode; key: string): Option[string] =
  if not n.hasKey(key):
    return none(string)
  let f = n[key]
  case f.kind
  of ojson.JString: some(f.getStr())
  of ojson.JNull: none(string)
  else:
    raise newException(CatchableError, "\"" & key &
      "\" must be a string, got " & jsonKindName(f))

proc jOptBool(n: JsonNode; key: string; dflt = false): bool =
  if not n.hasKey(key):
    return dflt
  let f = n[key]
  case f.kind
  of ojson.JBool: f.getBool()
  of ojson.JNull: dflt
  else:
    raise newException(CatchableError, "\"" & key &
      "\" must be a boolean, got " & jsonKindName(f))

proc jOptInt(n: JsonNode; key: string): Option[int] =
  if not n.hasKey(key):
    return none(int)
  let f = n[key]
  case f.kind
  of ojson.JInt: some(int(f.getBiggestInt()))
  of ojson.JFloat:
    let fv = f.getFloat()
    if fv == trunc(fv) and fv >= -9007199254740991.0 and
        fv <= 9007199254740991.0:
      some(int(fv))
    else:
      raise newException(CatchableError, "\"" & key &
        "\" must be an integer, got non-integral number")
  of ojson.JNull: none(int)
  else:
    raise newException(CatchableError, "\"" & key &
      "\" must be a number, got " & jsonKindName(f))

proc jReqStrArray(n: JsonNode; key: string): seq[string] =
  if not n.hasKey(key):
    raise newException(CatchableError, "missing \"" & key & "\"")
  let f = n[key]
  if f.kind != ojson.JArray:
    raise newException(CatchableError, "\"" & key &
      "\" must be an array, got " & jsonKindName(f))
  for item in f.elems:
    if item.kind != ojson.JString:
      raise newException(CatchableError, "\"" & key &
        "\" entries must be strings, got " & jsonKindName(item))
    result.add(item.getStr())

proc jReadQuery(n: JsonNode): seq[QueryParam] =
  if not n.hasKey("query"):
    return @[]
  let f = n["query"]
  case f.kind
  of ojson.JNull:
    return @[]
  of ojson.JArray:
    for item in f.elems:
      if item.kind != ojson.JObject:
        raise newException(CatchableError,
          "\"query\" entries must be {key, value} objects")
      if not item.hasKey("key") or not item.hasKey("value"):
        raise newException(CatchableError,
          "\"query\" entries must be {key, value} objects")
      let k = item["key"]
      let val = item["value"]
      if k.kind != ojson.JString or val.kind != ojson.JString:
        raise newException(CatchableError,
          "\"query\" entries must be {key, value} strings")
      result.add((key: k.getStr(), value: val.getStr()))
  else:
    raise newException(CatchableError,
      "\"query\" must be an array, got " & jsonKindName(f))

proc jsonToPath(n: JsonNode): Path =
  if n == nil or n.kind != ojson.JObject:
    raise newException(CatchableError, "expected object, got " &
      jsonKindName(n))
  let k = pathKindFromString(jReqStr(n, "kind"))
  if k == pkLocal:
    let absolute = jOptBool(n, "absolute")
    let segs = if n.hasKey("segments"): jReqStrArray(n, "segments")
      else: @[]
    let drive = jOptStr(n, "drive")
    result = Path(raw: "", kind: pkLocal, isLocal: true, drive: drive,
      isAbsolute: absolute, segments: segs, localExt: none(string))
  else:
    let scheme = jReqStr(n, "scheme")
    let user = jOptStr(n, "user")
    var auth = none(AuthInfo)
    if user.isSome:
      auth = some(AuthInfo(user: user.get(),
        password: jOptStr(n, "password")))
    elif n.hasKey("password") and n["password"].kind != ojson.JNull:
      raise newException(CatchableError, "\"password\" needs \"user\"")
    let host = jReqStr(n, "host")
    let port = jOptInt(n, "port")
    var pathStr = ""
    if n.hasKey("path"):
      let pf = n["path"]
      case pf.kind
      of ojson.JString: pathStr = pf.getStr()
      of ojson.JNull: pathStr = ""
      else:
        raise newException(CatchableError, "\"path\" must be a string, " &
          "got " & jsonKindName(pf))
    result = Path(raw: "", kind: k, isLocal: false, scheme: scheme,
      auth: auth, host: host, port: port, path: pathStr,
      pathSegments: splitLocalSegments(pathStr), query: jReadQuery(n),
      fragment: jOptStr(n, "fragment"), ext: none(string))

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

proc pathParseImpl(args: StackView; argc: int): Value =
  let text = reqStrArg(args, argc, 0, "parse", "text")
  try:
    result = initValue(pathToJson(parsePath(text)))
  except CatchableError as e:
    raise newException(CatchableError, "parse: " & e.msg)

proc pathFormatImpl(args: StackView; argc: int): Value =
  if argc < 1:
    raise mismatch("format", "value", "undefined", "object")
  try:
    result = initValue($jsonToPath(jsValueToJson(args[0])))
  except CatchableError as e:
    raise newException(CatchableError, "format: " & e.msg)

proc pathJoinImpl(args: StackView; argc: int): Value =
  if argc < 1:
    raise mismatch("join", "parts", "undefined", "array")
  let node = jsValueToJson(args[0])
  if node == nil or node.kind != ojson.JArray:
    raise newException(CatchableError, "join: expected array, got " &
      jsonKindName(node))
  try:
    var raw: seq[string] = @[]
    for item in node.elems:
      if item.kind != ojson.JString:
        raise newException(CatchableError,
          "join: entries must be strings, got " & jsonKindName(item))
      raw.add(item.getStr())
    result = initValue(normalizeLocalText(raw.join("/")))
  except CatchableError as e:
    if e.msg.startsWith("join: "):
      raise
    raise newException(CatchableError, "join: " & e.msg)

proc pathNormalizeImpl(args: StackView; argc: int): Value =
  let text = reqStrArg(args, argc, 0, "normalize", "text")
  try:
    result = initValue(normalizeParsedPath(parsePath(text)))
  except CatchableError as e:
    raise newException(CatchableError, "normalize: " & e.msg)

proc buildPathNs(state: NativeRequireState): Value =
  result = newNs()
  nsPut(result, "parse", fnVal(state, "__std_path_parse"))
  nsPut(result, "format", fnVal(state, "__std_path_format"))
  nsPut(result, "join", fnVal(state, "__std_path_join"))
  nsPut(result, "normalize", fnVal(state, "__std_path_normalize"))

# --- registration --------------------------------------------------------

proc registerNativeStd*(script: Script; module: Module;
    state: NativeRequireState) =
  ## Registers every native std foreign proc (mangled internal names)
  ## and installs the namespace builders loader dispatches to.
  ## Called from loadLibrary before registerJsRequire snapshots the
  ## host surface.
  let p0: seq[TempParamDef] = @[]
  let p1 = @[paramDef("a0", ttyAny)]
  let p1o = @[paramDef("a0", ttyAny, isOpt = true)]
  let p2 = @[paramDef("a0", ttyAny), paramDef("a1", ttyAny)]
  let p2o = @[paramDef("a0", ttyAny, isOpt = true),
    paramDef("a1", ttyAny, isOpt = true)]

  # std/nanoid
  reg(state, script, module, "__std_nanoid_nanoid", p1o, nanoidImpl)
  reg(state, script, module, "__std_nanoid_custom", p2o,
    customAlphabetImpl)
  reg(state, script, module, "__std_nanoid_nonsecure", p1o,
    nanoidNonSecureImpl)
  state.stdBuilders["std/nanoid"] =
    proc (s: NativeRequireState): Value = buildNanoidNs(s)

  # std/uuid
  reg(state, script, module, "__std_uuid_uuid1", p0,
    uuidGenImpl("uuid1", proc (): Uuid = newUuidV1()))
  reg(state, script, module, "__std_uuid_uuid4", p0,
    uuidGenImpl("uuid4", proc (): Uuid = newUuidV4()))
  reg(state, script, module, "__std_uuid_uuid6", p0,
    proc (args: StackView; argc: int): Value = initValue($newUuidV6()))
  reg(state, script, module, "__std_uuid_uuid7", p0,
    uuidGenImpl("uuid7", proc (): Uuid = newUuidV7()))
  reg(state, script, module, "__std_uuid_uuid2", p2, uuidV2Impl("uuid2"))
  reg(state, script, module, "__std_uuid_v2", p2, uuidV2Impl("v2"))
  reg(state, script, module, "__std_uuid_uuid3", p2, uuidV3Impl("uuid3"))
  reg(state, script, module, "__std_uuid_v3", p2, uuidV3Impl("v3"))
  reg(state, script, module, "__std_uuid_uuid5", p2, uuidV5Impl("uuid5"))
  reg(state, script, module, "__std_uuid_v5", p2, uuidV5Impl("v5"))
  reg(state, script, module, "__std_uuid_uuid8", p1, uuidV8Impl("uuid8"))
  reg(state, script, module, "__std_uuid_v8", p1, uuidV8Impl("v8"))
  reg(state, script, module, "__std_uuid_parse", p1, uuidParseImpl("parse"))
  reg(state, script, module, "__std_uuid_isvalid", p1,
    proc (args: StackView; argc: int): Value =
      initValue(isValidUuid(reqStrArg(args, argc, 0, "isValid", "s"))))
  reg(state, script, module, "__std_uuid_version", p1,
    proc (args: StackView; argc: int): Value =
      let s = reqStrArg(args, argc, 0, "version", "s")
      try:
        result = initValue(parseUuid(s).version().int64)
      except CatchableError as e:
        raise newException(CatchableError, "version: " & e.msg))
  reg(state, script, module, "__std_uuid_variant", p1,
    proc (args: StackView; argc: int): Value =
      let s = reqStrArg(args, argc, 0, "variant", "s")
      try:
        result = initValue(variantName(parseUuid(s).variant()))
      except CatchableError as e:
        raise newException(CatchableError, "variant: " & e.msg))
  reg(state, script, module, "__std_uuid_isnil", p1,
    proc (args: StackView; argc: int): Value =
      let s = reqStrArg(args, argc, 0, "isNil", "s")
      try:
        result = initValue(parseUuid(s).isNil())
      except CatchableError as e:
        raise newException(CatchableError, "isNil: " & e.msg))
  state.stdBuilders["std/uuid"] =
    proc (s: NativeRequireState): Value = buildUuidNs(s)

  # std/env
  reg(state, script, module, "__std_env_args", p0, envArgsImpl(state.argv))
  reg(state, script, module, "__std_env_getenv", p1, envGetEnvImpl)
  reg(state, script, module, "__std_env_putenv", p2, envPutEnvImpl)
  reg(state, script, module, "__std_env_delenv", p1, envDelEnvImpl)
  reg(state, script, module, "__std_env_hasenv", p1, envHasEnvImpl)
  reg(state, script, module, "__std_env_parse", p1, envParseImpl)
  reg(state, script, module, "__std_env_load", p2o, envLoadImpl)
  reg(state, script, module, "__std_env_cwd", p0, envCwdImpl)
  reg(state, script, module, "__std_env_stringify", p1, envStringifyImpl)
  reg(state, script, module, "__std_env_exit", p1o, envExitImpl)
  state.stdBuilders["std/env"] =
    proc (s: NativeRequireState): Value = buildEnvNs(s)

  # std/path
  reg(state, script, module, "__std_path_parse", p1, pathParseImpl)
  reg(state, script, module, "__std_path_format", p1, pathFormatImpl)
  reg(state, script, module, "__std_path_join", p1, pathJoinImpl)
  reg(state, script, module, "__std_path_normalize", p1,
    pathNormalizeImpl)
  state.stdBuilders["std/path"] =
    proc (s: NativeRequireState): Value = buildPathNs(s)
