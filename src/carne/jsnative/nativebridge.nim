# Native std binding macros for the vanjit JS engine.
#
# Mirrors the JSC bridge API (`src/carne/bridge.nim`) so native std
# providers read the same way as their JSC counterparts:
#
#   init proc(module: Module) =
#     exportObject:
#       module.registerFn getEnv(key: string):
#         ## env.getEnv("HOME") -> string | undefined
#         if not existsEnv(key):
#           return undefinedValue()
#         toJS(ctx, getEnv(key))
#
# The macro generates a typed adapter host proc per member (arity
# check, strict param readers, `HostThrow` conversion) plus the tiny
# wrapper line that exports it (`exports.f = function (a) { return
# __native_f(a); };`, machine-generated, no dummy receiver param).
# Bodies return `Value`; `ctx` is the vanjit `Runtime`, and
# `throwError(ctx, msg, exception)` raises `HostThrow`, which the
# adapter converts to a JS throw. Leading `##` doc lines render as a
# JSDoc block in error messages, with `@param` lines synthesised
# from the declared Nim param types (string->string,
# int/float->number, bool->boolean, HostValue/Value->any) and an
# `@returns` line parsed from a trailing `-> type` in the doc text.

import std/[macros, math, strutils]

import ./vanjit_wires
import vanjit/abi/value
import vanjit/abi/instr
import vanjit/frontend/symbols
import vanjit/ffi/client
import ./hostapi

export hostapi

type
  Module* = ref object
    ## A native std module under construction (the JSC bridge's
    ## `Module` analogue): the provider context the `init` macro
    ## threads through setup statements and member bodies.
    ctx*: NativeStdContext
    source*: ptr string
      ## Generated wrapper-source accumulator (setup statements may
      ## append dialect/object wrapper lines via `addWrapperLine`).

  JsArgKind* = enum
    ## Declared `registerFn` parameter kinds (native subset of the
    ## JSC bridge's list). anything else is a build error.
    jakString     ## string: strict JS string
    jakInt        ## int/int64: integral number
    jakFloat      ## float: any number
    jakBool       ## bool: strict boolean
    jakHostValue  ## HostValue: eager snapshot (hostapi.toHostValue)
    jakRaw        ## Value: raw vanjit value, unchecked

proc addWrapperLine*(module: Module, line: string) =
  ## Append raw JS to the generated wrapper source (escape hatch for
  ## setup statements building nested exports, e.g. std/sql dialects).
  if module.source != nil:
    module.source[].add(line)

template exportObject*(body: untyped): untyped =
  ## Marker for member declarations inside `init`. Only `init`
  ## understands it; direct expansion is a compile error.
  {.error: "exportObject is only valid directly inside an init block" &
    " (if you are inside one, `init` is shadowed by another import:" &
    " qualify it or narrow the import)".}

proc throwError*(rt: Runtime, msg: string, exception: ptr Value,
    name = "Error"): Value =
  ## Bridge-shaped throw helper for member bodies:
  ## `return throwError(ctx, "msg", exception)` never returns.
  discard exception
  let e = new(HostThrow)
  e.value = makeError(rt, name, msg)
  raise e

proc valueTypeName*(rt: Runtime, v: Value): string =
  ## JS type name for error messages (mirrors the hand-written
  ## readers this macro replaces).
  discard rt
  if isEmpty(v) or isUndefined(v): "undefined"
  elif isNull(v): "null"
  elif isBool(v): "boolean"
  elif isInt32(v) or isDouble(v): "number"
  elif isStringValue(v): "string"
  elif isArrayValue(v): "array"
  elif isObjectValue(v): "object"
  elif isCell(v) and kindOfCell(v) == cellFunction: "function"
  else: "value"

proc argAt*(args: ptr UncheckedArray[Value], argc: int32,
    idx: int): Value =
  ## Raw argument by index (undefined past the end).
  if args == nil or idx < 0 or idx >= int(argc):
    undefinedValue()
  else:
    args[idx]

proc isAbsent*(args: ptr UncheckedArray[Value], argc: int32,
    idx: int): bool {.inline.} =
  ## True when argument `idx` is missing or explicitly undefined
  ## (JS optional-parameter semantics).
  args == nil or idx >= int(argc) or isEmpty(args[idx]) or
    isUndefined(args[idx])

proc mismatch(rt: Runtime, outValue: ptr Value, fname, pname,
    got, want, docBlock: string): bool =
  var msg = fname & ": expected " & want & " for '" & pname &
    "', got " & got
  if docBlock.len > 0:
    msg &= "\n" & docBlock
  outValue[] = makeError(rt, "TypeError", msg)
  false

proc stringParam*(rt: Runtime, v: Value, fname, pname,
    docBlock: string, outValue: ptr Value): tuple[ok: bool, s: string] =
  if isStringValue(v):
    (true, asString(rt, v))
  else:
    discard mismatch(rt, outValue, fname, pname,
      valueTypeName(rt, v), "string", docBlock)
    (false, "")

proc intParam*(rt: Runtime, v: Value, fname, pname,
    docBlock: string, outValue: ptr Value): tuple[ok: bool, i: int64] =
  if isInt32(v):
    (true, int64(asInt32(v)))
  elif isDouble(v):
    let d = asDouble(v)
    if d == d and d == trunc(d) and abs(d) <= 9007199254740991.0:
      (true, int64(d))
    else:
      discard mismatch(rt, outValue, fname, pname, "number",
        "integer", docBlock)
      (false, 0'i64)
  else:
    discard mismatch(rt, outValue, fname, pname,
      valueTypeName(rt, v), "integer", docBlock)
    (false, 0'i64)

proc floatParam*(rt: Runtime, v: Value, fname, pname,
    docBlock: string, outValue: ptr Value): tuple[ok: bool, f: float64] =
  if isInt32(v) or isDouble(v):
    (true, asNumber(v))
  else:
    discard mismatch(rt, outValue, fname, pname,
      valueTypeName(rt, v), "number", docBlock)
    (false, 0.0)

proc boolParam*(rt: Runtime, v: Value, fname, pname,
    docBlock: string, outValue: ptr Value): tuple[ok: bool, b: bool] =
  if isBool(v):
    (true, asBool(v))
  else:
    discard mismatch(rt, outValue, fname, pname,
      valueTypeName(rt, v), "boolean", docBlock)
    (false, false)

proc hostValueParam*(rt: Runtime, v: Value, fname, pname,
    docBlock: string, outValue: ptr Value): tuple[ok: bool,
      hv: HostValue] =
  ## Eager snapshot; depth/size failures become a TypeError.
  try:
    (true, toHostValue(rt, v))
  except CatchableError as e:
    var msg = fname & ": " & e.msg
    if docBlock.len > 0:
      msg &= "\n" & docBlock
    outValue[] = makeError(rt, "TypeError", msg)
    (false, hvUndefined())

proc checkArity*(argc: int32, wantMin, wantMax: int, name: string,
    rt: Runtime, outValue: ptr Value, usage: string = ""): bool =
  ## Validates arg count (same message shape as the JSC bridge).
  let n = int(argc)
  if n < wantMin or n > wantMax:
    var msg = name & ": expected "
    if wantMin == wantMax:
      msg &= $wantMin & " argument(s), got " & $n
    else:
      msg &= $wantMin & "-" & $wantMax & " argument(s), got " & $n
    if usage.len > 0:
      msg &= "\n" & usage
    outValue[] = makeError(rt, "TypeError", msg)
    return false
  true

proc toJS*(rt: Runtime, v: string): Value =
  hostStringValue(rt, v)

proc toJS*(rt: Runtime, v: bool): Value =
  boolValue(v)

proc toJS*(rt: Runtime, v: int64): Value =
  fromHostValue(rt, hvInt(v))

proc toJS*(rt: Runtime, v: int): Value =
  toJS(rt, int64(v))

proc toJS*(rt: Runtime, v: float64): Value =
  doubleValue(v)

proc toJS*(rt: Runtime, v: HostValue): Value =
  fromHostValue(rt, v)

proc toJS*(rt: Runtime, v: Value): Value =
  v

proc toJS*(rt: Runtime, xs: seq[string]): Value =
  result = newArrayValue(rt, xs.len)
  discard pushRoot(rt, result)
  for x in xs:
    let sv = hostStringValue(rt, x)
    discard pushRoot(rt, sv)
    arrayPush(result, sv)
    discard popRoot(rt)
  discard popRoot(rt)

proc toJS*(rt: Runtime, xs: seq[HostValue]): Value =
  fromHostValue(rt, hvArray(xs))

proc jsLiteral*(v: string): string =
  ## JS string literal for generated `module.property` lines.
  result = "\""
  for c in v:
    case c
    of '"': result &= "\\\""
    of '\\': result &= "\\\\"
    of '\n': result &= "\\n"
    of '\r': result &= "\\r"
    of '\t': result &= "\\t"
    else:
      if ord(c) < 0x20:
        result &= "\\u" & toHex(ord(c), 4).toLowerAscii()
      else:
        result.add(c)
  result.add('"')

proc jsLiteral*(v: bool): string =
  if v: "true" else: "false"

proc jsLiteral*(v: int64): string =
  $v

proc jsLiteral*(v: int): string =
  $v

proc jsLiteral*(v: float64): string =
  $v

proc jsLiteral*(v: HostValue): string =
  case v.kind
  of hvUndefined: "undefined"
  of hvNull: "null"
  of hvBool: jsLiteral(v.boolVal)
  of hvInt: jsLiteral(v.intVal)
  of hvFloat: jsLiteral(v.floatVal)
  of hvString: jsLiteral(v.strVal)
  else:
    raise newException(CatchableError,
      "module.property: only scalar values can be exported by the " &
      "native bridge")

proc jsLiteral*(v: Value): string =
  raise newException(CatchableError,
    "module.property: raw Value cannot be serialized by the " &
    "native bridge")

# --- Macro machinery (adapted from bridge.nim) -------------------------

type
  ParamSpec = tuple[name: string, kind: JsArgKind, hasDefault: bool,
    default: NimNode]
    ## One declared `registerFn` parameter, parsed at compile time.

const reservedParamNames = ["ctx", "function", "thisObject",
  "argumentCount", "arguments", "exception", "args", "docBlock",
  "module"]

proc jsArgKindFromIdent(t: NimNode; fname, pname: string): JsArgKind =
  if t.kind != nnkIdent:
    error("registerFn " & fname & ": parameter `" & pname &
      "` needs a plain type name", t)
  case t.strVal
  of "string": result = jakString
  of "int", "int64": result = jakInt
  of "float": result = jakFloat
  of "bool": result = jakBool
  of "HostValue": result = jakHostValue
  of "Value": result = jakRaw
  of "RestArgs":
    error("registerFn " & fname & ": RestArgs is not supported by " &
      "the native bridge yet (generated wrappers cannot spread)", t)
  else:
    error("registerFn " & fname & ": unknown arg type '" & t.strVal &
      "' for `" & pname & "` (use string, int, int64, float, bool," &
      " HostValue or Value)", t)

proc defaultExprFor(kind: JsArgKind): NimNode =
  ## Zero default for an optional parameter.
  case kind
  of jakString: result = newStrLitNode("")
  of jakInt:
    result = newNimNode(nnkInt64Lit)
    result.intVal = 0
  of jakFloat: result = newFloatLitNode(0.0)
  of jakBool: result = newIdentNode("false")
  of jakHostValue:
    result = newCall("hvUndefined")
  of jakRaw:
    result = newCall("undefinedValue")

proc paramVarType(kind: JsArgKind): NimNode =
  ## Declared Nim type of a generated parameter binding.
  case kind
  of jakString: newIdentNode("string")
  of jakInt: newIdentNode("int64")
  of jakFloat: newIdentNode("float64")
  of jakBool: newIdentNode("bool")
  of jakHostValue: newIdentNode("HostValue")
  of jakRaw: newIdentNode("Value")

proc paramTtyName(kind: JsArgKind): string =
  ## `paramDef` type-kind name for the generated host proc symbol.
  case kind
  of jakString: "ttyString"
  of jakInt, jakFloat: "ttyFloat"
  of jakBool: "ttyBool"
  of jakHostValue, jakRaw: "ttyAny"

proc paramName(n: NimNode; fname: string): string =
  if n.kind != nnkIdent:
    error("registerFn " & fname & ": parameter name must be an " &
      "identifier", n)
  if n.strVal in reservedParamNames:
    error("registerFn " & fname & ": `" & n.strVal & "` is reserved" &
      " (callback binding)", n)
  n.strVal

proc parseOneParam(p: NimNode; fname: string): ParamSpec =
  ## One header entry: `name: Type` (required), `name?: Type`
  ## (optional, zero default) or `name: default(Type, value)`
  ## (optional, explicit default).
  if p.kind == nnkExprColonExpr and p.len >= 2:
    let nm = paramName(p[0], fname)
    if p[1].kind == nnkCall and p[1].len == 3 and
        p[1][0].kind == nnkIdent and p[1][0].strVal == "default":
      let k = jsArgKindFromIdent(p[1][1], fname, nm)
      return (nm, k, true, copy(p[1][2]))
    return (nm, jsArgKindFromIdent(p[1], fname, nm), false, newNilLit())
  if p.kind == nnkInfix and p.len >= 3 and p[0].kind == nnkIdent and
      p[0].strVal == "?:" and p[1].kind == nnkIdent:
    let nm = paramName(p[1], fname)
    let k = jsArgKindFromIdent(p[2], fname, nm)
    return (nm, k, true, defaultExprFor(k))
  error("registerFn " & fname & ": write each parameter as `name: Type`," &
    " `name?: Type` or `name: default(Type, value)`", p)

proc parseHeader(header: NimNode; what: string): tuple[fname: string,
    params: seq[ParamSpec]] =
  ## Normalizes a `registerFn` header (same shapes as bridge).
  if header.kind == nnkIdent:
    error(what & " expects declared arg types, e.g. `" & header.strVal &
      "(text: string)` (`" & header.strVal & "()` for zero args)", header)
  if header.kind in {nnkObjConstr, nnkCall} and header.len >= 1 and
      header[0].kind == nnkIdent:
    let fname = header[0].strVal
    var ps: seq[ParamSpec] = @[]
    for i in 1 ..< header.len:
      if header[i].kind == nnkEmpty:
        continue
      ps.add(parseOneParam(header[i], fname))
    var seenOptional = false
    for p in ps:
      if p.hasDefault:
        seenOptional = true
      elif seenOptional:
        error(what & " " & fname & ": required `" & p.name &
          "` follows an optional parameter", header)
    return (fname, ps)
  error(what & " expects `name(param: Type, ...)`", header)

proc jsTypeFor(kind: JsArgKind): string =
  ## JSDoc type name for a declared arg kind.
  case kind
  of jakString: "string"
  of jakInt, jakFloat: "number"
  of jakBool: "boolean"
  of jakHostValue, jakRaw: "any"

proc docBlockFor(doc: string, params: seq[ParamSpec]): string =
  ## Renders leading `##` doc lines as a JSDoc block for error
  ## output: the description verbatim, `@param` lines synthesised
  ## from the declared Nim types, and `@returns` parsed from a
  ## trailing `-> type` in the description. "" when there is
  ## neither doc nor params.
  var lines: seq[string] = @[]
  if doc.strip().len > 0:
    for line in doc.splitLines():
      lines.add(line.strip())
  for p in params:
    let nm = if p.hasDefault: "[" & p.name & "]" else: p.name
    lines.add("@param {" & jsTypeFor(p.kind) & "} " & nm)
  if doc.strip().len > 0:
    # `@returns` from a simple `-> type` tail on the doc's first
    # line only (later lines and brace-heavy tails stay prose).
    let firstLine = doc.splitLines()[0]
    let arrow = firstLine.find(" -> ")
    if arrow >= 0:
      let tail = firstLine[arrow + 4 .. ^1].strip()
      var simple = tail.len <= 48
      for c in tail:
        if c notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', ' ', '|', '.',
            '[', ']', '<', '>', '?', ','}:
          simple = false
          break
      if simple and tail.len > 0:
        lines.add("@returns {" & tail & "}")
  if lines.len == 0:
    return ""
  result = "/*"
  for line in lines:
    if line.len == 0:
      result &= "\n *"
    else:
      result &= "\n * " & line
  result &= "\n */"

proc collectDoc(fnBody: NimNode): string =
  ## Leading `##` doc lines of a member body.
  if fnBody.kind == nnkStmtList:
    for stmt in fnBody:
      if stmt.kind == nnkCommentStmt:
        result =
          if result.len > 0: result & "\n" & stmt.strVal
          else: stmt.strVal
      else:
        break

const routineKinds = {nnkProcDef, nnkFuncDef, nnkMethodDef, nnkMacroDef,
  nnkTemplateDef, nnkIteratorDef, nnkConverterDef, nnkLambda}

type
  FnBindings = object
    ctxSym, functionSym, thisObjectSym: NimNode
    argcSym, argsSym, exSym: NimNode
    moduleName: string
    moduleSym: NimNode

proc newBindings(moduleName: string, moduleSym: NimNode): FnBindings =
  FnBindings(
    ctxSym: genSym(nskParam, "ctx"),
    functionSym: genSym(nskParam, "function"),
    thisObjectSym: genSym(nskParam, "thisObject"),
    argcSym: genSym(nskParam, "argumentCount"),
    argsSym: genSym(nskParam, "arguments"),
    exSym: genSym(nskParam, "exception"),
    moduleName: moduleName,
    moduleSym: moduleSym)

proc substBody(n: NimNode; b: FnBindings): NimNode =
  ## Rewrites callback-body identifiers to the generated proc's
  ## gensyms (same rules as bridge.substBody, plus the init module
  ## parameter). Nested routine definitions are left untouched.
  if n.kind == nnkIdent:
    case n.strVal
    of "ctx": return b.ctxSym
    of "function": return b.functionSym
    of "thisObject": return b.thisObjectSym
    of "argumentCount": return b.argcSym
    of "arguments": return b.argsSym
    of "exception": return b.exSym
    of "args": return b.argsSym
    else:
      if b.moduleSym != nil and n.strVal == b.moduleName:
        return b.moduleSym
      return copy(n)
  if n.kind in routineKinds:
    return copy(n)
  result = copyNimNode(n)
  for i, child in n.pairs:
    if (n.kind == nnkDotExpr and i == 1) or
        (n.kind in {nnkExprColonExpr, nnkExprEqExpr} and i == 0):
      result.add(copy(child))
    else:
      result.add(substBody(child, b))

proc substModule(n: NimNode; mname: string; moduleSym: NimNode): NimNode =
  ## Rewrites the `init` module name to the generated module symbol
  ## in setup statements and property values (bridge parity).
  if n.kind == nnkIdent:
    if n.strVal == mname:
      return moduleSym
    return copy(n)
  result = copyNimNode(n)
  for i, child in n.pairs:
    if (n.kind == nnkDotExpr and i == 1) or
        (n.kind in {nnkExprColonExpr, nnkExprEqExpr} and i == 0):
      result.add(copy(child))
    else:
      result.add(substModule(child, mname, moduleSym))

proc addErrorContext(n: NimNode; docBlock: string): NimNode =
  ## Appends the JSDoc block to every `throwError` message in the
  ## body (same traversal rules as substBody).
  if docBlock.len == 0:
    return copy(n)
  if n.kind == nnkCall and n.len >= 4 and n[0].kind == nnkIdent and
      n[0].strVal == "throwError":
    result = copyNimNode(n)
    result.add(copy(n[0]))
    result.add(copy(n[1]))
    let withDoc = nnkInfix.newTree(newIdentNode("&"), copy(n[2]),
      newStrLitNode("\n" & docBlock))
    result.add(withDoc)
    for i in 3 ..< n.len:
      result.add(copy(n[i]))
    return
  if n.kind in routineKinds:
    return copy(n)
  result = copyNimNode(n)
  for i, child in n.pairs:
    if (n.kind == nnkDotExpr and i == 1) or
        (n.kind in {nnkExprColonExpr, nnkExprEqExpr} and i == 0):
      result.add(copy(child))
    else:
      result.add(addErrorContext(child, docBlock))

proc buildImplProc(fname: string; fnBody: NimNode;
    params: seq[ParamSpec]; moduleName: string;
    moduleSym: NimNode): NimNode =
  ## The typed member body as a local proc:
  ## `(ctx, exception, argumentCount, arguments, function,
  ## thisObject, <typed params...>) -> Value`.
  let doc = collectDoc(fnBody)
  let docBlock = docBlockFor(doc, params)
  let b = newBindings(moduleName, moduleSym)
  let formal = newNimNode(nnkFormalParams)
  formal.add(newIdentNode("Value"))
  formal.add(nnkIdentDefs.newTree(b.ctxSym, newIdentNode("Runtime"),
    newEmptyNode()))
  formal.add(nnkIdentDefs.newTree(b.exSym,
    nnkPtrTy.newTree(newIdentNode("Value")), newEmptyNode()))
  formal.add(nnkIdentDefs.newTree(b.argcSym, newIdentNode("int32"),
    newEmptyNode()))
  formal.add(nnkIdentDefs.newTree(b.argsSym,
    nnkPtrTy.newTree(nnkBracketExpr.newTree(
      newIdentNode("UncheckedArray"), newIdentNode("Value"))),
    newEmptyNode()))
  formal.add(nnkIdentDefs.newTree(b.functionSym,
    newIdentNode("Value"), newEmptyNode()))
  formal.add(nnkIdentDefs.newTree(b.thisObjectSym,
    newIdentNode("Value"), newEmptyNode()))
  for p in params:
    formal.add(nnkIdentDefs.newTree(newIdentNode(p.name),
      paramVarType(p.kind), newEmptyNode()))
  let body = newStmtList()
  body.add(newLetStmt(newIdentNode("docBlock"), newStrLitNode(docBlock)))
  body.add(nnkDiscardStmt.newTree(newIdentNode("docBlock")))
  let subbed = substBody(fnBody, b)
  body.add(if docBlock.len > 0: addErrorContext(subbed, docBlock)
    else: subbed)
  result = newNimNode(nnkProcDef)
  result.add(newIdentNode(fname & "Impl"))
  result.add(newEmptyNode())
  result.add(newEmptyNode())
  result.add(formal)
  result.add(newEmptyNode())
  result.add(newEmptyNode())
  result.add(body)

proc checkedHelperFor(kind: JsArgKind): string =
  case kind
  of jakString: "stringParam"
  of jakInt: "intParam"
  of jakFloat: "floatParam"
  of jakBool: "boolParam"
  else: ""

proc checkedFieldFor(kind: JsArgKind): string =
  case kind
  of jakString: "s"
  of jakInt: "i"
  of jakFloat: "f"
  of jakBool: "b"
  of jakHostValue: "hv"
  else: ""

proc runHostAdapter*(rt: Runtime, outValue: ptr Value, fname: string,
    call: proc (): Value {.closure.}): cint =
  ## Runs a member impl under the generated adapters: `HostThrow`
  ## becomes a JS throw of the carried error value, other
  ## CatchableErrors become `Error` throws naming the function.
  try:
    outValue[] = call()
    hostCallHandled
  except HostThrow as e:
    outValue[] = e.value
    hostCallThrow
  except CatchableError as e:
    outValue[] = makeError(rt, "Error", fname & ": " & e.msg)
    hostCallThrow

proc emitCheckedAssign(stmts: NimNode; rId, argAtCall, outId,
    pname: NimNode; helper, field, fname, pnameStr,
    docBlock: string) =
  ## `let chk = helper(r, argAt(...), fname, pname, doc, out)` + ok
  ## guard + `pname = chk.field` (macro-time helper).
  let chk = genSym(nskLet, "chk")
  stmts.add(newLetStmt(chk,
    newCall(helper, copy(rId), copy(argAtCall),
      newStrLitNode(fname), newStrLitNode(pnameStr),
      newStrLitNode(docBlock), copy(outId))))
  stmts.add(nnkIfStmt.newTree(nnkElifBranch.newTree(
    nnkPrefix.newTree(newIdentNode("not"),
      nnkDotExpr.newTree(copy(chk), newIdentNode("ok"))),
    newStmtList(nnkReturnStmt.newTree(
      newIdentNode("hostCallThrow"))))))
  stmts.add(nnkAsgn.newTree(copy(pname),
    nnkDotExpr.newTree(copy(chk), newIdentNode(field))))

proc presentCond(argsId, argcId: NimNode; idx: int): NimNode =
  ## `idx < int(argc) and not isAbsent(args, argc, idx)`.
  nnkInfix.newTree(newIdentNode("and"),
    nnkInfix.newTree(newIdentNode("<"), newLit(idx),
      newCall("int", copy(argcId))),
    nnkPrefix.newTree(newIdentNode("not"),
      newCall("isAbsent", copy(argsId), copy(argcId), newLit(idx))))

proc buildHostAdapter(fname: string; fnBody: NimNode;
    params: seq[ParamSpec]): NimNode =
  ## The `HostProcImpl` closure: arity check, typed readers with
  ## defaults, then the impl call under `runHostAdapter`.
  let docBlock = docBlockFor(collectDoc(fnBody), params)
  var minArity = 0
  for p in params:
    if not p.hasDefault:
      inc minArity
  let fixed = params.len
  let rtId = newIdentNode("rt")
  let argsId = newIdentNode("args")
  let argcId = newIdentNode("argc")
  let outId = newIdentNode("outValue")
  let rId = newIdentNode("r")
  let body = newStmtList()
  body.add(newLetStmt(rId,
    nnkCast.newTree(newIdentNode("Runtime"), copy(rtId))))
  let arityCall = newCall("checkArity", copy(argcId),
    newLit(minArity), newLit(fixed), newStrLitNode(fname), copy(rId),
    copy(outId), newStrLitNode(docBlock))
  body.add(nnkIfStmt.newTree(nnkElifBranch.newTree(
    nnkPrefix.newTree(newIdentNode("not"), arityCall),
    newStmtList(nnkReturnStmt.newTree(
      newIdentNode("hostCallThrow"))))))
  var callArgs: seq[NimNode] = @[]
  var idx = 0
  for p in params:
    let pname = newIdentNode(p.name)
    let argAtCall = newCall("argAt", copy(argsId), copy(argcId),
      newLit(idx))
    if p.kind == jakRaw:
      if p.hasDefault:
        var sec = newNimNode(nnkVarSection)
        sec.add(newIdentDefs(copy(pname), paramVarType(p.kind),
          copy(p.default)))
        body.add(sec)
        body.add(nnkIfStmt.newTree(nnkElifBranch.newTree(
          presentCond(argsId, argcId, idx),
          newStmtList(nnkAsgn.newTree(copy(pname),
            copy(argAtCall))))))
      else:
        body.add(newLetStmt(copy(pname), copy(argAtCall)))
    elif p.kind == jakHostValue:
      if p.hasDefault:
        var sec = newNimNode(nnkVarSection)
        sec.add(newIdentDefs(copy(pname), paramVarType(p.kind),
          copy(p.default)))
        body.add(sec)
        var inner = newStmtList()
        emitCheckedAssign(inner, rId, argAtCall, outId, pname,
          "hostValueParam", "hv", fname, p.name, docBlock)
        body.add(nnkIfStmt.newTree(nnkElifBranch.newTree(
          presentCond(argsId, argcId, idx), inner)))
      else:
        var sec = newNimNode(nnkVarSection)
        sec.add(newIdentDefs(copy(pname), paramVarType(p.kind),
          newEmptyNode()))
        body.add(sec)
        emitCheckedAssign(body, rId, argAtCall, outId, pname,
          "hostValueParam", "hv", fname, p.name, docBlock)
    else:
      let helper = checkedHelperFor(p.kind)
      let field = checkedFieldFor(p.kind)
      if p.hasDefault:
        var sec = newNimNode(nnkVarSection)
        sec.add(newIdentDefs(copy(pname), paramVarType(p.kind),
          copy(p.default)))
        body.add(sec)
        var inner = newStmtList()
        emitCheckedAssign(inner, rId, argAtCall, outId, pname,
          helper, field, fname, p.name, docBlock)
        body.add(nnkIfStmt.newTree(nnkElifBranch.newTree(
          presentCond(argsId, argcId, idx), inner)))
      else:
        var sec = newNimNode(nnkVarSection)
        sec.add(newIdentDefs(copy(pname), paramVarType(p.kind),
          newEmptyNode()))
        body.add(sec)
        emitCheckedAssign(body, rId, argAtCall, outId, pname,
          helper, field, fname, p.name, docBlock)
    callArgs.add(copy(pname))
    inc idx
  var implCall = nnkCall.newTree(newIdentNode(fname & "Impl"),
    copy(rId), copy(outId), copy(argcId), copy(argsId),
    newCall("undefinedValue"), newCall("undefinedValue"))
  for a in callArgs:
    implCall.add(a)
  # Local caller proc (a hand-built nnkLambda is fragile here).
  let callerName = genSym(nskProc, "caller")
  let callerFormal = nnkFormalParams.newTree(newIdentNode("Value"))
  let callerDef = newNimNode(nnkProcDef)
  callerDef.add(callerName)
  callerDef.add(newEmptyNode())
  callerDef.add(newEmptyNode())
  callerDef.add(callerFormal)
  callerDef.add(newEmptyNode())
  callerDef.add(newEmptyNode())
  callerDef.add(newStmtList(implCall))
  body.add(callerDef)
  body.add(newCall("runHostAdapter", copy(rId), copy(outId),
    newStrLitNode(fname), copy(callerName)))
  result = newNimNode(nnkProcDef)
  result.add(newIdentNode(fname & "Host"))
  result.add(newEmptyNode())
  result.add(newEmptyNode())
  let formal = newNimNode(nnkFormalParams)
  formal.add(newIdentNode("cint"))
  formal.add(nnkIdentDefs.newTree(copy(rtId), newIdentNode("pointer"),
    newEmptyNode()))
  formal.add(nnkIdentDefs.newTree(copy(argsId),
    nnkPtrTy.newTree(nnkBracketExpr.newTree(
      newIdentNode("UncheckedArray"), newIdentNode("Value"))),
    newEmptyNode()))
  formal.add(nnkIdentDefs.newTree(copy(argcId), newIdentNode("int32"),
    newEmptyNode()))
  formal.add(nnkIdentDefs.newTree(copy(outId),
    nnkPtrTy.newTree(newIdentNode("Value")), newEmptyNode()))
  result.add(formal)
  result.add(newEmptyNode())
  result.add(newEmptyNode())
  result.add(body)

proc buildRegistration(moduleSym, wrapperSym: NimNode, fname: string,
    params: seq[ParamSpec]): seq[NimNode] =
  ## `addNativeProc` registration + the generated wrapper line for
  ## one member (no dummy receiver parameter).
  var defs = newNimNode(nnkBracket)
  var names: seq[string] = @[]
  for p in params:
    defs.add(newCall("paramDef", newStrLitNode(p.name),
      newIdentNode(paramTtyName(p.kind))))
    names.add(p.name)
  let joined = names.join(", ")
  result.add(nnkDiscardStmt.newTree(newCall("addNativeProc",
    nnkDotExpr.newTree(copy(moduleSym), newIdentNode("ctx")),
    newStrLitNode("__native_" & fname),
    nnkPrefix.newTree(newIdentNode("@"), defs),
    newIdentNode(fname & "Host"))))
  let line = "exports." & fname & " = function (" & joined &
    ") { return __native_" & fname & "(" & joined & "); };\n"
  result.add(newCall("add", copy(wrapperSym), newStrLitNode(line)))

proc dotCallTarget(n: NimNode; mname, field: string): bool =
  ## True when `n` is `mname.field(...)` / `mname.field ...`.
  (n.kind in {nnkCommand, nnkCall}) and n.len > 0 and
    n[0].kind == nnkDotExpr and n[0][0].kind == nnkIdent and
    n[0][0].strVal == mname and n[0][1].kind == nnkIdent and
    n[0][1].strVal == field

proc concatChain(parts: seq[NimNode]): NimNode =
  ## Left-assoc `&` chain over literal/call parts.
  result = parts[0]
  for i in 1 ..< parts.len:
    result = nnkInfix.newTree(newIdentNode("&"), result, parts[i])

macro init*(def: untyped): untyped =
  ## Native module initializer. Takes `proc(<name>: Module) = ...`
  ## and generates `install(ctx: NativeStdContext): string`, the
  ## factory the native registry registers for the spec: it runs the
  ## setup statements, registers every `registerFn` host proc, and
  ## returns the generated wrapper source. `module.property` lines
  ## export scalar constants.
  if def.kind != nnkLambda:
    error("init expects `proc(<name>: Module) = ...`", def)
  var formal: NimNode = nil
  for child in def:
    if child.kind == nnkFormalParams:
      formal = child
      break
  if formal == nil or formal.len != 2 or formal[1].kind != nnkIdentDefs or
      formal[1].len != 3 or formal[1][0].kind != nnkIdent or
      formal[1][1].kind != nnkIdent or formal[1][1].strVal != "Module":
    error("init expects exactly one parameter of type Module", def)
  let mname = formal[1][0].strVal
  let body = def[^1]
  if body.kind != nnkStmtList:
    error("init expects a block body", def)
  let moduleSym = genSym(nskLet, "module")
  let wrapperSym = genSym(nskVar, "wrapperSource")
  let ctxId = newIdentNode("ctx")
  let outStmts = newStmtList()
  for stmt in body:
    if stmt.kind in {nnkCommand, nnkCall} and stmt.len > 0 and
        stmt[0].kind == nnkIdent and stmt[0].strVal == "exportObject":
      if stmt.len != 2 or stmt[1].kind != nnkStmtList:
        error("exportObject takes a single block", stmt)
      for member in stmt[1]:
        if member.kind == nnkCommentStmt:
          continue
        elif dotCallTarget(member, mname, "registerFn"):
          if member.len != 3 or member[2].kind != nnkStmtList:
            error("registerFn expects a header with params and a body",
              member)
          let parsed = parseHeader(member[1], "registerFn")
          outStmts.add(buildImplProc(parsed.fname, member[2],
            parsed.params, mname, moduleSym))
          outStmts.add(buildHostAdapter(parsed.fname, member[2],
            parsed.params))
          for s in buildRegistration(moduleSym, wrapperSym,
              parsed.fname, parsed.params):
            outStmts.add(s)
        elif dotCallTarget(member, mname, "property"):
          if member.len != 2 or member[1].kind != nnkExprEqExpr:
            error("property expects `name = value`", member)
          let key = member[1][0]
          if key.kind notin {nnkIdent, nnkStrLit}:
            error("property name must be an identifier or string", member)
          let pname = key.strVal
          let line = concatChain(@[
            newStrLitNode("exports." & pname & " = "),
            newCall("jsLiteral",
              substModule(member[1][1], mname, moduleSym)),
            newStrLitNode(";\n")])
          outStmts.add(newCall("add", copy(wrapperSym), line))
        elif dotCallTarget(member, mname, "exportClass"):
          error("exportClass is not supported in the native bridge " &
            "yet", member)
        else:
          error("only module.property, module.registerFn and " &
            "module.exportClass allowed in exportObject", member)
    elif dotCallTarget(stmt, mname, "registerFn") or
        dotCallTarget(stmt, mname, "exportClass") or
        dotCallTarget(stmt, mname, "property"):
      error("member declarations must live in exportObject:", stmt)
    else:
      outStmts.add(substModule(stmt, mname, moduleSym))
  result = newNimNode(nnkProcDef)
  result.add(newIdentNode("install").postfix("*"))
  result.add(newEmptyNode())
  result.add(newEmptyNode())
  let formalOut = newNimNode(nnkFormalParams)
  formalOut.add(newIdentNode("string"))
  formalOut.add(nnkIdentDefs.newTree(ctxId,
    newIdentNode("NativeStdContext"), newEmptyNode()))
  result.add(formalOut)
  result.add(newEmptyNode())
  result.add(newEmptyNode())
  let wrapper = newStmtList()
  var varSec = newNimNode(nnkVarSection)
  varSec.add(newIdentDefs(wrapperSym, newIdentNode("string"),
    newStrLitNode("")))
  wrapper.add(varSec)
  wrapper.add(newLetStmt(moduleSym,
    nnkObjConstr.newTree(
      nnkDotExpr.newTree(newIdentNode("nativebridge"),
        newIdentNode("Module")),
      nnkExprColonExpr.newTree(newIdentNode("ctx"), copy(ctxId)),
      nnkExprColonExpr.newTree(newIdentNode("source"),
        nnkCommand.newTree(newIdentNode("addr"), copy(wrapperSym))))))
  for s in outStmts:
    wrapper.add(s)
  wrapper.add(copy(wrapperSym))
  result.add(wrapper)

macro registerFn*(mctx: untyped; header: untyped;
    fnBody: untyped): untyped =
  ## Defines the typed impl and host adapter procs for one member
  ## outside an `init` block (registration stays explicit via
  ## `addNativeProc`). Inside `init`, `module.registerFn` members
  ## are handled by the `init` macro and never expand here.
  discard mctx
  let parsed = parseHeader(header, "registerFn")
  result = newStmtList(
    buildImplProc(parsed.fname, fnBody, parsed.params, "", nil),
    buildHostAdapter(parsed.fname, fnBody, parsed.params))

