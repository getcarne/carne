# Libsystem: JS builtin statics and globals as real objects.
#
# An internal module (compiled lazily per loader, like the promise
# factory) whose exports are the `Math`/`JSON`/`Object`/`Array`/
# `String` objects user code sees, built by wrapper JS over typed
# nativebridge host procs. The parser desugars those identifiers to
# `__sysXxx()` accessor procs declared on every user module, which
# return the per-run singletons (rooted on `ProcessState`).
#
# Prototype methods (arr/str members) and internal pattern ops stay
# on the name-dispatch path for now (Slice 2 moves their bodies here
# behind a registration table); console/process singletons are
# Slice 3. See plans/libsystem-jsbuiltins-plan.md.

import std/[math, random, strutils, tables]

import pkg/openparser/json as ojson

import vanjit/abi/value
import vanjit/abi/instr
from vanjit/frontend/symbols import HostProcImpl, paramDef, ttyAny,
  ttyFloat, ttyString
import vanjit/ffi/client

import ./hostapi
import ./nativebridge

proc isFunctionValue(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellFunction

nativebridge.init proc(module: Module) =
  exportObject:

    module.registerFn sysMathFloor(x: float):
      ## Math.floor(x) -> number
      doubleValue(floor(x))

    module.registerFn sysMathCeil(x: float):
      ## Math.ceil(x) -> number
      doubleValue(ceil(x))

    module.registerFn sysMathRound(x: float):
      ## Math.round(x) -> number
      doubleValue(floor(x + 0.5))

    module.registerFn sysMathTrunc(x: float):
      ## Math.trunc(x) -> number
      doubleValue(trunc(x))

    module.registerFn sysMathAbs(x: float):
      ## Math.abs(x) -> number
      doubleValue(abs(x))

    module.registerFn sysMathSqrt(x: float):
      ## Math.sqrt(x) -> number
      doubleValue(sqrt(x))

    module.registerFn sysMathCbrt(x: float):
      ## Math.cbrt(x) -> number
      doubleValue(if x < 0.0: -pow(-x, 1.0 / 3.0) else: pow(x, 1.0 / 3.0))

    module.registerFn sysMathExp(x: float):
      ## Math.exp(x) -> number
      doubleValue(exp(x))

    module.registerFn sysMathLog(x: float):
      ## Math.log(x) -> number
      doubleValue(ln(x))

    module.registerFn sysMathLog10(x: float):
      ## Math.log10(x) -> number
      doubleValue(log10(x))

    module.registerFn sysMathLog2(x: float):
      ## Math.log2(x) -> number
      doubleValue(log2(x))

    module.registerFn sysMathSin(x: float):
      ## Math.sin(x) -> number
      doubleValue(sin(x))

    module.registerFn sysMathCos(x: float):
      ## Math.cos(x) -> number
      doubleValue(cos(x))

    module.registerFn sysMathTan(x: float):
      ## Math.tan(x) -> number
      doubleValue(tan(x))

    module.registerFn sysMathPow(a: float, b: float):
      ## Math.pow(a, b) -> number
      doubleValue(pow(a, b))

    module.registerFn sysMathAtan2(y: float, x: float):
      ## Math.atan2(y, x) -> number
      doubleValue(arctan2(y, x))

    module.registerFn sysMathRandom():
      ## Math.random() -> number in [0, 1)
      doubleValue(rand(1.0))

    module.registerFn sysMathMax(vals: Value):
      ## Math.max(...values) -> number (arguments array from wrapper)
      var result = -Inf
      for i in 0 ..< arrayLength(vals):
        let d = jsToNumberValue(arrayGet(vals, i))
        if d != d:
          return doubleValue(d)
        result = max(result, d)
      doubleValue(result)

    module.registerFn sysMathMin(vals: Value):
      ## Math.min(...values) -> number (arguments array from wrapper)
      var result = Inf
      for i in 0 ..< arrayLength(vals):
        let d = jsToNumberValue(arrayGet(vals, i))
        if d != d:
          return doubleValue(d)
        result = min(result, d)
      doubleValue(result)

    module.registerFn sysJsonParse(s: string):
      ## JSON.parse(text) -> value
      try:
        jsonNodeToValue(ctx, ojson.fromJson(s))
      except CatchableError as e:
        return throwError(ctx, "JSON.parse: " & e.msg, exception,
          "SyntaxError")

    module.registerFn sysJsonStringify(v: Value):
      ## JSON.stringify(value) -> string | undefined
      var stack: seq[uint64] = @[]
      try:
        let node = valueToJsonNode(ctx, v, stack, 0)
        if node == nil:
          undefinedValue()
        else:
          hostStringValue(ctx, ojson.toJson(node))
      except CatchableError as e:
        return throwError(ctx, "JSON.stringify: " & e.msg, exception,
          "TypeError")

    module.registerFn sysObjKeys(o: Value):
      ## Object.keys(obj) -> string[]
      let entries = propertyEntries(ctx, o)
      let arr = newArrayValue(ctx, entries.len)
      discard pushRoot(ctx, arr)
      for entry in entries:
        let kv = hostStringValue(ctx, entry[0])
        discard pushRoot(ctx, kv)
        arrayPush(arr, kv)
        discard popRoot(ctx)
      discard popRoot(ctx)
      arr

    module.registerFn sysObjValues(o: Value):
      ## Object.values(obj) -> any[]
      let entries = propertyEntries(ctx, o)
      let arr = newArrayValue(ctx, entries.len)
      discard pushRoot(ctx, arr)
      for entry in entries:
        arrayPush(arr, entry[1])
      discard popRoot(ctx)
      arr

    module.registerFn sysObjEntries(o: Value):
      ## Object.entries(obj) -> [string, any][]
      let entries = propertyEntries(ctx, o)
      let arr = newArrayValue(ctx, entries.len)
      discard pushRoot(ctx, arr)
      for entry in entries:
        let pair = newArrayValue(ctx, 2)
        discard pushRoot(ctx, pair)
        let kv = hostStringValue(ctx, entry[0])
        discard pushRoot(ctx, kv)
        arrayPush(pair, kv)
        arrayPush(pair, entry[1])
        discard popRoot(ctx)
        arrayPush(arr, pair)
        discard popRoot(ctx)
      discard popRoot(ctx)
      arr

    module.registerFn sysObjAssign(target: Value, srcs: Value):
      ## Object.assign(target, ...sources) -> target (sources array)
      if not isObjectValue(target):
        return throwError(ctx,
          "Object.assign target must be an object", exception,
          "TypeError")
      if isArrayValue(srcs):
        for i in 0 ..< arrayLength(srcs):
          let src = arrayGet(srcs, i)
          if isEmpty(src) or isNullOrUndefined(src):
            continue
          for entry in propertyEntries(ctx, src):
            discard pushRoot(ctx, entry[1])
            setPropValue(ctx, target, entry[0], entry[1])
            discard popRoot(ctx)
      target

    module.registerFn sysObjHasOwn(o: Value, k: Value):
      ## Object.hasOwn(obj, key) -> boolean
      let key = jsDisplayString(ctx, k)
      if isObjectValue(o):
        let kk = internKeyZ(ctx, key.cstring)
        let off = objectOffsetOfKey(ctx, o, kk)
        var ok = off >= 0
        if ok:
          let v = objectGet(o, off)
          ok = not isEmpty(v) and not isDeleted(v) and
            not isUndefined(v)
        return boolValue(ok)
      if isArrayValue(o):
        if key == "length":
          return boolValue(true)
        let idx = parseIndexKey(key)
        var ok = idx >= 0 and idx < arrayLength(o)
        if ok:
          let v = arrayGet(o, idx)
          ok = not isEmpty(v) and not isDeleted(v)
        return boolValue(ok)
      if isStringCellValue(o):
        if key == "length":
          return boolValue(true)
        let idx = parseIndexKey(key)
        return boolValue(idx >= 0 and idx < stringLength(o))
      boolValue(false)

    module.registerFn sysObjFromEntries(a: Value):
      ## Object.fromEntries(entries) -> object
      if not isArrayValue(a):
        return throwError(ctx,
          "Object.fromEntries needs an array of pairs", exception,
          "TypeError")
      let obj = newObjectValue(ctx)
      discard pushRoot(ctx, obj)
      for i in 0 ..< arrayLength(a):
        let e = arrayGet(a, i)
        var k, v: Value
        if isArrayValue(e):
          k = if arrayLength(e) > 0: arrayGet(e, 0)
            else: undefinedValue()
          v = if arrayLength(e) > 1: arrayGet(e, 1)
            else: undefinedValue()
        elif isStringCellValue(e):
          let units = stringUnitsOf(ctx, e)
          k = if units.len > 0: stringChar(ctx, units[0])
            else: undefinedValue()
          v = if units.len > 1: stringChar(ctx, units[1])
            else: undefinedValue()
        else:
          discard popRoot(ctx)
          return throwError(ctx,
            "Object.fromEntries entry is not iterable", exception,
            "TypeError")
        discard pushRoot(ctx, k)
        discard pushRoot(ctx, v)
        let key = if isEmpty(k) or isNull(k) or isUndefined(k):
            "undefined"
          else:
            jsDisplayString(ctx, k)
        setPropValue(ctx, obj, key, v)
        discard popRoot(ctx)
        discard popRoot(ctx)
      discard popRoot(ctx)
      obj

    module.registerFn sysArrayIsArray(v: Value):
      ## Array.isArray(value) -> boolean
      boolValue(isArrayValue(v))

    module.registerFn sysStrFromCharCode(codes: Value):
      ## String.fromCharCode(...codes) -> string (codes array)
      var units: seq[uint16] = @[]
      for i in 0 ..< arrayLength(codes):
        let d = jsToNumberValue(arrayGet(codes, i))
        var u: uint16 = 0
        if d == d and d != Inf and d != -Inf and abs(d) < 9.0e18:
          let m = int64(d) mod 65536
          u = uint16(if m < 0: m + 65536 else: m)
        units.add(u)
      var allLatin = true
      for u in units:
        if u > 255'u16:
          allLatin = false
          break
      if allLatin:
        var bytes: seq[char] = @[]
        for u in units:
          bytes.add(char(u))
        if bytes.len > 0:
          newStringValue(ctx,
            cast[ptr UncheckedArray[char]](addr bytes[0]), bytes.len)
        else:
          newStringValue(ctx, nil, 0)
      else:
        newStringUtf16(ctx,
          cast[ptr UncheckedArray[uint16]](addr units[0]), units.len)

  module.addWrapperLine("""
const __sysMathObj = {
  floor: function(x) { return __native_sysMathFloor(x); },
  ceil: function(x) { return __native_sysMathCeil(x); },
  round: function(x) { return __native_sysMathRound(x); },
  trunc: function(x) { return __native_sysMathTrunc(x); },
  abs: function(x) { return __native_sysMathAbs(x); },
  sqrt: function(x) { return __native_sysMathSqrt(x); },
  cbrt: function(x) { return __native_sysMathCbrt(x); },
  exp: function(x) { return __native_sysMathExp(x); },
  log: function(x) { return __native_sysMathLog(x); },
  log10: function(x) { return __native_sysMathLog10(x); },
  log2: function(x) { return __native_sysMathLog2(x); },
  sin: function(x) { return __native_sysMathSin(x); },
  cos: function(x) { return __native_sysMathCos(x); },
  tan: function(x) { return __native_sysMathTan(x); },
  pow: function(a, b) { return __native_sysMathPow(a, b); },
  atan2: function(y, x) { return __native_sysMathAtan2(y, x); },
  random: function() { return __native_sysMathRandom(); },
  max: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysMathMax(arguments); },
  min: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysMathMin(arguments); },
  PI: 3.141592653589793,
  E: 2.718281828459045,
  LN2: 0.6931471805599453,
  LN10: 2.302585092994046,
  LOG2E: 1.4426950408889634,
  LOG10E: 0.4342944819032518,
  SQRT1_2: 0.7071067811865476,
  SQRT2: 1.4142135623730951
};
const __sysJSONObj = {
  parse: function(s) { return __native_sysJsonParse(s); },
  stringify: function(v) { return __native_sysJsonStringify(v); }
};
const __sysObjectObj = {
  keys: function(o) { return __native_sysObjKeys(o); },
  values: function(o) { return __native_sysObjValues(o); },
  entries: function(o) { return __native_sysObjEntries(o); },
  assign: function(t, a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysObjAssign(t, arguments); },
  hasOwn: function(o, k) { return __native_sysObjHasOwn(o, k); },
  fromEntries: function(a) { return __native_sysObjFromEntries(a); }
};
const __sysArrayObj = {
  isArray: function(v) { return __native_sysArrayIsArray(v); }
};
const __sysStringObj = {
  fromCharCode: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysStrFromCharCode(arguments); }
};
const __sysNumberObj = {
  parseInt: function(s, r) { return __sysParseInt(s, r); },
  parseFloat: function(s) { return __sysParseFloat(s); }
};
const __sysBooleanObj = {};
const __sysConsoleObj = {
  log: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysConsoleLog(arguments, 0); },
  info: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysConsoleLog(arguments, 0); },
  debug: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysConsoleLog(arguments, 0); },
  warn: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysConsoleLog(arguments, 1); },
  error: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysConsoleLog(arguments, 1); }
};
const __sysProcessObj = {
  argv: __native_sysProcessArgv(),
  env: __native_sysProcessEnv(),
  exit: function(code) { return __native_sysProcessExit(code); },
  isWorker: false
};
function __makeBoundMethod(recv, implName) {
  return function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) {
    return __native_callProto(implName, recv, arguments);
  };
}
exports.__makeBoundMethod = __makeBoundMethod;
exports.Math = __sysMathObj;
exports.JSON = __sysJSONObj;
exports.Object = __sysObjectObj;
exports.Array = __sysArrayObj;
exports.String = __sysStringObj;
exports.Number = __sysNumberObj;
exports.Boolean = __sysBooleanObj;
exports.Console = __sysConsoleObj;
exports.Process = __sysProcessObj;
""")
  for internal in ["sysMathFloor", "sysMathCeil", "sysMathRound",
      "sysMathTrunc", "sysMathAbs", "sysMathSqrt", "sysMathCbrt",
      "sysMathExp", "sysMathLog", "sysMathLog10", "sysMathLog2",
      "sysMathSin", "sysMathCos", "sysMathTan", "sysMathPow",
      "sysMathAtan2", "sysMathRandom", "sysMathMax", "sysMathMin",
      "sysJsonParse", "sysJsonStringify", "sysObjKeys",
      "sysObjValues", "sysObjEntries", "sysObjAssign", "sysObjHasOwn",
      "sysObjFromEntries", "sysArrayIsArray", "sysStrFromCharCode"]:
    module.addWrapperLine("delete exports." & internal & ";\n")

# --- Per-module globals (accessors + conversions) ---------------------
# Declared on every user module by the loader (declareSystemGlobals).
# Accessors return the system module's singleton objects; conversion
# procs implement the global functions (parseInt family, Number(),
# Boolean()) whose bodies moved here from the adapter hook.

proc makeSysGlobalProcs*(p: ProcessState): seq[tuple[name: string,
    impl: HostProcImpl]] =
  result = @[]

  proc accessor(name: string): HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint =
      discard args
      discard argc
      let rt = cast[Runtime](rtPtr)
      if p.sysObject != nil:
        outValue[] = p.sysObject(rt, name)
      else:
        outValue[] = newObjectValue(rt)
      hostCallHandled

  for (exportName, procName) in [("Math", "__sysMath"),
      ("JSON", "__sysJson"), ("Object", "__sysObject"),
      ("Array", "__sysArray"), ("String", "__sysString"),
      ("Number", "__sysNumber"), ("Boolean", "__sysBoolean"),
      ("Console", "__sysConsole"), ("Process", "__sysProcess")]:
    result.add((procName, accessor(exportName)))

  proc printAccessor(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard args
    discard argc
    let rt = cast[Runtime](rtPtr)
    if p.sysObject != nil:
      let consoleObj = p.sysObject(rt, "Console")
      outValue[] = getProp(rt, consoleObj, "log")
    if isEmpty(outValue[]):
      outValue[] = newObjectValue(rt)
    hostCallHandled

  result.add(("__sysPrint", printAccessor))

  proc numberConv(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard rtPtr
    if argc < 1 or args == nil:
      outValue[] = doubleValue(0.0)
    else:
      outValue[] = doubleValue(jsToNumberValue(args[0]))
    hostCallHandled

  proc booleanConv(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard rtPtr
    outValue[] = boolValue(argc >= 1 and args != nil and
      isTruthyValue(args[0]))
    hostCallHandled

  proc isNaNImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard rtPtr
    if argc < 1 or args == nil:
      outValue[] = boolValue(true)
    else:
      let d = jsToNumberValue(args[0])
      outValue[] = boolValue(d != d)
    hostCallHandled

  proc isFiniteImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard rtPtr
    if argc < 1 or args == nil:
      outValue[] = boolValue(false)
    else:
      let d = jsToNumberValue(args[0])
      outValue[] = boolValue(d == d and d != Inf and d != -Inf)
    hostCallHandled

  proc parseFloatImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let s = valueStringArg(rt,
      if argc > 0 and args != nil: args[0]
      else: undefinedValue()).strip()
    var i = 0
    if i < s.len and s[i] in {'+', '-'}:
      inc i
    var digits = 0
    while i < s.len and s[i] in {'0'..'9'}:
      inc i
      inc digits
    if i < s.len and s[i] == '.':
      inc i
      while i < s.len and s[i] in {'0'..'9'}:
        inc i
        inc digits
    if digits == 0:
      outValue[] = doubleValue(0.0 / 0.0)
      return hostCallHandled
    if i < s.len and s[i] in {'e', 'E'}:
      var j = i + 1
      if j < s.len and s[j] in {'+', '-'}:
        inc j
      var expDigits = 0
      while j < s.len and s[j] in {'0'..'9'}:
        inc j
        inc expDigits
      if expDigits > 0:
        i = j
    try:
      outValue[] = doubleValue(parseFloat(s[0 ..< i]))
    except CatchableError:
      outValue[] = doubleValue(0.0 / 0.0)
    hostCallHandled

  proc parseIntImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let s = valueStringArg(rt,
      if argc > 0 and args != nil: args[0]
      else: undefinedValue()).strip()
    var i = 0
    var sign = 1.0
    if i < s.len and s[i] in {'+', '-'}:
      if s[i] == '-': sign = -1.0
      inc i
    var radix = if argc > 1 and args != nil and
        not (isEmpty(args[1]) or isNull(args[1]) or
          isUndefined(args[1])):
      toIntIndex(args[1]) else: 0
    if radix == 0:
      if i + 1 < s.len and s[i] == '0' and s[i + 1] in {'x', 'X'}:
        radix = 16
        i += 2
      else:
        radix = 10
    elif radix == 16 and i + 1 < s.len and s[i] == '0' and
        s[i + 1] in {'x', 'X'}:
      i += 2
    if radix < 2 or radix > 36:
      outValue[] = doubleValue(0.0 / 0.0)
      return hostCallHandled
    var value = 0.0
    var any = false
    while i < s.len:
      let c = s[i]
      var digit = -1
      if c in {'0'..'9'}:
        digit = ord(c) - ord('0')
      elif c in {'a'..'z'}:
        digit = ord(c) - ord('a') + 10
      elif c in {'A'..'Z'}:
        digit = ord(c) - ord('A') + 10
      if digit < 0 or digit >= radix:
        break
      value = value * float64(radix) + float64(digit)
      any = true
      inc i
    outValue[] = if any: doubleValue(sign * value)
      else: doubleValue(0.0 / 0.0)
    hostCallHandled

  result.add(("__sysNumberConv", numberConv))
  result.add(("__sysBooleanConv", booleanConv))
  result.add(("__sysIsNaN", isNaNImpl))
  result.add(("__sysIsFinite", isFiniteImpl))
  result.add(("__sysParseFloat", parseFloatImpl))
  result.add(("__sysParseInt", parseIntImpl))

# --- Prototype/member impls (moved from the adapter hook) ---
# Bodies keep the exact semantics of the old hook cases; the
# signature gains the run's ProcessState (previously the
# discarded hook context).

proc arrPushImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return 0
  for i in 1 ..< int(argc):
    arrayPush(args[0], args[i])
  outValue[] = int32Value(cast[int32](arrayLength(args[0])))
  return 1

proc arrPopImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return 0
  outValue[] = arrayPop(args[0])
  return 1

proc arrJoinImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return 0
  let sep = if argc > 1 and not isUndefined(args[1]):
    jsDisplayString(rt, args[1])
  else:
    ","
  var parts: seq[string] = @[]
  for i in 0 ..< arrayLength(args[0]):
    let elem = arrayGet(args[0], i)
    parts.add(if isEmpty(elem) or isUndefined(elem) or isNull(elem): "" else: jsDisplayString(rt, elem))
  outValue[] = hostStringValue(rt, parts.join(sep))
  return 1

proc arrReverseImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return 0
  var lo = 0
  var hi = arrayLength(args[0]) - 1
  while lo < hi:
    let tmp = arrayGet(args[0], lo)
    arraySet(args[0], lo, arrayGet(args[0], hi))
    arraySet(args[0], hi, tmp)
    inc lo
    dec hi
  outValue[] = args[0]
  return 1

proc arrShiftImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return 0
  if arrayLength(args[0]) == 0:
    outValue[] = undefinedValue()
    return 1
  outValue[] = arrayGet(args[0], 0)
  for i in 0 ..< arrayLength(args[0]) - 1:
    arraySet(args[0], i, arrayGet(args[0], i + 1))
  arraySetLength(args[0], arrayLength(args[0]) - 1)
  return 1

proc arrUnshiftImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isCell(args[0]) or kindOfCell(args[0]) != cellArray or
      not isCell(args[1]) or kindOfCell(args[1]) != cellArray:
    return 0
  let oldLen = arrayLength(args[0])
  let addLen = arrayLength(args[1])
  arraySetLength(args[0], oldLen + addLen)
  for i in countdown(oldLen - 1, 0):
    arraySet(args[0], i + addLen, arrayGet(args[0], i))
  for i in 0 ..< addLen:
    arraySet(args[0], i, arrayGet(args[1], i))
  outValue[] = int32Value(cast[int32](arrayLength(args[0])))
  return 1

proc arrFillImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return 0
  let len = arrayLength(args[0])
  var start = if argc > 2 and not isUndefined(args[2]): toIntIndex(args[2]) else: 0
  var finish = if argc > 3 and not isUndefined(args[3]): toIntIndex(args[3]) else: len
  if start < 0: start = max(0, len + start)
  if finish < 0: finish = max(0, len + finish)
  start = clamp(start, 0, len)
  finish = clamp(finish, 0, len)
  for i in start ..< finish:
    arraySet(args[0], i, args[1])
  outValue[] = args[0]
  return 1

proc arrSpliceImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return 0
  let arr = args[0]
  let oldLen = arrayLength(arr)
  var start = toIntIndex(args[1])
  if start < 0: start = max(0, oldLen + start)
  start = clamp(start, 0, oldLen)
  var deleteCount = oldLen - start
  if argc > 2 and not isUndefined(args[2]):
    deleteCount = clamp(toIntIndex(args[2]), 0, oldLen - start)
  var items: seq[Value] = @[]
  if argc > 3 and isCell(args[3]) and kindOfCell(args[3]) == cellArray:
    for i in 0 ..< arrayLength(args[3]):
      items.add(arrayGet(args[3], i))
  let removed = newArrayValue(rt, deleteCount)
  for i in 0 ..< deleteCount:
    arrayPush(removed, arrayGet(arr, start + i))
  let tailLen = oldLen - start - deleteCount
  arraySetLength(arr, oldLen - deleteCount + items.len)
  for i in countdown(tailLen - 1, 0):
    arraySet(arr, start + items.len + i, arrayGet(arr, start + deleteCount + i))
  for i, v in items:
    arraySet(arr, start + i, v)
  outValue[] = removed
  return 1

proc arrSortImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return 0
  for i in 0 ..< arrayLength(args[0]):
    for j in i + 1 ..< arrayLength(args[0]):
      if jsDisplayString(rt, arrayGet(args[0], j)) <
          jsDisplayString(rt, arrayGet(args[0], i)):
        let tmp = arrayGet(args[0], i)
        arraySet(args[0], i, arrayGet(args[0], j))
        arraySet(args[0], j, tmp)
  outValue[] = args[0]
  return 1

proc strCharCodeAtImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isStringCellValue(args[0]):
    return 0
  let idx = toIntIndex(args[1])
  let unit = stringCharCodeAt(rt, args[0], int64(idx))
  if unit < 0:
    outValue[] = doubleValue(0.0 / 0.0)
  else:
    outValue[] = int32Value(unit)
  return 1

proc strCharAtImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isStringCellValue(args[0]):
    return 0
  let idx = toIntIndex(args[1])
  let v = stringCharAt(rt, args[0], int64(idx))
  if v == emptyValue():
    outValue[] = hostStringValue(rt, "")
  else:
    outValue[] = v
  return 1

proc strSubstringImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  let s = asString(rt, args[0])
  var a = if argc > 1 and not isUndefined(args[1]): toIntIndex(args[1]) else: 0
  var b = if argc > 2 and not isUndefined(args[2]): toIntIndex(args[2]) else: s.len
  a = clamp(a, 0, s.len)
  b = clamp(b, 0, s.len)
  if a > b:
    swap(a, b)
  outValue[] = hostStringValue(rt, s[a ..< b])
  return 1

proc strSubstrImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  let s = asString(rt, args[0])
  var a = if argc > 1 and not isUndefined(args[1]): toIntIndex(args[1]) else: 0
  if a < 0: a = max(0, s.len + a)
  a = clamp(a, 0, s.len)
  var count = s.len - a
  if argc > 2 and not isUndefined(args[2]):
    count = max(0, toIntIndex(args[2]))
  outValue[] = hostStringValue(rt, s[a ..< min(s.len, a + count)])
  return 1

proc strSplitImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  let s = asString(rt, args[0])
  let sep = if argc > 1 and not isUndefined(args[1]): jsDisplayString(rt, args[1]) else: ""
  let limit = if argc > 2 and not isUndefined(args[2]): toIntIndex(args[2]) else: 0
  var parts: seq[string] = @[]
  if sep.len == 0:
    for ch in s:
      parts.add($ch)
  else:
    var startPos = 0
    while true:
      let found = s.find(sep, startPos)
      if found < 0:
        parts.add(s[startPos ..< s.len])
        break
      parts.add(s[startPos ..< found])
      startPos = found + sep.len
      if limit > 0 and parts.len >= limit:
        break
  if limit > 0 and parts.len > limit:
    parts.setLen(limit)
  let arr = newArrayValue(rt, parts.len)
  for part in parts:
    arrayPush(arr, hostStringValue(rt, part))
  outValue[] = arr
  return 1

proc strUpperImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = hostStringValue(rt, toUpper(asString(rt, args[0])))
  return 1

proc strLowerImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = hostStringValue(rt, toLower(asString(rt, args[0])))
  return 1

proc strTrimImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = hostStringValue(rt, asString(rt, args[0]).strip())
  return 1

proc strStartsWithImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isStringCellValue(args[0]):
    return 0
  let s = asString(rt, args[0])
  let w = jsDisplayString(rt, args[1])
  var pos = if argc > 2 and not isUndefined(args[2]): toIntIndex(args[2]) else: 0
  pos = clamp(pos, 0, s.len)
  outValue[] = boolValue(pos + w.len <= s.len and s[pos ..< pos + w.len] == w)
  return 1

proc strEndsWithImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isStringCellValue(args[0]):
    return 0
  let s = asString(rt, args[0])
  let w = jsDisplayString(rt, args[1])
  var endPos = s.len
  if argc > 2 and not isUndefined(args[2]):
    endPos = clamp(toIntIndex(args[2]), 0, s.len)
  outValue[] = boolValue(w.len <= endPos and s[endPos - w.len ..< endPos] == w)
  return 1

proc strRepeatImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isStringCellValue(args[0]):
    return 0
  let count = toIntIndex(args[1])
  if count < 0:
    return 0
  var s = ""
  for i in 0 ..< count:
    s.add(asString(rt, args[0]))
  outValue[] = hostStringValue(rt, s)
  return 1

proc strReplaceImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 3 or not isStringCellValue(args[0]):
    return 0
  let s = asString(rt, args[0])
  let w = jsDisplayString(rt, args[1])
  let r = jsDisplayString(rt, args[2])
  if w.len == 0:
    outValue[] = hostStringValue(rt, r & s)
  else:
    let at = s.find(w)
    outValue[] = if at >= 0:
      hostStringValue(rt, s[0 ..< at] & r & s[at + w.len ..< s.len])
    else:
      args[0]
  return 1

proc patRootImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil:
    return throwJsError(rt, outValue, "TypeError",
      "cannot destructure null or undefined")
  let src = args[0]
  if isEmpty(src) or isNullOrUndefined(src):
    return throwJsError(rt, outValue, "TypeError",
      "cannot destructure null or undefined")
  outValue[] = src
  return 1

proc patRootArrImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil:
    return throwJsError(rt, outValue, "TypeError",
      "array pattern is not iterable")
  let src = args[0]
  if isArrayValue(src) or isStringCellValue(src):
    outValue[] = src
    return 1
  return throwJsError(rt, outValue, "TypeError",
    "array pattern is not iterable")

proc isArrayImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  outValue[] = boolValue(argc >= 1 and args != nil and isArrayValue(args[0]))
  return 1

proc arrSpreadImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil:
    return throwJsError(rt, outValue, "TypeError", "value is not iterable")
  let src = args[0]
  if isArrayValue(src):
    let arr = newArrayValue(rt, arrayLength(src))
    discard pushRoot(rt, arr)
    for i in 0 ..< arrayLength(src):
      let e = arrayGet(src, i)
      if isEmpty(e) or isDeleted(e):
        arrayPush(arr, undefinedValue())
      else:
        arrayPush(arr, e)
    discard popRoot(rt)
    outValue[] = arr
    return 1
  if isStringCellValue(src):
    let flat = flattenString(rt, src)
    discard pushRoot(rt, flat)
    let n = stringLength(flat)
    let arr = newArrayValue(rt, n)
    discard pushRoot(rt, arr)
    for i in 0 ..< n:
      let ch = stringChar(rt, stringUnitAt(flat, i))
      discard pushRoot(rt, ch)
      arrayPush(arr, ch)
      discard popRoot(rt)
    discard popRoot(rt)
    discard popRoot(rt)
    outValue[] = arr
    return 1
  return throwJsError(rt, outValue, "TypeError", "value is not iterable")

proc arrConcatImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil or not isArrayValue(args[0]) or
      not isArrayValue(args[1]):
    return throwJsError(rt, outValue, "TypeError",
      "array concat expects arrays")
  let a = args[0]
  let b = args[1]
  let res = newArrayValue(rt, arrayLength(a) + arrayLength(b))
  discard pushRoot(rt, res)
  for i in 0 ..< arrayLength(a):
    let e = arrayGet(a, i)
    if isEmpty(e) or isDeleted(e):
      arrayPush(res, undefinedValue())
    else:
      arrayPush(res, e)
  for i in 0 ..< arrayLength(b):
    let e = arrayGet(b, i)
    if isEmpty(e) or isDeleted(e):
      arrayPush(res, undefinedValue())
    else:
      arrayPush(res, e)
  discard popRoot(rt)
  outValue[] = res
  return 1

proc arrTailImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil:
    return throwJsError(rt, outValue, "TypeError", "value is not iterable")
  let src = args[0]
  let start = max(0, toIntIndex(args[1]))
  if isArrayValue(src):
    let n = arrayLength(src)
    let lo = min(start, n)
    let res = newArrayValue(rt, n - lo)
    discard pushRoot(rt, res)
    for i in lo ..< n:
      let e = arrayGet(src, i)
      if isEmpty(e) or isDeleted(e):
        arrayPush(res, undefinedValue())
      else:
        arrayPush(res, e)
    discard popRoot(rt)
    outValue[] = res
    return 1
  if isStringCellValue(src):
    let units = stringUnitsOf(rt, src)
    let lo = min(start, units.len)
    let res = newArrayValue(rt, max(0, units.len - lo))
    discard pushRoot(rt, res)
    for i in lo ..< units.len:
      let ch = stringChar(rt, units[i])
      discard pushRoot(rt, ch)
      arrayPush(res, ch)
      discard popRoot(rt)
    discard popRoot(rt)
    outValue[] = res
    return 1
  return throwJsError(rt, outValue, "TypeError", "value is not iterable")

proc objRestImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil or isEmpty(args[0]):
    return throwJsError(rt, outValue, "TypeError",
      "cannot destructure null or undefined")
  let src = args[0]
  if isNullOrUndefined(src):
    return throwJsError(rt, outValue, "TypeError",
      "cannot destructure null or undefined")
  var excluded: seq[string] = @[]
  if isArrayValue(args[1]):
    for i in 0 ..< arrayLength(args[1]):
      let k = arrayGet(args[1], i)
      if not (isEmpty(k) or isUndefined(k) or isNull(k)):
        excluded.add(jsDisplayString(rt, k))
  let obj = newObjectValue(rt)
  discard pushRoot(rt, obj)
  for entry in propertyEntries(rt, src):
    if entry[0] notin excluded:
      discard pushRoot(rt, entry[1])
      setPropValue(rt, obj, entry[0], entry[1])
      discard popRoot(rt)
  discard popRoot(rt)
  outValue[] = obj
  return 1

proc objSpreadImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil:
    outValue[] = if argc >= 1 and args != nil: args[0] else: undefinedValue()
    return 1
  let acc = args[0]
  let src = args[1]
  if not isObjectValue(acc):
    outValue[] = acc
    return 1
  if isEmpty(src) or isNullOrUndefined(src):
    outValue[] = acc
    return 1
  for entry in propertyEntries(rt, src):
    discard pushRoot(rt, entry[1])
    setPropValue(rt, acc, entry[0], entry[1])
    discard popRoot(rt)
  outValue[] = acc
  return 1

proc deletePropImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil:
    outValue[] = boolValue(false)
    return 1
  let target = args[0]
  if isEmpty(target) or isNullOrUndefined(target):
    outValue[] = boolValue(false)
    return 1
  let key = jsDisplayString(rt, args[1])
  if isObjectValue(target):
    let k = internKeyZ(rt, key.cstring)
    let off = objectOffsetOfKey(rt, target, k)
    if off >= 0:
      objectSet(target, off, undefinedValue())
    outValue[] = boolValue(true)
    return 1
  if isArrayValue(target):
    if key == "length":
      outValue[] = boolValue(false)
      return 1
    let idx = parseIndexKey(key)
    if idx >= 0 and idx < arrayLength(target):
      arraySet(target, idx, emptyValue())
    outValue[] = boolValue(true)
    return 1
  outValue[] = boolValue(true)
  return 1

proc objKeysImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  # Internal (parser for-in lowering); Object.keys itself lives in
  # libsystem. Kept on the name path until the Slice 2 table lands.
  if argc < 1 or args == nil:
    outValue[] = newArrayValue(rt, 0)
    return 1
  let entries = propertyEntries(rt, args[0])
  let arr = newArrayValue(rt, entries.len)
  discard pushRoot(rt, arr)
  for entry in entries:
    let kv = hostStringValue(rt, entry[0])
    discard pushRoot(rt, kv)
    arrayPush(arr, kv)
    discard popRoot(rt)
  discard popRoot(rt)
  outValue[] = arr
  return 1

proc jsSliceImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil:
    outValue[] = undefinedValue()
    return 1
  let v = args[0]
  if isArrayValue(v):
    let n = arrayLength(v)
    let lo = if argc > 1 and not (isEmpty(args[1]) or isNullOrUndefined(args[1])):
      resolveSliceIndex(toIntIndex(args[1]), n) else: 0
    let hi = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      resolveSliceIndex(toIntIndex(args[2]), n) else: n
    let res = newArrayValue(rt, max(0, hi - lo))
    discard pushRoot(rt, res)
    for i in lo ..< hi:
      arrayPush(res, arrayGet(v, i))
    discard popRoot(rt)
    outValue[] = res
    return 1
  if isStringCellValue(v):
    let units = stringUnitsOf(rt, v)
    let n = units.len
    let lo = if argc > 1 and not (isEmpty(args[1]) or isNullOrUndefined(args[1])):
      resolveSliceIndex(toIntIndex(args[1]), n) else: 0
    let hi = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      resolveSliceIndex(toIntIndex(args[2]), n) else: n
    if hi <= lo:
      outValue[] = hostStringValue(rt, "")
    else:
      outValue[] = stringFromUnits(rt, units[lo ..< hi])
    return 1
  outValue[] = undefinedValue()
  return 1

proc jsConcatImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil:
    outValue[] = if argc >= 1 and args != nil: args[0] else: undefinedValue()
    return 1
  let v = args[0]
  let w = args[1]
  if isArrayValue(v):
    let extra = if isArrayValue(w): arrayLength(w) else: 1
    let res = newArrayValue(rt, arrayLength(v) + extra)
    discard pushRoot(rt, res)
    for i in 0 ..< arrayLength(v):
      arrayPush(res, arrayGet(v, i))
    if isArrayValue(w):
      for i in 0 ..< arrayLength(w):
        arrayPush(res, arrayGet(w, i))
    else:
      arrayPush(res, w)
    discard popRoot(rt)
    outValue[] = res
    return 1
  if isStringCellValue(v):
    let ws = jsToStringValue(rt, w)
    discard pushRoot(rt, ws)
    let res = stringConcat(rt, v, ws)
    discard popRoot(rt)
    outValue[] = res
    return 1
  outValue[] = undefinedValue()
  return 1

proc jsIndexOfImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil:
    outValue[] = int32Value(-1)
    return 1
  let v = args[0]
  if isArrayValue(v):
    let start = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      toIntIndex(args[2]) else: 0
    outValue[] = int32Value(int32(indexInArray(rt, v, args[1], start, false)))
    return 1
  if isStringCellValue(v):
    let hay = asString(rt, v)
    let needle = valueStringArg(rt, args[1])
    let start = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      toIntIndex(args[2]) else: 0
    outValue[] = int32Value(int32(findInString(hay, needle, start, false)))
    return 1
  outValue[] = int32Value(-1)
  return 1

proc jsLastIndexOfImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil:
    outValue[] = int32Value(-1)
    return 1
  let v = args[0]
  if isArrayValue(v):
    let n = arrayLength(v)
    var start = n - 1
    if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      let raw = toIntIndex(args[2])
      start = if raw < 0: n + raw else: min(raw, n - 1)
    outValue[] = int32Value(int32(indexInArray(rt, v, args[1], start, true)))
    return 1
  if isStringCellValue(v):
    let hay = asString(rt, v)
    let needle = valueStringArg(rt, args[1])
    var start = hay.len
    if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      let raw = toIntIndex(args[2])
      start = if raw < 0: max(0, hay.len + raw) else: min(raw, hay.len)
    if needle.len > 0:
      start = min(start, hay.len - needle.len)
    outValue[] = int32Value(int32(findInString(hay, needle, start, true)))
    return 1
  outValue[] = int32Value(-1)
  return 1

proc jsIncludesImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil:
    outValue[] = boolValue(false)
    return 1
  let v = args[0]
  if isArrayValue(v):
    let start = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      toIntIndex(args[2]) else: 0
    outValue[] = boolValue(indexInArray(rt, v, args[1], start, false) >= 0)
    return 1
  if isStringCellValue(v):
    let hay = asString(rt, v)
    let needle = valueStringArg(rt, args[1])
    let start = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      toIntIndex(args[2]) else: 0
    outValue[] = boolValue(findInString(hay, needle, start, false) >= 0)
    return 1
  outValue[] = boolValue(false)
  return 1

proc jsAtImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil:
    outValue[] = undefinedValue()
    return 1
  let v = args[0]
  let raw = toIntIndex(args[1])
  if isArrayValue(v):
    let n = arrayLength(v)
    let idx = if raw < 0: n + raw else: raw
    if idx >= 0 and idx < n:
      outValue[] = arrayGet(v, idx)
    else:
      outValue[] = undefinedValue()
    return 1
  if isStringCellValue(v):
    let n = stringLength(v)
    let idx = if raw < 0: n + raw else: raw
    if idx >= 0 and idx < n:
      outValue[] = stringCharAt(rt, v, int64(idx))
    else:
      outValue[] = undefinedValue()
    return 1
  outValue[] = undefinedValue()
  return 1

proc lenImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc >= 1 and args != nil:
    let v = args[0]
    if isArrayValue(v):
      outValue[] = int32Value(int32(arrayLength(v)))
      return 1
    if isStringCellValue(v):
      outValue[] = int32Value(int32(stringLength(v)))
      return 1
  return throwJsError(rt, outValue, "TypeError",
    "len: expected array or string")

proc strTrimStartImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = hostStringValue(rt, asString(rt, args[0]).strip(leading = true, trailing = false))
  return 1

proc strTrimLeftImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = hostStringValue(rt, asString(rt, args[0]).strip(leading = true, trailing = false))
  return 1

proc strTrimEndImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = hostStringValue(rt, asString(rt, args[0]).strip(leading = false, trailing = true))
  return 1

proc strTrimRightImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = hostStringValue(rt, asString(rt, args[0]).strip(leading = false, trailing = true))
  return 1

proc strPadStartImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isStringCellValue(args[0]):
    return 0
  let s = asString(rt, args[0])
  let target = toIntIndex(args[1])
  var pad = " "
  if argc > 2 and not isUndefined(args[2]):
    pad = jsDisplayString(rt, args[2])
    if pad.len == 0:
      pad = " "
  if s.len >= target:
    outValue[] = args[0]
    return 1
  var fill = ""
  while fill.len < target - s.len:
    fill.add(pad)
  fill = fill[0 ..< target - s.len]
  outValue[] = hostStringValue(rt,
    fill & s)
  return 1

proc strPadEndImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or not isStringCellValue(args[0]):
    return 0
  let s = asString(rt, args[0])
  let target = toIntIndex(args[1])
  var pad = " "
  if argc > 2 and not isUndefined(args[2]):
    pad = jsDisplayString(rt, args[2])
    if pad.len == 0:
      pad = " "
  if s.len >= target:
    outValue[] = args[0]
    return 1
  var fill = ""
  while fill.len < target - s.len:
    fill.add(pad)
  fill = fill[0 ..< target - s.len]
  outValue[] = hostStringValue(rt,
    s & fill)
  return 1

# --- Console/process host procs (system module scope) -----------------

proc toStrImpl(p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  discard p
  if argc < 1:
    return 0
  outValue[] = jsToStringValue(rt, args[0])
  return 1

proc makeSysConsoleLogProc*(p: ProcessState): HostProcImpl =
  ## `__native_sysConsoleLog(argumentsArray, kind)`: formats each
  ## argument with the shared display conversion and writes one
  ## space-joined line (kind 0 = stdout, 1 = stderr).
  result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    discard p
    let rt = cast[Runtime](rtPtr)
    var parts: seq[string] = @[]
    if argc >= 1 and args != nil and isArrayValue(args[0]):
      for i in 0 ..< arrayLength(args[0]):
        parts.add(jsDisplayString(rt, arrayGet(args[0], i)))
    let line = parts.join(" ")
    let toErr = argc >= 2 and args != nil and isInt32(args[1]) and
      asInt32(args[1]) != 0
    if toErr:
      stderr.writeLine(line)
    else:
      stdout.writeLine(line)
    outValue[] = undefinedValue()
    hostCallHandled

when defined(posix):
  var environPosix {.importc: "environ".}: cstringArray

proc makeSysProcessProcs*(p: ProcessState): seq[tuple[name: string,
    impl: HostProcImpl]] =
  ## `__native_sysProcessArgv/Env/Exit` for the process singleton
  ## (declared on the system module by the loader).
  result = @[]

  proc argvProc(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard args
    discard argc
    let rt = cast[Runtime](rtPtr)
    let argv = if p != nil: p.argv else: @[]
    let arr = newArrayValue(rt, argv.len)
    discard pushRoot(rt, arr)
    for item in argv:
      let sv = hostStringValue(rt, item)
      discard pushRoot(rt, sv)
      arrayPush(arr, sv)
      discard popRoot(rt)
    discard popRoot(rt)
    outValue[] = arr
    hostCallHandled

  proc envProc(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard args
    discard argc
    let rt = cast[Runtime](rtPtr)
    let obj = newObjectValue(rt)
    discard pushRoot(rt, obj)
    when defined(posix):
      var i = 0
      while environPosix[i] != nil:
        let entry = $environPosix[i]
        let eq = entry.find('=')
        if eq > 0:
          let vv = hostStringValue(rt, entry[eq + 1 .. ^1])
          discard pushRoot(rt, vv)
          setPropValue(rt, obj, entry[0 ..< eq], vv)
          discard popRoot(rt)
        inc i
    # Windows: std/os exposes no enumeration; the env object stays
    # empty there (documented deviation, per-key std/env still works).
    discard popRoot(rt)
    outValue[] = obj
    hostCallHandled

  proc exitProc(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let code = if argc >= 1 and args != nil: toIntIndex(args[0]) else: 0
    if p != nil:
      p.exitCode = code
      p.exitRequested = true
    outValue[] = makeJsErrorValue(rt, "Error",
      "process.exit(" & $code & ")")
    hostCallThrow

  result.add(("__native_sysProcessArgv", argvProc))
  result.add(("__native_sysProcessEnv", envProc))
  result.add(("__native_sysProcessExit", exitProc))

# --- Builtin impl registry (thetos) -----------------------------------
# Write-once at startup, read-only afterwards, shared across runs and
# threads without locks. The generic `__native_callProto` dispatcher
# (declared on the system module by the loader) re-enters this table
# for bound-method calls created by `jsGetMethod` fallback.

import thetos/triemap

import ./classlib

type
  BuiltinImpl* = proc (p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.closure.}

proc buildBuiltinTable(): TrieMap[string, BuiltinImpl] =
  result = initTrieMap[string, BuiltinImpl]()
  for (name, impl) in [("arrPush", arrPushImpl), ("arrPop", arrPopImpl), ("arrJoin", arrJoinImpl), ("arrReverse", arrReverseImpl), ("arrShift", arrShiftImpl), ("arrUnshift", arrUnshiftImpl), ("arrFill", arrFillImpl), ("arrSplice", arrSpliceImpl), ("arrSort", arrSortImpl), ("strCharCodeAt", strCharCodeAtImpl), ("strCharAt", strCharAtImpl), ("strSubstring", strSubstringImpl), ("strSubstr", strSubstrImpl), ("strSplit", strSplitImpl), ("strUpper", strUpperImpl), ("strLower", strLowerImpl), ("strTrim", strTrimImpl), ("strStartsWith", strStartsWithImpl), ("strEndsWith", strEndsWithImpl), ("strRepeat", strRepeatImpl), ("strReplace", strReplaceImpl), ("patRoot", patRootImpl), ("patRootArr", patRootArrImpl), ("isArray", isArrayImpl), ("arrSpread", arrSpreadImpl), ("arrConcat", arrConcatImpl), ("arrTail", arrTailImpl), ("objRest", objRestImpl), ("objSpread", objSpreadImpl), ("deleteProp", deletePropImpl), ("objKeys", objKeysImpl), ("jsSlice", jsSliceImpl), ("jsConcat", jsConcatImpl), ("jsIndexOf", jsIndexOfImpl), ("jsLastIndexOf", jsLastIndexOfImpl), ("jsIncludes", jsIncludesImpl), ("jsAt", jsAtImpl), ("len", lenImpl), ("strTrimStart", strTrimStartImpl), ("strTrimLeft", strTrimLeftImpl), ("strTrimEnd", strTrimEndImpl), ("strTrimRight", strTrimRightImpl), ("strPadStart", strPadStartImpl), ("strPadEnd", strPadEndImpl), ("toStr", toStrImpl)]:
    result = result.put(name, impl)
  # Coverage: every classlib member row with an impl must resolve.
  for c in classlib.JsBuiltinClasses:
    for m in c.members:
      if m.impl.len > 0 and m.impl notin result:
        raise newException(CatchableError,
          "libsystem: missing builtin impl " & m.impl)

var builtinTable* = buildBuiltinTable()

proc builtinImpl*(name: string): BuiltinImpl =
  ## Table lookup for the adapter hook's remaining name dispatch.
  if builtinTable.hasKey(name):
    builtinTable[name]
  else:
    nil

proc buildProtoTable(className: string): TrieMap[string, string] =
  result = initTrieMap[string, string]()
  for c in classlib.JsBuiltinClasses:
    if c.name == className:
      for m in c.members:
        if m.impl.len > 0 and m.impl != "toStr":
          result = result.put(m.jsName, m.impl)

var arrProtoTable = buildProtoTable("Array")
var strProtoTable = buildProtoTable("String")

proc protoImplFor*(v: Value, jsName: string): string =
  ## Prototype impl name for a method access on an array/string
  ## receiver ("" when the type has no such method).
  if isArrayValue(v):
    if arrProtoTable.hasKey(jsName):
      return arrProtoTable[jsName]
  elif isStringCellValue(v):
    if strProtoTable.hasKey(jsName):
      return strProtoTable[jsName]
  ""

proc makeBoundMethod*(p: ProcessState, rt: Runtime, recv: Value,
    implName: string): Value =
  ## Mints a bound-prototype-method closure via the system factory
  ## (`__makeBoundMethod(recv, implName)`), for `jsGetMethod` hits on
  ## arrays/strings without an own property. Empty on any failure.
  if p == nil or rt == nil or p.sysObject == nil:
    return emptyValue()
  discard p.sysObject(rt, "Math") # ensures the system module compiled
  if isEmpty(p.sysExports):
    return emptyValue()
  let fn = getProp(rt, p.sysExports, "__makeBoundMethod")
  if isEmpty(fn) or not isCell(fn) or kindOfCell(fn) != cellFunction:
    return emptyValue()
  let nameVal = hostStringValue(rt, implName)
  discard pushRoot(rt, nameVal)
  discard pushRoot(rt, recv)
  let (res, status) = callJsFunction(rt, fn, [recv, nameVal],
    undefinedValue())
  discard popRoot(rt)
  discard popRoot(rt)
  if status in {runDone, runReturn, runSuspended}:
    res
  else:
    emptyValue()

proc makeCallProtoProc*(p: ProcessState): HostProcImpl =
  ## `__native_callProto(implName, recv, argsArray)` (system module
  ## only): re-dispatches a bound-method call into the impl table
  ## with the receiver prepended, passing the impl's raw result and
  ## throw channel through verbatim.
  result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    if argc < 3 or args == nil:
      outValue[] = makeJsErrorValue(rt, "TypeError",
        "internal: callProto needs (impl, receiver, args)")
      return hostCallThrow
    let implName = valueStringArg(rt, args[0])
    let impl = builtinImpl(implName)
    if impl == nil:
      outValue[] = makeJsErrorValue(rt, "TypeError",
        "method `" & implName & "` is not supported")
      return hostCallThrow
    var argv: seq[Value] = @[args[1]]
    if isArrayValue(args[2]):
      for i in 0 ..< arrayLength(args[2]):
        argv.add(arrayGet(args[2], i))
    discard pushRoot(rt, args[1])
    let code = impl(p, rt, cast[ptr UncheckedArray[Value]](addr argv[0]),
      int32(argv.len), outValue)
    discard popRoot(rt)
    code
