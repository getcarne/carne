# Carne native JS: host bindings (console, process, Math, JSON, operators).
#
# VanCode base already emits builtin number `+ - * / %` and `== != < <= > >=`
# for matching static types. The host fills JS gaps that have no builtin:
# - `toStr(v: any) -> string` (JS String(v) coercion; `String(x)` desugars here)
# - `echo(x: string)` / `echoErr(x: string)` (console.log/info/debug and
#   console.warn/error desugar targets; stdout vs stderr)
# - `processArgv()` / `processExit(code?)` / `processEnv(name)`
#   (`process.argv`, `process.exit()`, `process.env.NAME` desugars;
#   argv is captured per run, exit raises NativeExit)
# - `Math_*` (floor/ceil/round/trunc/abs/sqrt/cbrt/exp/log/log10/log2/
#   sin/cos/tan/max/min/random; `Math.PI`/`Math.E` desugar to literals)
# - `objKeys`/`objValues`/`objEntries` (`Object.*` desugars; for-in uses keys)
# - `jsonParse`/`jsonStringify` (`JSON.*` desugars; objects stringify via
#   a Value->JsonNode walk, bracket access reads parsed JSON)
# - `parseInt`/`parseFloat` (JS prefix parsing), `isNaN`/`isFinite`,
#   `Number`/`Boolean` coercions, `isArray`, `lenient len` (`jsLenOf`
#   for `.length`: arrays/strings, nil otherwise)
# - `+` for string combos, `==`/`!=` strict, `**`, dynamic `- * / %
#   < <= > >=` fallbacks, `optGet`/`optIdx` (`?.` chains), `len`
#   (for-of desugar; strict, raises on non-arrays), `seq2` (comma desugar)
# - `jsAdd/jsSub/jsMul/jsMod/jsEq/jsNe/jsLt/jsLe/jsGt/jsGe`: the same
#   operators under distinct names for explicit dynamic dispatch (the
#   parser emits them when an operand is statically `any`, where the
#   int-family substitution would miscompile floats), plus
#   `arrPush`/`arrPop` (`Array.push/pop` desugar targets)
#
# Type errors in `len` raise a CatchableError (surfaced as CarneError,
# matching JS TypeError). `process.exit` raises NativeExit (translated to
# an exit code, no teardown needed: each run owns its VM). Every other
# proc is total: failures yield nil/false instead. Raising is safe here
# because each run uses a fresh VM that is discarded when interpretation
# aborts.
#
# Upstream gap (vancode): when both static operand types are `any`
# (e.g. untyped function params), the gradual substitution emits the
# int-family opcode. At runtime that crashes or misbehaves for strings
# (`f("a","b")` with `a+b` inside). Tracked for a dynamic-dispatch fix
# in vancode; meanwhile prefer union-typed or literal-shaped values.

import std/[math, strutils, tables, unicode, random, os, sequtils, algorithm]
import ./wires
import pkg/vancode/interpreter/[ast, chunk, codegen, sym, value, vm]
import pkg/vancode/interpreter/stdlib/[syslib, utils]
import pkg/vancode/interpreter/jit/[jit_values, compiler_bridge]
import pkg/openparser/json as ojson

type
  NativeExit* = object of VmControlError
    ## Raised by `process.exit(code)`; translated to a process exit code
    ## by runNativeCodeEx (no VM teardown needed: each run owns its VM).
    ## Inherits the control-flow marker so guarded `try` regions never
    ## convert it to a handler value (it must keep terminating the run).
    code*: int

proc jsErrorValue*(nm, msg: string): Value =
  ## `{message, name}` Error object (message first: dot reads without
  ## the dynGetField flag see field 0). Total: falls back to nil only
  ## on allocation failure.
  try:
    result = initObject(tyObjectStorage, 2)
    result.objectVal.keys = @["message", "name"]
    result.objectVal.fields[0] = initValue(msg).toStorage()
    result.objectVal.fields[1] = initValue(nm).toStorage()
  except CatchableError:
    return nil

proc jsToDisplayString*(v: Value): string =
  if v == nil:
    return "undefined"
  case v.typeId
  of tyNil: "undefined"
  of tyBool: $v.boolVal
  of tyInt: $v.intVal
  of tyFloat:
    # JS prints integral floats without decimals (3, not 3.0),
    # NaN as "NaN" and infinities as "Infinity"/"-Infinity".
    if v.floatVal != v.floatVal:
      "NaN"
    elif v.floatVal == Inf:
      "Infinity"
    elif v.floatVal == -Inf:
      "-Infinity"
    elif v.floatVal == trunc(v.floatVal) and
        abs(v.floatVal) < 9007199254740991.0:
      $v.floatVal.int64
    else:
      $v.floatVal
  of tyString:
    if v.stringVal == nil: ""
    else: v.stringVal[]
  of tyJsonStorage: ojson.toJson(v.jsonVal)
  else: $v

proc jsToNum(v: Value): float =
  ## JS ToNumber coercion for arithmetic. nil (null/undefined conflated)
  ## maps to NaN so misuse stays visible instead of silently becoming 0.
  if v == nil:
    return 0.0/0.0
  case v.typeId
  of tyInt: float(v.intVal)
  of tyFloat: v.floatVal
  of tyBool:
    if v.boolVal: 1.0 else: 0.0
  of tyNil: 0.0/0.0
  of tyString:
    if v.stringVal == nil:
      return 0.0/0.0
    let s = v.stringVal[].strip()
    if s.len == 0:
      return 0.0
    try: parseFloat(s)
    except ValueError: 0.0/0.0
  else: 0.0/0.0

proc jsTruthy(v: Value): bool =  ## JS truthiness: nil, false, 0, "", and NaN are falsy.
  if v == nil:
    return false
  case v.typeId
  of tyNil: false
  of tyBool: v.boolVal
  of tyInt: v.intVal != 0
  of tyFloat: v.floatVal != 0.0 and v.floatVal == v.floatVal
  of tyString: v.stringVal != nil and v.stringVal[].len > 0
  else: true

proc toInt32(v: Value): int32 =
  ## JS ToInt32 (modulo 2^32 into the signed range). NaN/Infinities/zeros
  ## map to 0; huge magnitudes follow double arithmetic like JS does.
  let n = jsToNum(v)
  if n != n or n == Inf or n == -Inf or n == 0.0:
    return 0
  var m = n - floor(n / 4294967296.0) * 4294967296.0
  if m >= 2147483648.0:
    m -= 4294967296.0
  m.int32

proc jsPlusImpl(a, b: Value): Value =
  ## Shared JS `+` core (used by the `+`/`jsAdd` host registrations and
  ## the `fastAdd` JIT bridge, so all three stay bit-identical): string
  ## concat when either side is a string, int-preserving numeric add for
  ## int+int (int64 overflow falls back to the float path, matching JS
  ## doubles that never wrap), float numeric add otherwise. May raise on
  ## unexpected defects (callers map that to "undefined").
  let aStr = a != nil and a.typeId == tyString
  let bStr = b != nil and b.typeId == tyString
  if aStr or bStr:
    result = initValue(jsToDisplayString(a) & jsToDisplayString(b))
    # Propagate cached length/ascii when both sides are plain strings
    # (display of a string is its buffer, so counts add and ASCII-ness
    # conjoins); mixed/stringified operands stay lazy.
    if aStr and bStr:
      strCombineMeta(result, a, b)
  elif a != nil and b != nil and a.typeId == tyInt and
      b.typeId == tyInt:
    # JSC Int32-shape analog: pure-int adds stay ints so field/array
    # fast paths keep hitting; overflow falls back to the float path
    # (JS doubles lose precision, never wrap).
    let ai = a.intVal
    let bi = b.intVal
    if (bi > 0 and ai > high(int64) - bi) or
        (bi < 0 and ai < low(int64) - bi):
      result = initValue(float(ai) + float(bi))
    else:
      result = initValue(ai + bi)
  else:
    # numeric add as float (declared ttyString, but this path only
    # runs for dynamic/static-mixed operands; a float mistyped as
    # string fails loudly downstream instead of silently)
    result = initValue(jsToNum(a) + jsToNum(b))

proc jsonEntries(j: JsonNode): seq[tuple[k: string, v: Value]] =
  ## Object fields / array items as (key, value) pairs (indices as
  ## strings for arrays), so host procs treat parsed JSON like vancode
  ## objects. Anything else yields no pairs.
  if j == nil:
    return @[]
  if j.kind == JObject:
    for k, v in j.pairs:
      result.add((k, initValue(v)))
  elif j.kind == JArray:
    for i in 0 ..< j.len:
      result.add(($i, initValue(j[i])))

proc idxToArrayPos(idx: Value): tuple[ok: bool, n: int64]
proc idxToObjectKey(idx: Value): tuple[ok: bool, key: string]

proc optIdxRead(o, idx: Value): Value =
  ## Shared element/field read (`optIdx`, `arrSwap`, `arrCmp`): nil base
  ## or miss yields nil, never raises. Arrays take int/integral-float/
  ## canonical-numeric-string positions (out of range -> nil); objects
  ## take int/stringified keys (integral floats stringify as ints);
  ## strings index by rune; parsed JSON reads either shape.
  if o == nil:
    return nil
  if o.typeId == tyArrayObject and o.objectVal != nil:
    let (ok, n) = idxToArrayPos(idx)
    if ok and n >= 0 and n < o.objectVal.fields.len:
      return o.objectVal.fields[n].toValue()
    return nil
  if o.typeId == tyString and o.stringVal != nil:
    # JS string indexing (rune-based; OOB is nil, not an error).
    # ASCII strings index by byte (O(1) after one validation walk);
    # anything else keeps the rune walk below.
    let (ok, n) = idxToArrayPos(idx)
    if not ok or n < 0:
      return nil
    let meta = strMeta(o)
    if meta.ascii:
      if n < o.stringVal[].len.int64:
        return initValue($o.stringVal[][n.int])
      return nil
    var pos = 0'i64
    for r in o.stringVal[].runes():
      if pos == n:
        return initValue($r)
      inc pos
    return nil
  if o.typeId == tyObjectStorage and o.objectVal != nil and idx != nil:
    let (ok, key) = idxToObjectKey(idx)
    if not ok:
      return nil
    for i, k in o.objectVal.keys.pairs:
      if k == key:
        return o.objectVal.fields[i].toValue()
    return nil
  if o.typeId == tyJsonStorage:
    let (okA, n) = idxToArrayPos(idx)
    let (okO, key) = idxToObjectKey(idx)
    for (k, v) in jsonEntries(o.jsonVal):
      if okA and k == $n:
        return v
      if okO and k == key:
        return v
    return nil
  return nil

proc optSetWrite(o, idx, val: Value): Value =
  ## Shared element/field store (`optSet`, `arrSwap`): arrays grow with
  ## nil holes like JS (capped against OOM); objects gain keys; parsed
  ## JSON stays immutable. Always returns the assigned value.
  ## Nil base is a no-op returning the value (callers map nil to their
  ## own convention first).
  if o == nil:
    return val
  if o.typeId == tyArrayObject and o.objectVal != nil:
    let (ok, n) = idxToArrayPos(idx)
    if not ok or n < 0:
      return val
    # JS arrays are sparse, ours are dense: cap growth so a huge
    # index cannot OOM the process (loud error instead).
    if n > 4_000_000:
      raise newException(CatchableError, "array index too large")
    # Growth holes are nils (numeric-compatible); record them before the
    # value so an `IntOnly`/`Empty` array widened by a gap stays truthful
    # (append with `n == len` leaves no persistent hole).
    let oldLen = o.objectVal.fields.len
    while o.objectVal.fields.len <= n:
      o.objectVal.fields.add(ValueStorage(typeId: tyNil))
    if n > oldLen:
      arrNoteStore(o.objectVal, tyNil)
    o.objectVal.fields[n] = val.toStorage()
    arrNoteStore(o.objectVal, if val == nil: tyNil else: val.typeId)
    return val
  if o.typeId == tyObjectStorage and o.objectVal != nil and idx != nil:
    let (ok, key) = idxToObjectKey(idx)
    if not ok:
      return val
    for i, k in o.objectVal.keys.pairs:
      if k == key and i < o.objectVal.fields.len:
        o.objectVal.fields[i] = val.toStorage()
        arrNoteStore(o.objectVal, if val == nil: tyNil else: val.typeId)
        return val
    o.objectVal.keys.add(key)
    o.objectVal.fields.add(val.toStorage())
    # New key changes the layout: record the added field's type (a fresh
    # key on an `IntOnly` object with an int value stays `IntOnly`).
    arrNoteStore(o.objectVal, if val == nil: tyNil else: val.typeId)
    return val
  return val

proc classField(o: Value, key: string): Value =
  ## nil-safe own-field read for class metadata and instances (key
  ## scan; metadata objects are tiny). Missing keys yield nil.
  if o == nil or o.typeId != tyObjectStorage or o.objectVal == nil:
    return nil
  for i, k in o.objectVal.keys.pairs:
    if k == key and i < o.objectVal.fields.len:
      return o.objectVal.fields[i].toValue()
  nil

proc isClassMeta(v: Value): bool =
  ## Metadata shape: an object carrying a numeric `cid`. Duck-typed
  ## on purpose (user objects never carry one; the parser mints them).
  if v == nil or v.typeId != tyObjectStorage or v.objectVal == nil:
    return false
  let c = classField(v, "cid")
  c != nil and c.typeId == tyInt

proc classChainHas(obj, meta: Value): bool =
  ## Brand check: the object's `__class` chain contains `meta`'s cid.
  if not isClassMeta(meta):
    return false
  let cid = classField(meta, "cid").intVal
  var m = classField(obj, "__class")
  while isClassMeta(m):
    if classField(m, "cid").intVal == cid:
      return true
    m = classField(m, "base")
  false

proc toUint32(v: Value): uint32 =
  ## JS ToUint32 (modulo 2^32, unsigned).
  let n = jsToNum(v)
  if n != n or n == Inf or n == -Inf or n == 0.0:
    return 0
  uint32(n - floor(n / 4294967296.0) * 4294967296.0)

proc idxToArrayPos(idx: Value): tuple[ok: bool, n: int64] =
  ## Normalize a subscript for array indexing (JS semantics): ints
  ## directly, integral floats that fit (`a[a.length - 1]` is float
  ## through `jsSub`), and canonical numeric strings (`a["0"]`).
  ## Anything else is not an array position.
  if idx == nil:
    return (false, 0)
  case idx.typeId
  of tyInt:
    result = (true, idx.intVal)
  of tyFloat:
    if idx.floatVal == trunc(idx.floatVal) and
        abs(idx.floatVal) < 9223372036854775807.0:
      result = (true, idx.floatVal.int64)
    else:
      result = (false, 0)
  of tyString:
    result = (false, 0)
    if idx.stringVal != nil:
      let s = idx.stringVal[]
      if s.len > 0 and s.len <= 18:
        try:
          let n = parseBiggestInt(s)
          if $n == s:
            result = (true, n)
        except ValueError:
          discard
  else:
    result = (false, 0)

proc idxToObjectKey(idx: Value): tuple[ok: bool, key: string] =
  ## Normalize a subscript for object key lookup: ints stringify,
  ## integral floats stringify as ints (`o[1.0]` is `o["1"]` in JS),
  ## strings pass through.
  if idx == nil:
    return (false, "")
  case idx.typeId
  of tyInt:
    result = (true, $idx.intVal)
  of tyFloat:
    if idx.floatVal == trunc(idx.floatVal) and
        abs(idx.floatVal) < 9223372036854775807.0:
      result = (true, $idx.floatVal.int64)
    else:
      result = (false, "")
  of tyString:
    if idx.stringVal == nil: result = (false, "")
    else: result = (true, idx.stringVal[])
  else:
    result = (false, "")

proc jsAttachStack*(v: Value, trace: seq[VmTraceFrame]): bool =
  ## Attach a `stack` string property (`Name: message` header plus
  ## `formatVmTrace` lines) to Error-shaped objects (`{message, name}`,
  ## as built by `jsErrorValue`): true when attached. Skips
  ## non-objects, non-Error shapes, and objects that already carry
  ## `stack` (rethrows keep the first site, like V8).
  ## Total: never raises.
  try:
    if v == nil or v.typeId != tyObjectStorage or v.objectVal == nil:
      return false
    var hasMsg = false
    var hasName = false
    var nm = "Error"
    var msg = ""
    for i, k in v.objectVal.keys.pairs:
      if k == "stack" and i < v.objectVal.fields.len:
        return false
      if i < v.objectVal.fields.len:
        if k == "message":
          hasMsg = true
          let fv = v.objectVal.fields[i].toValue()
          msg = if fv == nil or fv.typeId == tyNil: ""
            else: jsToDisplayString(fv)
        elif k == "name":
          hasName = true
          let fv = v.objectVal.fields[i].toValue()
          if fv != nil and fv.typeId == tyString and
              fv.stringVal != nil and fv.stringVal[].len > 0:
            nm = fv.stringVal[]
    if not hasMsg or not hasName:
      return false
    discard optSetWrite(v, initValue("stack"),
      initValue(nm & ": " & msg & formatVmTrace(trace)))
    return true
  except CatchableError:
    return false

proc jsValueToJson(v: Value): JsonNode =
  ## VanCode value -> JsonNode for `JSON.stringify`. Non-serializable
  ## values (procs, pointers, coroutines) and NaN/Infinity become null,
  ## mirroring JSON's representable set.
  if v == nil:
    return ojson.newJNull()
  case v.typeId
  of tyNil:
    result = ojson.newJNull()
  of tyBool:
    result = %(v.boolVal)
  of tyInt:
    result = %(v.intVal)
  of tyFloat:
    if v.floatVal != v.floatVal or v.floatVal == Inf or
        v.floatVal == -Inf:
      result = ojson.newJNull()
    else:
      result = %(v.floatVal)
  of tyString:
    if v.stringVal == nil:
      result = ojson.newJString("")
    else:
      result = %(v.stringVal[])
  of tyJsonStorage:
    if v.jsonVal == nil:
      result = ojson.newJNull()
    else:
      result = v.jsonVal
  of tyArrayObject:
    result = ojson.newJArray()
    if v.objectVal != nil:
      for f in v.objectVal.fields:
        result.add(jsValueToJson(f.toValue()))
  of tyObjectStorage:
    result = ojson.newJObject()
    if v.objectVal != nil:
      for i, k in v.objectVal.keys.pairs:
        if i < v.objectVal.fields.len:
          result[k] = jsValueToJson(v.objectVal.fields[i].toValue())
  else:
    result = ojson.newJNull()

proc makeArith(op: string): ForeignProc =
  ## Dynamic arithmetic fallback (`- * %` for non-statically-numeric
  ## pairs; `/` always desugars to `jsDiv`). Always returns float (the
  ## declared type): a runtime int under a float static type crashes
  ## float opcodes downstream. Integral results print without decimals
  ## via jsToDisplayString. Builtins still win for statically numeric pairs.
  result = proc (args: StackView, argc: int): Value =
    if argc < 2:
      return initValue(0.0/0.0)
    let a = args[0]
    let b = args[1]
    try:
      case op
      of "-":
        result = initValue(jsToNum(a) - jsToNum(b))
      of "*":
        result = initValue(jsToNum(a) * jsToNum(b))
      else:
        let fa = jsToNum(a)
        let fb = jsToNum(b)
        # truncated remainder (sign of dividend), like JS
        if fb == 0.0:
          result = initValue(0.0/0.0)
        else:
          result = initValue(fa - trunc(fa / fb) * fb)
    except CatchableError:
      result = initValue(0.0/0.0)

proc makeBitOp(name: string): ForeignProc =
  ## Bitwise ops (all 32-bit in JS). Dispatched by name so one factory
  ## covers `& | ^ << >> >>>` (see the `registerJsOperators` section).
  result = proc (args: StackView, argc: int): Value =
    try:
      if argc < 2:
        return initValue(0'i64)
      let a = toInt32(args[0])
      let b = toInt32(args[1])
      case name
      of "jsBitAnd": result = initValue((a and b).int64)
      of "jsBitOr": result = initValue((a or b).int64)
      of "jsBitXor": result = initValue((a xor b).int64)
      of "jsShl": result = initValue((a shl (b and 31)).int64)
      of "jsShr": result = initValue((a shr (b and 31)).int64)
      else:
        let au = toUint32(args[0])
        result = initValue(int64(au shr (b and 31).uint32))
    except CatchableError:
      result = initValue(0'i64)

proc cmpValues(op: string, a, b: Value): Value =
  ## Shared JS relational core (both-strings lexicographic, otherwise
  ## ToNumber; NaN comparisons are false, per JS). Used by the
  ## `jsLt/jsLe/jsGt/jsGe` fallbacks and `arrCmp` (compare idiom).
  try:
    if a != nil and b != nil and a.typeId == tyString and
        b.typeId == tyString and a.stringVal != nil and
        b.stringVal != nil:
      case op
      of "<": result = initValue(a.stringVal[] < b.stringVal[])
      of "<=": result = initValue(a.stringVal[] <= b.stringVal[])
      of ">": result = initValue(a.stringVal[] > b.stringVal[])
      else: result = initValue(a.stringVal[] >= b.stringVal[])
    else:
      let fa = jsToNum(a)
      let fb = jsToNum(b)
      case op
      of "<": result = initValue(fa < fb)
      of "<=": result = initValue(fa <= fb)
      of ">": result = initValue(fa > fb)
      else: result = initValue(fa >= fb)
  except CatchableError:
    result = initValue(false)

proc makeCmp(op: string): ForeignProc =
  ## Dynamic relational fallback (same stranded-stack hazard as
  ## arithmetic: an `any` operand with a statically-numeric pair would
  ## otherwise emit the wrong int-family opcode).
  result = proc (args: StackView, argc: int): Value =
    if argc < 2:
      return initValue(false)
    cmpValues(op, args[0], args[1])

proc forceAddProc(script: Script, module: Module, name: string,
    params: seq[TempParamDef], returnTy: TypeKind, impl: ForeignProc) =
  ## Like `addProc`, but bypasses `canAdd` dedup. An `any`-typed param
  ## `sameType`-matches every existing overload, so a generic fallback
  ## registered through `addProc` is silently dropped as a "duplicate".
  ## Appended last, it only fires when no specific overload matched
  ## (`findOverload` returns the first match in choice order).
  var nodeParams: seq[ProcParam]
  for raw in params:
    let paramTy =
      case raw.pKind
      of ttyHtmlElement: module.sym(raw.pKindIdent)
      else: module.sym($raw.pKind)
    let optional = raw.isOpt or raw.val != nil
    nodeParams.add((ast.newIdent(raw.pName), paramTy, raw.pImplSym,
      raw.isMut, optional))
  let (sym, theProc) = script.newProc(ast.newIdent(name), impl = nil,
    nodeParams, module.sym($returnTy), pkForeign, true)
  theProc.foreign = impl
  if module.functions.hasKey(sym.name.ident):
    let existing = module.functions[sym.name.ident]
    if existing.kind == skChoice:
      existing.choices.add(sym)
    elif existing.kind == skProc:
      # single overload: upgrade to a choice pair manually (addCallable
      # would run the same canAdd dedup that dropped us here)
      var choice = newSym(skChoice, existing.name)
      choice.choices.add(existing)
      choice.choices.add(sym)
      module.functions[sym.name.ident] = choice
    else:
      discard module.addCallable(sym, sym.name)
  else:
    discard module.addCallable(sym, sym.name)
  script.procs.add(theProc)


proc argGiven(args: StackView, argc: int, i: int): bool =
  ## Whether optional arg `i` was actually passed. The parser pads
  ## missing trailing args with nil, and explicit `undefined` arrives
  ## as a `tyNil` value; both count as absent (JS treats an explicit
  ## `undefined` like an omission for defaults).
  i < argc and args[i] != nil and args[i].typeId != tyNil

proc toJsInt(v: Value): int64 =
  ## JS ToInteger (truncate toward zero; NaN -> +0; infinities saturate;
  ## nil -> +0, matching `jsToNum(nil)` NaN).
  if v == nil:
    return 0
  let f = jsToNum(v)
  if f != f:
    return 0
  if f == Inf:
    return high(int64)
  if f == -Inf:
    return low(int64)
  trunc(f).int64

proc clampRel(n, len: int64): int64 =
  ## Resolve a possibly-negative index against `len`, clamped to bounds.
  if n < 0: max(len + n, 0'i64)
  else: min(n, len)

proc runeSliceStr(s: string, lo, hi: int64): string =
  ## Rune slice [lo, hi) with already-resolved bounds.
  result = newStringOfCap(max(0, min(hi - lo, s.len.int64)).int)
  var i = 0'i64
  for r in s.runes:
    if i >= lo and i < hi:
      result.add(r)
    inc i
    if i >= hi:
      break

proc sameValueZero(a, b: Value): bool =
  ## `Array.includes`/`indexOf` equality: SameValueZero (NaN matches
  ## NaN, int/float bridge numerically, strings by value, objects and
  ## other refs by identity, nil matches nil holes).
  if a == nil or b == nil:
    return a == nil and b == nil
  if a.typeId != b.typeId:
    if a.typeId == tyInt and b.typeId == tyFloat:
      return float(a.intVal) == b.floatVal
    if a.typeId == tyFloat and b.typeId == tyInt:
      return a.floatVal == float(b.intVal)
    return false
  case a.typeId
  of tyBool: a.boolVal == b.boolVal
  of tyInt: a.intVal == b.intVal
  of tyFloat:
    a.floatVal == b.floatVal or
      (a.floatVal != a.floatVal and b.floatVal != b.floatVal)
  of tyString:
    if a.stringVal == nil or b.stringVal == nil:
      a.stringVal == nil and b.stringVal == nil
    else:
      a.stringVal[] == b.stringVal[]
  of tyNil: true
  else: cast[pointer](a) == cast[pointer](b)

proc joinStr(v: Value): string =
  ## `Array.join` element coercion: nil holes -> "", objects (incl.
  ## arrays) -> "[object Object]", everything else via display.
  if v == nil:
    return ""
  case v.typeId
  of tyNil: ""
  of tyObjectStorage, tyArrayObject: "[object Object]"
  else: jsToDisplayString(v)

proc strOf(v: Value): string =
  ## ToString for string-method receivers/args (nil -> "undefined",
  ## matching the display helper).
  jsToDisplayString(v)

# --- JIT fast bridges -------------------------------------------------
# Allocation-light native entry points for the hottest host calls
# (array indexing, the compare idiom, `.length`), registered below via
# `registerJitForeignFast` so the method and trace compilers emit them
# instead of the generic bridge. Same C ABI as `jitCallProcBridgeFlat`:
# raw native-stack slots plus the baked kind array.
#
# Bit-identity contract (checked by the differential bench suite): each
# bridge resolves args exactly like `jitFillTmpBuf` (resolve-first: a
# live tag wins, untagged slots box by kind) and packs the result
# exactly like the generic bridge (`jitPackResult` with the callee's
# tagAll: tagged for the `ttyAny` trio, raw 0/1 for `ttyBool` arrCmp).
# The fast paths only skip Value boxing, the shared tmpbuf, and the
# ForeignProc dispatch; exotic shapes run the real host helpers above,
# so semantics stay identical by construction.

proc fastBridgeArg(slot: int64, kind: int32): Value {.inline.} =
  ## One arg exactly like `jitFillTmpBuf` (see its resolve-first note).
  let (rv, rok) = jitTryUnroot(slot)
  if rok:
    rv
  else:
    case kind
    of tyInt: initValue(slot)
    of tyBool: Value(typeId: tyBool, boolVal: slot != 0)
    of tyFloat: initValue(cast[float64](slot))
    else: initValue(slot)

proc fastLenOf*(procId: int32, flatArgs: ptr int64, argc: int32,
    argTypes: ptr int32): int64 {.cdecl, exportc.} =
  ## Fast bridge for `jsLenOf`: lenient `.length` (arrays and strings,
  ## nil otherwise), mirroring the host registration exactly. Misses
  ## travel as tagged nils (never raw 0, which reads as int 0).
  try:
    if argc < 1:
      return jitRootValue(nil)
    let arr = cast[ptr UncheckedArray[int64]](flatArgs)
    let tys = cast[ptr UncheckedArray[int32]](argTypes)
    let v = fastBridgeArg(arr[0],
      if argTypes == nil: tyAny.int32 else: tys[0])
    if v == nil:
      return jitRootValue(nil)
    if v.typeId == tyArrayObject and v.objectVal != nil:
      return jitPackResult(initValue(v.objectVal.fields.len.int64), true)
    if v.typeId == tyString and v.stringVal != nil:
      # Cached rune count (computed once, then O(1)); same rune
      # semantics as before, just no walk per call.
      return jitPackResult(initValue(strRuneLen(v)), true)
    if v.typeId == tyJsonStorage and v.jsonVal != nil and
        v.jsonVal.kind == JArray:
      return jitPackResult(initValue(v.jsonVal.len.int64), true)
    return jitRootValue(nil)
  except CatchableError:
    return jitRootValue(nil)

proc fastArrCmp*(procId: int32, flatArgs: ptr int64, argc: int32,
    argTypes: ptr int32): int64 {.cdecl, exportc.} =
  ## Fast bridge for `arrCmp(a, i, j, op)`: the compare-idiom desugar
  ## target. Zero-alloc fast path for plain arrays with int indices and
  ## int/float elements (float64 comparison, exactly like `cmpValues`
  ## via `jsToNum`); everything else runs the real helpers.
  try:
    if argc < 4:
      return 0
    let arr = cast[ptr UncheckedArray[int64]](flatArgs)
    let tys = cast[ptr UncheckedArray[int32]](argTypes)
    let k0 = if argTypes == nil: tyAny.int32 else: tys[0]
    let k1 = if argTypes == nil: tyAny.int32 else: tys[1]
    let k2 = if argTypes == nil: tyAny.int32 else: tys[2]
    let k3 = if argTypes == nil: tyAny.int32 else: tys[3]
    let a = fastBridgeArg(arr[0], k0)
    if a != nil and a.typeId == tyArrayObject and a.objectVal != nil and
        not a.objectVal.isForeign and argTypes != nil and
        tys[1] == tyInt.int32 and tys[2] == tyInt.int32 and
        tys[3] == tyInt.int32 and
        (arr[1].uint64 shr 32) == 0 and (arr[2].uint64 shr 32) == 0 and
        (arr[3].uint64 shr 32) == 0:
      # Direct indexing, no `let f` bind (see fastOptIdx: the bind
      # duplicates the seq element-wise under ARC).
      let i = arr[1]
      let j = arr[2]
      if i >= 0 and j >= 0 and i < a.objectVal.fields.len and
          j < a.objectVal.fields.len:
        let ei = a.objectVal.fields[i].typeId
        let ej = a.objectVal.fields[j].typeId
        if ei in {tyInt, tyFloat} and ej in {tyInt, tyFloat}:
          let fa = if ei == tyInt: float(a.objectVal.fields[i].intVal)
            else: a.objectVal.fields[i].floatVal
          let fb = if ej == tyInt: float(a.objectVal.fields[j].intVal)
            else: a.objectVal.fields[j].floatVal
          let r = case arr[3]
            of 0: fa < fb
            of 1: fa <= fb
            of 2: fa > fb
            else: fa >= fb
          return if r: 1 else: 0
    let v1 = fastBridgeArg(arr[1], k1)
    let v2 = fastBridgeArg(arr[2], k2)
    let v3 = fastBridgeArg(arr[3], k3)
    let ti = optIdxRead(a, v1)
    let tj = optIdxRead(a, v2)
    if v3 == nil or v3.typeId != tyInt:
      return 0
    let opStr = case v3.intVal
      of 0: "<"
      of 1: "<="
      of 2: ">"
      else: ">="
    return jitPackResult(cmpValues(opStr, ti, tj), false)
  except CatchableError:
    return 0

proc fastOptIdx*(procId: int32, flatArgs: ptr int64, argc: int32,
    argTypes: ptr int32): int64 {.cdecl, exportc.} =
  ## Fast bridge for `optIdx(o, i)`: element/field read, nil on miss.
  ## Zero-boxing fast path for plain arrays with int indices and
  ## int/float/nil elements; everything else runs `optIdxRead`. Misses
  ## travel as tagged nils (never raw 0, which reads as int 0).
  try:
    if argc < 2:
      return jitRootValue(nil)
    let arr = cast[ptr UncheckedArray[int64]](flatArgs)
    let tys = cast[ptr UncheckedArray[int32]](argTypes)
    let k0 = if argTypes == nil: tyAny.int32 else: tys[0]
    let k1 = if argTypes == nil: tyAny.int32 else: tys[1]
    let (oav, oook) = jitTryUnroot(arr[0])
    if oook and oav != nil and oav.typeId == tyArrayObject and
        oav.objectVal != nil and not oav.objectVal.isForeign and
        argTypes != nil and tys[1] == tyInt.int32 and
        (arr[1].uint64 shr 32) == 0:
      # JSC butterfly-style: index the live seq directly without binding
      # it to a local. A `let f = ...fields` bind duplicates the whole
      # seq element-wise under ARC (O(n) copy + setLen per call), which
      # made large-array reads quadratic; direct header reloads are O(1).
      let n = arr[1]
      if n >= 0 and n < oav.objectVal.fields.len:
        case oav.objectVal.fields[n].typeId
        of tyInt:
          return jitPackResult(
            initValue(oav.objectVal.fields[n].intVal), true)
        of tyFloat:
          return jitPackResult(
            initValue(oav.objectVal.fields[n].floatVal), true)
        of tyNil:
          return jitRootValue(nil)
        else:
          discard
    let o = fastBridgeArg(arr[0], k0)
    if o == nil:
      return jitRootValue(nil)
    return jitPackResult(optIdxRead(o, fastBridgeArg(arr[1], k1)), true)
  except CatchableError:
    return jitRootValue(nil)

proc fastOptSet*(procId: int32, flatArgs: ptr int64, argc: int32,
    argTypes: ptr int32): int64 {.cdecl, exportc.} =
  ## Fast bridge for `optSet(o, k, v)`: element/field store, returns the
  ## assigned value. Zero-boxing fast path for plain arrays with int
  ## indices (nil-hole growth included); everything else runs
  ## `optSetWrite`. The 4M growth cap mirrors the host: it raises, the
  ## registration catches, and the value is returned unchanged. Misses
  ## (short argc) travel as tagged nils.
  try:
    if argc < 3:
      return jitRootValue(nil)
    let arr = cast[ptr UncheckedArray[int64]](flatArgs)
    let tys = cast[ptr UncheckedArray[int32]](argTypes)
    let k0 = if argTypes == nil: tyAny.int32 else: tys[0]
    let k1 = if argTypes == nil: tyAny.int32 else: tys[1]
    let k2 = if argTypes == nil: tyAny.int32 else: tys[2]
    let (oav, oook) = jitTryUnroot(arr[0])
    if oook and oav != nil and oav.typeId == tyArrayObject and
        oav.objectVal != nil and not oav.objectVal.isForeign and
        argTypes != nil and tys[1] == tyInt.int32 and
        (arr[1].uint64 shr 32) == 0:
      let n = arr[1]
      if n >= 0 and n <= oav.objectVal.fields.len:
        if n > 4_000_000:
          return jitPackResult(fastBridgeArg(arr[2], k2), true)
        # Nil-hole growth widens the kind before the value lands.
        let oldFLen = oav.objectVal.fields.len
        while oav.objectVal.fields.len <= n:
          oav.objectVal.fields.add(ValueStorage(typeId: tyNil))
        if n > oldFLen:
          arrNoteStore(oav.objectVal, tyNil)
        let (vv, vok) = jitTryUnroot(arr[2])
        if vok:
          if vv == nil:
            oav.objectVal.fields[n] = ValueStorage(typeId: tyNil)
            arrNoteStore(oav.objectVal, tyNil)
          else:
            oav.objectVal.fields[n] = vv.toStorage()
            arrNoteStore(oav.objectVal, vv.typeId)
        else:
          case k2
          of tyBool:
            oav.objectVal.fields[n] = ValueStorage(typeId: tyBool,
              boolVal: arr[2] != 0)
            arrNoteStore(oav.objectVal, tyBool)
          of tyFloat:
            oav.objectVal.fields[n] = ValueStorage(typeId: tyFloat,
              floatVal: cast[float64](arr[2]))
            arrNoteStore(oav.objectVal, tyFloat)
          else:
            oav.objectVal.fields[n] = ValueStorage(typeId: tyInt,
              intVal: arr[2])
            arrNoteStore(oav.objectVal, tyInt)
        return jitPackResult(fastBridgeArg(arr[2], k2), true)
    let o = fastBridgeArg(arr[0], k0)
    if o == nil:
      return jitPackResult(fastBridgeArg(arr[2], k2), true)
    return jitPackResult(
      optSetWrite(o, fastBridgeArg(arr[1], k1), fastBridgeArg(arr[2], k2)),
      true)
  except CatchableError:
    if argc >= 3:
      let arr = cast[ptr UncheckedArray[int64]](flatArgs)
      let tys = cast[ptr UncheckedArray[int32]](argTypes)
      return jitPackResult(fastBridgeArg(arr[2],
        if argTypes == nil: tyAny.int32 else: tys[2]), true)
    return jitRootValue(nil)

proc fastAdd*(procId: int32, flatArgs: ptr int64, argc: int32,
    argTypes: ptr int32): int64 {.cdecl, exportc.} =
  ## Fast bridge for `jsAdd` (dynamic `+`): two allocation-free inline
  ## paths plus an exact slow fallback, all packing like the generic
  ## bridge (`tagAll`, since `jsAdd` is `ttyString`-declared).
  ## - int+int (raw with int-compatible kind, or tagged tyInt): exact
  ##   int64 add; overflow computes the float fallback inline.
  ## - any other non-string pair: numeric add via the host's ToNumber
  ##   mapping (no boxing, no string parsing); strings concatenate via
  ##   the shared `jsPlusImpl` core with FillTmpBuf-identical boxing.
  try:
    if argc < 2:
      return jitPackResult(initValue("undefined"), true)
    let arr = cast[ptr UncheckedArray[int64]](flatArgs)
    let tys = cast[ptr UncheckedArray[int32]](argTypes)
    let k0 = if argTypes == nil: tyAny.int32 else: tys[0]
    let k1 = if argTypes == nil: tyAny.int32 else: tys[1]
    # Resolve-first without boxing (mirrors `fastBridgeArg`, but stays
    # allocation-free): tagged ints read out directly, raw slots count
    # as int only for tyInt/tyAny (bool/float raw go slow, exactly like
    # the host's `both tyInt` gate).
    var ai, bi: int64
    var okA, okB: bool
    block resolveA:
      let (rv, rok) = jitTryUnroot(arr[0])
      if rok:
        if rv != nil and rv.typeId == tyInt:
          ai = rv.intVal
          okA = true
      elif k0 == tyInt.int32 or k0 == tyAny.int32:
        ai = arr[0]
        okA = true
    block resolveB:
      let (rv, rok) = jitTryUnroot(arr[1])
      if rok:
        if rv != nil and rv.typeId == tyInt:
          bi = rv.intVal
          okB = true
      elif k1 == tyInt.int32 or k1 == tyAny.int32:
        bi = arr[1]
        okB = true
    if okA and okB:
      # Same overflow rule as the host: wrap-free int64 add stays int,
      # overflow computes the float fallback inline (identical bits).
      if (bi > 0 and ai > high(int64) - bi) or
          (bi < 0 and ai < low(int64) - bi):
        return jitPackResult(initValue(float(ai) + float(bi)), true)
      return jitPackResult(initValue(ai + bi), true)
    # Numeric float path without boxing (strings excluded — they
    # concatenate via the slow path, exactly like the host). Converts
    # with the same ToNumber mapping (ints/bools convert, floats pass,
    # nil and exotics are NaN); strings fall through to the host.
    var fa, fb: float64
    var flA, flB: bool
    block floatA:
      let (rv, rok) = jitTryUnroot(arr[0])
      if rok:
        if rv == nil:
          fa = 0.0/0.0
          flA = true
        else:
          case rv.typeId
          of tyString:
            discard  # slow: concat
          of tyInt:
            fa = float(rv.intVal)
            flA = true
          of tyFloat:
            fa = rv.floatVal
            flA = true
          of tyBool:
            fa = if rv.boolVal: 1.0 else: 0.0
            flA = true
          else:
            fa = 0.0/0.0  # nil and exotics are NaN, like jsToNum
            flA = true
      elif k0 == tyInt.int32 or k0 == tyAny.int32:
        fa = arr[0].float
        flA = true
      elif k0 == tyFloat.int32:
        fa = cast[float64](arr[0])
        flA = true
      elif k0 == tyBool.int32:
        fa = if arr[0] != 0: 1.0 else: 0.0
        flA = true
    block floatB:
      let (rv, rok) = jitTryUnroot(arr[1])
      if rok:
        if rv == nil:
          fb = 0.0/0.0
          flB = true
        else:
          case rv.typeId
          of tyString:
            discard  # slow: concat
          of tyInt:
            fb = float(rv.intVal)
            flB = true
          of tyFloat:
            fb = rv.floatVal
            flB = true
          of tyBool:
            fb = if rv.boolVal: 1.0 else: 0.0
            flB = true
          else:
            fb = 0.0/0.0  # nil and exotics are NaN, like jsToNum
            flB = true
      elif k1 == tyInt.int32 or k1 == tyAny.int32:
        fb = arr[1].float
        flB = true
      elif k1 == tyFloat.int32:
        fb = cast[float64](arr[1])
        flB = true
      elif k1 == tyBool.int32:
        fb = if arr[1] != 0: 1.0 else: 0.0
        flB = true
    if flA and flB:
      return jitPackResult(initValue(fa + fb), true)
    return jitPackResult(jsPlusImpl(fastBridgeArg(arr[0], k0),
      fastBridgeArg(arr[1], k1)), true)
  except CatchableError:
    return jitPackResult(initValue("undefined"), true)

proc registerJsBase*(script: Script, module: Module, argv: seq[string]) =
  ## `toStr`, console targets, and the `process` namespace (`argv`
  ## captured per run for `process.argv`).
  script.addProc(module, "toStr", @[paramDef("v", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil:
          return initValue("undefined")
        result = initValue(jsToDisplayString(args[0]))
      except CatchableError:
        result = initValue("undefined")
  )

  script.addProc(module, "echo", @[paramDef("x", ttyString)], ttyVoid,
    proc (args: StackView, argc: int): Value =
      try:
        if argc >= 1 and args[0] != nil and args[0].typeId == tyString and
            args[0].stringVal != nil:
          echo args[0].stringVal[]
        else:
          echo jsToDisplayString(if argc >= 1: args[0] else: nil)
      except CatchableError:
        discard
  )

  # `echoErr(x: string)`: console.warn/error target (stderr).
  script.addProc(module, "echoErr", @[paramDef("x", ttyString)], ttyVoid,
    proc (args: StackView, argc: int): Value =
      try:
        if argc >= 1 and args[0] != nil and args[0].typeId == tyString and
            args[0].stringVal != nil:
          stderr.writeLine(args[0].stringVal[])
        else:
          stderr.writeLine(jsToDisplayString(if argc >= 1: args[0] else: nil))
      except CatchableError:
        discard
  )

  # `process.argv`: the full argv vector as an array. Desugared from
  # member access; indexed with `[]` like any other array.
  let argvCopy = argv
  script.addProc(module, "processArgv", @[], ttyArray,
    proc (args: StackView, argc: int): Value =
      result = initArray(argvCopy.len)
      for i, s in argvCopy:
        result.objectVal.fields[i] = initValue(s).toStorage()
      arrKindRecompute(result.objectVal)
  )

  # `process.exit(code?)`: terminates the run via NativeExit.
  script.addProc(module, "processExit", @[paramDef("code", ttyAny)], ttyVoid,
    proc (args: StackView, argc: int): Value =
      var code = 0
      if argc >= 1 and args[0] != nil and args[0].typeId == tyInt:
        let n = args[0].intVal
        code = if n < 0 or n > 255: 1 else: n.int
      raise (ref NativeExit)(code: code, msg: "process.exit(" & $code & ")")
  )

  # `process.env.NAME`: environment variable or nil when absent.
  script.addProc(module, "processEnv", @[paramDef("name", ttyString)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil or args[0].typeId != tyString or
            args[0].stringVal == nil:
          return nil
        let key = args[0].stringVal[]
        if existsEnv(key):
          return initValue(getEnv(key))
        return nil
      except CatchableError:
        return nil
  )

proc registerJsOperators*(script: Script, module: Module) =
  ## JS operators for dynamic operands and static/dynamic mixes
  ## (`+`, strict `==`/`!=`, arithmetic fallbacks, `jsDiv`, `jsTypeof`,
  ## `seq2`, unary `jsNeg`/`jsPos`, relational fallbacks, `jsNot`,
  ## bitwise ops, `**`, and `len`).
  # JS `+`: string concat when either side is a string, numeric add
  # otherwise (bool/nil coerce via ToNumber). Builtins cover statically
  # numeric pairs; this is the dynamic/static-mixed path.
  let jsPlus = proc (args: StackView, argc: int): Value =
    try:
      if argc < 2:
        return initValue("undefined")
      result = jsPlusImpl(args[0], args[1])
    except CatchableError:
      result = initValue("undefined")
  for (ta, tb) in [(ttyString, ttyString), (ttyString, ttyInt),
      (ttyInt, ttyString), (ttyString, ttyFloat), (ttyFloat, ttyString),
      (ttyString, ttyBool), (ttyBool, ttyString), (ttyString, ttyAny),
      (ttyAny, ttyString)]:
    script.addProc(module, "+", @[paramDef("a", ta), paramDef("b", tb)],
      ttyString, impl = jsPlus)
  # generic fallback: would be dropped by canAdd dedup (`any` matches
  # every existing signature), so force-append it last
  forceAddProc(script, module, "+",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyString,
    impl = jsPlus)
  # `jsAdd`: the same `+` under a distinct host name so the parser can
  # force dynamic dispatch for statically-`any` operands. The infix
  # path substitutes the int family for `any` and miscompiles floats
  # (vancode gap); an explicit host call always runs jsPlus.
  script.addProc(module, "jsAdd",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyString,
    impl = jsPlus)

  # JS `==`/`!=` Phase 0: strict (no coercion except int<->float numeric).
  let jsEq = proc (args: StackView, argc: int): Value =
    try:
      if argc < 2:
        return initValue(false)
      let a = args[0]
      let b = args[1]
      # nil identity first: Nim-nil (missing/foreign) and tyNil (null /
      # undefined literals) are the same JS nullish for `==` purposes
      let aNil = a == nil or (a.typeId == tyNil)
      let bNil = b == nil or (b.typeId == tyNil)
      if aNil and bNil:
        return initValue(true)
      if aNil or bNil:
        return initValue(false)
      if a.typeId != b.typeId:
        # int <-> float numeric bridge
        if a.typeId == tyInt and b.typeId == tyFloat:
          return initValue(float(a.intVal) == b.floatVal)
        if a.typeId == tyFloat and b.typeId == tyInt:
          return initValue(a.floatVal == float(b.intVal))
        return initValue(false)
      case a.typeId
      of tyBool: result = initValue(a.boolVal == b.boolVal)
      of tyInt: result = initValue(a.intVal == b.intVal)
      of tyFloat: result = initValue(a.floatVal == b.floatVal)
      of tyString: result = initValue(a.stringVal[] == b.stringVal[])
      of tyNil: result = initValue(true)
      else: result = initValue(false)
    except CatchableError:
      result = initValue(false)
  let jsNe = proc (args: StackView, argc: int): Value =
    result = jsEq(args, argc)
    if result != nil and result.typeId == tyBool:
      result = initValue(not result.boolVal)
    else:
      result = initValue(true)
  for (ta, tb) in [(ttyString, ttyString),
      (ttyInt, ttyString), (ttyString, ttyInt)]:
    script.addProc(module, "==", @[paramDef("a", ta), paramDef("b", tb)],
      ttyBool, impl = jsEq)
    script.addProc(module, "!=", @[paramDef("a", ta), paramDef("b", tb)],
      ttyBool, impl = jsNe)
  # generic fallbacks (dropped by canAdd dedup without forcing)
  forceAddProc(script, module, "==",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyBool, impl = jsEq)
  forceAddProc(script, module, "!=",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyBool, impl = jsNe)
  # `jsEq`/`jsNe`: the same strict equality under distinct host names
  # so the parser can force dynamic dispatch for statically-`any`
  # operands (same int-family substitution gap as arithmetic).
  script.addProc(module, "jsEq",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyBool, impl = jsEq)
  script.addProc(module, "jsNe",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyBool, impl = jsNe)

  # Dynamic arithmetic fallbacks (`- * %` for non-statically-numeric
  # pairs; `/` always desugars to `jsDiv`). Without these, operations
  # like `nilVal - 1` degrade to stranded stack values (silent wrong
  # results).
  for op in ["-", "*", "%"]:
    forceAddProc(script, module, op,
      @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
      impl = makeArith(op))
  # `jsSub`/`jsMul`/`jsMod`: the same arithmetic under distinct host
  # names so the parser can force dynamic dispatch for
  # statically-`any` operands (always float, like the fallbacks).
  for (nm, op) in [("jsSub", "-"), ("jsMul", "*"), ("jsMod", "%")]:
    script.addProc(module, nm,
      @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
      impl = makeArith(op))

  # JS `/` is always float division (7/2 is 3.5, not 3), so the parser
  # desugars every `/` to this host proc instead of the int-division
  # builtin. Always returns float (declared ttyFloat): integral values
  # print without decimals via jsToDisplayString.
  script.addProc(module, "jsDiv",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 2:
          return initValue(0.0/0.0)
        result = initValue(jsToNum(args[0]) / jsToNum(args[1]))
      except CatchableError:
        result = initValue(0.0/0.0)
  )

  # `typeof x`: vancode's prefix form evaluates and discards (a JS-fidelity
  # stub that pushes nothing), so the parser desugars to this runtime
  # dispatch instead. null/undefined conflate to "undefined" (single nil).
  script.addProc(module, "jsTypeof", @[paramDef("v", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil:
          return initValue("undefined")
        case args[0].typeId
        of tyNil: result = initValue("undefined")
        of tyBool: result = initValue("boolean")
        of tyInt, tyFloat: result = initValue("number")
        of tyString: result = initValue("string")
        of tyProc: result = initValue("function")
        else: result = initValue("object")
      except CatchableError:
        result = initValue("undefined")
  )

  # `seq2(a, b)`: comma-sequence value (evaluates both, yields `b`).
  # Used by the paren-group comma desugar.
  script.addProc(module, "seq2",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      if argc < 2:
        return nil
      result = args[1]
  )

  # `jsNeg`/`jsPos`: unary `-`/`+` via ToNumber. The parser desugars every
  # unary minus/plus to these (vancode's prefix form only handles bools
  # for `!` and has a dead noBuiltin path for other prefix/matrix combos).
  # Distinct names keep them clear of syslib's impl-less unary overloads.
  script.addProc(module, "jsNeg", @[paramDef("v", ttyAny)], ttyFloat,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1:
          return initValue(0.0/0.0)
        result = initValue(-jsToNum(args[0]))
      except CatchableError:
        result = initValue(0.0/0.0)
  )
  script.addProc(module, "jsPos", @[paramDef("v", ttyAny)], ttyFloat,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1:
          return initValue(0.0/0.0)
        result = initValue(jsToNum(args[0]))
      except CatchableError:
        result = initValue(0.0/0.0)
  )

  # Dynamic relational fallbacks (same stranded-stack hazard).
  for op in ["<", "<=", ">", ">="]:
    forceAddProc(script, module, op,
      @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyBool,
      impl = makeCmp(op))
  # `jsLt`/`jsLe`/`jsGt`/`jsGe`: the same comparisons under distinct
  # host names so the parser can force dynamic dispatch for
  # statically-`any` operands.
  for (nm, op) in [("jsLt", "<"), ("jsLe", "<="),
      ("jsGt", ">"), ("jsGe", ">=")]:
    script.addProc(module, nm,
      @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyBool,
      impl = makeCmp(op))

  # Dynamic `not`: the parser desugars every `!x` to a `jsNot` runtime
  # call (vancode's `not` prefix only handles bools; anything else hits
  # an early return that emits nothing). Separate name on purpose:
  # syslib's impl-less `(bool) not` overload would otherwise shadow the
  # call or crash it (nil foreign proc).
  let jsNot = proc (args: StackView, argc: int): Value =
    try:
      if argc < 1:
        return initValue(true)
      result = initValue(not jsTruthy(args[0]))
    except CatchableError:
      result = initValue(false)
  script.addProc(module, "jsNot",
    @[paramDef("x", ttyAny)], ttyBool, impl = jsNot)

  # Bitwise ops are all 32-bit in JS (ToInt32/ToUint32). The parser routes
  # every `& | ^ << >> >>> ~` (and compounds) through these host procs,
  # dodging both the missing builtins and the `&`-as-string-concat
  # special case for statically-string operands.
  for opName in ["jsBitAnd", "jsBitOr", "jsBitXor",
      "jsShl", "jsShr", "jsUShr"]:
    script.addProc(module, opName,
      @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyInt,
      impl = makeBitOp(opName))
  script.addProc(module, "jsBitNot", @[paramDef("x", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1:
          return initValue(0'i64)
        result = initValue((not toInt32(args[0])).int64)
      except CatchableError:
        result = initValue(0'i64)
  )

  # `len(a: any) -> int`: array length for the for-of desugar.
  script.addProc(module, "len", @[paramDef("a", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      if argc >= 1 and args[0] != nil and
          args[0].typeId == tyArrayObject and args[0].objectVal != nil:
        return initValue(args[0].objectVal.fields.len.int64)
      raise newException(CatchableError, "len() expects an array")
  )

  # `arrPush(a, v)`: `a.push(v)` desugar target. Appends (plain arrays
  # grow; parsed-JSON arrays append the converted value) and returns the
  # new length, like JS. Total on non-arrays (nil); out-of-range caps
  # from `optSet` do not apply (push is always adjacent).
  script.addProc(module, "arrPush",
    @[paramDef("a", ttyAny), paramDef("v", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 2 or args[0] == nil:
          return nil
        let o = args[0]
        if o.typeId == tyArrayObject and o.objectVal != nil:
          if args[1] == nil:
            o.objectVal.fields.add(ValueStorage(typeId: tyNil))
            arrNoteStore(o.objectVal, tyNil)
          else:
            o.objectVal.fields.add(args[1].toStorage())
            arrNoteStore(o.objectVal, args[1].typeId)
          return initValue(o.objectVal.fields.len.int64)
        if o.typeId == tyJsonStorage and o.jsonVal != nil and
            o.jsonVal.kind == JArray:
          o.jsonVal.add(jsValueToJson(if argc >= 2: args[1] else: nil))
          return initValue(o.jsonVal.len.int64)
        return nil
      except CatchableError:
        return nil
  )

  # `arrPop(a)`: `a.pop()` desugar target. Removes and returns the last
  # element (nil for empty/non-arrays); plain and parsed-JSON arrays.
  script.addProc(module, "arrPop", @[paramDef("a", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil:
          return nil
        let o = args[0]
        if o.typeId == tyArrayObject and o.objectVal != nil:
          if o.objectVal.fields.len == 0:
            return nil
          return o.objectVal.fields.pop().toValue()
        if o.typeId == tyJsonStorage and o.jsonVal != nil and
            o.jsonVal.kind == JArray and o.jsonVal.len > 0:
          return initValue(o.jsonVal.elems.pop())
        return nil
      except CatchableError:
        return nil
  )

  # `**`: JS exponentiation for dynamically-typed operand combinations
  # (statically numeric pairs stay on the builtin path... which does not
  # exist for `**`, so every `**` lands here).
  let jsPow = proc (args: StackView, argc: int): Value =
    if argc < 2:
      return initValue(0.0/0.0)
    let a = args[0]
    let b = args[1]
    if a != nil and b != nil and a.typeId == tyInt and b.typeId == tyInt and
        b.intVal >= 0:
      # exact path for 0/1/-1 bases (result still float: the declared
      # return type is ttyFloat, and a runtime int under a float static
      # type crashes float opcodes downstream)
      if a.intVal == 0:
        return initValue(if b.intVal == 0: 1.0 else: 0.0)
      if a.intVal == 1:
        return initValue(1.0)
      if a.intVal == -1:
        return initValue(if b.intVal mod 2 == 0: 1.0 else: -1.0)
    result = initValue(pow(jsToNum(a), jsToNum(b)))
    # integral floats that fit print like ints downstream; keep the float
  for (ta, tb) in [(ttyInt, ttyInt), (ttyFloat, ttyFloat),
      (ttyInt, ttyFloat), (ttyFloat, ttyInt)]:
    script.addProc(module, "**", @[paramDef("a", ta), paramDef("b", tb)],
      ttyFloat, impl = jsPow)
  # generic fallback (dropped by canAdd dedup without forcing)
  forceAddProc(script, module, "**",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
    impl = jsPow)

proc registerJsPatterns*(script: Script, module: Module) =
  ## Dynamic access and shape helpers (`optGet`/`optIdx`/`optSet`,
  ## `arrSwap`, `patRoot`/`patRootArr`, `arrCmp`).
  # `optGet(o, k)`: dynamic field read for `?.` chains. Missing keys and
  # nullish receivers yield nil (never throws), so chained `?.` links
  # stay total. Runtime name lookup, so statically-unknown shapes work.
  script.addProc(module, "optGet",
    @[paramDef("o", ttyAny), paramDef("k", ttyString)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 2 or args[0] == nil:
          return nil
        let o = args[0]
        if args[1] == nil or args[1].typeId != tyString or
            args[1].stringVal == nil:
          return nil
        let key = args[1].stringVal[]
        if o.typeId == tyObjectStorage and o.objectVal != nil:
          for i, k in o.objectVal.keys.pairs:
            if k == key:
              return o.objectVal.fields[i].toValue()
        elif o.typeId == tyJsonStorage:
          for (k, v) in jsonEntries(o.jsonVal):
            if k == key:
              return v
        return nil
      except CatchableError:
        return nil
  )

  # `optIdx(o, i)`: dynamic index read for `?.[` chains. Arrays index by
  # int, integral float (`a[a.length - 1]` is float via `jsSub`), or
  # canonical numeric string (out of range -> nil); objects accept
  # int/stringified keys (integral floats stringify as ints).
  script.addProc(module, "optIdx",
    @[paramDef("o", ttyAny), paramDef("i", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 2 or args[0] == nil:
          return nil
        optIdxRead(args[0], args[1])
      except CatchableError:
        return nil
  )

  # `optSet(o, k, v)`: element/field store for `a[i] = v` / `o[k] = v`.
  # (The parser rewrites `nkInfix(=, optIdx-call, rhs)` into this.)
  # Arrays grow with nil holes like JS; objects gain keys; parsed JSON
  # stays immutable (assignment is a no-op returning the value).
  # Returns the assigned value so chains keep working.
  script.addProc(module, "optSet",
    @[paramDef("o", ttyAny), paramDef("k", ttyAny), paramDef("v", ttyAny)],
    ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 3 or args[0] == nil:
          return nil
        optSetWrite(args[0], args[1], args[2])
      except CatchableError:
        if argc >= 3: return args[2] else: return nil
  )

  # `arrSwap(a, i, j)`: swap-idiom desugar target (`tmp = a[i];
  # `a[i] = a[j]; a[j] = tmp` in one call). Reads/writes use
  # optIdx/optSet semantics exactly (JS order: read both, then write
  # both; nil holes, growth, index normalization); returns the old
  # `a[i]`, matching the last statement's value. Each index evaluates
  # once (the naive idiom evaluates them twice: documented caveat).
  script.addProc(module, "arrSwap",
    @[paramDef("a", ttyAny), paramDef("i", ttyAny),
      paramDef("j", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 3 or args[0] == nil:
          return nil
        let o = args[0]
        let ti = optIdxRead(o, args[1])
        let tj = optIdxRead(o, args[2])
        discard optSetWrite(o, args[1], tj)
        discard optSetWrite(o, args[2], ti)
        return ti
      except CatchableError:
        return nil
  )

  # `patRoot(v)`: destructuring source check for object patterns
  # (declarations and for-targets): nil throws, like JS. Anything else
  # passes through. Total except for the throw.
  script.addProc(module, "patRoot",
    @[paramDef("v", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil or args[0].typeId == tyNil:
          raise newException(CatchableError,
            "cannot destructure null or undefined")
        result = args[0]
      except CatchableError as e:
        raise e
  )

  # `patRootArr(v)`: destructuring source check for array patterns:
  # nil throws, and so does anything but arrays, strings (which
  # iterate by rune), and parsed JSON arrays. Total except for the
  # throw (mirrors the catch-pattern guard).
  script.addProc(module, "patRootArr",
    @[paramDef("v", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil or args[0].typeId == tyNil:
          raise newException(CatchableError,
            "cannot destructure null or undefined")
        let v = args[0]
        if v.typeId == tyArrayObject and v.objectVal != nil:
          return v
        if v.typeId == tyString and v.stringVal != nil:
          return v
        if v.typeId == tyJsonStorage and v.jsonVal != nil and
            v.jsonVal.kind == JArray:
          return v
        raise newException(CatchableError, "array pattern is not iterable")
      except CatchableError as e:
        raise e
  )

  # `arrCmp(a, i, j, op)`: compare-idiom desugar target (`a[i] <op>
  # `a[j]` in one call; op is 0=`<`, 1=`<=`, 2=`>`, 3=`>=`). Reads use
  # optIdx semantics; the comparison is `cmpValues` (strings
  # lexicographic, else ToNumber).
  script.addProc(module, "arrCmp",
    @[paramDef("a", ttyAny), paramDef("i", ttyAny),
      paramDef("j", ttyAny), paramDef("op", ttyInt)], ttyBool,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 4 or args[0] == nil:
          return initValue(false)
        let ti = optIdxRead(args[0], args[1])
        let tj = optIdxRead(args[0], args[2])
        if args[3] == nil or args[3].typeId != tyInt:
          return initValue(false)
        let opStr =
          case args[3].intVal
          of 0: "<"
          of 1: "<="
          of 2: ">"
          else: ">="
        cmpValues(opStr, ti, tj)
      except CatchableError:
        return initValue(false)
  )

proc registerJsNamespaces*(script: Script, module: Module) =
  ## Namespace builtins (`Math.*`, `Object.*`, `JSON.*`), the Error
  ## constructors, and global coercions/predicates (`parseInt`,
  ## `Number`, `isArray`, `jsLenOf`, ...).
  # --- Math.* (desugared from member access; unknown members are a
  # parse error, so every name here is reachable) ---
  proc makeMath1(op: string): ForeignProc =
    result = proc (args: StackView, argc: int): Value =
      if argc < 1:
        return initValue(0.0/0.0)
      let x = jsToNum(args[0])
      try:
        case op
        of "floor": result = initValue(floor(x))
        of "ceil": result = initValue(ceil(x))
        of "round": result = initValue(floor(x + 0.5))
        of "trunc": result = initValue(trunc(x))
        of "abs": result = initValue(abs(x))
        of "sqrt": result = initValue(sqrt(x))
        of "cbrt":
          result = initValue(if x < 0.0: -pow(-x, 1.0/3.0)
                             else: pow(x, 1.0/3.0))
        of "exp": result = initValue(exp(x))
        of "log": result = initValue(ln(x))
        of "log10": result = initValue(log10(x))
        of "log2": result = initValue(log2(x))
        of "sin": result = initValue(sin(x))
        of "cos": result = initValue(cos(x))
        of "tan": result = initValue(tan(x))
        else: result = initValue(0.0/0.0)
      except CatchableError:
        result = initValue(0.0/0.0)
  for opName in ["Math_floor", "Math_ceil", "Math_round", "Math_trunc",
      "Math_abs", "Math_sqrt", "Math_cbrt", "Math_exp", "Math_log",
      "Math_log10", "Math_log2", "Math_sin", "Math_cos", "Math_tan"]:
    script.addProc(module, opName, @[paramDef("x", ttyAny)], ttyFloat,
      impl = makeMath1(opName[5 .. ^1]))
  # Math.max/Math.min fold in the parser (variadic via nesting); the
  # binary hosts below do the pairwise work (NaN propagates, like JS).
  script.addProc(module, "Math_max",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
    proc (args: StackView, argc: int): Value =
      if argc < 2:
        return initValue(0.0/0.0)
      let a = jsToNum(args[0])
      let b = jsToNum(args[1])
      if a != a or b != b:
        return initValue(0.0/0.0)
      result = initValue(if a >= b: a else: b)
  )
  script.addProc(module, "Math_min",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
    proc (args: StackView, argc: int): Value =
      if argc < 2:
        return initValue(0.0/0.0)
      let a = jsToNum(args[0])
      let b = jsToNum(args[1])
      if a != a or b != b:
        return initValue(0.0/0.0)
      result = initValue(if a <= b: a else: b)
  )
  script.addProc(module, "Math_random", @[], ttyFloat,
    proc (args: StackView, argc: int): Value =
      result = initValue(rand(1.0))
  )
  script.addProc(module, "Math_pow",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
    proc (args: StackView, argc: int): Value =
      if argc < 2:
        return initValue(0.0/0.0)
      result = initValue(pow(jsToNum(args[0]), jsToNum(args[1])))
  )

  # --- Object.keys/values/entries (desugared; for-in uses keys) ---
  proc objKeysOf(o: Value): seq[string] =
    if o == nil:
      return @[]
    if o.typeId == tyObjectStorage and o.objectVal != nil:
      return o.objectVal.keys
    if o.typeId == tyArrayObject and o.objectVal != nil:
      for i in 0 ..< o.objectVal.fields.len:
        result.add($i)
      return result
    if o.typeId == tyJsonStorage:
      for (k, _) in jsonEntries(o.jsonVal):
        result.add(k)
      return result
  script.addProc(module, "objKeys", @[paramDef("o", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      let ks = if argc >= 1: objKeysOf(args[0]) else: @[]
      result = initArray(ks.len)
      for i, k in ks:
        result.objectVal.fields[i] = initValue(k).toStorage()
  )
  script.addProc(module, "objValues", @[paramDef("o", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil:
          return initArray(0)
        let o = args[0]
        if o.typeId == tyObjectStorage and o.objectVal != nil:
          result = initArray(o.objectVal.fields.len)
          for i, f in o.objectVal.fields:
            result.objectVal.fields[i] = f
          return result
        if o.typeId == tyArrayObject and o.objectVal != nil:
          result = initArray(o.objectVal.fields.len)
          for i, f in o.objectVal.fields:
            result.objectVal.fields[i] = f
          return result
        if o.typeId == tyJsonStorage:
          let es = jsonEntries(o.jsonVal)
          result = initArray(es.len)
          for i, (_, v) in es:
            result.objectVal.fields[i] = v.toStorage()
          return result
        return initArray(0)
      except CatchableError:
        return initArray(0)
  )
  script.addProc(module, "objEntries", @[paramDef("o", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      try:
        var pairs: seq[(string, ValueStorage)] = @[]
        if argc >= 1 and args[0] != nil:
          let o = args[0]
          if o.typeId == tyObjectStorage and o.objectVal != nil:
            for i, k in o.objectVal.keys.pairs:
              if i < o.objectVal.fields.len:
                pairs.add((k, o.objectVal.fields[i]))
          elif o.typeId == tyArrayObject and o.objectVal != nil:
            for i, f in o.objectVal.fields:
              pairs.add(($i, f))
          elif o.typeId == tyJsonStorage:
            for (k, v) in jsonEntries(o.jsonVal):
              pairs.add((k, v.toStorage()))
        result = initArray(pairs.len)
        for i, (k, f) in pairs:
          let entry = initArray(2)
          entry.objectVal.fields[0] = initValue(k).toStorage()
          entry.objectVal.fields[1] = f
          result.objectVal.fields[i] = ValueStorage(
            typeId: tyArrayObject, refVal: entry)
      except CatchableError:
        result = initArray(0)
  )

  script.addProc(module, "objHasOwn",
    @[paramDef("o", ttyAny), paramDef("k", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      ## `Object.hasOwn(o, k)`: own-key presence. Arrays and strings
      ## count indices (and `length`, a real own property); anything
      ## else (including nil) is false.
      try:
        if argc < 2 or args[0] == nil or args[1] == nil:
          return initValue(false)
        let o = args[0]
        let (ok, key) = idxToObjectKey(args[1])
        if not ok:
          return initValue(false)
        if o.typeId == tyObjectStorage and o.objectVal != nil:
          for i, k in o.objectVal.keys.pairs:
            if k == key and i < o.objectVal.fields.len:
              return initValue(true)
          return initValue(false)
        if o.typeId == tyArrayObject and o.objectVal != nil:
          if key == "length":
            return initValue(true)
          let (okN, n) = idxToArrayPos(args[1])
          return initValue(okN and n >= 0 and
            n < o.objectVal.fields.len.int64)
        if o.typeId == tyString and o.stringVal != nil:
          if key == "length":
            return initValue(true)
          let (okN, n) = idxToArrayPos(args[1])
          return initValue(okN and n >= 0 and
            n < o.stringVal[].runeLen().int64)
        if o.typeId == tyJsonStorage and o.jsonVal != nil:
          if key == "length" and o.jsonVal.kind == JArray:
            return initValue(true)
          for (k, _) in jsonEntries(o.jsonVal):
            if k == key:
              return initValue(true)
          return initValue(false)
        return initValue(false)
      except CatchableError:
        return initValue(false)
  )

  script.addProc(module, "objFromEntries",
    @[paramDef("a", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## `Object.fromEntries([[k, v], ...])`: fresh object from pair
      ## entries (arrays and strings by rune; anything else throws,
      ## like JS). Missing values bind nil (`[k]` -> `k: undefined`).
      try:
        result = initObject(tyObjectStorage, 0)
        if argc < 1 or args[0] == nil:
          raise newException(CatchableError,
            "Object.fromEntries of nil is not iterable")
        let src = args[0]
        if src.typeId != tyArrayObject or src.objectVal == nil:
          raise newException(CatchableError,
            "Object.fromEntries needs an array of pairs")
        for f in src.objectVal.fields:
          let e = f.toValue()
          var kk, vv: Value
          if e != nil and e.typeId == tyArrayObject and
              e.objectVal != nil:
            kk = if e.objectVal.fields.len > 0:
              e.objectVal.fields[0].toValue() else: nil
            vv = if e.objectVal.fields.len > 1:
              e.objectVal.fields[1].toValue() else: nil
          elif e != nil and e.typeId == tyString and
              e.stringVal != nil:
            let rs = e.stringVal[].toRunes()
            kk = if rs.len > 0: initValue($rs[0]) else: nil
            vv = if rs.len > 1: initValue($rs[1]) else: nil
          else:
            raise newException(CatchableError,
              "Object.fromEntries entry is not iterable")
          let (ok, key) = if kk == nil: (false, "")
            else: idxToObjectKey(kk)
          let keyNode =
            if ok: kk
            else: initValue(jsToDisplayString(kk))
          discard optSetWrite(result, keyNode, vv)
        return result
      except CatchableError as e:
        raise e
  )

  # --- JSON.parse / JSON.stringify ---
  script.addProc(module, "jsonParse", @[paramDef("s", ttyAny)], ttyJson,
    proc (args: StackView, argc: int): Value =
      var text = ""
      if argc >= 1 and args[0] != nil and args[0].typeId == tyString and
          args[0].stringVal != nil:
        text = args[0].stringVal[]
      elif argc >= 1 and args[0] != nil:
        text = jsToDisplayString(args[0])
      try:
        result = initValue(ojson.fromJson(text))
      except Exception as e:
        raise newException(CatchableError, "JSON.parse: " & e.msg)
  )
  script.addProc(module, "jsonStringify", @[paramDef("v", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      var v: Value = nil
      if argc >= 1:
        v = args[0]
      result = initValue(ojson.toJson(jsValueToJson(v)))
  )

  # --- Error constructors (thrown values; `throw` is an opcode) ---
  # `new Error(msg?)` (or plain `Error(msg?)`) builds
  # `{message, name}` (message first: without the dynGetField flag dot
  # reads see field 0, so `e.message` works everywhere). Missing/nil
  # messages default to `""`, like JS (`String(undefined)` would say
  # "undefined", but `Error(undefined).message` is `""`).
  # `jsErrorValue` doubles as the engine's defect hook (see
  # `runNativeCodeEx`): converted engine defects arrive as Error objects
  # too, named by the engine's suggestion ("Error", "TypeError").
  let makeJsError = proc (nm: string): ForeignProc =
    result = proc (args: StackView, argc: int): Value =
      try:
        var msg = ""
        if argc >= 1 and args[0] != nil and args[0].typeId != tyNil:
          msg = jsToDisplayString(args[0])
        result = jsErrorValue(nm, msg)
      except CatchableError:
        return nil
  for nm in ["Error", "TypeError", "RangeError", "SyntaxError",
      "ReferenceError", "URIError", "EvalError"]:
    script.addProc(module, nm, @[], ttyAny, impl = makeJsError(nm))
    script.addProc(module, nm, @[paramDef("msg", ttyAny)], ttyAny,
      impl = makeJsError(nm))

  # --- global coercions and predicates (plain calls, no desugar needed) ---
  # `parseInt(s, radix?)`: JS prefix parsing (trailing junk ignored,
  # `0x` auto-detect, explicit radix strips a `0x` prefix like JS).
  # Two overloads so 1-arg calls match: a missing non-optional param
  # fails overload resolution, which strands the argument with no call
  # emitted (silent wrong value downstream).
  let jsParseIntImpl = proc (args: StackView, argc: int): Value =
      var text = ""
      if argc >= 1 and args[0] != nil:
        text = jsToDisplayString(args[0]).strip()
      var radix = 0
      if argc >= 2 and args[1] != nil and args[1].typeId == tyInt:
        radix = args[1].intVal.int
      if radix != 0 and (radix < 2 or radix > 36):
        return initValue(0.0/0.0)
      var i = 0
      var neg = false
      if i < text.len and text[i] in {'+', '-'}:
        neg = text[i] == '-'
        inc i
      if radix == 0:
        if text.len - i >= 2 and text[i] == '0' and
            text[i+1] in {'x', 'X'}:
          radix = 16
          inc i, 2
        else:
          radix = 10
      elif radix == 16:
        # explicit 16 strips an optional 0x prefix, like JS
        if text.len - i >= 2 and text[i] == '0' and
            text[i+1] in {'x', 'X'}:
          inc i, 2
      var digits = ""
      while i < text.len:
        let d =
          if text[i] in '0'..'9': ord(text[i]) - ord('0')
          elif text[i] in 'a'..'z': ord(text[i]) - ord('a') + 10
          elif text[i] in 'A'..'Z': ord(text[i]) - ord('A') + 10
          else: -1
        if d < 0 or d >= radix:
          break
        digits.add(text[i])
        inc i
      if digits.len == 0:
        return initValue(0.0/0.0)
      var acc = 0.0
      for ch in digits:
        let d =
          if ch in '0'..'9': ord(ch) - ord('0')
          elif ch in 'a'..'z': ord(ch) - ord('a') + 10
          else: ord(ch) - ord('A') + 10
        acc = acc * radix.float + d.float
      result = initValue(if neg: -acc else: acc)
  script.addProc(module, "parseInt", @[paramDef("s", ttyAny)], ttyFloat,
    impl = jsParseIntImpl)
  script.addProc(module, "parseInt",
    @[paramDef("s", ttyAny), paramDef("radix", ttyAny)], ttyFloat,
    impl = jsParseIntImpl)
  script.addProc(module, "parseFloat", @[paramDef("s", ttyAny)], ttyFloat,
    proc (args: StackView, argc: int): Value =
      var text = ""
      if argc >= 1 and args[0] != nil:
        text = jsToDisplayString(args[0]).strip()
      var i = 0
      if i < text.len and text[i] in {'+', '-'}:
        inc i
      let rest = if i < text.len: text[i .. ^1] else: ""
      if rest.startsWith("Infinity"):
        let v = Inf
        return initValue(if i > 0 and text[0] == '-': -v else: v)
      var j = i
      while j < text.len and text[j].isDigit():
        inc j
      if j < text.len and text[j] == '.':
        inc j
        while j < text.len and text[j].isDigit():
          inc j
      if j == i or (j == i + 1 and text[i] == '.'):
        return initValue(0.0/0.0)
      var k = j
      if k < text.len and text[k] in {'e', 'E'}:
        var m = k + 1
        if m < text.len and text[m] in {'+', '-'}:
          inc m
        var edigits = 0
        while m < text.len and text[m].isDigit():
          inc m
          inc edigits
        if edigits > 0:
          j = m
      try:
        result = initValue(parseFloat(text[0 ..< j]))
      except ValueError:
        result = initValue(0.0/0.0)
  )
  script.addProc(module, "isNaN", @[paramDef("v", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      if argc < 1:
        return initValue(true)
      let n = jsToNum(args[0])
      result = initValue(n != n)
  )
  script.addProc(module, "isFinite", @[paramDef("v", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      if argc < 1:
        return initValue(false)
      let n = jsToNum(args[0])
      result = initValue(n == n and n != Inf and n != -Inf)
  )
  script.addProc(module, "Number", @[paramDef("v", ttyAny)], ttyFloat,
    proc (args: StackView, argc: int): Value =
      if argc < 1:
        return initValue(0.0)
      result = initValue(jsToNum(args[0]))
  )
  script.addProc(module, "Boolean", @[paramDef("v", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      if argc < 1:
        return initValue(false)
      result = initValue(jsTruthy(args[0]))
  )
  script.addProc(module, "jsIsArray", @[paramDef("v", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      result = initValue(argc >= 1 and args[0] != nil and
        args[0].typeId == tyArrayObject)
  )

  # `jsLenOf(v)`: lenient `.length` (arrays and strings; nil otherwise).
  # `len()` stays strict (TypeError on non-arrays) for internal use.
  script.addProc(module, "jsLenOf", @[paramDef("v", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil:
          return nil
        let v = args[0]
        if v.typeId == tyArrayObject and v.objectVal != nil:
          return initValue(v.objectVal.fields.len.int64)
        if v.typeId == tyString and v.stringVal != nil:
          return initValue(strRuneLen(v))
        if v.typeId == tyJsonStorage and v.jsonVal != nil and
            v.jsonVal.kind == JArray:
          return initValue(v.jsonVal.len.int64)
        return nil
      except CatchableError:
        return nil
  )

proc registerJsPrototypes*(script: Script, module: Module) =
  ## `Array.prototype` / `String.prototype` (no-callback subset) plus
  ## the combined array/string dispatch procs (`jsSlice`, ...).
  # --- Array.prototype (no-callback subset) ---------------------------
  # Each desugars from `a.<m>(...)` in the parser; receivers that are
  # not arrays yield nil (lenient, like `optIdx` misses).

  script.addProc(module, "arrSlice",
    @[paramDef("a", ttyAny), paramDef("s", ttyAny), paramDef("e", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        let f = args[0].objectVal.fields
        let n = f.len.int64
        let lo = if argGiven(args, argc, 1): clampRel(toJsInt(args[1]), n) else: 0'i64
        let hi = if argGiven(args, argc, 2): clampRel(toJsInt(args[2]), n) else: n
        result = initArray(max(0, hi - lo).int)
        for i in lo ..< hi:
          result.objectVal.fields[i - lo] = f[i]
      except CatchableError:
        return nil
  )

  script.addProc(module, "arrConcat",
    @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      # Variadic: `a.concat(x, y, ...)` spreads array args one level.
      try:
        if argc < 1 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        var items: seq[ValueStorage] = @[]
        for k in 0 ..< argc:
          let v = args[k]
          if v != nil and v.typeId == tyArrayObject and v.objectVal != nil:
            for f in v.objectVal.fields:
              items.add(f)
          else:
            items.add(v.toStorage())
        result = initArray(items.len)
        for i, f in items:
          result.objectVal.fields[i] = f
      except CatchableError:
        return nil
  )

  script.addProc(module, "arrJoin",
    @[paramDef("a", ttyAny), paramDef("s", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        let sep = if argGiven(args, argc, 1): strOf(args[1]) else: ","
        var parts: seq[string] = @[]
        for f in args[0].objectVal.fields:
          parts.add(joinStr(f.toValue()))
        result = initValue(parts.join(sep))
      except CatchableError:
        return nil
  )

  proc arrFindIdx(args: StackView, argc: int, fromEnd: bool): int64 =
    ## Shared indexOf/lastIndexOf/includes scan. Returns -1 on miss.
    if argc < 2 or args[0] == nil or args[0].typeId != tyArrayObject or
        args[0].objectVal == nil:
      return -1
    let f = args[0].objectVal.fields
    let n = f.len
    if n == 0:
      return -1
    let want = args[1]
    if fromEnd and argc >= 3 and args[2] != nil and
        args[2].typeId == tyFloat and args[2].floatVal != args[2].floatVal:
      # Explicit NaN fromIndex on arrays matches nothing (nil padding
      # means "absent" and searches from the end, like omitting it).
      return -1
    var i =
      if argc < 3 or not argGiven(args, argc, 2): (if fromEnd: n - 1 else: 0)
      else:
        let r = toJsInt(args[2])
        if fromEnd:
          if r < 0: n + r else: min(r, n - 1)
        else:
          if r < 0: max(n + r, 0) else: r
    if fromEnd:
      while i >= 0:
        if sameValueZero(f[i].toValue(), want):
          return i.int64
        dec i
    else:
      while i < n:
        if sameValueZero(f[i].toValue(), want):
          return i.int64
        inc i
    -1

  script.addProc(module, "arrIndexOf",
    @[paramDef("a", ttyAny), paramDef("v", ttyAny), paramDef("f", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(arrFindIdx(args, argc, false))
      except CatchableError:
        result = initValue(-1'i64)
  )

  script.addProc(module, "arrLastIndexOf",
    @[paramDef("a", ttyAny), paramDef("v", ttyAny), paramDef("f", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(arrFindIdx(args, argc, true))
      except CatchableError:
        result = initValue(-1'i64)
  )

  script.addProc(module, "arrIncludes",
    @[paramDef("a", ttyAny), paramDef("v", ttyAny), paramDef("f", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(arrFindIdx(args, argc, false) >= 0)
      except CatchableError:
        result = initValue(false)
  )

  script.addProc(module, "arrReverse",
    @[paramDef("a", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        let f = addr args[0].objectVal.fields
        var i = 0
        var j = f[].len - 1
        while i < j:
          swap(f[][i], f[][j])
          inc i
          dec j
        result = args[0]
      except CatchableError:
        return nil
  )

  script.addProc(module, "arrShift",
    @[paramDef("a", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 1 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        let fs = addr args[0].objectVal.fields
        if fs[].len == 0:
          return nil
        result = fs[][0].toValue()
        fs[].delete(0)
      except CatchableError:
        return nil
  )

  script.addProc(module, "arrUnshift",
    @[paramDef("a", ttyAny), paramDef("items", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      # `a.unshift(...items)`: parser packs items into an array, so
      # arity stays exact. Prepends in order, returns new length.
      try:
        if argc < 2 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        var items: seq[ValueStorage] = @[]
        if args[1] != nil and args[1].typeId == tyArrayObject and
            args[1].objectVal != nil:
          for f in args[1].objectVal.fields:
            items.add(f)
        for f in args[0].objectVal.fields:
          items.add(f)
        args[0].objectVal.fields = items
        # Arbitrary prepend: recompute the exact kind (cold path).
        arrKindRecompute(args[0].objectVal)
        result = initValue(items.len.int64)
      except CatchableError:
        return nil
  )

  script.addProc(module, "arrAt",
    @[paramDef("a", ttyAny), paramDef("i", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 2 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        let f = args[0].objectVal.fields
        var i = toJsInt(args[1])
        if i < 0:
          i += f.len.int64
        if i < 0 or i >= f.len.int64:
          return nil
        result = f[i].toValue()
      except CatchableError:
        return nil
  )

  script.addProc(module, "arrFill",
    @[paramDef("a", ttyAny), paramDef("v", ttyAny), paramDef("s", ttyAny),
       paramDef("e", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 2 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        let n = args[0].objectVal.fields.len.int64
        let lo = if argGiven(args, argc, 2): clampRel(toJsInt(args[2]), n) else: 0'i64
        let hi = if argGiven(args, argc, 3): clampRel(toJsInt(args[3]), n) else: n
        for i in lo ..< hi:
          args[0].objectVal.fields[i] = args[1].toStorage()
        # Single widening note suffices (same value throughout; empty
        # ranges write nothing and must not widen).
        if hi > lo:
          arrNoteStore(args[0].objectVal,
            if args[1] == nil: tyNil else: args[1].typeId)
        result = args[0]
      except CatchableError:
        return nil
  )

  script.addProc(module, "arrSplice",
    @[paramDef("a", ttyAny), paramDef("s", ttyAny), paramDef("d", ttyAny),
     paramDef("items", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      # `a.splice(start, deleteCount?, ...items)`: parser packs items
      # into an array, so arity stays exact. Missing deleteCount removes
      # through the end (explicit undefined counts as missing here).
      try:
        if argc < 4 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        let fs = addr args[0].objectVal.fields
        let n = fs[].len.int64
        let at = if argGiven(args, argc, 1): clampRel(toJsInt(args[1]), n) else: 0'i64
        var del = n - at
        if argGiven(args, argc, 2):
          del = max(0'i64, min(toJsInt(args[2]), n - at))
        result = initArray(del.int)
        for i in 0 ..< del.int:
          result.objectVal.fields[i] = fs[][at.int + i]
        var rest: seq[ValueStorage] = @[]
        if args[3] != nil and args[3].typeId == tyArrayObject and
            args[3].objectVal != nil:
          for f in args[3].objectVal.fields:
            rest.add(f)
        for i in (at.int + del.int) ..< fs[].len:
          rest.add(fs[][i])
        fs[].setLen(at.int)
        for f in rest:
          fs[].add(f)
        # Arbitrary removal + insertion: recompute the exact kind (cold
        # path, one scan next to the O(n) splice itself).
        arrKindRecompute(args[0].objectVal)
        arrKindRecompute(result.objectVal)
      except CatchableError:
        return nil
  )

  script.addProc(module, "arrSort",
    @[paramDef("a", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      # Default lexicographic sort only (comparators are rejected in the
      # parser: callbacks cannot round-trip yet). Sorts in place by
      # string coercion, like JS without arguments.
      try:
        if argc < 1 or args[0] == nil or args[0].typeId != tyArrayObject or
            args[0].objectVal == nil:
          return nil
        let fs = addr args[0].objectVal.fields
        var keys: seq[(string, int)] = @[]
        for i, f in fs[]:
          keys.add((joinStr(f.toValue()), i))
        keys.sort(proc (x, y: (string, int)): int = cmp(x[0], y[0]))
        var done: seq[ValueStorage] = @[]
        for (_, i) in keys:
          done.add(fs[][i])
        fs[] = done
        result = args[0]
      except CatchableError:
        return nil
  )

  # --- String.prototype (rune-based, matching `s[i]` indexing) ---------
  # Non-string receivers coerce via ToString; nil receivers raise
  # (mirroring TypeError, mapped to CarneError by the run boundary).

  proc strRecv(args: StackView, argc: int): string =
    if argc < 1 or args[0] == nil:
      raise newException(CatchableError, "method called on nil")
    strOf(args[0])

  script.addProc(module, "strCharAt",
    @[paramDef("s", ttyAny), paramDef("i", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        if argc >= 1 and args[0] != nil and
            args[0].typeId == tyString and
            args[0].stringVal != nil and strMeta(args[0]).ascii:
          let i = if argc >= 2: toJsInt(args[1]) else: 0'i64
          if i < 0 or i >= args[0].stringVal[].len.int64:
            return initValue("")
          return initValue($args[0].stringVal[][i.int])
        let s = strRecv(args, argc)
        let rs = s.toRunes()
        let i = if argc >= 2: toJsInt(args[1]) else: 0'i64
        if i < 0 or i >= rs.len.int64:
          return initValue("")
        result = initValue($rs[i])
      except CatchableError:
        return nil
  )

  script.addProc(module, "strCharCodeAt",
    @[paramDef("s", ttyAny), paramDef("i", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      try:
        if argc >= 1 and args[0] != nil and
            args[0].typeId == tyString and
            args[0].stringVal != nil and strMeta(args[0]).ascii:
          let i = if argc >= 2: toJsInt(args[1]) else: 0'i64
          if i < 0 or i >= args[0].stringVal[].len.int64:
            return initValue(0.0/0.0)
          return initValue(args[0].stringVal[][i.int].ord.int64)
        let s = strRecv(args, argc)
        let rs = s.toRunes()
        let i = if argc >= 2: toJsInt(args[1]) else: 0'i64
        if i < 0 or i >= rs.len.int64:
          return initValue(0.0/0.0)
        result = initValue(rs[i].ord.int64)
      except CatchableError:
        return nil
  )

  script.addProc(module, "strSlice",
    @[paramDef("s", ttyAny), paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        let s = strRecv(args, argc)
        let n = unicode.runeLen(s).int64
        let lo = if argc >= 2: clampRel(toJsInt(args[1]), n) else: 0'i64
        let hi = if argGiven(args, argc, 2): clampRel(toJsInt(args[2]), n) else: n
        result = initValue(runeSliceStr(s, lo, max(lo, hi)))
      except CatchableError:
        return nil
  )

  script.addProc(module, "strSubstring",
    @[paramDef("s", ttyAny), paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        let s = strRecv(args, argc)
        let n = unicode.runeLen(s).int64
        var lo = if argc >= 2 and args[1] != nil: max(toJsInt(args[1]), 0'i64) else: 0'i64
        var hi = if argGiven(args, argc, 2): max(toJsInt(args[2]), 0'i64) else: n
        lo = min(lo, n)
        hi = min(hi, n)
        if lo > hi:
          swap(lo, hi)
        result = initValue(runeSliceStr(s, lo, hi))
      except CatchableError:
        return nil
  )

  script.addProc(module, "strSubstr",
    @[paramDef("s", ttyAny), paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        let s = strRecv(args, argc)
        let n = unicode.runeLen(s).int64
        var lo = if argc >= 2: toJsInt(args[1]) else: 0'i64
        if lo < 0:
          lo = max(n + lo, 0'i64)
        var hi = n
        if argGiven(args, argc, 2):
          hi = min(lo + max(toJsInt(args[2]), 0'i64), n)
        result = initValue(runeSliceStr(s, lo, hi))
      except CatchableError:
        return nil
  )

  script.addProc(module, "strSplit",
    @[paramDef("s", ttyAny), paramDef("d", ttyAny), paramDef("l", ttyAny)], ttyArray,
    proc (args: StackView, argc: int): Value =
      try:
        let s = strRecv(args, argc)
        var parts: seq[string] = @[]
        if not argGiven(args, argc, 1):
          parts.add(s)
        else:
          let d = strOf(args[1])
          if d.len == 0:
            for r in s.runes:
              parts.add($r)
          else:
            parts = s.split(d)
        if argGiven(args, argc, 2):
          # ToUint32 limit (negative wraps huge -> effectively no cut).
          let f = jsToNum(args[2])
          var lim = parts.len
          if f == f and f != Inf and f != -Inf:
            var m = f - floor(f / 4294967296.0) * 4294967296.0
            lim = min(m.int, parts.len)
          parts.setLen(min(lim, parts.len))
        result = initArray(parts.len)
        for i, p in parts:
          result.objectVal.fields[i] = initValue(p).toStorage()
      except CatchableError:
        return nil
  )

  script.addProc(module, "strUpper",
    @[paramDef("s", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(strRecv(args, argc).toUpper())
      except CatchableError:
        return nil
  )

  script.addProc(module, "strLower",
    @[paramDef("s", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(strRecv(args, argc).toLower())
      except CatchableError:
        return nil
  )

  script.addProc(module, "strTrim",
    @[paramDef("s", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(strRecv(args, argc).strip())
      except CatchableError:
        return nil
  )

  script.addProc(module, "strTrimStart",
    @[paramDef("s", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(strRecv(args, argc).strip(leading = true, trailing = false))
      except CatchableError:
        return nil
  )

  script.addProc(module, "strTrimEnd",
    @[paramDef("s", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(strRecv(args, argc).strip(leading = false, trailing = true))
      except CatchableError:
        return nil
  )

  script.addProc(module, "strStartsWith",
    @[paramDef("s", ttyAny), paramDef("w", ttyAny), paramDef("p", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      try:
        let s = strRecv(args, argc).toRunes()
        let w = if argc >= 2: strOf(args[1]).toRunes() else: @[]
        var pos = if argc >= 3: max(toJsInt(args[2]), 0'i64) else: 0'i64
        pos = min(pos, s.len.int64)
        if w.len == 0:
          return initValue(true)
        if pos + w.len.int64 > s.len.int64:
          return initValue(false)
        for i in 0 ..< w.len:
          if s[pos.int + i] != w[i]:
            return initValue(false)
        result = initValue(true)
      except CatchableError:
        result = initValue(false)
  )

  script.addProc(module, "strEndsWith",
    @[paramDef("s", ttyAny), paramDef("w", ttyAny), paramDef("e", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      try:
        let s = strRecv(args, argc).toRunes()
        let w = if argc >= 2: strOf(args[1]).toRunes() else: @[]
        var fin = s.len.int64
        if argGiven(args, argc, 2):
          fin = clampRel(toJsInt(args[2]), fin)
        if w.len == 0:
          return initValue(true)
        if w.len.int64 > fin:
          return initValue(false)
        for i in 0 ..< w.len:
          if s[(fin - w.len.int64).int + i] != w[i]:
            return initValue(false)
        result = initValue(true)
      except CatchableError:
        result = initValue(false)
  )

  proc strFind(args: StackView, argc: int, fromEnd: bool): int64 =
    ## Shared indexOf/lastIndexOf/includes scan over runes. -1 on miss.
    let s = strRecv(args, argc).toRunes()
    let w =
      if argc >= 2 and args[1] != nil: strOf(args[1]).toRunes()
      else: strOf(nil).toRunes()
    let n = s.len
    if w.len == 0:
      if fromEnd:
        var e = n
        if argGiven(args, argc, 2):
          e = clampRel(toJsInt(args[2]), n.int64).int
        return min(e, n).int64
      var p = if argGiven(args, argc, 2): max(toJsInt(args[2]), 0'i64).int else: 0
      return min(p, n).int64
    if fromEnd:
      var e = n - w.len
      if argGiven(args, argc, 2) and not
          (args[2].typeId == tyFloat and args[2].floatVal != args[2].floatVal):
        e = clampRel(toJsInt(args[2]), n.int64).int
      e = min(e, n - w.len)
      var i = e
      while i >= 0:
        var ok = true
        for k in 0 ..< w.len:
          if s[i + k] != w[k]:
            ok = false
            break
        if ok:
          return i.int64
        dec i
      return -1
    var p = if argGiven(args, argc, 2): max(toJsInt(args[2]), 0'i64).int else: 0
    while p + w.len <= n:
      var ok = true
      for k in 0 ..< w.len:
        if s[p + k] != w[k]:
          ok = false
          break
      if ok:
        return p.int64
      inc p
    -1

  script.addProc(module, "strIndexOf",
    @[paramDef("s", ttyAny), paramDef("w", ttyAny), paramDef("p", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(strFind(args, argc, false))
      except CatchableError:
        result = initValue(-1'i64)
  )

  script.addProc(module, "strLastIndexOf",
    @[paramDef("s", ttyAny), paramDef("w", ttyAny), paramDef("p", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(strFind(args, argc, true))
      except CatchableError:
        result = initValue(-1'i64)
  )

  script.addProc(module, "strIncludes",
    @[paramDef("s", ttyAny), paramDef("w", ttyAny), paramDef("p", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      try:
        result = initValue(strFind(args, argc, false) >= 0)
      except CatchableError:
        result = initValue(false)
  )

  script.addProc(module, "strRepeat",
    @[paramDef("s", ttyAny), paramDef("c", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        let s = strRecv(args, argc)
        let c = if argc >= 2: toJsInt(args[1]) else: 0'i64
        if c < 0 or (argc >= 2 and args[1] != nil and
            args[1].typeId == tyFloat and args[1].floatVal == Inf):
          raise newException(CatchableError, "repeat count out of range")
        result = initValue(s.repeat(c.int))
      except CatchableError:
        return nil
  )

  script.addProc(module, "strPadStart",
    @[paramDef("s", ttyAny), paramDef("l", ttyAny), paramDef("p", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        let s = strRecv(args, argc)
        let rs = s.toRunes()
        var target = if argc >= 2: max(toJsInt(args[1]), 0'i64) else: 0'i64
        var pad = " "
        if argGiven(args, argc, 2):
          pad = strOf(args[2])
        if pad.len == 0 or rs.len.int64 >= target:
          return initValue(s)
        var fill = ""
        while unicode.runeLen(fill).int64 < target - rs.len.int64:
          fill.add(pad)
        let fr = fill.toRunes()
        var take = ""
        for i in 0 ..< (target - rs.len.int64).int:
          take.add(fr[i mod fr.len])
        result = initValue(take & s)
      except CatchableError:
        return nil
  )

  script.addProc(module, "strPadEnd",
    @[paramDef("s", ttyAny), paramDef("l", ttyAny), paramDef("p", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      try:
        let s = strRecv(args, argc)
        let rs = s.toRunes()
        var target = if argc >= 2: max(toJsInt(args[1]), 0'i64) else: 0'i64
        var pad = " "
        if argGiven(args, argc, 2):
          pad = strOf(args[2])
        if pad.len == 0 or rs.len.int64 >= target:
          return initValue(s)
        var fill = ""
        while unicode.runeLen(fill).int64 < target - rs.len.int64:
          fill.add(pad)
        let fr = fill.toRunes()
        var take = s
        for i in 0 ..< (target - rs.len.int64).int:
          take.add(fr[i mod fr.len])
        result = initValue(take)
      except CatchableError:
        return nil
  )

  script.addProc(module, "strReplace",
    @[paramDef("s", ttyAny), paramDef("w", ttyAny), paramDef("r", ttyAny)], ttyString,
    proc (args: StackView, argc: int): Value =
      # String-pattern only (regex literals are unsupported in the
      # native engine, so no RegExp can reach here). Replacement is
      # literal: `$` sequences are not processed.
      try:
        let s = strRecv(args, argc)
        let w = if argc >= 2: strOf(args[1]) else: "undefined"
        let r = if argc >= 3: strOf(args[2]) else: "undefined"
        let at = s.find(w)
        if at < 0:
          return initValue(s)
        result = initValue(s[0 ..< at] & r & s[at + w.len .. ^1])
      except CatchableError:
        return nil
  )

  script.addProc(module, "strAt",
    @[paramDef("s", ttyAny), paramDef("i", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        let rs = strRecv(args, argc).toRunes()
        if argc < 2:
          return nil
        var i = toJsInt(args[1])
        if i < 0:
          i += rs.len.int64
        if i < 0 or i >= rs.len.int64:
          return nil
        result = initValue($rs[i])
      except CatchableError:
        return nil
  )

  # --- Combined array/string dispatch (parser routes by name only) ----
  # `x.slice/indexOf/...` on an `any` receiver must work for both, so
  # these hosts branch on the runtime type instead of the parser doing
  # it (the parser has no receiver types in `desugarCall`).
  script.addProc(module, "jsSlice",
    @[paramDef("v", ttyAny), paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## `x.slice(start?, end?)` for arrays (copy) and strings (rune
      ## substring); nil for anything else.
      try:
        if argc < 1 or args[0] == nil:
          return nil
        let v = args[0]
        if v.typeId == tyArrayObject and v.objectVal != nil:
          let f = v.objectVal.fields
          let n = f.len.int64
          let lo = if argc >= 2 and args[1] != nil: clampRel(toJsInt(args[1]), n) else: 0'i64
          let hi = if argGiven(args, argc, 2): clampRel(toJsInt(args[2]), n) else: n
          result = initArray(max(0, hi - lo).int)
          for i in lo ..< hi:
            result.objectVal.fields[i - lo] = f[i]
          return result
        if v.typeId == tyString and v.stringVal != nil:
          let str = v.stringVal[]
          let n = unicode.runeLen(str).int64
          let lo = if argc >= 2 and args[1] != nil: clampRel(toJsInt(args[1]), n) else: 0'i64
          let hi = if argGiven(args, argc, 2): clampRel(toJsInt(args[2]), n) else: n
          return initValue(runeSliceStr(str, lo, max(lo, hi)))
        return nil
      except CatchableError:
        return nil
  )

  script.addProc(module, "jsIndexOf",
    @[paramDef("v", ttyAny), paramDef("w", ttyAny), paramDef("p", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      ## `x.indexOf(search, from?)` for arrays (SameValueZero) and
      ## strings (rune substring); -1 on miss or wrong receiver.
      try:
        if argc < 2 or args[0] == nil:
          return initValue(-1'i64)
        let v = args[0]
        if v.typeId == tyArrayObject and v.objectVal != nil:
          return initValue(arrFindIdx(args, argc, false))
        if v.typeId == tyString and v.stringVal != nil:
          let rs = v.stringVal[].toRunes()
          let w =
            if args[1] != nil: strOf(args[1]).toRunes()
            else: strOf(nil).toRunes()
          var p = if argc >= 3 and args[2] != nil: max(toJsInt(args[2]), 0'i64).int else: 0
          while p + w.len <= rs.len:
            var ok = true
            for k in 0 ..< w.len:
              if rs[p + k] != w[k]:
                ok = false
                break
            if ok:
              return initValue(p.int64)
            inc p
          return initValue(-1'i64)
        return initValue(-1'i64)
      except CatchableError:
        return initValue(-1'i64)
  )

  script.addProc(module, "jsLastIndexOf",
    @[paramDef("v", ttyAny), paramDef("w", ttyAny), paramDef("p", ttyAny)], ttyInt,
    proc (args: StackView, argc: int): Value =
      ## `x.lastIndexOf(search, from?)`; -1 on miss or wrong receiver.
      try:
        if argc < 2 or args[0] == nil:
          return initValue(-1'i64)
        let v = args[0]
        if v.typeId == tyArrayObject and v.objectVal != nil:
          return initValue(arrFindIdx(args, argc, true))
        if v.typeId == tyString and v.stringVal != nil:
          return initValue(strFind(args, argc, true))
        return initValue(-1'i64)
      except CatchableError:
        return initValue(-1'i64)
  )

  script.addProc(module, "jsIncludes",
    @[paramDef("v", ttyAny), paramDef("w", ttyAny), paramDef("p", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      ## `x.includes(search, from?)`; false on miss or wrong receiver.
      try:
        if argc < 2 or args[0] == nil:
          return initValue(false)
        let v = args[0]
        if v.typeId == tyArrayObject and v.objectVal != nil:
          return initValue(arrFindIdx(args, argc, false) >= 0)
        if v.typeId == tyString and v.stringVal != nil:
          return initValue(strFind(args, argc, false) >= 0)
        return initValue(false)
      except CatchableError:
        return initValue(false)
  )

  script.addProc(module, "jsAt",
    @[paramDef("v", ttyAny), paramDef("i", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## `x.at(i)` for arrays and strings (negative from the end).
      try:
        if argc < 2 or args[0] == nil:
          return nil
        let v = args[0]
        if v.typeId == tyArrayObject and v.objectVal != nil:
          let f = v.objectVal.fields
          var i = toJsInt(args[1])
          if i < 0:
            i += f.len.int64
          if i < 0 or i >= f.len.int64:
            return nil
          return f[i].toValue()
        if v.typeId == tyString and v.stringVal != nil:
          let rs = v.stringVal[].toRunes()
          var i = toJsInt(args[1])
          if i < 0:
            i += rs.len.int64
          if i < 0 or i >= rs.len.int64:
            return nil
          return initValue($rs[i])
        return nil
      except CatchableError:
        return nil
  )

  script.addProc(module, "jsConcat",
    @[paramDef("v", ttyAny), paramDef("w", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## `x.concat(...)`: arrays spread one level; strings join all
      ## parts as strings; anything else yields nil.
      try:
        if argc < 1 or args[0] == nil:
          return nil
        let v = args[0]
        if v.typeId == tyArrayObject and v.objectVal != nil:
          var items: seq[ValueStorage] = @[]
          for k in 0 ..< argc:
            let u = args[k]
            if u != nil and u.typeId == tyArrayObject and u.objectVal != nil:
              for f in u.objectVal.fields:
                items.add(f)
            else:
              items.add(u.toStorage())
          result = initArray(items.len)
          for i, f in items:
            result.objectVal.fields[i] = f
          return result
        if v.typeId == tyString:
          var res = strOf(v)
          for k in 1 ..< argc:
            res.add(strOf(args[k]))
          return initValue(res)
        return nil
      except CatchableError:
        return nil
  )

  script.addProc(module, "jsDelete",
    @[paramDef("o", ttyAny), paramDef("k", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      ## `delete o.k` / `delete o[k]` / `delete ident` (the last arrives
      ## with a nil/undefined base and always yields false, like an
      ## unqualified identifier in sloppy mode). Objects keep the key
      ## with a nil hole and arrays get a nil hole too: vancode field
      ## access is positional (baked slot ids), so physically removing a
      ## key would shift later fields and corrupt compiled reads.
      ## Caveat: deleted keys still enumerate in `Object.keys` (as
      ## undefined values); reads resolve to undefined, like JS.
      try:
        if argc < 2:
          return initValue(true)
        let o = args[0]
        if o == nil or o.typeId == tyNil:
          return initValue(false)
        if o.typeId == tyObjectStorage and o.objectVal != nil:
          let (ok, key) = idxToObjectKey(args[1])
          if ok:
            for i, k in o.objectVal.keys.pairs:
              if k == key and i < o.objectVal.fields.len:
                o.objectVal.fields[i] = ValueStorage(typeId: tyNil)
                break
          return initValue(true)
        if o.typeId == tyArrayObject and o.objectVal != nil:
          let (ok, n) = idxToArrayPos(args[1])
          if ok and n >= 0 and n < o.objectVal.fields.len.int64:
            o.objectVal.fields[n] = ValueStorage(typeId: tyNil)
          return initValue(true)
        return initValue(true)
      except CatchableError:
        return initValue(false)
  )

  # `sysGetField(o, k)`: vancode-side dynamic field read used by the
  # gradual-mode unknown-field fallback when
  # `-d:features.vancode.dynGetField` is set (see vancode codegen's
  # `genDynGetField`). Same read semantics as `optIdx` (misses are nil),
  # so field access keeps working after `Object.assign` adds keys the
  # static shape never declared.
  script.addProc(module, "sysGetField",
    @[paramDef("o", ttyAny), paramDef("k", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 2:
          return nil
        result = optIdxRead(args[0], args[1])
        if result == nil:
          return nil
      except CatchableError:
        return nil
  )

  script.addProc(module, "objAssign",
    @[paramDef("t", ttyAny), paramDef("s", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## `Object.assign(target, ...sources)`: parser packs sources into
      ## an array, so arity stays exact. Own string keys (array indices
      ## count) copy over; nil sources are skipped, like JS.
      ## Non-object targets raise (mirroring TypeError).
      try:
        if argc < 2 or args[0] == nil:
          raise newException(CatchableError, "assign of nil target")
        let t = args[0]
        if t.typeId != tyObjectStorage or t.objectVal == nil:
          raise newException(CatchableError, "assign target must be an object")
        if args[1] != nil and args[1].typeId == tyArrayObject and
            args[1].objectVal != nil:
          for src in args[1].objectVal.fields:
            let s = src.toValue()
            if s == nil:
              continue
            if s.typeId == tyObjectStorage and s.objectVal != nil:
              for i, key in s.objectVal.keys.pairs:
                if i < s.objectVal.fields.len:
                  discard optSetWrite(t, initValue(key), s.objectVal.fields[i].toValue())
            elif s.typeId == tyArrayObject and s.objectVal != nil:
              for i, f in s.objectVal.fields:
                discard optSetWrite(t, initValue(i.int64), f.toValue())
            elif s.typeId == tyString and s.stringVal != nil:
              # `Object.assign({}, "ab")` copies indices, like JS (also
              # serving `{..."ab"}` spread, which shares this path).
              var si = 0'i64
              for r in s.stringVal[].runes():
                discard optSetWrite(t, initValue(si), initValue($r))
                inc si
            elif s.typeId == tyJsonStorage:
              for (key, v) in jsonEntries(s.jsonVal):
                discard optSetWrite(t, initValue(key), v)
        result = t
      except CatchableError as e:
        raise e
  )

  script.addProc(module, "objPut",
    @[paramDef("o", ttyAny), paramDef("k", ttyAny), paramDef("v", ttyAny)],
    ttyAny,
    proc (args: StackView, argc: int): Value =
      ## Single-key store returning the receiver: chaining block for
      ## computed-key (`{[k]: v}`) and multi-step literal desugars
      ## (`objPut(objPut({}, "a", 1), k, v)` keeps evaluation order).
      ## Non-stringifiable keys (objects, exotic) fall back to the
      ## display string, matching JS ToPropertyKey loosely; nil reads
      ## as "undefined" (null/undefined conflate to one nil here).
      try:
        if argc < 3 or args[0] == nil:
          raise newException(CatchableError, "objPut of nil target")
        let o = args[0]
        if o.typeId != tyObjectStorage or o.objectVal == nil:
          raise newException(CatchableError, "objPut target must be an object")
        let idx = args[1]
        let (ok, key) = idxToObjectKey(idx)
        let kk = if ok: idx else: initValue(jsToDisplayString(idx))
        discard optSetWrite(o, kk, args[2])
        result = o
      except CatchableError as e:
        raise e
  )

  script.addProc(module, "arrSpread",
    @[paramDef("x", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## Array-spread element source (`[...x]` joints): arrays pass
      ## through (the `jsConcat` fold spreads one level), strings become
      ## rune arrays, anything else raises (JS: not iterable).
      try:
        if argc < 1 or args[0] == nil:
          raise newException(CatchableError,
            "array spread of nil is not iterable")
        let x = args[0]
        if x.typeId == tyArrayObject and x.objectVal != nil:
          return x
        if x.typeId == tyJsonStorage and x.jsonVal != nil and
            x.jsonVal.kind == JArray:
          # parsed JSON arrays spread like arrays (copy into one so
          # the immutable JSON stays untouched by later stores).
          result = initArray(x.jsonVal.len)
          for i in 0 ..< x.jsonVal.len:
            result.objectVal.fields[i] = initValue(x.jsonVal[i]).toStorage()
          return result
        if x.typeId == tyString and x.stringVal != nil:
          let rs = x.stringVal[].toRunes()
          result = initArray(rs.len)
          for i, r in rs:
            result.objectVal.fields[i] = initValue($r).toStorage()
          arrNoteStore(result.objectVal, tyString)
          return result
        raise newException(CatchableError, "array spread is not iterable")
      except CatchableError as e:
        raise e
  )

  script.addProc(module, "arrTail",
    @[paramDef("a", ttyAny), paramDef("n", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## Array-pattern rest (`let [h, ...t] = v`): copy from element `n`.
      ## Strings yield rune arrays; anything else yields nil (lenient:
      ## binding position, not iteration).
      try:
        if argc < 2 or args[0] == nil:
          return nil
        let a = args[0]
        let n = max(toJsInt(args[1]), 0'i64)
        if a.typeId == tyJsonStorage and a.jsonVal != nil and
            a.jsonVal.kind == JArray:
          # parsed JSON arrays rest like arrays (copy; JSON is immutable).
          if n >= a.jsonVal.len.int64:
            return initArray(0)
          result = initArray(a.jsonVal.len - n.int)
          for i in n ..< a.jsonVal.len.int64:
            result.objectVal.fields[i - n] =
              initValue(a.jsonVal[i.int]).toStorage()
          return result
        if a.typeId == tyArrayObject and a.objectVal != nil:
          let f = a.objectVal.fields
          if n >= f.len.int64:
            return initArray(0)
          result = initArray(f.len - n.int)
          for i in n ..< f.len.int64:
            result.objectVal.fields[i - n] = f[i]
          return result
        if a.typeId == tyString and a.stringVal != nil:
          let rs = a.stringVal[].toRunes()
          if n >= rs.len.int64:
            return initArray(0)
          result = initArray(rs.len - n.int)
          for i in n ..< rs.len.int64:
            result.objectVal.fields[i - n] = initValue($rs[i]).toStorage()
          arrNoteStore(result.objectVal, tyString)
          return result
        return nil
      except CatchableError:
        return nil
  )

  script.addProc(module, "objRest",
    @[paramDef("o", ttyAny), paramDef("k", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## Object-pattern rest (`let {a, ...r} = v`): fresh object with own
      ## keys of `v` minus the `k` string list. Arrays contribute index
      ## keys, JSON stringifies via entries; non-objects yield `{}`.
      try:
        var skip: seq[string] = @[]
        if argc >= 2 and args[1] != nil and
            args[1].typeId == tyArrayObject and args[1].objectVal != nil:
          for f in args[1].objectVal.fields:
            let fv = f.toValue()
            if fv != nil and fv.typeId == tyString and fv.stringVal != nil:
              skip.add(fv.stringVal[])
        result = initObject(tyObjectStorage, 0)
        if argc < 1 or args[0] == nil:
          return result
        let o = args[0]
        template keep(key: string, val: Value) =
          if key notin skip:
            discard optSetWrite(result, initValue(key), val)
        if o.typeId == tyObjectStorage and o.objectVal != nil:
          for i, key in o.objectVal.keys.pairs:
            if i < o.objectVal.fields.len:
              keep(key, o.objectVal.fields[i].toValue())
        elif o.typeId == tyArrayObject and o.objectVal != nil:
          for i, f in o.objectVal.fields:
            keep($i, f.toValue())
        elif o.typeId == tyJsonStorage:
          for (key, v) in jsonEntries(o.jsonVal):
            keep(key, v)
        return result
      except CatchableError:
        return initObject(tyObjectStorage, 0)
  )

proc registerJsClasses*(script: Script, module: Module) =
  ## User-class runtime machinery (`jsAllocClass`, method/static
  ## lookup, private accessors, `jsInstanceof`).
  script.addProc(module, "jsAllocClass", @[paramDef("m", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## `new C(...)` allocation target: a fresh instance carrying its
      ## class metadata under `__class`. Field initializers and the
      ## constructor body run as ordinary VanCode procs afterwards
      ## (see the parser's `C_new` desugar). Total except for the throw.
      try:
        if argc < 1 or not isClassMeta(args[0]):
          raise newException(CatchableError,
            "value is not a constructor")
        result = initObject(tyObjectStorage, 1)
        result.objectVal.keys = @["__class"]
        result.objectVal.fields = @[args[0].toStorage()]
      except CatchableError as e:
        raise e
  )

  script.addProc(module, "jsGetMethod", @[paramDef("o", ttyAny),
      paramDef("n", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## Dynamic method lookup for `obj.m(...)` (the `nkJsCallInd`
      ## wire): own proc-valued fields first (object-literal methods),
      ## then the `__class` metadata chain. Anything else throws, like
      ## JS. Total except for the throw.
      try:
        let o = if argc >= 1: args[0] else: nil
        let nv = if argc >= 2: args[1] else: nil
        if o == nil or nv == nil or nv.typeId != tyString or
            nv.stringVal == nil:
          raise newException(CatchableError,
            "cannot read method of null or undefined")
        let nm = nv.stringVal[]
        let own = classField(o, nm)
        if own != nil:
          if own.typeId == tyProc:
            return own
          raise newException(CatchableError, nm & " is not a function")
        # Static method call `C.m()`: the receiver is the class object
        # itself; statics live in its `statics` map (inherited through
        # `base`).
        if isClassMeta(o):
          var sm = o
          while isClassMeta(sm):
            let f = classField(classField(sm, "statics"), nm)
            if f != nil:
              if f.typeId == tyProc:
                return f
              raise newException(CatchableError, nm & " is not a function")
            sm = classField(sm, "base")
          raise newException(CatchableError, nm & " is not a function")
        var m = classField(o, "__class")
        while isClassMeta(m):
          let f = classField(classField(m, "methods"), nm)
          if f != nil:
            if f.typeId == tyProc:
              return f
            raise newException(CatchableError, nm & " is not a function")
          m = classField(m, "base")
        raise newException(CatchableError, nm & " is not a function")
      except CatchableError as e:
        raise e
  )

  script.addProc(module, "jsGetStatic", @[paramDef("m", ttyAny),
      paramDef("n", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## Static member read `C.s`: walk the metadata `base` chain.
      ## Missing members yield nil (undefined); a non-class receiver
      ## throws, like JS. Total except for the throw.
      try:
        if argc < 2 or args[1] == nil or args[1].typeId != tyString or
            args[1].stringVal == nil:
          raise newException(CatchableError,
            "cannot read static of null or undefined")
        if argc < 1 or not isClassMeta(args[0]):
          raise newException(CatchableError, "not a class")
        let nm = args[1].stringVal[]
        var m = args[0]
        while isClassMeta(m):
          let f = classField(classField(m, "statics"), nm)
          if f != nil:
            return f
          m = classField(m, "base")
        return nil
      except CatchableError as e:
        raise e
  )

  script.addProc(module, "jsPrivGet", @[paramDef("o", ttyAny),
      paramDef("m", ttyAny), paramDef("k", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## `this.#x` read with brand check: the receiver's class chain
      ## must contain the declaring metadata, else a TypeError, like
      ## JS. The key arrives raw; the runtime `cid` mangles it, so the
      ## parser never deals in mangled names. Uninitialized fields read
      ## nil (documented v1 gap).
      try:
        if argc < 3 or not isClassMeta(args[1]) or args[2] == nil or
            args[2].typeId != tyString or args[2].stringVal == nil:
          raise newException(CatchableError, "bad private access")
        if args[0] == nil:
          raise newException(CatchableError,
            "cannot read private member of null or undefined")
        if not classChainHas(args[0], args[1]):
          raise newException(CatchableError,
            "cannot read private member from an object whose class did not declare it")
        let key = "__priv" & $classField(args[1], "cid").intVal &
          "_" & args[2].stringVal[]
        result = classField(args[0], key)
      except CatchableError as e:
        raise e
  )

  script.addProc(module, "jsPrivSet", @[paramDef("o", ttyAny),
      paramDef("m", ttyAny), paramDef("k", ttyAny),
      paramDef("v", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      ## `this.#x = v` with the same brand check; yields the value.
      try:
        if argc < 4 or not isClassMeta(args[1]) or args[2] == nil or
            args[2].typeId != tyString or args[2].stringVal == nil:
          raise newException(CatchableError, "bad private access")
        if args[0] == nil:
          raise newException(CatchableError,
            "cannot write private member of null or undefined")
        if not classChainHas(args[0], args[1]):
          raise newException(CatchableError,
            "cannot write private member from an object whose class did not declare it")
        let key = "__priv" & $classField(args[1], "cid").intVal &
          "_" & args[2].stringVal[]
        discard optSetWrite(args[0], initValue(key), args[3])
        result = args[3]
      except CatchableError as e:
        raise e
  )

  script.addProc(module, "jsInstanceof",
    @[paramDef("v", ttyAny), paramDef("c", ttyAny)], ttyBool,
    proc (args: StackView, argc: int): Value =
      ## `x instanceof B`: builtins take the constructor name (parser
      ## passes a string; custom constructors stay a parse error), user
      ## classes pass their metadata object (chain walk by cid). No
      ## boxed values exist, so String/Number/Boolean are always false.
      ## `Error` matches the whole family (subclass constructors extend
      ## it, like JS).
      try:
        if argc < 2 or args[1] == nil:
          return initValue(false)
        let v = if argc >= 1: args[0] else: nil
        if args[1].typeId != tyString and isClassMeta(args[1]):
          return initValue(classChainHas(v, args[1]))
        if args[1].typeId != tyString or args[1].stringVal == nil:
          return initValue(false)
        let name = args[1].stringVal[]
        const errFamily = ["Error", "TypeError", "RangeError", "SyntaxError",
          "ReferenceError", "URIError", "EvalError"]
        if name == "Array":
          return initValue(v != nil and
            ((v.typeId == tyArrayObject and v.objectVal != nil) or
             (v.typeId == tyJsonStorage and v.jsonVal.kind == JArray)))
        elif name == "Object":
          if v == nil:
            return initValue(false)
          return initValue(
            (v.typeId == tyObjectStorage and v.objectVal != nil) or
            (v.typeId == tyArrayObject and v.objectVal != nil) or
            (v.typeId == tyJsonStorage and v.jsonVal.kind in
              {JObject, JArray}) or
            v.typeId == tyProc)
        elif name == "Function":
          return initValue(v != nil and v.typeId == tyProc)
        elif name in ["String", "Number", "Boolean"]:
          return initValue(false)
        elif name in errFamily:
          if v == nil or v.typeId != tyObjectStorage or v.objectVal == nil:
            return initValue(false)
          var hasMsg = false
          var nm = ""
          for i, key in v.objectVal.keys.pairs:
            if i < v.objectVal.fields.len:
              if key == "message":
                hasMsg = true
              elif key == "name":
                let nv = v.objectVal.fields[i].toValue()
                if nv != nil and nv.typeId == tyString and
                    nv.stringVal != nil:
                  nm = nv.stringVal[]
          if not hasMsg or nm.len == 0:
            return initValue(false)
          if name == "Error":
            return initValue(nm in errFamily)
          return initValue(nm == name)
        else:
          return initValue(false)
      except CatchableError:
        return initValue(false)
  )
