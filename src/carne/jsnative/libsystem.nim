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

import vancode/abi/value
import vancode/abi/types
import vancode/abi/instr
from vancode/frontend/symbols import HostProcImpl, paramDef, ttyAny,
  ttyFloat, ttyString
import vancode/ffi/client

import ./hostapi
import ../bridge
import pkg/openparser/regex/[parser, compiler, vm]

proc implsysJsonParse*(ctx: Runtime, exception: ptr Value, s: string): Value =
  try:
    jsonNodeToValue(ctx, ojson.fromJson(s))
  except CatchableError as e:
    return throwError(ctx, "JSON.parse: " & e.msg, exception,
      "SyntaxError")

proc implsysJsonStringify*(ctx: Runtime, exception: ptr Value, v: Value): Value =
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

proc implsysObjKeys*(ctx: Runtime, exception: ptr Value, o: Value): Value =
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

proc implsysObjValues*(ctx: Runtime, exception: ptr Value, o: Value): Value =
  let entries = propertyEntries(ctx, o)
  let arr = newArrayValue(ctx, entries.len)
  discard pushRoot(ctx, arr)
  for entry in entries:
    arrayPush(arr, entry[1])
  discard popRoot(ctx)
  arr

proc implsysObjEntries*(ctx: Runtime, exception: ptr Value, o: Value): Value =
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

proc implsysObjAssign*(ctx: Runtime, exception: ptr Value, target: Value, srcs: Value): Value =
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

proc implsysObjHasOwn*(ctx: Runtime, exception: ptr Value, o: Value, k: Value): Value =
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

proc implsysObjFromEntries*(ctx: Runtime, exception: ptr Value, a: Value): Value =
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

proc implsysNumIsInteger*(ctx: Runtime, exception: ptr Value, v: Value): Value =
  if not isNumber(v):
    return boolValue(false)
  let d = asNumber(v)
  boolValue(d == d and d != Inf and d != -Inf and d == trunc(d))

proc implsysNumIsSafeInteger*(ctx: Runtime, exception: ptr Value, v: Value): Value =
  if not isNumber(v):
    return boolValue(false)
  let d = asNumber(v)
  boolValue(d == d and d != Inf and d != -Inf and d == trunc(d) and
    abs(d) <= 9007199254740991.0)

proc implsysNumIsFinite*(ctx: Runtime, exception: ptr Value, v: Value): Value =
  if not isNumber(v):
    return boolValue(false)
  let d = asNumber(v)
  boolValue(d == d and d != Inf and d != -Inf)

proc implsysNumIsNaN*(ctx: Runtime, exception: ptr Value, v: Value): Value =
  boolValue(isNumber(v) and asNumber(v) != asNumber(v))

proc implsysArrayIsArray*(ctx: Runtime, exception: ptr Value, v: Value): Value =
  boolValue(isArrayValue(v))

proc implsysObjIs*(ctx: Runtime, exception: ptr Value, a: Value, b: Value): Value =
  if isNumber(a) and isNumber(b):
    let da = asNumber(a)
    let db = asNumber(b)
    if da != da and db != db:
      return boolValue(true)
    if da == 0.0 and db == 0.0:
      return boolValue((1.0 / da) == (1.0 / db))
    return boolValue(da == db)
  boolValue(jsStrictEqValue(a, b))

proc implsysArrayFrom*(ctx: Runtime, exception: ptr Value, x: Value): Value =
  if isEmpty(x) or isNullOrUndefined(x):
    return newArrayValue(ctx, 0)
  if isBytesValue(x):
    let arr = newArrayValue(ctx, bytesLength(x))
    discard pushRoot(ctx, arr)
    for i in 0 ..< bytesLength(x):
      let bv = int32Value(int32(bytesGet(x, i)))
      discard pushRoot(ctx, bv)
      arrayPush(arr, bv)
      discard popRoot(ctx)
    discard popRoot(ctx)
    return arr
  if isArrayValue(x):
    let arr = newArrayValue(ctx, arrayLength(x))
    discard pushRoot(ctx, arr)
    for i in 0 ..< arrayLength(x):
      let elem = arrayGet(x, i)
      arrayPush(arr, if isEmpty(elem) or isDeleted(elem):
        undefinedValue() else: elem)
    discard popRoot(ctx)
    return arr
  if isStringCellValue(x):
    let flat = flattenString(ctx, x)
    let n = stringLength(flat)
    let arr = newArrayValue(ctx, n)
    discard pushRoot(ctx, arr)
    for i in 0 ..< n:
      let cv = stringCharAt(ctx, flat, int64(i))
      discard pushRoot(ctx, cv)
      arrayPush(arr, cv)
      discard popRoot(ctx)
    discard popRoot(ctx)
    return arr
  if isObjectValue(x):
    var n = 0
    let lenVal = getProp(ctx, x, "length")
    if isNumber(lenVal):
      n = max(0, toIntIndex(lenVal))
    let arr = newArrayValue(ctx, n)
    discard pushRoot(ctx, arr)
    for i in 0 ..< n:
      let elem = getProp(ctx, x, $i)
      discard pushRoot(ctx, elem)
      arrayPush(arr, elem)
      discard popRoot(ctx)
    discard popRoot(ctx)
    return arr
  newArrayValue(ctx, 0)

proc implsysStrFromCharCode*(ctx: Runtime, exception: ptr Value, codes: Value): Value =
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

proc implsysStrFromCodePoint*(ctx: Runtime, exception: ptr Value, codes: Value): Value =
  var units: seq[uint16] = @[]
  for i in 0 ..< arrayLength(codes):
    let d = jsToNumberValue(arrayGet(codes, i))
    if d != d or d == Inf or d == -Inf or trunc(d) != d or
        d < 0.0 or d > 1114111.0:
      return throwError(ctx,
        "String.fromCodePoint: invalid code point", exception,
        "RangeError")
    let cp = int64(d)
    if cp > 0xFFFF:
      let v = cp - 0x10000
      units.add(uint16(0xD800 + (v shr 10)))
      units.add(uint16(0xDC00 + (v and 0x3FF)))
    else:
      units.add(uint16(cp))
  if units.len == 0:
    newStringValue(ctx, nil, 0)
  else:
    newStringUtf16(ctx,
      cast[ptr UncheckedArray[uint16]](addr units[0]), units.len)

bridge.init proc(module: bridge.Module) =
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

    module.registerFn sysMathAtan(x: float):
      ## Math.atan(x) -> number
      doubleValue(arctan(x))

    module.registerFn sysMathRandom():
      ## Math.random() -> number in [0, 1)
      doubleValue(rand(1.0))

    module.registerFn sysMathMax(vals: Value):
      ## Math.max(...values) -> number (arguments array from wrapper)
      var best = -Inf
      for i in 0 ..< arrayLength(vals):
        let d = jsToNumberValue(arrayGet(vals, i))
        if d != d:
          return doubleValue(d)
        best = max(best, d)
      doubleValue(best)

    module.registerFn sysMathMin(vals: Value):
      ## Math.min(...values) -> number (arguments array from wrapper)
      var best = Inf
      for i in 0 ..< arrayLength(vals):
        let d = jsToNumberValue(arrayGet(vals, i))
        if d != d:
          return doubleValue(d)
        best = min(best, d)
      doubleValue(best)

    module.registerFn sysJsonParse(s: string):
      ## JSON.parse(text) -> value
      implsysJsonParse(ctx, exception, s)

    module.registerFn sysJsonStringify(v: Value):
      ## JSON.stringify(value) -> string | undefined
      implsysJsonStringify(ctx, exception, v)

    module.registerFn sysObjKeys(o: Value):
      ## Object.keys(obj) -> string[]
      implsysObjKeys(ctx, exception, o)

    module.registerFn sysObjValues(o: Value):
      ## Object.values(obj) -> any[]
      implsysObjValues(ctx, exception, o)

    module.registerFn sysObjEntries(o: Value):
      ## Object.entries(obj) -> [string, any][]
      implsysObjEntries(ctx, exception, o)

    module.registerFn sysObjAssign(target: Value, srcs: Value):
      ## Object.assign(target, ...sources) -> target (sources array)
      implsysObjAssign(ctx, exception, target, srcs)

    module.registerFn sysObjHasOwn(o: Value, k: Value):
      ## Object.hasOwn(obj, key) -> boolean
      implsysObjHasOwn(ctx, exception, o, k)

    module.registerFn sysObjFromEntries(a: Value):
      ## Object.fromEntries(entries) -> object
      implsysObjFromEntries(ctx, exception, a)

    module.registerFn sysNumIsInteger(v: Value):
      ## Number.isInteger(value) -> boolean
      implsysNumIsInteger(ctx, exception, v)

    module.registerFn sysNumIsSafeInteger(v: Value):
      ## Number.isSafeInteger(value) -> boolean
      implsysNumIsSafeInteger(ctx, exception, v)

    module.registerFn sysNumIsFinite(v: Value):
      ## Number.isFinite(value) -> boolean
      implsysNumIsFinite(ctx, exception, v)

    module.registerFn sysNumIsNaN(v: Value):
      ## Number.isNaN(value) -> boolean
      implsysNumIsNaN(ctx, exception, v)

    module.registerFn sysArrayIsArray(v: Value):
      ## Array.isArray(value) -> boolean
      implsysArrayIsArray(ctx, exception, v)

    module.registerFn sysObjIs(a: Value, b: Value):
      ## Object.is(a, b) -> boolean (SameValue: NaN equals NaN,
      ## +0 differs from -0)
      implsysObjIs(ctx, exception, a, b)

    module.registerFn sysArrayFrom(x: Value):
      ## Array.from(value) -> any[]
      implsysArrayFrom(ctx, exception, x)

    module.registerFn sysStrFromCharCode(codes: Value):
      ## String.fromCharCode(...codes) -> string (codes array)
      implsysStrFromCharCode(ctx, exception, codes)

    module.registerFn sysStrFromCodePoint(codes: Value):
      ## String.fromCodePoint(...codePoints) -> string
      ## (codePoints array from wrapper; RangeError out of range)
      implsysStrFromCodePoint(ctx, exception, codes)

  module.addWrapperLine("""
const __sysGlobalThisObj = {};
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
  atan: function(x) { return __native_sysMathAtan(x); },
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
const __sysObjectProtoObj = {
  hasOwnProperty: function(k) { return __native_sysObjHasOwn(this, k); }
};
const __sysObjectObj = {
  keys: function(o) { return __native_sysObjKeys(o); },
  values: function(o) { return __native_sysObjValues(o); },
  entries: function(o) { return __native_sysObjEntries(o); },
  assign: function(t, a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysObjAssign(t, arguments); },
  hasOwn: function(o, k) { return __native_sysObjHasOwn(o, k); },
  is: function(a, b) { return __native_sysObjIs(a, b); },
  prototype: __sysObjectProtoObj,
  fromEntries: function(a) { return __native_sysObjFromEntries(a); }
};
const __sysArrayObj = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newArray(arguments); };
__sysArrayObj.isArray = function(v) { return __native_sysArrayIsArray(v); };
__sysArrayObj.from = function(x) { return __native_sysArrayFrom(x); };
const __sysStringObj = {
  fromCharCode: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysStrFromCharCode(arguments); },
  fromCodePoint: function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_sysStrFromCodePoint(arguments); }
};
const __sysNumberObj = {
  parseInt: function(s, r) { return __sysParseInt(s, r); },
  parseFloat: function(s) { return __sysParseFloat(s); },
  isInteger: function(v) { return __native_sysNumIsInteger(v); },
  isSafeInteger: function(v) { return __native_sysNumIsSafeInteger(v); },
  isFinite: function(v) { return __native_sysNumIsFinite(v); },
  isNaN: function(v) { return __native_sysNumIsNaN(v); }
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
const __sysUint8ArrayObj = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newUint8Array(arguments); };
__sysUint8ArrayObj.from = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newUint8Array(arguments); };
__sysUint8ArrayObj.of = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newUint8Array([arguments]); };
const __sysUint8ClampedArrayObj = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newUint8ClampedArray(arguments); };
__sysUint8ClampedArrayObj.from = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newUint8ClampedArray(arguments); };
__sysUint8ClampedArrayObj.of = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newUint8ClampedArray([arguments]); };
const __sysArrayBufferObj = function(n) { return __native_newArrayBuffer(n); };
exports.Uint8Array = __sysUint8ArrayObj;
exports.Uint8ClampedArray = __sysUint8ClampedArrayObj;
exports.ArrayBuffer = __sysArrayBufferObj;
const __sysRegExpObj = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newRegExp(arguments); };
exports.RegExp = __sysRegExpObj;
const __sysDataViewObj = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newDataView(arguments); };
exports.DataView = __sysDataViewObj;
function __makeCallMethod(fn) {
  return function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) {
    var rest = [];
    for (var i = 1; i < arguments.length; i++) rest.push(arguments[i]);
    return __native_callFn(fn, arguments[0], rest);
  };
}
function __makeApplyMethod(fn) {
  return function(t, arr) { return __native_callFn(fn, t, arr); };
}
exports.__makeCallMethod = __makeCallMethod;
exports.__makeApplyMethod = __makeApplyMethod;
function __sysSetTimeoutFn(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) {
  var rest = [];
  for (var i = 2; i < arguments.length; i++) rest.push(arguments[i]);
  return __timerSetTimeout(arguments[0], arguments[1], rest);
}
function __sysSetIntervalFn(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) {
  var rest = [];
  for (var i = 2; i < arguments.length; i++) rest.push(arguments[i]);
  return __timerSetInterval(arguments[0], arguments[1], rest);
}
function __sysClearFn(id) { return __timerClear(id); }
exports.SetTimeout = __sysSetTimeoutFn;
exports.SetInterval = __sysSetIntervalFn;
exports.ClearTimeout = __sysClearFn;
exports.ClearInterval = __sysClearFn;
exports.__makeBoundMethod = __makeBoundMethod;
exports.Math = __sysMathObj;
exports.GlobalThis = __sysGlobalThisObj;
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
      "sysObjFromEntries", "sysArrayIsArray", "sysArrayFrom", "sysObjIs", "sysStrFromCharCode", "sysStrFromCodePoint", "sysNumIsInteger", "sysNumIsSafeInteger", "sysNumIsFinite", "sysNumIsNaN", "sysMathAtan"]:
    module.addWrapperLine("delete exports." & internal & ";\n")

# --- Per-module globals (accessors + conversions) ---------------------
# Declared on every user module by the loader (declareSystemGlobals).
# Accessors return the system module's singleton objects; conversion
# procs implement the global functions (parseInt family, Number(),
# Boolean()) whose bodies moved here from the adapter hook.

proc buildRegExp(rt: Runtime, patVal: Value, flagsStr: string,
    outValue: ptr Value): cint

# --- Math statics: direct host procs + cells -------------------------
# Registered on every user module by the loader (declareSystemGlobals)
# under the same names the system-module bridge uses, so the parser
# can desugar `Math.floor(x)` to a direct host call (which the
# optimizing tier classifies as an intrinsic) and the Math singleton
# can expose direct host cells in value positions. Semantics mirror
# the bridge-registered sysMath* procs above (ToNumber conversion,
# NaN on missing arguments).

proc makeSysMathProcs*(p: ProcessState):
    seq[tuple[name: string, arity: int, impl: HostProcImpl]] =
  discard p
  proc unary(f: proc (x: float64): float64 {.closure.}): HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      discard rtPtr
      let d = if argc >= 1 and args != nil: jsToNumberValue(args[0])
        else: 0.0 / 0.0
      outValue[] = doubleValue(f(d))
      hostCallHandled
  proc binary(f: proc (x, y: float64): float64 {.closure.}): HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      discard rtPtr
      let a = if argc >= 1 and args != nil: jsToNumberValue(args[0])
        else: 0.0 / 0.0
      let b = if argc >= 2 and args != nil: jsToNumberValue(args[1])
        else: 0.0 / 0.0
      outValue[] = doubleValue(f(a, b))
      hostCallHandled
  result = @[
    ("__native_sysMathFloor", 1, unary(proc (x: float64): float64 = floor(x))),
    ("__native_sysMathCeil", 1, unary(proc (x: float64): float64 = ceil(x))),
    ("__native_sysMathRound", 1,
      unary(proc (x: float64): float64 = floor(x + 0.5))),
    ("__native_sysMathTrunc", 1, unary(proc (x: float64): float64 = trunc(x))),
    ("__native_sysMathAbs", 1, unary(proc (x: float64): float64 = abs(x))),
    ("__native_sysMathSqrt", 1, unary(proc (x: float64): float64 = sqrt(x))),
    ("__native_sysMathCbrt", 1,
      unary(proc (x: float64): float64 =
        if x < 0.0: -pow(-x, 1.0 / 3.0) else: pow(x, 1.0 / 3.0))),
    ("__native_sysMathExp", 1, unary(proc (x: float64): float64 = exp(x))),
    ("__native_sysMathLog", 1, unary(proc (x: float64): float64 = ln(x))),
    ("__native_sysMathLog10", 1,
      unary(proc (x: float64): float64 = log10(x))),
    ("__native_sysMathLog2", 1, unary(proc (x: float64): float64 = log2(x))),
    ("__native_sysMathSin", 1, unary(proc (x: float64): float64 = sin(x))),
    ("__native_sysMathCos", 1, unary(proc (x: float64): float64 = cos(x))),
    ("__native_sysMathTan", 1, unary(proc (x: float64): float64 = tan(x))),
    ("__native_sysMathAtan", 1, unary(proc (x: float64): float64 = arctan(x))),
    ("__native_sysMathPow", 2,
      binary(proc (x, y: float64): float64 = pow(x, y))),
    ("__native_sysMathAtan2", 2,
      binary(proc (x, y: float64): float64 = arctan2(x, y))),
    ("__native_sysMathRandom", 0,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
          argc: int32, outValue: ptr Value): cint {.closure.} =
        discard rtPtr
        discard args
        discard argc
        outValue[] = doubleValue(rand(1.0))
        hostCallHandled)]

type
  MathCellProc = proc (ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.}

proc mathFloorCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard thisValue
  let d = if argc >= 1 and args != nil: jsToNumberValue(args[0]) else: 0.0 / 0.0
  outValue[] = doubleValue(floor(d))
  hostCallHandled

proc mathCeilCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard thisValue
  let d = if argc >= 1 and args != nil: jsToNumberValue(args[0]) else: 0.0 / 0.0
  outValue[] = doubleValue(ceil(d))
  hostCallHandled

proc mathAbsCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard thisValue
  let d = if argc >= 1 and args != nil: jsToNumberValue(args[0]) else: 0.0 / 0.0
  outValue[] = doubleValue(abs(d))
  hostCallHandled

proc mathSqrtCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard thisValue
  let d = if argc >= 1 and args != nil: jsToNumberValue(args[0]) else: 0.0 / 0.0
  outValue[] = doubleValue(sqrt(d))
  hostCallHandled

proc mathRoundCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard thisValue
  let d = if argc >= 1 and args != nil: jsToNumberValue(args[0]) else: 0.0 / 0.0
  outValue[] = doubleValue(floor(d + 0.5))
  hostCallHandled

proc mathTruncCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard thisValue
  let d = if argc >= 1 and args != nil: jsToNumberValue(args[0]) else: 0.0 / 0.0
  outValue[] = doubleValue(trunc(d))
  hostCallHandled

proc valueArg(args: ptr UncheckedArray[Value], argc: int32, idx: int): Value =
  if args != nil and idx >= 0 and idx < int(argc): args[idx]
  else: undefinedValue()

proc callImpl(rt: Runtime, outValue: ptr Value,
    f: proc (ctx: Runtime, ex: ptr Value): Value {.closure.}): cint =
  var ex = emptyValue()
  try:
    outValue[] = f(rt, addr ex)
    if not isEmpty(ex):
      outValue[] = ex
      return hostCallThrow
  except HostThrow as e:
    outValue[] = e.value
    return hostCallThrow
  hostCallHandled

proc packArgs(rt: Runtime, args: ptr UncheckedArray[Value],
    argc: int32, lo: int): Value =
  let n = max(0, int(argc) - lo)
  result = newArrayValue(rt, n)
  discard pushRoot(rt, result)
  for i in 0 ..< n:
    arrayPush(result, args[lo + i])
  discard popRoot(rt)

proc cellJsonParse(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let (ok, s) = stringParam(rt, valueArg(args, argc, 0), "sysJsonParse",
    "s", "JSON.parse(text) -> value", outValue)
  if not ok:
    return hostCallThrow
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysJsonParse(c, ex, s))

proc cellJsonStringify(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysJsonStringify(c, ex, v))

proc cellObjKeys(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjKeys(c, ex, v))

proc cellObjValues(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjValues(c, ex, v))

proc cellObjEntries(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjEntries(c, ex, v))

proc cellObjAssign(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let t = valueArg(args, argc, 0)
  let packed = packArgs(rt, args, argc, 1)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjAssign(c, ex, t, packed))

proc cellObjHasOwn(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let a = valueArg(args, argc, 0)
  let b = valueArg(args, argc, 1)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjHasOwn(c, ex, a, b))

proc cellObjFromEntries(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjFromEntries(c, ex, v))

proc cellObjIs(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let a = valueArg(args, argc, 0)
  let b = valueArg(args, argc, 1)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjIs(c, ex, a, b))

proc cellArrayIsArray(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysArrayIsArray(c, ex, v))

proc cellArrayFrom(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysArrayFrom(c, ex, v))

proc cellStrFromCharCode(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let packed = packArgs(rt, args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysStrFromCharCode(c, ex, packed))

proc cellStrFromCodePoint(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let packed = packArgs(rt, args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysStrFromCodePoint(c, ex, packed))

proc cellNumIsInteger(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysNumIsInteger(c, ex, v))

proc cellNumIsSafeInteger(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysNumIsSafeInteger(c, ex, v))

proc cellNumIsFinite(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysNumIsFinite(c, ex, v))

proc cellNumIsNaN(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysNumIsNaN(c, ex, v))

proc patchMathCells*(p: ProcessState, rt: Runtime, mathObj: Value) =
  ## Replace the JS wrapper functions on the Math singleton with
  ## direct host cells (one-time, called by the loader's sysObject
  ## accessor on first Math access). Direct `Math.floor(x)` calls
  ## are desugared by the parser and never reach these cells; they
  ## serve value positions (`const f = Math.floor`).
  if rt == nil or not isObjectValue(mathObj):
    return
  proc install(name: string, cellFn: MathCellProc) =
    let cell = newHostFunctionValue(rt, nil, cast[pointer](cellFn))
    setProp(rt, mathObj, name, cell)
    if p != nil and not isEmpty(cell):
      fnPropSet(p, rt, cell, "name", newStringValueZ(rt, name.cstring))
      fnPropSet(p, rt, cell, "length", int32Value(1))
  install("floor", mathFloorCell)
  install("ceil", mathCeilCell)
  install("abs", mathAbsCell)
  install("sqrt", mathSqrtCell)
  install("round", mathRoundCell)
  install("trunc", mathTruncCell)

proc patchSysCells*(p: ProcessState, rt: Runtime, obj: Value, kind: string) =
  ## Replace the JS wrapper functions on a builtin singleton with
  ## direct host cells (one-time, called by the loader's sysObject
  ## accessor together with `patchMathCells`). Direct calls are
  ## desugared by the parser to host procs; these cells serve value
  ## positions (`const k = Object.keys`, `typeof JSON.parse`).
  ## Lengths match the JS builtins. `Number.parseInt`/`parseFloat`
  ## keep their wrappers (direct calls desugar to the
  ## `__sysParseInt`/`__sysParseFloat` globals).
  if rt == nil or isEmpty(obj):
    return
  proc install(name: string, cellFn: MathCellProc, len: int32) =
    let cell = newHostFunctionValue(rt, nil, cast[pointer](cellFn))
    if isEmpty(cell):
      return
    if isObjectValue(obj):
      setProp(rt, obj, name, cell)
    elif p != nil and isCell(obj) and kindOfCell(obj) == cellFunction:
      # Function singletons (Array) keep props in the side table.
      fnPropSet(p, rt, obj, name, cell)
    else:
      return
    if p != nil:
      fnPropSet(p, rt, cell, "name", newStringValueZ(rt, name.cstring))
      fnPropSet(p, rt, cell, "length", int32Value(len))
  case kind
  of "JSON":
    install("parse", cellJsonParse, 2)
    install("stringify", cellJsonStringify, 3)
  of "Object":
    install("keys", cellObjKeys, 1)
    install("values", cellObjValues, 1)
    install("entries", cellObjEntries, 1)
    install("assign", cellObjAssign, 2)
    install("hasOwn", cellObjHasOwn, 2)
    install("fromEntries", cellObjFromEntries, 1)
    install("is", cellObjIs, 2)
  of "Array":
    install("isArray", cellArrayIsArray, 1)
    install("from", cellArrayFrom, 1)
  of "String":
    install("fromCharCode", cellStrFromCharCode, 1)
    install("fromCodePoint", cellStrFromCodePoint, 1)
  of "Number":
    install("isInteger", cellNumIsInteger, 1)
    install("isSafeInteger", cellNumIsSafeInteger, 1)
    install("isFinite", cellNumIsFinite, 1)
    install("isNaN", cellNumIsNaN, 1)
    # parseInt/parseFloat keep their JS wrappers (direct calls
    # desugar to the __sysParseInt/__sysParseFloat globals); give
    # the wrappers correct name/length side-table props.
    if p != nil:
      for (wname, wlen) in [("parseInt", 2'i32), ("parseFloat", 1'i32)]:
        let w = getProp(rt, obj, wname)
        if not isEmpty(w) and isCell(w) and kindOfCell(w) == cellFunction:
          fnPropSet(p, rt, w, "name", newStringValueZ(rt, wname.cstring))
          fnPropSet(p, rt, w, "length", int32Value(wlen))
  else:
    discard

# --- Builtin statics: direct host procs + cells ----------------------
# Registered on every user module by the loader (declareSystemGlobals)
# under the same names the system-module bridge uses, so the parser
# can desugar `Object.keys(x)` etc. to direct host calls and the
# singletons can expose direct host cells in value positions. Impls
# delegate to the extracted implSys* bodies above (shared with the
# bridge registrations on the system module).

proc makeSysJsonProcs*(p: ProcessState):
    seq[tuple[name: string, arity: int, impl: HostProcImpl]] =
  discard p
  result = @[
    ("__native_sysJsonParse", 1,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let (ok, s) = stringParam(rt, valueArg(args, argc, 0),
          "sysJsonParse", "s", "JSON.parse(text) -> value", outValue)
        if not ok:
          return hostCallThrow
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysJsonParse(ctx, ex, s))),
    ("__native_sysJsonStringify", 1,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let v = valueArg(args, argc, 0)
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysJsonStringify(ctx, ex, v)))]

proc makeSysObjectProcs*(p: ProcessState):
    seq[tuple[name: string, arity: int, impl: HostProcImpl]] =
  discard p
  proc v1(f: proc (ctx: Runtime, ex: ptr Value, a: Value): Value {.closure.}):
      HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      let rt = cast[Runtime](rtPtr)
      let v = valueArg(args, argc, 0)
      callImpl(rt, outValue,
        proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
          f(ctx, ex, v))
  proc v2(f: proc (ctx: Runtime, ex: ptr Value, a, b: Value): Value {.closure.}):
      HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      let rt = cast[Runtime](rtPtr)
      let a = valueArg(args, argc, 0)
      let b = valueArg(args, argc, 1)
      callImpl(rt, outValue,
        proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
          f(ctx, ex, a, b))
  result = @[
    ("__native_sysObjKeys", 1, v1(implSysObjKeys)),
    ("__native_sysObjValues", 1, v1(implSysObjValues)),
    ("__native_sysObjEntries", 1, v1(implSysObjEntries)),
    ("__native_sysObjHasOwn", 2, v2(implSysObjHasOwn)),
    ("__native_sysObjFromEntries", 1, v1(implSysObjFromEntries)),
    ("__native_sysObjIs", 2, v2(implSysObjIs)),
    ("__native_sysObjAssign", 2,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let t = valueArg(args, argc, 0)
        # The parser packs the sources into the second argument.
        let srcs = valueArg(args, argc, 1)
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysObjAssign(ctx, ex, t, srcs)))]

proc makeSysStringProcs*(p: ProcessState):
    seq[tuple[name: string, arity: int, impl: HostProcImpl]] =
  discard p
  proc packAll(f: proc (ctx: Runtime, ex: ptr Value, codes: Value): Value {.
      closure.}): HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      let rt = cast[Runtime](rtPtr)
      # The parser packs the codes into the single argument.
      let codes = valueArg(args, argc, 0)
      callImpl(rt, outValue,
        proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
          f(ctx, ex, codes))
  result = @[
    ("__native_sysStrFromCharCode", 1, packAll(implSysStrFromCharCode)),
    ("__native_sysStrFromCodePoint", 1, packAll(implSysStrFromCodePoint))]

proc makeSysNumberProcs*(p: ProcessState):
    seq[tuple[name: string, arity: int, impl: HostProcImpl]] =
  discard p
  proc v1(f: proc (ctx: Runtime, ex: ptr Value, a: Value): Value {.closure.}):
      HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      let rt = cast[Runtime](rtPtr)
      let v = valueArg(args, argc, 0)
      callImpl(rt, outValue,
        proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
          f(ctx, ex, v))
  result = @[
    ("__native_sysNumIsInteger", 1, v1(implSysNumIsInteger)),
    ("__native_sysNumIsSafeInteger", 1, v1(implSysNumIsSafeInteger)),
    ("__native_sysNumIsFinite", 1, v1(implSysNumIsFinite)),
    ("__native_sysNumIsNaN", 1, v1(implSysNumIsNaN))]

proc makeSysArrayProcs*(p: ProcessState):
    seq[tuple[name: string, arity: int, impl: HostProcImpl]] =
  discard p
  proc v1(f: proc (ctx: Runtime, ex: ptr Value, a: Value): Value {.closure.}):
      HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      let rt = cast[Runtime](rtPtr)
      let v = valueArg(args, argc, 0)
      callImpl(rt, outValue,
        proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
          f(ctx, ex, v))
  result = @[
    ("__native_sysArrayIsArray", 1, v1(implSysArrayIsArray)),
    ("__native_sysArrayFrom", 1, v1(implSysArrayFrom))]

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
      ("Console", "__sysConsole"), ("Process", "__sysProcess"),
      ("GlobalThis", "__sysGlobalThis"),
      ("Uint8Array", "__sysUint8Array"),
      ("Uint8ClampedArray", "__sysUint8ClampedArray"),
      ("ArrayBuffer", "__sysArrayBuffer"), ("RegExp", "__sysRegExp"),
      ("DataView", "__sysDataView"), ("SetTimeout", "__sysSetTimeout"),
      ("SetInterval", "__sysSetInterval"),
      ("ClearTimeout", "__sysClearTimeout"),
      ("ClearInterval", "__sysClearInterval")]:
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

  proc undefinedProc(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard rtPtr
    discard args
    discard argc
    outValue[] = undefinedValue()
    hostCallHandled

  result.add(("__sysUndefined", undefinedProc))

  proc regExpLit(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    # Regex literal from the parser: __sysRegExpLit(pattern, flags).
    let rt = cast[Runtime](rtPtr)
    let patVal = if argc > 0 and args != nil: args[0]
      else: undefinedValue()
    let flagsStr = if argc > 1 and args != nil:
      valueStringArg(rt, args[1]) else: ""
    buildRegExp(rt, patVal, flagsStr, outValue)

  result.add(("__sysRegExpLit", regExpLit))

# --- Prototype/member impls (moved from the adapter hook) ---
# Bodies keep the exact semantics of the old hook cases; the
# signature gains the run's ProcessState (previously the
# discarded hook context).

proc arrPushImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil:
    return 0
  if not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return throwJsError(rt, outValue, "TypeError",
      "push called on a non-array receiver")
  if argc < 2:
    # Bound `push()` with no value: length unchanged, like JS.
    outValue[] = int32Value(cast[int32](arrayLength(args[0])))
    return 1
  for i in 1 ..< int(argc):
    arrayPush(args[0], args[i])
  outValue[] = int32Value(cast[int32](arrayLength(args[0])))
  return 1

proc arrPopImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil:
    return 0
  if not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return throwJsError(rt, outValue, "TypeError",
      "pop called on a non-array receiver")
  outValue[] = arrayPop(args[0])
  return 1

proc arrPushFast*(rt: Runtime, args: ptr UncheckedArray[Value],
    argc: int32, outValue: ptr Value): cint {.cdecl.} =
  ## Legacy-signature fast entry for the `arrPush` builtin (the impl
  ## ignores ProcessState, so no context is needed).
  arrPushImpl(nil, rt, args, argc, outValue)

proc arrPopFast*(rt: Runtime, args: ptr UncheckedArray[Value],
    argc: int32, outValue: ptr Value): cint {.cdecl.} =
  ## Legacy-signature fast entry for the `arrPop` builtin.
  arrPopImpl(nil, rt, args, argc, outValue)

proc arrPushFast2*(ctx: pointer, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Ctx-carrying fast entry for the `arrPush` builtin.
  discard ctx
  arrPushImpl(nil, rt, args, argc, outValue)

proc arrPopFast2*(ctx: pointer, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Ctx-carrying fast entry for the `arrPop` builtin.
  discard ctx
  arrPopImpl(nil, rt, args, argc, outValue)

proc arrJoinImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil:
    return 0
  let sep = if argc > 1 and not isUndefined(args[1]):
    jsDisplayString(rt, args[1])
  else:
    ","
  var parts: seq[string] = @[]
  if isBytesValue(args[0]):
    for i in 0 ..< bytesLength(args[0]):
      parts.add($bytesGet(args[0], i))
    outValue[] = hostStringValue(rt, parts.join(sep))
    return 1
  if not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
    return 0
  for i in 0 ..< arrayLength(args[0]):
    let elem = arrayGet(args[0], i)
    parts.add(if isEmpty(elem) or isUndefined(elem) or isNull(elem): "" else: jsDisplayString(rt, elem))
  outValue[] = hostStringValue(rt, parts.join(sep))
  return 1

proc arrReverseImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil:
    return 0
  if isBytesValue(args[0]):
    var blo = 0
    var bhi = bytesLength(args[0]) - 1
    while blo < bhi:
      let btmp = bytesGet(args[0], blo)
      bytesSet(args[0], blo, uint8(bytesGet(args[0], bhi)))
      bytesSet(args[0], bhi, uint8(btmp))
      inc blo
      dec bhi
    outValue[] = args[0]
    return 1
  if not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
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
  if argc < 2 or args == nil:
    return 0
  if isBytesValue(args[0]):
    let blen = bytesLength(args[0])
    var bstart = if argc > 2 and not isUndefined(args[2]): toIntIndex(args[2]) else: 0
    var bfinish = if argc > 3 and not isUndefined(args[3]): toIntIndex(args[3]) else: blen
    if bstart < 0: bstart = max(0, blen + bstart)
    if bfinish < 0: bfinish = max(0, blen + bfinish)
    bstart = clamp(bstart, 0, blen)
    bfinish = clamp(bfinish, 0, blen)
    for i in bstart ..< bfinish:
      storeByteAt(args[0], i, args[1])
    outValue[] = args[0]
    return 1
  if not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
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
  if argc < 1 or args == nil:
    return 0
  if isBytesValue(args[0]):
    # Default typed array sort is numeric ascending (a comparator
    # argument routes through the parser loop desugar instead).
    let bn = bytesLength(args[0])
    for i in 0 ..< bn:
      for j in i + 1 ..< bn:
        if bytesGet(args[0], j) < bytesGet(args[0], i):
          let btmp = bytesGet(args[0], i)
          bytesSet(args[0], i, uint8(bytesGet(args[0], j)))
          bytesSet(args[0], j, uint8(btmp))
    outValue[] = args[0]
    return 1
  if not isCell(args[0]) or kindOfCell(args[0]) != cellArray:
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

# --- RegExp helpers (openparser/regex engine, JS adapter) -------------
# openparser/regex works on UTF-8 bytes with i/m/s options only; this
# section adapts it to JS semantics: g/y lastIndex handling in code
# units (byte<->unit maps), $ substitution in replace, and the String
# match/search/split wrappers. Compiled Programs are cached by
# (flags, pattern) for the process; a RegexVM is created per JS-level
# operation and closed afterwards (its JIT is freed on close).
# Documented deviations from JS (engine-level): `$` also matches
# before a trailing newline (PCRE-style, openparser vm.anchorEndAt);
# `.` and classes match UTF-8 bytes, so patterns that split a
# multibyte character match bytes rather than code points (ASCII
# behavior is exact); \s is ASCII-only in the engine.

type RxFlags = object
  global, ignoreCase, multiline, dotAll, sticky, unicode, hasIndices: bool

proc rxFlagsFromBits(bits: int): RxFlags =
  result.global = (bits and int(rxFlagGlobal)) != 0
  result.ignoreCase = (bits and int(rxFlagIgnoreCase)) != 0
  result.multiline = (bits and int(rxFlagMultiline)) != 0
  result.dotAll = (bits and int(rxFlagDotAll)) != 0
  result.sticky = (bits and int(rxFlagSticky)) != 0
  result.unicode = (bits and int(rxFlagUnicode)) != 0
  result.hasIndices = (bits and int(rxFlagHasIndices)) != 0

proc rxFlagsBits(f: RxFlags): uint8 =
  if f.global: result = result or rxFlagGlobal
  if f.ignoreCase: result = result or rxFlagIgnoreCase
  if f.multiline: result = result or rxFlagMultiline
  if f.dotAll: result = result or rxFlagDotAll
  if f.sticky: result = result or rxFlagSticky
  if f.unicode: result = result or rxFlagUnicode
  if f.hasIndices: result = result or rxFlagHasIndices

proc rxOpts(f: RxFlags): RegexOptions =
  RegexOptions(caseInsensitive: f.ignoreCase, multiLine: f.multiline,
    dotAll: f.dotAll)

proc rxErrLine(msg: string): string =
  ## First non-empty line of an openparser compile error (their
  ## messages carry a source-context block after the summary).
  var i = 0
  while i < msg.len:
    var j = i
    while j < msg.len and msg[j] != '\n':
      inc j
    if j > i:
      return msg[i ..< j]
    i = j + 1
  "invalid regular expression"

var rxProgramCache = initTable[string, Program]()

proc rxProgram(pat: string, flags: RxFlags): tuple[ok: bool,
    prog: Program, msg: string] =
  let key = $int(rxFlagsBits(flags)) & "\0" & pat
  if rxProgramCache.hasKey(key):
    return (true, rxProgramCache[key], "")
  let res = tryCompile(pat, rxOpts(flags))
  if not res.ok:
    return (false, res.prog, rxErrLine(res.error.msg))
  rxProgramCache[key] = res.prog
  (true, res.prog, "")

proc rxSetup(rt: Runtime, patText: string, flags: RxFlags,
    outValue: ptr Value, vm: var RegexVM): bool =
  ## Compile (cached) and open a VM for `patText`; on failure the
  ## SyntaxError is written to `outValue` and false returned.
  let (ok, prog, msg) = rxProgram(patText, flags)
  if not ok:
    discard throwJsError(rt, outValue, "SyntaxError",
      "Invalid regular expression: /" & patText & "/" &
      regExpFlagsString(int(rxFlagsBits(flags))) & ": " & msg)
    return false
  vm = initRegexVM(prog)
  true

proc rxSetupRx(rt: Runtime, rx: Value, outValue: ptr Value,
    vm: var RegexVM, flags: var RxFlags): bool =
  flags = rxFlagsFromBits(regexFlags(rx))
  rxSetup(rt, asString(rt, regexPattern(rx)), flags, outValue, vm)

proc rxSetupArg(rt: Runtime, v: Value, outValue: ptr Value,
    vm: var RegexVM, flags: var RxFlags): bool =
  ## RegExp value -> its program; anything else compiles from its
  ## string form with no flags (String-method conversion).
  if isRegExpValue(v):
    return rxSetupRx(rt, v, outValue, vm, flags)
  flags = RxFlags()
  rxSetup(rt, asString(rt, jsToStringValue(rt, v)), flags, outValue, vm)

proc utf8DecodeAt(s: string, i: int): tuple[cp: int32, size: int] =
  ## Decode one UTF-8 rune at byte `i` (invalid -> U+FFFD, size 1,
  ## mirroring std/unicode rune iteration).
  let b0 = int(uint8(s[i]))
  if b0 < 0x80:
    return (int32(b0), 1)
  var size = 0
  var cp = 0
  if b0 in 0xC2 .. 0xDF:
    size = 2
    cp = b0 and 0x1F
  elif b0 in 0xE0 .. 0xEF:
    size = 3
    cp = b0 and 0x0F
  elif b0 in 0xF0 .. 0xF4:
    size = 4
    cp = b0 and 0x07
  else:
    return (0xFFFD'i32, 1)
  if i + size > s.len:
    return (0xFFFD'i32, 1)
  for k in 1 ..< size:
    let bx = int(uint8(s[i + k]))
    if bx < 0x80 or bx > 0xBF:
      return (0xFFFD'i32, 1)
    cp = (cp shl 6) or (bx and 0x3F)
  if (size == 3 and cp < 0x800) or
      (size == 4 and (cp < 0x10000 or cp > 0x10FFFF)) or
      (cp >= 0xD800 and cp <= 0xDFFF):
    return (0xFFFD'i32, 1)
  (int32(cp), size)

proc rxByteMaps(s: string): tuple[byteToUnit: seq[int],
    unitToByte: seq[int]] =
  ## Byte offset -> UTF-16 code unit offset (mid-rune bytes floor to
  ## their rune's first unit), and the inverse by code unit.
  result.byteToUnit = newSeq[int](s.len + 1)
  result.unitToByte = @[0]
  var bi = 0
  var ui = 0
  while bi < s.len:
    let (cp, size) = utf8DecodeAt(s, bi)
    let units = if cp > 0xFFFF: 2 else: 1
    for k in 0 ..< size:
      result.byteToUnit[bi + k] = ui
    bi += size
    ui += units
    result.unitToByte.add(bi)
    if units == 2:
      result.unitToByte.add(bi)
  result.byteToUnit[s.len] = ui

proc rxNextBoundary(s: string, pos: int): int =
  ## Byte position after the rune starting at `pos` (pos+1 at end).
  if pos >= s.len: pos + 1
  else: pos + utf8DecodeAt(s, pos).size

proc rxSlice(s: string, lo, hi: int): string =
  if hi > lo: s[lo ..< hi] else: ""

proc buildMatchArray(p: ProcessState, rt: Runtime, subj: Value,
    text: string, maps: tuple[byteToUnit: seq[int], unitToByte: seq[int]],
    m: MatchResult): Value =
  let nGroups = groupCount(m)
  let arr = newArrayValue(rt, 1 + nGroups)
  discard pushRoot(rt, arr)
  discard pushRoot(rt, subj)
  proc pushPart(lo, hi: int, matched: bool) =
    var v: Value
    if not matched:
      v = undefinedValue()
    else:
      v = hostStringValue(rt, rxSlice(text, lo, hi))
    discard pushRoot(rt, v)
    arrayPush(arr, v)
    discard popRoot(rt)
  pushPart(m.start, m.stop, m.matched)
  for gi in 1 .. nGroups:
    let g = m.group(gi)
    pushPart(g.start, g.stop, g.matched)
  arrPropSet(p, rt, arr, "index",
    int32Value(int32(maps.byteToUnit[clamp(m.start, 0, text.len)])))
  arrPropSet(p, rt, arr, "input", subj)
  arrPropSet(p, rt, arr, "groups", undefinedValue())
  discard popRoot(rt)
  discard popRoot(rt)
  arr

proc regexExecImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  if argc < 2 or args == nil or not isRegExpValue(args[0]):
    return 0
  let rx = args[0]
  var flags: RxFlags
  var vm: RegexVM
  if not rxSetupRx(rt, rx, outValue, vm, flags):
    return hostCallThrow
  defer: closeRegexVM(vm)
  let subjStr = jsToStringValue(rt, args[1])
  let text = asString(rt, subjStr)
  let maps = rxByteMaps(text)
  let useLast = flags.global or flags.sticky
  var byteStart = 0
  if useLast:
    let last = regexLastIndex(rx)
    let maxUnit = maps.unitToByte.len - 1
    if last < 0 or last > maxUnit:
      setRegexLastIndex(rx, 0)
      outValue[] = nullValue()
      return 1
    byteStart = maps.unitToByte[int(last)]
  var m = vm.find(text, byteStart)
  if m.matched and flags.sticky and m.start != byteStart:
    m = noMatch()
  if not m.matched:
    if useLast:
      setRegexLastIndex(rx, 0)
    outValue[] = nullValue()
    return 1
  if useLast:
    setRegexLastIndex(rx, int64(maps.byteToUnit[m.stop]))
  outValue[] = buildMatchArray(p, rt, subjStr, text, maps, m)
  return 1

proc regexTestImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil or not isRegExpValue(args[0]):
    return 0
  let rx = args[0]
  var flags: RxFlags
  var vm: RegexVM
  if not rxSetupRx(rt, rx, outValue, vm, flags):
    return hostCallThrow
  defer: closeRegexVM(vm)
  let text = asString(rt, jsToStringValue(rt, args[1]))
  let maps = rxByteMaps(text)
  let useLast = flags.global or flags.sticky
  var byteStart = 0
  if useLast:
    let last = regexLastIndex(rx)
    let maxUnit = maps.unitToByte.len - 1
    if last < 0 or last > maxUnit:
      setRegexLastIndex(rx, 0)
      outValue[] = boolValue(false)
      return 1
    byteStart = maps.unitToByte[int(last)]
  var m = vm.find(text, byteStart)
  if m.matched and flags.sticky and m.start != byteStart:
    m = noMatch()
  if useLast:
    setRegexLastIndex(rx, if m.matched: int64(maps.byteToUnit[m.stop]) else: 0)
  outValue[] = boolValue(m.matched)
  return 1

proc strMatchImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  if argc < 2 or args == nil or not isStringCellValue(args[0]):
    return 0
  var vm: RegexVM
  var flags: RxFlags
  if not rxSetupArg(rt, args[1], outValue, vm, flags):
    return hostCallThrow
  defer: closeRegexVM(vm)
  let subj = args[0]
  let text = asString(rt, subj)
  let maps = rxByteMaps(text)
  if flags.global:
    let arr = newArrayValue(rt, 0)
    discard pushRoot(rt, arr)
    var pos = 0
    var count = 0
    while pos <= text.len:
      let m = vm.find(text, pos)
      if not m.matched:
        break
      let sv = hostStringValue(rt, rxSlice(text, m.start, m.stop))
      discard pushRoot(rt, sv)
      arrayPush(arr, sv)
      discard popRoot(rt)
      inc count
      pos = if m.stop == m.start: rxNextBoundary(text, m.stop) else: m.stop
    discard popRoot(rt)
    outValue[] = if count == 0: nullValue() else: arr
    return 1
  let m = vm.find(text, 0)
  if not m.matched:
    outValue[] = nullValue()
    return 1
  outValue[] = buildMatchArray(p, rt, subj, text, maps, m)
  return 1

proc strSearchImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil or not isStringCellValue(args[0]):
    return 0
  var vm: RegexVM
  var flags: RxFlags
  if not rxSetupArg(rt, args[1], outValue, vm, flags):
    return hostCallThrow
  defer: closeRegexVM(vm)
  let text = asString(rt, args[0])
  let maps = rxByteMaps(text)
  let m = vm.find(text, 0)
  outValue[] = int32Value(if m.matched:
    int32(maps.byteToUnit[m.start]) else: -1)
  return 1

proc replacementText(p: ProcessState, rt: Runtime, repl: Value,
    subjVal: Value, text: string,
    maps: tuple[byteToUnit: seq[int], unitToByte: seq[int]],
    m: MatchResult, outValue: ptr Value): tuple[ok: bool, text: string] =
  discard p
  if isCell(repl) and kindOfCell(repl) == cellFunction:
    var argv: seq[Value] = @[]
    var rooted = 0
    proc pushArg(v: Value) =
      argv.add(v)
      discard pushRoot(rt, v)
      inc rooted
    pushArg(hostStringValue(rt, rxSlice(text, m.start, m.stop)))
    for gi in 1 .. groupCount(m):
      let g = m.group(gi)
      if g.matched:
        pushArg(hostStringValue(rt, rxSlice(text, g.start, g.stop)))
      else:
        pushArg(undefinedValue())
    pushArg(int32Value(int32(maps.byteToUnit[clamp(m.start, 0, text.len)])))
    pushArg(subjVal)
    let (res, status) = callJsFunction(rt, repl, argv, undefinedValue())
    for _ in 0 ..< rooted:
      discard popRoot(rt)
    if status == runUncaughtThrow:
      outValue[] = res
      return (false, "")
    if not isRunOk(status):
      discard throwJsError(rt, outValue, "Error",
        "replace callback failed")
      return (false, "")
    return (true, asString(rt, jsToStringValue(rt, res)))
  let tpl = asString(rt, jsToStringValue(rt, repl))
  var acc = ""
  var i = 0
  while i < tpl.len:
    let c = tpl[i]
    if c != '$' or i + 1 >= tpl.len:
      acc.add(c)
      inc i
      continue
    let nxt = tpl[i + 1]
    if nxt == '$':
      acc.add('$')
      inc i, 2
    elif nxt == '&':
      acc.add(rxSlice(text, m.start, m.stop))
      inc i, 2
    elif nxt == '`':
      acc.add(rxSlice(text, 0, m.start))
      inc i, 2
    elif nxt == '\'':
      acc.add(rxSlice(text, m.stop, text.len))
      inc i, 2
    elif nxt in {'0'..'9'}:
      let d1 = ord(nxt) - ord('0')
      var used = 2
      var gnum = d1
      if i + 2 < tpl.len and tpl[i + 2] in {'0'..'9'}:
        let nn = d1 * 10 + (ord(tpl[i + 2]) - ord('0'))
        if nn >= 1 and nn <= groupCount(m):
          gnum = nn
          used = 3
      if gnum >= 1 and gnum <= groupCount(m):
        let g = m.group(gnum)
        if g.matched:
          acc.add(rxSlice(text, g.start, g.stop))
        i += used
      else:
        acc.add(c)
        inc i
    else:
      acc.add(c)
      inc i
  (true, acc)

proc regexReplace(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], outValue: ptr Value): cint =
  let rx = args[1]
  var vm: RegexVM
  var flags: RxFlags
  if not rxSetupRx(rt, rx, outValue, vm, flags):
    return hostCallThrow
  defer: closeRegexVM(vm)
  let subjVal = args[0]
  let text = asString(rt, subjVal)
  let maps = rxByteMaps(text)
  var acc = ""
  var lastEnd = 0
  var pos = 0
  while pos <= text.len:
    let m = vm.find(text, pos)
    if not m.matched:
      break
    acc.add(rxSlice(text, lastEnd, m.start))
    let (ok, replText) = replacementText(p, rt, args[2], subjVal, text,
      maps, m, outValue)
    if not ok:
      return hostCallThrow
    acc.add(replText)
    lastEnd = m.stop
    if not flags.global:
      break
    pos = if m.stop == m.start: rxNextBoundary(text, m.stop) else: m.stop
  acc.add(rxSlice(text, lastEnd, text.len))
  outValue[] = hostStringValue(rt, acc)
  return 1

proc regexSplit(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  let rx = args[1]
  var vm: RegexVM
  var flags: RxFlags
  if not rxSetupRx(rt, rx, outValue, vm, flags):
    return hostCallThrow
  defer: closeRegexVM(vm)
  discard flags
  let text = asString(rt, args[0])
  let limit = if argc > 2 and not isUndefined(args[2]):
    toIntIndex(args[2]) else: 0
  let arr = newArrayValue(rt, 0)
  discard pushRoot(rt, arr)
  proc pushPart(lo, hi: int) =
    let sv = hostStringValue(rt, rxSlice(text, lo, hi))
    discard pushRoot(rt, sv)
    arrayPush(arr, sv)
    discard popRoot(rt)
  proc pushUndef() =
    let uv = undefinedValue()
    discard pushRoot(rt, uv)
    arrayPush(arr, uv)
    discard popRoot(rt)
  var lastEnd = 0
  var pos = 0
  var done = false
  while pos <= text.len and not done:
    let m = vm.find(text, pos)
    if not m.matched:
      break
    if m.start == m.stop and m.start == lastEnd:
      pos = rxNextBoundary(text, m.stop)
      continue
    pushPart(lastEnd, m.start)
    if limit > 0 and arrayLength(arr) >= limit:
      done = true
      break
    for gi in 1 .. groupCount(m):
      if limit > 0 and arrayLength(arr) >= limit:
        done = true
        break
      let g = m.group(gi)
      if g.matched:
        pushPart(g.start, g.stop)
      else:
        pushUndef()
    lastEnd = m.stop
    pos = m.stop
  if not done:
    pushPart(lastEnd, text.len)
  discard popRoot(rt)
  outValue[] = arr
  return 1

proc strSplitImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  if argc < 1 or args == nil or not isStringCellValue(args[0]):
    return 0
  if argc > 1 and isRegExpValue(args[1]):
    return regexSplit(p, rt, args, argc, outValue)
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
  var pos = if argc > 2 and not isEmpty(args[2]) and
      not isNullOrUndefined(args[2]): toIntIndex(args[2]) else: 0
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
  if argc > 2 and not isEmpty(args[2]) and not isNullOrUndefined(args[2]):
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
  if argc < 3 or args == nil or not isStringCellValue(args[0]):
    return 0
  if isRegExpValue(args[1]):
    return regexReplace(p, rt, args, outValue)
  let s = asString(rt, args[0])
  let w = jsDisplayString(rt, args[1])
  if isCell(args[2]) and kindOfCell(args[2]) == cellFunction:
    # String pattern with a function replacer: fn(match, offset, str).
    let at = if w.len == 0: 0 else: strutils.find(s, w)
    if at < 0:
      outValue[] = args[0]
      return 1
    let matchVal = hostStringValue(rt, w)
    discard pushRoot(rt, matchVal)
    let (res, status) = callJsFunction(rt, args[2],
      [matchVal, int32Value(int32(at)), args[0]], undefinedValue())
    discard popRoot(rt)
    if status == runUncaughtThrow:
      outValue[] = res
      return hostCallThrow
    if not isRunOk(status):
      return throwJsError(rt, outValue, "Error",
        "replace callback failed")
    let replText = asString(rt, jsToStringValue(rt, res))
    outValue[] = hostStringValue(rt,
      s[0 ..< at] & replText & s[at + w.len ..< s.len])
    return 1
  let r = jsDisplayString(rt, args[2])
  if w.len == 0:
    outValue[] = hostStringValue(rt, r & s)
  else:
    let at = strutils.find(s, w)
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
  if isBytesValue(src):
    let arr = newArrayValue(rt, bytesLength(src))
    discard pushRoot(rt, arr)
    for i in 0 ..< bytesLength(src):
      arrayPush(arr, int32Value(int32(bytesGet(src, i))))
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
  if isBytesValue(target) or isArrayBufferValue(target):
    # Typed array elements and ArrayBuffer props are non-configurable.
    outValue[] = boolValue(false)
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
  if isBytesValue(v):
    let n = bytesLength(v)
    let lo = if argc > 1 and not (isEmpty(args[1]) or isNullOrUndefined(args[1])):
      resolveSliceIndex(toIntIndex(args[1]), n) else: 0
    let hi = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      resolveSliceIndex(toIntIndex(args[2]), n) else: n
    if hi <= lo:
      outValue[] = uint8ArrayFromBytes(rt, nil, 0, bytesClamped(v))
    else:
      let all = bytesToString(v)
      outValue[] = bytesValue(rt, all[lo ..< hi], bytesClamped(v))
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

proc findUnits(hayFlat, needleFlat: Value, start: int,
    backwards: bool): int =
  ## UTF-16 code-unit search for the String indexOf family (results
  ## are unit indices, matching JS String semantics). Callers clamp
  ## `start` per spec before calling.
  let hayLen = stringLength(hayFlat)
  let needleLen = stringLength(needleFlat)
  if needleLen == 0:
    return clamp(start, 0, hayLen)
  proc matches(pos: int): bool =
    for k in 0 ..< needleLen:
      if stringUnitAt(hayFlat, pos + k) != stringUnitAt(needleFlat, k):
        return false
    true
  if backwards:
    var i = min(start, hayLen - needleLen)
    while i >= 0:
      if matches(i):
        return i
      dec i
  else:
    var i = max(0, start)
    while i + needleLen <= hayLen:
      if matches(i):
        return i
      inc i
  -1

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
  if isBytesValue(v):
    let n = bytesLength(v)
    var start = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      toIntIndex(args[2]) else: 0
    if start < 0: start = max(0, n + start)
    let needle = toUint8Value(args[1])
    var found = -1
    for i in start ..< n:
      if uint8(bytesGet(v, i)) == needle:
        found = i
        break
    outValue[] = int32Value(int32(found))
    return 1
  if isStringCellValue(v):
    let hayFlat = flattenString(rt, v)
    let needleFlat = flattenString(rt, jsToStringValue(rt, args[1]))
    var start = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      toIntIndex(args[2]) else: 0
    start = clamp(start, 0, stringLength(hayFlat))
    outValue[] = int32Value(int32(findUnits(hayFlat, needleFlat, start, false)))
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
  if isBytesValue(v):
    let n = bytesLength(v)
    var start = n - 1
    if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      let raw = toIntIndex(args[2])
      start = if raw < 0: n + raw else: min(raw, n - 1)
    let needle = toUint8Value(args[1])
    var found = -1
    for i in countdown(min(start, n - 1), 0):
      if uint8(bytesGet(v, i)) == needle:
        found = i
        break
    outValue[] = int32Value(int32(found))
    return 1
  if isStringCellValue(v):
    let hayFlat = flattenString(rt, v)
    let needleFlat = flattenString(rt, jsToStringValue(rt, args[1]))
    let hayLen = stringLength(hayFlat)
    var start = hayLen
    if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      start = toIntIndex(args[2])
    start = clamp(start, 0, max(0, hayLen - stringLength(needleFlat)))
    outValue[] = int32Value(int32(findUnits(hayFlat, needleFlat, start, true)))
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
  if isBytesValue(v):
    let n = bytesLength(v)
    var start = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      toIntIndex(args[2]) else: 0
    if start < 0: start = max(0, n + start)
    let needle = toUint8Value(args[1])
    var found = false
    for i in start ..< n:
      if uint8(bytesGet(v, i)) == needle:
        found = true
        break
    outValue[] = boolValue(found)
    return 1
  if isStringCellValue(v):
    let hayFlat = flattenString(rt, v)
    let needleFlat = flattenString(rt, jsToStringValue(rt, args[1]))
    var start = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      toIntIndex(args[2]) else: 0
    start = clamp(start, 0, stringLength(hayFlat))
    outValue[] = boolValue(findUnits(hayFlat, needleFlat, start, false) >= 0)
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
  if isBytesValue(v):
    let n = bytesLength(v)
    let idx = if raw < 0: n + raw else: raw
    if idx >= 0 and idx < n:
      outValue[] = int32Value(int32(bytesGet(v, idx)))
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

proc formatNumberRadix(x: float64, radix: int): string =
  ## `Number.prototype.toString(radix)` body for radix != 10
  ## (radix already validated; NaN/Infinity format as in JS).
  ## Float arithmetic throughout, so digits past 2^53 are
  ## approximate like `formatJsNumber`'s `$d` fallback.
  if x != x:
    return "NaN"
  if x == Inf:
    return "Infinity"
  if x == -Inf:
    return "-Infinity"
  if x == 0:
    return "0"
  var s = ""
  var ax = x
  if ax < 0:
    s.add('-')
    ax = -ax
  let r = float64(radix)
  var intPart = trunc(ax)
  let fracPart = ax - intPart
  if intPart == 0:
    s.add('0')
  else:
    var digits = ""
    while intPart >= 1:
      let d = int(intPart mod r)
      digits.add(if d < 10: char(ord('0') + d)
        else: char(ord('a') + d - 10))
      intPart = trunc(intPart / r)
    for i in countdown(digits.high, 0):
      s.add(digits[i])
  if fracPart > 0:
    s.add('.')
    var f = fracPart
    var guard = 0
    while f > 0 and guard < 64:
      f *= r
      let d = int(trunc(f))
      s.add(if d < 10: char(ord('0') + d)
        else: char(ord('a') + d - 10))
      f -= float64(d)
      inc guard
  s

proc toStrImpl(p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  discard p
  if argc < 1:
    return 0
  # Number receivers honor an explicit radix; strings and every
  # other receiver ignore extra args (JS semantics).
  if isNumber(args[0]) and argc >= 2 and
      not isEmpty(args[1]) and not isNullOrUndefined(args[1]):
    let rnum = jsToNumberValue(args[1])
    if rnum != rnum or trunc(rnum) < 2 or trunc(rnum) > 36:
      outValue[] = makeJsErrorValue(rt, "RangeError",
        "toString() radix must be between 2 and 36")
      return hostCallThrow
    let radix = int(trunc(rnum))
    if radix != 10:
      outValue[] = hostStringValue(rt,
        formatNumberRadix(asNumber(args[0]), radix))
      return 1
  outValue[] = jsToStringValue(rt, args[0])
  return 1

proc numToFixedImpl(p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  ## `Number.prototype.toFixed(digits)`: round half up on the
  ## magnitude (ties to the larger scaled integer, like JS, so
  ## binary-float artifacts match), digits 0..100, default 0.
  discard p
  if argc < 1 or not isNumber(args[0]):
    return 0
  let x = asNumber(args[0])
  var f = 0
  if argc >= 2 and not isEmpty(args[1]) and not isNullOrUndefined(args[1]):
    let dn = jsToNumberValue(args[1])
    if dn == dn and (dn < 0 or dn > 100):
      outValue[] = makeJsErrorValue(rt, "RangeError",
        "toFixed() digits argument must be between 0 and 100")
      return hostCallThrow
    if dn == dn:
      f = int(trunc(dn))
  var body: string
  if x != x:
    body = "NaN"
  elif x == Inf:
    body = "Infinity"
  elif x == -Inf:
    body = "-Infinity"
  elif abs(x) >= 1e21:
    body = formatJsNumber(x)
  else:
    let scaled = abs(x) * pow(10.0, float64(f))
    var n = floor(scaled + 0.5)
    var digits = ""
    if n == 0:
      digits = "0"
    else:
      while n >= 1:
        let d = int(n mod 10.0)
        digits.add(char(ord('0') + d))
        n = trunc(n / 10.0)
      var rev = ""
      for i in countdown(digits.high, 0):
        rev.add(digits[i])
      digits = rev
    while digits.len < f + 1:
      digits = "0" & digits
    if f > 0:
      body = digits[0 ..< digits.len - f] & "." &
        digits[digits.len - f .. ^1]
    else:
      body = digits
    if x < 0:
      body = "-" & body
  outValue[] = hostStringValue(rt, body)
  1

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

proc makeCallFnProc*(p: ProcessState): HostProcImpl =
  ## `__native_callFn(fn, thisArg, argsArray)` (system module scope):
  ## Function.prototype call/apply dispatch. Throws propagate
  ## verbatim through the host-call throw channel.
  discard p
  result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    if argc < 3 or args == nil or not isCell(args[0]) or
        kindOfCell(args[0]) != cellFunction:
      outValue[] = makeJsErrorValue(rt, "TypeError",
        "value is not a function")
      return hostCallThrow
    var argv: seq[Value] = @[]
    if isArrayValue(args[2]):
      for i in 0 ..< arrayLength(args[2]):
        argv.add(arrayGet(args[2], i))
    discard pushRoot(rt, args[0])
    discard pushRoot(rt, args[1])
    let (res, status) = callJsFunction(rt, args[0], argv, args[1])
    discard popRoot(rt)
    discard popRoot(rt)
    if status == runUncaughtThrow:
      outValue[] = res
      return hostCallThrow
    if not isRunOkOrSuspended(status):
      outValue[] = makeJsErrorValue(rt, "Error",
        "function invocation failed")
      return hostCallThrow
    outValue[] = res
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

# --- Typed array impls and constructors -------------------------------

proc byteListFor(rt: Runtime, src: Value, clamped: bool): string =
  ## Host bytes for a typed-array constructor/`set` source, with
  ## elements converted under the target's wrap/clamp rule.
  proc convert(v: Value): char =
    char(if clamped: toClampedByte(v) else: toUint8Value(v))
  if isBytesValue(src):
    return bytesToString(src)
  if isArrayBufferValue(src):
    let (ok, s) = valueBytes(rt, src)
    return if ok: s else: ""
  if isArrayValue(src):
    result = newString(arrayLength(src))
    for i in 0 ..< arrayLength(src):
      let elem = arrayGet(src, i)
      result[i] = if isEmpty(elem) or isDeleted(elem): '\0'
        else: convert(elem)
    return
  if isStringCellValue(src):
    let units = stringUnitsOf(rt, src)
    result = newString(units.len)
    for i, u in units:
      result[i] = convert(int32Value(u))
    return
  if isObjectValue(src):
    var n = 0
    let lenVal = getProp(rt, src, "length")
    if isNumber(lenVal):
      n = max(0, toIntIndex(lenVal))
    result = newString(n)
    for i in 0 ..< n:
      result[i] = convert(getProp(rt, src, $i))
    return
  ""

proc bytesSubarrayImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil or not isBytesValue(args[0]):
    return 0
  let v = args[0]
  let n = bytesLength(v)
  let lo = if argc > 1 and not (isEmpty(args[1]) or
      isNullOrUndefined(args[1])):
    resolveSliceIndex(toIntIndex(args[1]), n) else: 0
  let hi = if argc > 2 and not (isEmpty(args[2]) or
      isNullOrUndefined(args[2])):
    resolveSliceIndex(toIntIndex(args[2]), n) else: n
  let len = max(0, hi - lo)
  outValue[] = newUint8ArrayValue(rt, bytesBuffer(v),
    bytesByteOffset(v) + lo, len, bytesClamped(v))
  return 1

proc bytesSetImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 2 or args == nil or not isBytesValue(args[0]):
    return 0
  var offset = 0
  if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
    offset = toIntIndex(args[2])
  let data = byteListFor(rt, args[1], bytesClamped(args[0]))
  if offset < 0 or offset + data.len > bytesLength(args[0]):
    return throwJsError(rt, outValue, "RangeError",
      "offset is out of bounds")
  for i in 0 ..< data.len:
    bytesSet(args[0], offset + i, uint8(data[i]))
  outValue[] = undefinedValue()
  return 1

proc bytesToStringImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or args == nil or not isBytesValue(args[0]):
    return 0
  outValue[] = hostStringValue(rt, asString(rt,
    jsToStringValue(rt, args[0])))
  return 1

proc buildTypedArray(rt: Runtime, argsArr: Value, clamped: bool,
    outValue: ptr Value): cint =
  ## `new Uint8Array(...)` / `new Uint8ClampedArray(...)` body over
  ## the packed arguments array from the wrapper.
  let n = if isArrayValue(argsArr): arrayLength(argsArr) else: 0
  if n == 0:
    outValue[] = uint8ArrayFromBytes(rt, nil, 0, clamped)
    return 1
  let first = arrayGet(argsArr, 0)
  if isArrayBufferValue(first):
    let bufLen = arrayBufferLength(first)
    var offset = 0
    if n > 1:
      let offVal = arrayGet(argsArr, 1)
      if not (isEmpty(offVal) or isNullOrUndefined(offVal)):
        offset = toIntIndex(offVal)
    if offset < 0 or offset > bufLen:
      return throwJsError(rt, outValue, "RangeError",
        "byteOffset out of bounds")
    var len = bufLen - offset
    if n > 2:
      let lenVal = arrayGet(argsArr, 2)
      if not (isEmpty(lenVal) or isNullOrUndefined(lenVal)):
        len = toIntIndex(lenVal)
        if len < 0 or offset + len > bufLen:
          return throwJsError(rt, outValue, "RangeError",
            "length out of bounds")
    outValue[] = newUint8ArrayValue(rt, first, offset, len, clamped)
    return 1
  if isNumber(first) or isBool(first):
    let d = jsToNumberValue(first)
    if d != d:
      outValue[] = uint8ArrayFromBytes(rt, nil, 0, clamped)
      return 1
    if d < 0.0:
      return throwJsError(rt, outValue, "RangeError",
        "length cannot be negative")
    if d == Inf or d > 268435456.0:
      return throwJsError(rt, outValue, "RangeError",
        "length too large")
    let len = int(trunc(d))
    let buf = newArrayBufferValue(rt, len)
    discard pushRoot(rt, buf)
    outValue[] = newUint8ArrayValue(rt, buf, 0, len, clamped)
    discard popRoot(rt)
    return 1
  let data = byteListFor(rt, first, clamped)
  outValue[] = bytesValue(rt, data, clamped)
  1

proc makeArrayCtorProc*(p: ProcessState): HostProcImpl =
  ## `__native_newArray(argsArray)`: `new Array(...)` / `Array(...)`
  ## (system module scope).
  discard p
  result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let argsArr = if argc > 0 and args != nil: args[0]
      else: undefinedValue()
    let n = if isArrayValue(argsArr): arrayLength(argsArr) else: 0
    if n == 1 and isNumber(arrayGet(argsArr, 0)):
      let d = asNumber(arrayGet(argsArr, 0))
      if d != d:
        outValue[] = newArrayValue(rt, 0)
        return hostCallHandled
      if d < 0.0 or d > 4294967295.0:
        outValue[] = makeJsErrorValue(rt, "RangeError",
          "Invalid array length")
        return hostCallThrow
      let len = int(trunc(d))
      if len > 268435456:
        outValue[] = makeJsErrorValue(rt, "RangeError",
          "Invalid array length")
        return hostCallThrow
      let arr = newArrayValue(rt, len)
      if len > 0:
        arraySetLength(arr, len)
      outValue[] = arr
      return hostCallHandled
    let arr = newArrayValue(rt, n)
    discard pushRoot(rt, arr)
    for i in 0 ..< n:
      let elem = arrayGet(argsArr, i)
      discard pushRoot(rt, elem)
      arrayPush(arr, elem)
      discard popRoot(rt)
    discard popRoot(rt)
    outValue[] = arr
    hostCallHandled

proc makeTypedArrayProcs*(p: ProcessState): seq[tuple[name: string,
    impl: HostProcImpl]] =
  ## `__native_newUint8Array(argsArray)` and friends for the system
  ## module (declared by the loader, like `__native_callProto`).
  discard p
  result = @[]

  proc mk(clamped: bool): HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      let rt = cast[Runtime](rtPtr)
      let arr = if argc > 0 and args != nil: args[0]
        else: undefinedValue()
      buildTypedArray(rt, arr, clamped, outValue)

  proc bufferProc(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let d = if argc > 0 and args != nil: jsToNumberValue(args[0])
      else: 0.0
    if d != d:
      outValue[] = newArrayBufferValue(rt, 0)
      return hostCallHandled
    if d < 0.0:
      return throwJsError(rt, outValue, "RangeError",
        "length cannot be negative")
    if d == Inf or d > 268435456.0:
      return throwJsError(rt, outValue, "RangeError",
        "length too large")
    outValue[] = newArrayBufferValue(rt, int(trunc(d)))
    hostCallHandled

  result.add(("__native_newUint8Array", mk(false)))
  result.add(("__native_newUint8ClampedArray", mk(true)))
  result.add(("__native_newArrayBuffer", bufferProc))

proc buildRegExp(rt: Runtime, patVal: Value, flagsStr: string,
    outValue: ptr Value): cint =
  ## Validate and mint a RegExp cell from a pattern value (string
  ## cell or convertible) and a flags string.
  let (fok, fbits, fmsg) = parseRegExpFlags(flagsStr)
  let patCell = if isStringCellValue(patVal): patVal
    else: jsToStringValue(rt, patVal)
  let patText = asString(rt, patCell)
  if not fok:
    return throwJsError(rt, outValue, "SyntaxError",
      "Invalid regular expression: /" & patText & "/" & flagsStr &
      ": " & fmsg)
  let flags = rxFlagsFromBits(fbits)
  let (ok, _, msg) = rxProgram(patText, flags)
  if not ok:
    return throwJsError(rt, outValue, "SyntaxError",
      "Invalid regular expression: /" & patText & "/" & flagsStr &
      ": " & msg)
  discard pushRoot(rt, patCell)
  outValue[] = newRegExpValue(rt, patCell, rxFlagsBits(flags))
  discard popRoot(rt)
  hostCallHandled

proc makeRegExpCtorProc*(p: ProcessState): HostProcImpl =
  ## `__native_newRegExp(argsArray)` for the system module:
  ## `new RegExp(pattern[, flags])` / `RegExp(pattern[, flags])`.
  discard p
  result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let argsArr = if argc > 0 and args != nil: args[0]
      else: undefinedValue()
    let n = if isArrayValue(argsArr): arrayLength(argsArr) else: 0
    var source: Value
    var flagsStr = ""
    var flagsGiven = false
    if n > 0:
      source = arrayGet(argsArr, 0)
    else:
      source = undefinedValue()
    if n > 1:
      let fv = arrayGet(argsArr, 1)
      if not (isEmpty(fv) or isUndefined(fv)):
        flagsStr = valueStringArg(rt, fv)
        flagsGiven = true
    if isRegExpValue(source) and not flagsGiven:
      let pat = regexPattern(source)
      discard pushRoot(rt, pat)
      outValue[] = newRegExpValue(rt, pat, uint8(regexFlags(source)))
      discard popRoot(rt)
      return hostCallHandled
    if isRegExpValue(source):
      source = regexPattern(source)
    if isEmpty(source) or isUndefined(source):
      source = hostStringValue(rt, "(?:)")
    buildRegExp(rt, source, flagsStr, outValue)

# --- DataView -----------------------------------------------------------

proc makeDataViewCtorProc*(p: ProcessState): HostProcImpl =
  ## `__native_newDataView(argsArray)`: `new DataView(buffer[,
  ## byteOffset[, byteLength]])` over an ArrayBuffer or typed array.
  discard p
  result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint =
    let rt = cast[Runtime](rtPtr)
    let argsArr = if argc > 0 and args != nil: args[0]
      else: undefinedValue()
    let n = if isArrayValue(argsArr): arrayLength(argsArr) else: 0
    if n < 1:
      return throwJsError(rt, outValue, "TypeError",
        "First argument to DataView constructor must be an ArrayBuffer")
    let first = arrayGet(argsArr, 0)
    var buffer: Value
    var baseOffset = 0
    var avail = 0
    if isArrayBufferValue(first):
      buffer = first
      avail = arrayBufferLength(first)
    elif isBytesValue(first):
      buffer = bytesBuffer(first)
      baseOffset = bytesByteOffset(first)
      avail = bytesLength(first)
    else:
      return throwJsError(rt, outValue, "TypeError",
        "First argument to DataView constructor must be an ArrayBuffer")
    var rel = 0
    if n > 1:
      let ov = arrayGet(argsArr, 1)
      if not (isEmpty(ov) or isNullOrUndefined(ov)):
        rel = toIntIndex(ov)
    if rel < 0 or rel > avail:
      return throwJsError(rt, outValue, "RangeError",
        "byteOffset out of bounds")
    var len = avail - rel
    if n > 2:
      let lv = arrayGet(argsArr, 2)
      if not (isEmpty(lv) or isNullOrUndefined(lv)):
        len = toIntIndex(lv)
        if len < 0 or rel + len > avail:
          return throwJsError(rt, outValue, "RangeError",
            "byteLength out of bounds")
    discard pushRoot(rt, buffer)
    outValue[] = newDataViewValue(rt, buffer, baseOffset + rel, len)
    discard popRoot(rt)
    hostCallHandled

proc dvView(rt: Runtime, dv: Value): Value =
  ## Fresh typed array view over the DataView region for byte ops.
  newUint8ArrayValue(rt, dataviewBuffer(dv), dataviewByteOffset(dv),
    dataviewByteLength(dv))

proc dvAssemble(view: Value, off: int, size: int, le: bool): uint64 =
  for i in 0 ..< size:
    let b = uint64(bytesGet(view, off + i))
    if le:
      result = result or (b shl (8 * i))
    else:
      result = (result shl 8) or b

proc dvDisassemble(view: Value, off: int, size: int, le: bool,
    u: uint64) =
  for i in 0 ..< size:
    let shift = if le: 8 * i else: 8 * (size - 1 - i)
    bytesSet(view, off + i, uint8((u shr shift) and 0xFF))

proc dvOffset(args: ptr UncheckedArray[Value], outValue: ptr Value,
    rt: Runtime, dv: Value, size: int): tuple[ok: bool, off: int] =
  let off = toIntIndex(args[1])
  if off < 0 or off + size > dataviewByteLength(dv):
    discard throwJsError(rt, outValue, "RangeError",
      "offset is out of bounds")
    return (false, 0)
  (true, off)

type
  BuiltinImpl* = proc (p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.closure.}

proc dvGetImpl(size: int, signed: bool, isFloat: bool): BuiltinImpl =
  result = proc (p: ProcessState, rt: Runtime,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint {.closure.} =
    discard p
    if argc < 2 or args == nil or not isDataViewValue(args[0]):
      return 0
    let dv = args[0]
    let (ok, off) = dvOffset(args, outValue, rt, dv, size)
    if not ok:
      return hostCallThrow
    let le = argc > 2 and isTruthyValue(args[2])
    let u = dvAssemble(dvView(rt, dv), off, size, le)
    if isFloat:
      if size == 4:
        outValue[] = doubleValue(float64(cast[float32](uint32(u))))
      else:
        outValue[] = doubleValue(cast[float64](u))
    elif signed:
      let bits = int64(u)
      let v = if size < 8 and (u and (1'u64 shl (8 * size - 1))) != 0:
        bits - int64(1'u64 shl (8 * size))
      else:
        bits
      outValue[] = if v >= int64(low(int32)) and v <= int64(high(int32)):
        int32Value(int32(v)) else: doubleValue(float64(v))
    else:
      outValue[] = if u <= uint64(high(int32)):
        int32Value(int32(u)) else: doubleValue(float64(u))
    return 1

proc dvSetImpl(size: int, isFloat: bool): BuiltinImpl =
  result = proc (p: ProcessState, rt: Runtime,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint {.closure.} =
    discard p
    if argc < 3 or args == nil or not isDataViewValue(args[0]):
      return 0
    let dv = args[0]
    let (ok, off) = dvOffset(args, outValue, rt, dv, size)
    if not ok:
      return hostCallThrow
    let le = argc > 3 and isTruthyValue(args[3])
    var u: uint64
    if isFloat:
      let d = jsToNumberValue(args[2])
      u = if size == 4: uint64(cast[uint32](float32(d)))
        else: cast[uint64](d)
    else:
      u = uint64(cast[uint32](jsToInt32Value(args[2])))
      if size == 8:
        u = cast[uint64](int64(jsToInt32Value(args[2])))
    dvDisassemble(dvView(rt, dv), off, size, le, u)
    outValue[] = undefinedValue()
    return 1

# --- Builtin impl registry (thetos) -----------------------------------
# Write-once at startup, read-only afterwards, shared across runs and
# threads without locks. The generic `__native_callProto` dispatcher
# (declared on the system module by the loader) re-enters this table
# for bound-method calls created by `jsGetMethod` fallback.

import thetos/triemap

import ./classlib

# Fixed (name, impl) pairs for the builtin table; built once at
# startup (module-level let), iterated by `buildBuiltinTable` below.
let builtinPairs: array[69, tuple[name: string, impl: BuiltinImpl]] = [
  ("arrPush", arrPushImpl),
  ("arrPop", arrPopImpl),
  ("arrJoin", arrJoinImpl),
  ("arrReverse", arrReverseImpl),
  ("arrShift", arrShiftImpl),
  ("arrUnshift", arrUnshiftImpl),
  ("arrFill", arrFillImpl),
  ("arrSplice", arrSpliceImpl),
  ("arrSort", arrSortImpl),
  ("strCharCodeAt", strCharCodeAtImpl),
  ("strCharAt", strCharAtImpl),
  ("strSubstring", strSubstringImpl),
  ("strSubstr", strSubstrImpl),
  ("strSplit", strSplitImpl),
  ("strUpper", strUpperImpl),
  ("strLower", strLowerImpl),
  ("strTrim", strTrimImpl),
  ("strStartsWith", strStartsWithImpl),
  ("strEndsWith", strEndsWithImpl),
  ("strRepeat", strRepeatImpl),
  ("strReplace", strReplaceImpl),
  ("patRoot", patRootImpl),
  ("patRootArr", patRootArrImpl),
  ("isArray", isArrayImpl),
  ("arrSpread", arrSpreadImpl),
  ("arrConcat", arrConcatImpl),
  ("arrTail", arrTailImpl),
  ("objRest", objRestImpl),
  ("objSpread", objSpreadImpl),
  ("deleteProp", deletePropImpl),
  ("objKeys", objKeysImpl),
  ("jsSlice", jsSliceImpl),
  ("jsConcat", jsConcatImpl),
  ("jsIndexOf", jsIndexOfImpl),
  ("jsLastIndexOf", jsLastIndexOfImpl),
  ("jsIncludes", jsIncludesImpl),
  ("jsAt", jsAtImpl),
  ("len", lenImpl),
  ("strTrimStart", strTrimStartImpl),
  ("strTrimLeft", strTrimLeftImpl),
  ("strTrimEnd", strTrimEndImpl),
  ("strTrimRight", strTrimRightImpl),
  ("strPadStart", strPadStartImpl),
  ("strPadEnd", strPadEndImpl),
  ("toStr", toStrImpl),
  ("numToFixed", numToFixedImpl),
  ("bytesSubarray", bytesSubarrayImpl),
  ("bytesSet", bytesSetImpl),
  ("bytesToString", bytesToStringImpl),
  ("regexTest", regexTestImpl),
  ("regexExec", regexExecImpl),
  ("strMatch", strMatchImpl),
  ("strSearch", strSearchImpl),
  ("dvGetInt8", dvGetImpl(1, true, false)),
  ("dvGetUint8", dvGetImpl(1, false, false)),
  ("dvGetInt16", dvGetImpl(2, true, false)),
  ("dvGetUint16", dvGetImpl(2, false, false)),
  ("dvGetInt32", dvGetImpl(4, true, false)),
  ("dvGetUint32", dvGetImpl(4, false, false)),
  ("dvGetFloat32", dvGetImpl(4, false, true)),
  ("dvGetFloat64", dvGetImpl(8, false, true)),
  ("dvSetInt8", dvSetImpl(1, false)),
  ("dvSetUint8", dvSetImpl(1, false)),
  ("dvSetInt16", dvSetImpl(2, false)),
  ("dvSetUint16", dvSetImpl(2, false)),
  ("dvSetInt32", dvSetImpl(4, false)),
  ("dvSetUint32", dvSetImpl(4, false)),
  ("dvSetFloat32", dvSetImpl(4, true)),
  ("dvSetFloat64", dvSetImpl(8, true))]
proc buildBuiltinTable(): TrieMap[string, BuiltinImpl] =
  result = initTrieMap[string, BuiltinImpl]()
  for (name, impl) in builtinPairs:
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
        # String#toString is identity (handled without the table);
        # Number#toString needs the shared toStr impl (radix).
        if m.impl.len > 0 and
            not (className == "String" and m.impl == "toStr"):
          result = result.put(m.jsName, m.impl)

var arrProtoTable = buildProtoTable("Array")
var strProtoTable = buildProtoTable("String")
var numProtoTable = buildProtoTable("Number")

var dvProtoTable = initTrieMap[string, string]()
for (jsName, implName) in [("getInt8", "dvGetInt8"), ("getUint8", "dvGetUint8"),
    ("getInt16", "dvGetInt16"), ("getUint16", "dvGetUint16"),
    ("getInt32", "dvGetInt32"), ("getUint32", "dvGetUint32"),
    ("getFloat32", "dvGetFloat32"), ("getFloat64", "dvGetFloat64"),
    ("setInt8", "dvSetInt8"), ("setUint8", "dvSetUint8"),
    ("setInt16", "dvSetInt16"), ("setUint16", "dvSetUint16"),
    ("setInt32", "dvSetInt32"), ("setUint32", "dvSetUint32"),
    ("setFloat32", "dvSetFloat32"), ("setFloat64", "dvSetFloat64")]:
  dvProtoTable = dvProtoTable.put(jsName, implName)

var bytesProtoTable = initTrieMap[string, string]()
for (jsName, implName) in [("subarray", "bytesSubarray"),
    ("set", "bytesSet"), ("slice", "jsSlice"), ("fill", "arrFill"),
    ("join", "arrJoin"), ("indexOf", "jsIndexOf"),
    ("lastIndexOf", "jsLastIndexOf"), ("includes", "jsIncludes"),
    ("at", "jsAt"), ("reverse", "arrReverse"), ("sort", "arrSort"),
    ("toString", "bytesToString")]:
  bytesProtoTable = bytesProtoTable.put(jsName, implName)

proc protoImplFor*(v: Value, jsName: string): string =
  ## Prototype impl name for a method access on an array/string
  ## receiver ("" when the type has no such method).
  if isArrayValue(v):
    if arrProtoTable.hasKey(jsName):
      return arrProtoTable[jsName]
  elif isStringCellValue(v):
    if strProtoTable.hasKey(jsName):
      return strProtoTable[jsName]
  elif isNumber(v):
    if numProtoTable.hasKey(jsName):
      return numProtoTable[jsName]
  elif isBytesValue(v):
    if bytesProtoTable.hasKey(jsName):
      return bytesProtoTable[jsName]
  elif isRegExpValue(v):
    if jsName == "test":
      return "regexTest"
    if jsName == "exec":
      return "regexExec"
  elif isDataViewValue(v):
    if dvProtoTable.hasKey(jsName):
      return dvProtoTable[jsName]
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
  if isRunOkOrSuspended(status):
    res
  else:
    emptyValue()

proc unboundMethodCall(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Shared unbound prototype-method entry: dispatch to the builtin
  ## impl with the call's `this` prepended as receiver. An impl
  ## decline (incompatible receiver, e.g. detached call) becomes a
  ## catchable TypeError, matching JS builtin method semantics.
  if ctx == nil or outValue == nil:
    return hostCallUnhandled
  let boxed = cast[HostMethodBox](ctx)
  if boxed == nil or boxed.p == nil:
    return hostCallUnhandled
  let impl = builtinImpl(boxed.implName)
  if impl == nil:
    return hostCallUnhandled
  var argv: seq[Value] = @[thisValue]
  for i in 0 ..< int(argc):
    argv.add(args[i])
  discard pushRoot(rt, thisValue)
  let code = impl(boxed.p, rt,
    cast[ptr UncheckedArray[Value]](addr argv[0]), int32(argv.len),
    outValue)
  discard popRoot(rt)
  if code == 0:
    return throwJsError(rt, outValue, "TypeError",
      boxed.jsName & " called on an incompatible receiver")
  code

proc makeUnboundMethod*(p: ProcessState, rt: Runtime, jsName: string,
    implName: string): Value =
  ## Shared unbound prototype-method cell for `implName` (created
  ## once per run, rooted on the ProcessState): immediate method
  ## calls supply the receiver as `this`; detached calls with an
  ## incompatible `this` throw a TypeError from the trampoline.
  if p == nil or rt == nil:
    return emptyValue()
  if p.unboundMethodCache.hasKey(implName):
    return p.unboundMethodCache[implName]
  let boxed = HostMethodBox(p: p, implName: implName, jsName: jsName)
  p.unboundMethodBoxes.add(boxed)
  result = newHostFunctionValue(rt, cast[pointer](boxed),
    cast[pointer](unboundMethodCall))
  if isEmpty(result):
    return emptyValue()
  p.unboundMethodCache[implName] = result
  rootAsyncValue(p, rt, result)
  fnPropSet(p, rt, result, "name", newStringValueZ(rt, jsName.cstring))
  fnPropSet(p, rt, result, "length", int32Value(0))

proc makeCallMethod*(p: ProcessState, rt: Runtime, fn: Value,
    applyMode: bool): Value =
  ## Mint a Function.prototype call/apply wrapper closure via the
  ## system factory (`__makeCallMethod(fn)` / `__makeApplyMethod(fn)`),
  ## for `jsGetMethod` hits named call/apply on a function value.
  ## Empty on any failure.
  if p == nil or rt == nil or p.sysObject == nil:
    return emptyValue()
  discard p.sysObject(rt, "Math") # ensures the system module compiled
  if isEmpty(p.sysExports):
    return emptyValue()
  let factoryName = if applyMode: "__makeApplyMethod"
    else: "__makeCallMethod"
  let fn2 = getProp(rt, p.sysExports, factoryName)
  if isEmpty(fn2) or not isCell(fn2) or kindOfCell(fn2) != cellFunction:
    return emptyValue()
  discard pushRoot(rt, fn)
  let (res, status) = callJsFunction(rt, fn2, [fn], undefinedValue())
  discard popRoot(rt)
  if isRunOkOrSuspended(status):
    res
  else:
    emptyValue()

proc regexpPropValue*(rt: Runtime, v: Value,
    keyName: string): tuple[found: bool, val: Value] =
  ## RegExp own-property read (source/flags/lastIndex and friends).
  let bits = regexFlags(v)
  case keyName
  of "source": (true, regexPattern(v))
  of "flags": (true, hostStringValue(rt, regExpFlagsString(bits)))
  of "global": (true, boolValue((bits and int(rxFlagGlobal)) != 0))
  of "ignoreCase":
    (true, boolValue((bits and int(rxFlagIgnoreCase)) != 0))
  of "multiline": (true, boolValue((bits and int(rxFlagMultiline)) != 0))
  of "dotAll": (true, boolValue((bits and int(rxFlagDotAll)) != 0))
  of "sticky": (true, boolValue((bits and int(rxFlagSticky)) != 0))
  of "unicode": (true, boolValue((bits and int(rxFlagUnicode)) != 0))
  of "hasIndices":
    (true, boolValue((bits and int(rxFlagHasIndices)) != 0))
  of "lastIndex":
    let n = regexLastIndex(v)
    (true, if n >= int64(low(int32)) and n <= int64(high(int32)):
      int32Value(int32(n)) else: doubleValue(float64(n)))
  else:
    (false, emptyValue())

proc dataviewPropValue*(v: Value,
    keyName: string): tuple[found: bool, val: Value] =
  ## DataView own-property read (buffer/byteOffset/byteLength).
  case keyName
  of "buffer": (true, dataviewBuffer(v))
  of "byteOffset": (true, int32Value(int32(dataviewByteOffset(v))))
  of "byteLength": (true, int32Value(int32(dataviewByteLength(v))))
  else: (false, emptyValue())

proc methodKeyOf(p: ProcessState, rt: Runtime,
    v: Value): tuple[key: KeyId, name: string] =
  ## Cached (KeyId, decoded name) for a method key cell: dynamic-key
  ## dispatch re-interns the same key cell on every call. Bounded
  ## (cleared wholesale at the cap); per-ProcessState, so KeyIds
  ## never outlive their runtime.
  if p != nil and isStringCellValue(v):
    let bits = bitsOf(v)
    if p.methodKeyCache.hasKey(bits):
      return p.methodKeyCache[bits]
    let name = asString(rt, v)
    let key = if name.len == 0:
      internKeyZ(rt, "".cstring)
    else:
      internKey(rt, cast[ptr UncheckedArray[char]](addr name[0]),
        name.len)
    if p.methodKeyCache.len >= 8192:
      p.methodKeyCache.clear()
    p.methodKeyCache[bits] = (key, name)
    return (key, name)
  let name = jsDisplayString(rt, v)
  let key = if name.len == 0:
    internKeyZ(rt, "".cstring)
  else:
    internKey(rt, cast[ptr UncheckedArray[char]](addr name[0]), name.len)
  (key, name)

proc jsGetMethodImpl*(p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  if argc < 2 or args == nil:
    return 0
  let (key, keyName) = methodKeyOf(p, rt, args[1])
  if isNumber(args[0]) or isBool(args[0]):
    # Primitive prototype fallback (Number/Boolean members):
    # bound builtin methods, undefined for anything else.
    let implName = if isNumber(args[0]):
        protoImplFor(args[0], keyName)
      elif keyName == "toString": "toStr"
      else: ""
    if implName.len > 0:
      let bound = makeUnboundMethod(p, rt, keyName, implName)
      if not isEmpty(bound):
        outValue[] = bound
        return 1
    outValue[] = undefinedValue()
    return 1
  if not isCell(args[0]):
    return 0
  if kindOfCell(args[0]) == cellObject:
    let found = objectLookup(rt, args[0], key)
    outValue[] = if found.found: found.value else: undefinedValue()
    return 1
  if kindOfCell(args[0]) == cellFunction:
    if keyName == "prototype":
      outValue[] = if p != nil:
        fnPrototype(p, rt, args[0], true) else: undefinedValue()
      return 1
    if p != nil:
      let (found, v) = fnPropGet(p, args[0], keyName)
      if found:
        outValue[] = v
        return 1
      if keyName in ["call", "apply"]:
        let bound = makeCallMethod(p, rt, args[0],
          keyName == "apply")
        if not isEmpty(bound):
          outValue[] = bound
          return 1
    outValue[] = undefinedValue()
    return 1
  if kindOfCell(args[0]) == cellArray:
    if keyName == "length":
      outValue[] = int32Value(int32(arrayLength(args[0])))
      return 1
    let idx = parseIndexKey(keyName)
    if idx >= 0 and idx < arrayLength(args[0]):
      let v = arrayGet(args[0], idx)
      outValue[] = if isEmpty(v) or isDeleted(v): undefinedValue() else: v
      return 1
    let pArr = p
    if pArr != nil:
      let (foundExp, expVal) = arrPropGet(pArr, args[0], keyName)
      if foundExp:
        outValue[] = expVal
        return 1
    let implName = protoImplFor(args[0], keyName)
    if implName.len > 0:
      let bound = makeUnboundMethod(p, rt, keyName, implName)
      if not isEmpty(bound):
        outValue[] = bound
        return 1
    outValue[] = undefinedValue()
    return 1
  if kindOfCell(args[0]) == cellString:
    if keyName == "length":
      outValue[] = int32Value(int32(stringLength(args[0])))
      return 1
    let idx = parseIndexKey(keyName)
    if idx >= 0 and idx < stringLength(args[0]):
      outValue[] = stringCharAt(rt, args[0], int64(idx))
      return 1
    let implName = protoImplFor(args[0], keyName)
    if implName.len > 0:
      let bound = makeUnboundMethod(p, rt, keyName, implName)
      if not isEmpty(bound):
        outValue[] = bound
        return 1
    outValue[] = undefinedValue()
    return 1
  if kindOfCell(args[0]) == cellUint8Array:
    if keyName == "length":
      outValue[] = int32Value(int32(bytesLength(args[0])))
      return 1
    if keyName == "byteLength":
      outValue[] = int32Value(int32(bytesLength(args[0])))
      return 1
    if keyName == "byteOffset":
      outValue[] = int32Value(int32(bytesByteOffset(args[0])))
      return 1
    if keyName == "buffer":
      outValue[] = bytesBuffer(args[0])
      return 1
    let idx = parseIndexKey(keyName)
    if idx >= 0 and idx < bytesLength(args[0]):
      outValue[] = int32Value(int32(bytesGet(args[0], idx)))
      return 1
    let implName = protoImplFor(args[0], keyName)
    if implName.len > 0:
      let bound = makeUnboundMethod(p, rt, keyName, implName)
      if not isEmpty(bound):
        outValue[] = bound
        return 1
    outValue[] = undefinedValue()
    return 1
  if kindOfCell(args[0]) == cellArrayBuffer:
    if keyName == "byteLength":
      outValue[] = int32Value(int32(arrayBufferLength(args[0])))
      return 1
    outValue[] = undefinedValue()
    return 1
  if kindOfCell(args[0]) == cellDataView:
    let (foundDv, dvVal) = dataviewPropValue(args[0], keyName)
    if foundDv:
      outValue[] = dvVal
      return 1
    let implName = protoImplFor(args[0], keyName)
    if implName.len > 0:
      let bound = makeUnboundMethod(p, rt, keyName, implName)
      if not isEmpty(bound):
        outValue[] = bound
        return 1
    outValue[] = undefinedValue()
    return 1
  if kindOfCell(args[0]) == cellRegExp:
    let (foundRx, rxVal) = regexpPropValue(rt, args[0], keyName)
    if foundRx:
      outValue[] = rxVal
      return 1
    let implName = protoImplFor(args[0], keyName)
    if implName.len > 0:
      let bound = makeUnboundMethod(p, rt, keyName, implName)
      if not isEmpty(bound):
        outValue[] = bound
        return 1
    outValue[] = undefinedValue()
    return 1
  return 0

proc makeJsGetMethodProc*(p: ProcessState): HostProcImpl =
  ## Registered `jsGetMethod` host proc (int32-id calls from compiled
  ## code); the adapter hook case remains as the name-dispatch
  ## fallback and shares this impl.
  result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    jsGetMethodImpl(p, cast[Runtime](rtPtr), args, argc, outValue)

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
