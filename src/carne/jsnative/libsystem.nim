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

import std/[algorithm, math, random, strutils, tables, times]

import pkg/openparser/json as ojson
import ../private/bigints

import vancode/abi/value
import vancode/abi/types
import vancode/abi/instr
from vancode/frontend/symbols import HostProcImpl, paramDef, ttyAny,
  ttyFloat, ttyString
import vancode/ffi/client

import ./hostapi
import ./promises as jsPromises
import ./unicoderanges
import ../bridge
import pkg/openparser/regex/[parser, compiler, vm]

proc implsysJsonParse*(ctx: Runtime, exception: ptr Value, s: string): Value =
  try:
    jsonNodeToValue(ctx, ojson.fromJson(s))
  except CatchableError as e:
    return throwError(ctx, "JSON.parse: " & e.msg, exception,
      "SyntaxError")

proc escapeJsonLoneSurrogates(s: string): string =
  ## Rewrites CESU-8 lone-surrogate sequences (ED A0..ED BF ..) in
  ## serialized JSON to `\uXXXX` escapes, matching JS
  ## JSON.stringify. Valid UTF-8 never contains those sequences.
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '\xED' and i + 2 < s.len and
        s[i + 1] >= '\xA0' and s[i + 1] <= '\xBF' and
        s[i + 2] >= '\x80' and s[i + 2] <= '\xBF':
      let cp = ((ord(s[i]) and 0x0F) shl 12) or
        ((ord(s[i + 1]) and 0x3F) shl 6) or (ord(s[i + 2]) and 0x3F)
      result.add("\\u")
      for shift in [12, 8, 4, 0]:
        result.add("0123456789abcdef"[(cp shr shift) and 0xF])
      i += 3
    else:
      result.add(s[i])
      inc i

proc implsysJsonStringify*(ctx: Runtime, exception: ptr Value, v: Value): Value =
  if isBigIntValue(ctx, v):
    return throwError(ctx,
      "JSON.stringify: Do not know how to serialize a BigInt", exception,
      "TypeError")
  var stack: seq[uint64] = @[]
  try:
    let node = valueToJsonNode(ctx, v, stack, 0, exception)
    if not isEmpty(exception[]):
      undefinedValue()
    elif node == nil:
      undefinedValue()
    else:
      hostStringValue(ctx,
        escapeJsonLoneSurrogates(ojson.toJson(node)))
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
  let entries = propertyEntries(ctx, o, true, exception)
  if not isEmpty(exception[]):
    return undefinedValue()
  let arr = newArrayValue(ctx, entries.len)
  discard pushRoot(ctx, arr)
  for entry in entries:
    arrayPush(arr, entry[1])
  discard popRoot(ctx)
  arr

proc implsysObjEntries*(ctx: Runtime, exception: ptr Value, o: Value): Value =
  let entries = propertyEntries(ctx, o, true, exception)
  if not isEmpty(exception[]):
    return undefinedValue()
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

proc implsysObjAssign*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, target: Value, srcs: Value): Value =
  ## Object.assign with [[Set]] semantics: object targets ride the
  ## core accessor slots, array targets the element/expando side
  ## tables (accessor setters intercept there too).
  if not isObjectValue(target) and not isArrayValue(target):
    return throwError(ctx,
      "Object.assign target must be an object", exception,
      "TypeError")
  if isArrayValue(srcs):
    for i in 0 ..< arrayLength(srcs):
      let src = arrayGet(srcs, i)
      if isEmpty(src) or isNullOrUndefined(src):
        continue
      for entry in propertyEntries(ctx, src, true, exception):
        discard pushRoot(ctx, entry[1])
        if isArrayValue(target):
          if p != nil:
            let aacc = arrAccessorGet(p, target, entry[0])
            if aacc.found:
              if isUndefined(aacc.set) or isEmpty(aacc.set):
                discard popRoot(ctx)
                continue
              let (res, st) = callFunction(ctx, aacc.set, [entry[1]],
                target)
              discard popRoot(ctx)
              if st == runUncaughtThrow:
                let e = new(HostThrow)
                e.value = res
                raise e
              continue
          let aidx = parseIndexKey(entry[0])
          if aidx >= 0:
            if aidx >= arrayLength(target):
              arraySetLength(target, aidx + 1)
            arraySet(target, aidx, entry[1])
          elif p != nil:
            arrPropSet(p, ctx, target, entry[0], entry[1])
          discard popRoot(ctx)
          continue
        # [[Set]] semantics: a target accessor setter intercepts.
        let tacc = objectLookupAccessor(ctx, target,
          internKeyZ(ctx, entry[0].cstring))
        if tacc.code == 2:
          if isUndefined(tacc.set) or isEmpty(tacc.set):
            discard popRoot(ctx)
            continue
          let (res, st) = callFunction(ctx, tacc.set, [entry[1]], target)
          discard popRoot(ctx)
          if st == runUncaughtThrow:
            let e = new(HostThrow)
            e.value = res
            raise e
          continue
        let lk = objectLookupSlotKind(ctx, target,
          internKeyZ(ctx, entry[0].cstring))
        if lk >= 0 and (lk and 1) == 0 and (lk and 4) != 0:
          discard popRoot(ctx)
          continue
        setPropValue(ctx, target, entry[0], entry[1])
        discard popRoot(ctx)
      # Entries collected before a throwing source getter were
      # already copied above (JS partial-assign order); now surface
      # the throw instead of processing further sources.
      if not isEmpty(exception[]):
        return undefinedValue()
  target

proc implsysObjHasOwn*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, o: Value, k: Value): Value =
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
    if p != nil:
      let aacc = arrAccessorGet(p, o, key)
      if aacc.found:
        return boolValue(true)
      let (foundExp, _) = arrPropGet(p, o, key)
      if foundExp:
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

proc descHasField(ctx: Runtime, d: Value, name: string): bool =
  ## Whether descriptor object `d` carries an own field `name`.
  objectOffsetOfKey(ctx, d, internKeyZ(ctx, name.cstring)) >= 0

proc implSysObjDefineProperty*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, o: Value, k: Value, d: Value): Value =
  ## Object.defineProperty: accessor and data descriptors over the
  ## core accessor slots (objects) or the function/array-cell side
  ## tables (functions and arrays, `p` required there). Attributes
  ## ride the shape kind bits
  ## (hidden/non-writable/non-configurable) and are enforced on
  ## objects: non-writable data writes drop, non-configurable
  ## redefinitions throw, sealed objects reject new properties.
  ## Deviations (documented): descriptor fields inherited from the
  ## descriptor's prototype are not seen, function/array-cell
  ## targets ignore enumerable/writable/configurable (cell props
  ## have no attribute storage in this engine; array `length`
  ## always reports writable and stays settable), and
  ## non-configurable rules use SameValue bit equality for
  ## values/get/set.
  let isFnTarget = isCell(o) and kindOfCell(o) == cellFunction
  let isArrTarget = isArrayValue(o)
  if not isObjectValue(o) and not isFnTarget and not isArrTarget:
    return throwError(ctx,
      "Object.defineProperty called on non-object", exception,
      "TypeError")
  if (isFnTarget or isArrTarget) and p == nil:
    return throwError(ctx,
      "Object.defineProperty called on non-object", exception,
      "TypeError")
  if not isObjectValue(d):
    return throwError(ctx,
      "Property descriptor must be an object", exception, "TypeError")
  let key = jsDisplayString(ctx, k)
  let kk = internKeyZ(ctx, key.cstring)
  let hasGet = descHasField(ctx, d, "get")
  let hasSet = descHasField(ctx, d, "set")
  let hasValue = descHasField(ctx, d, "value")
  let hasWritable = descHasField(ctx, d, "writable")
  let hasEnum = descHasField(ctx, d, "enumerable")
  if (hasGet or hasSet) and (hasValue or hasWritable):
    return throwError(ctx,
      "Invalid property descriptor. Cannot both specify accessors " &
      "and a value or writable attribute", exception, "TypeError")
  if isFnTarget:
    let accBefore = fnAccessorGet(p, o, key)
    let dataBefore = fnPropGet(p, o, key)
    let existedFn = accBefore.found or dataBefore.found
    if hasGet or hasSet:
      var getter = if hasGet: getProp(ctx, d, "get")
        else: undefinedValue()
      var setter = if hasSet: getProp(ctx, d, "set")
        else: undefinedValue()
      if hasGet and not isUndefined(getter) and
          not (isCell(getter) and kindOfCell(getter) == cellFunction):
        return throwError(ctx, "Getter must be a function", exception,
          "TypeError")
      if hasSet and not isUndefined(setter) and
          not (isCell(setter) and kindOfCell(setter) == cellFunction):
        return throwError(ctx, "Setter must be a function", exception,
          "TypeError")
      if accBefore.found:
        if not hasGet:
          getter = accBefore.get
        if not hasSet:
          setter = accBefore.set
      fnAccessorSet(p, ctx, o, key, getter, setter)
      if dataBefore.found:
        discard fnPropClear(p, o, key)
    else:
      if (hasValue or hasWritable) and accBefore.found:
        discard fnAccessorClear(p, o, key)
      if hasValue:
        fnPropSet(p, ctx, o, key, getProp(ctx, d, "value"))
      elif not existedFn:
        fnPropSet(p, ctx, o, key, undefinedValue())
    return o
  if isArrTarget:
    if key == "length":
      if hasGet or hasSet:
        return throwError(ctx, "Cannot redefine property: length",
          exception, "TypeError")
      if hasValue:
        let num = jsToNumberValue(getProp(ctx, d, "value"))
        if num != num or num < 0.0 or num > 4294967295.0 or
            num != trunc(num):
          return throwError(ctx, "Invalid array length", exception,
            "RangeError")
        arraySetLength(o, int(num))
      return o
    let aidx = parseIndexKey(key)
    let accBefore = arrAccessorGet(p, o, key)
    var wasAcc = accBefore.found
    let elemExisted = aidx >= 0 and aidx < arrayLength(o) and
      not isEmpty(arrayGet(o, aidx)) and
      not isDeleted(arrayGet(o, aidx))
    let expBefore = if aidx < 0: arrPropGet(p, o, key).found else: false
    let existedArr = wasAcc or elemExisted or expBefore
    if hasGet or hasSet:
      var getter = if hasGet: getProp(ctx, d, "get")
        else: undefinedValue()
      var setter = if hasSet: getProp(ctx, d, "set")
        else: undefinedValue()
      if hasGet and not isUndefined(getter) and
          not (isCell(getter) and kindOfCell(getter) == cellFunction):
        return throwError(ctx, "Getter must be a function", exception,
          "TypeError")
      if hasSet and not isUndefined(setter) and
          not (isCell(setter) and kindOfCell(setter) == cellFunction):
        return throwError(ctx, "Setter must be a function", exception,
          "TypeError")
      if wasAcc:
        if not hasGet:
          getter = accBefore.get
        if not hasSet:
          setter = accBefore.set
      arrAccessorSet(p, ctx, o, key, getter, setter)
      if aidx >= 0:
        discard arrPropClear(p, o, key)
        if aidx >= arrayLength(o):
          arraySetLength(o, aidx + 1)
        # The element slot becomes a hole behind the accessor, so
        # enumeration/descriptor element reads stay consistent.
        arraySet(o, aidx, emptyValue())
      else:
        discard arrPropClear(p, o, key)
      return o
    if (hasValue or hasWritable) and wasAcc:
      discard arrAccessorClear(p, o, key)
      wasAcc = false
    if aidx >= 0:
      if hasValue:
        if aidx >= arrayLength(o):
          arraySetLength(o, aidx + 1)
        arraySet(o, aidx, getProp(ctx, d, "value"))
      elif not existedArr:
        if aidx >= arrayLength(o):
          arraySetLength(o, aidx + 1)
        arraySet(o, aidx, undefinedValue())
      elif not wasAcc and accBefore.found:
        # Accessor converted to data without a value: undefined.
        arraySet(o, aidx, undefinedValue())
    else:
      if hasValue:
        arrPropSet(p, ctx, o, key, getProp(ctx, d, "value"))
      elif not existedArr:
        arrPropSet(p, ctx, o, key, undefinedValue())
    return o
  let ownBefore = objectAccessorOwn(ctx, o, kk)
  let existed = ownBefore.code != 0
  let offBefore = objectOffsetOfKey(ctx, o, kk)
  let kindBefore = if offBefore >= 0:
    shapeSlotKind(ctx, objectShapeId(o), offBefore) else: 0
  let wasAccessor = ownBefore.code == 2
  let wasWritable = (kindBefore and 4) == 0
  let wasConfigurable = (kindBefore and 8) == 0
  let hasConfigurable = descHasField(ctx, d, "configurable")
  proc redefineErr(): Value =
    throwError(ctx, "Cannot redefine property: " & key, exception,
      "TypeError")
  if not existed and objectIsSealed(ctx, o):
    return throwError(ctx,
      "Cannot define property " & key & ", object is not extensible",
      exception, "TypeError")
  if existed and not wasConfigurable:
    if hasEnum and isTruthyValue(getProp(ctx, d, "enumerable")) !=
        ((kindBefore and 2) == 0):
      return redefineErr()
    if hasConfigurable and
        isTruthyValue(getProp(ctx, d, "configurable")):
      return redefineErr()
    if wasAccessor:
      if hasValue or hasWritable:
        return redefineErr()
      if hasGet and bitsOf(getProp(ctx, d, "get")) !=
          bitsOf(ownBefore.get):
        return redefineErr()
      if hasSet and bitsOf(getProp(ctx, d, "set")) !=
          bitsOf(ownBefore.set):
        return redefineErr()
    else:
      if hasGet or hasSet:
        return redefineErr()
      if not wasWritable:
        if hasWritable and isTruthyValue(getProp(ctx, d, "writable")):
          return redefineErr()
        if hasValue:
          let cur = objectLookupOwn(ctx, o, kk)
          let nv = getProp(ctx, d, "value")
          if bitsOf(nv) != bitsOf(
              if cur.found: cur.value else: undefinedValue()):
            return redefineErr()
  if hasGet or hasSet:
    var getter = if hasGet: getProp(ctx, d, "get")
      else: undefinedValue()
    var setter = if hasSet: getProp(ctx, d, "set")
      else: undefinedValue()
    if hasGet and not isUndefined(getter) and
        not (isCell(getter) and kindOfCell(getter) == cellFunction):
      return throwError(ctx, "Getter must be a function", exception,
        "TypeError")
    if hasSet and not isUndefined(setter) and
        not (isCell(setter) and kindOfCell(setter) == cellFunction):
      return throwError(ctx, "Setter must be a function", exception,
        "TypeError")
    if ownBefore.code == 2:
      # Redefinition: an absent field keeps the previous side; a
      # present-but-undefined field clears it (core semantics).
      if not hasGet:
        getter = ownBefore.get
      if not hasSet:
        setter = ownBefore.set
    discard objectDefineAccessor(ctx, o, kk, getter, setter)
  else:
    if (hasValue or hasWritable) and ownBefore.code == 2:
      discard objectClearAccessor(ctx, o, kk)
    if hasValue:
      discard objectAddProperty(ctx, o, kk, getProp(ctx, d, "value"))
    elif not existed:
      discard objectAddProperty(ctx, o, kk, undefinedValue())
  # Final attributes into the kind byte (bit 0 preserved from the
  # post-define state; absent fields keep current values on
  # existing props and default false on new props).
  let ownNow = objectAccessorOwn(ctx, o, kk)
  let offNow = objectOffsetOfKey(ctx, o, kk)
  if offNow >= 0:
    var writableF = wasWritable
    if hasWritable:
      writableF = isTruthyValue(getProp(ctx, d, "writable"))
    var configurableF = wasConfigurable
    if hasConfigurable:
      configurableF = isTruthyValue(getProp(ctx, d, "configurable"))
    var enumerableF = (kindBefore and 2) == 0
    if hasEnum:
      enumerableF = isTruthyValue(getProp(ctx, d, "enumerable"))
    if not existed:
      if not hasWritable: writableF = false
      if not hasConfigurable: configurableF = false
      if not hasEnum: enumerableF = false
    let kindNow = shapeSlotKind(ctx, objectShapeId(o), offNow)
    var finalKind = kindNow and 1
    if not enumerableF: finalKind = finalKind or 2
    if ownNow.code != 2 and not writableF: finalKind = finalKind or 4
    if not configurableF: finalKind = finalKind or 8
    discard objectSetSlotKind(ctx, o, kk, int(finalKind))
  o

proc implSysObjGetOwnPropertyDescriptor*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, o: Value, k: Value): Value =
  ## Object.getOwnPropertyDescriptor: a fresh descriptor object for
  ## own properties (accessor or data), undefined when absent.
  ## Attributes read from the shape kind bits (function/array-cell
  ## targets report the documented defaults instead).
  if isCell(o) and kindOfCell(o) == cellFunction and p != nil:
    let fkey = jsDisplayString(ctx, k)
    let acc = fnAccessorGet(p, o, fkey)
    let desc = newObjectValue(ctx)
    discard pushRoot(ctx, desc)
    if acc.found:
      setProp(ctx, desc, "get", acc.get)
      setProp(ctx, desc, "set", acc.set)
    else:
      let found = fnPropGet(p, o, fkey)
      if not found.found:
        discard popRoot(ctx)
        return undefinedValue()
      setProp(ctx, desc, "value", found.v)
      setProp(ctx, desc, "writable", boolValue(true))
    setProp(ctx, desc, "enumerable", boolValue(false))
    setProp(ctx, desc, "configurable", boolValue(false))
    discard popRoot(ctx)
    return desc
  if isArrayValue(o):
    # Array-cell attributes are not tracked (see defineProperty):
    # data props report the literal/assignment defaults, accessor
    # props the defineProperty defaults (mirroring the function
    # branch), length its fixed attributes.
    let akey = jsDisplayString(ctx, k)
    let desc = newObjectValue(ctx)
    discard pushRoot(ctx, desc)
    if akey == "length":
      setProp(ctx, desc, "value",
        int32Value(int32(arrayLength(o))))
      setProp(ctx, desc, "writable", boolValue(true))
      setProp(ctx, desc, "enumerable", boolValue(false))
      setProp(ctx, desc, "configurable", boolValue(false))
      discard popRoot(ctx)
      return desc
    if p != nil:
      let acc = arrAccessorGet(p, o, akey)
      if acc.found:
        setProp(ctx, desc, "get", acc.get)
        setProp(ctx, desc, "set", acc.set)
        setProp(ctx, desc, "enumerable", boolValue(false))
        setProp(ctx, desc, "configurable", boolValue(false))
        discard popRoot(ctx)
        return desc
    let aidx = parseIndexKey(akey)
    if aidx >= 0:
      if aidx < arrayLength(o):
        let v = arrayGet(o, aidx)
        if not isEmpty(v) and not isDeleted(v):
          setProp(ctx, desc, "value", v)
          setProp(ctx, desc, "writable", boolValue(true))
          setProp(ctx, desc, "enumerable", boolValue(true))
          setProp(ctx, desc, "configurable", boolValue(true))
          discard popRoot(ctx)
          return desc
      discard popRoot(ctx)
      return undefinedValue()
    if p != nil:
      let (foundExp, expVal) = arrPropGet(p, o, akey)
      if foundExp:
        setProp(ctx, desc, "value", expVal)
        setProp(ctx, desc, "writable", boolValue(true))
        setProp(ctx, desc, "enumerable", boolValue(true))
        setProp(ctx, desc, "configurable", boolValue(true))
        discard popRoot(ctx)
        return desc
    discard popRoot(ctx)
    return undefinedValue()
  if not isObjectValue(o):
    if isEmpty(o) or isNullOrUndefined(o):
      return throwError(ctx,
        "Object.getOwnPropertyDescriptor called on null or undefined",
        exception, "TypeError")
    return undefinedValue()
  let key = jsDisplayString(ctx, k)
  let kk = internKeyZ(ctx, key.cstring)
  let own = objectAccessorOwn(ctx, o, kk)
  if own.code == 0:
    return undefinedValue()
  let desc = newObjectValue(ctx)
  discard pushRoot(ctx, desc)
  let off = objectOffsetOfKey(ctx, o, kk)
  let kindNow = if off >= 0:
    shapeSlotKind(ctx, objectShapeId(o), off) else: 0
  if own.code == 2:
    setProp(ctx, desc, "get", own.get)
    setProp(ctx, desc, "set", own.set)
  else:
    let found = objectLookupOwn(ctx, o, kk)
    setProp(ctx, desc, "value",
      if found.found: found.value else: undefinedValue())
    setProp(ctx, desc, "writable", boolValue((kindNow and 4) == 0))
  setProp(ctx, desc, "enumerable", boolValue((kindNow and 2) == 0))
  setProp(ctx, desc, "configurable", boolValue((kindNow and 8) == 0))
  discard popRoot(ctx)
  desc

proc implSysParseFloatValue*(rt: Runtime, v: Value): float64 =
  ## `parseFloat(string)` core (shared by the __sys host proc and
  ## the global cell): longest valid numeric prefix, NaN if none.
  let s = valueStringArg(rt, v).strip()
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
    return 0.0 / 0.0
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
    parseFloat(s[0 ..< i])
  except CatchableError:
    0.0 / 0.0

proc implSysParseIntValue*(rt: Runtime, v: Value, radixV: Value): float64 =
  ## `parseInt(string[, radix])` core (see implSysParseFloatValue).
  let s = valueStringArg(rt, v).strip()
  var i = 0
  var sign = 1.0
  if i < s.len and s[i] in {'+', '-'}:
    if s[i] == '-': sign = -1.0
    inc i
  var radix = if not (isEmpty(radixV) or isNull(radixV) or
      isUndefined(radixV)):
    toIntIndex(radixV) else: 0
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
    return 0.0 / 0.0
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
  if any: sign * value else: 0.0 / 0.0

proc uriUnreserved(cp: uint32, component: bool): bool =
  ## JS `encodeURI[Component]` never-escaped set (ASCII only).
  if cp >= 0x80'u32:
    return false
  let c = char(cp)
  if c in {'A'..'Z', 'a'..'z', '0'..'9'}:
    return true
  if component:
    c in {'-', '_', '.', '!', '~', '*', '\'', '(', ')'}
  else:
    c in {'-', '_', '.', '!', '~', '*', '\'', '(', ')',
      ';', '/', '?', ':', '@', '&', '=', '+', '$', ',', '#'}

proc implSysUriEncode*(ctx: Runtime, exception: ptr Value, v: Value,
    component: bool): Value =
  ## `encodeURI`/`encodeURIComponent`: UTF-8 percent-encoding over
  ## UTF-16 units; lone surrogates throw URIError (JS semantics).
  let s = jsToStringValue(ctx, v)
  if not isStringCellValue(s):
    return throwError(ctx, "URI malformed", exception, "URIError")
  let flat = flattenString(ctx, s)
  let n = stringLength(flat)
  let hexd = "0123456789ABCDEF"
  var outStr = ""
  var i = 0
  while i < n:
    let u = uint32(stringUnitAt(flat, i))
    inc i
    var cp = u
    if u >= 0xD800'u32 and u <= 0xDBFF'u32:
      if i >= n:
        return throwError(ctx, "URI malformed", exception, "URIError")
      let u2 = uint32(stringUnitAt(flat, i))
      if u2 < 0xDC00'u32 or u2 > 0xDFFF'u32:
        return throwError(ctx, "URI malformed", exception, "URIError")
      cp = 0x10000'u32 + (((u - 0xD800'u32) shl 10) + (u2 - 0xDC00'u32))
      inc i
    elif u >= 0xDC00'u32 and u <= 0xDFFF'u32:
      return throwError(ctx, "URI malformed", exception, "URIError")
    if uriUnreserved(cp, component):
      outStr.add(char(cp))
    else:
      var buf: array[4, uint8]
      var blen = 0
      if cp < 0x80'u32:
        buf[0] = uint8(cp)
        blen = 1
      elif cp < 0x800'u32:
        buf[0] = uint8(0xC0'u32 or (cp shr 6))
        buf[1] = uint8(0x80'u32 or (cp and 0x3F'u32))
        blen = 2
      elif cp < 0x10000'u32:
        buf[0] = uint8(0xE0'u32 or (cp shr 12))
        buf[1] = uint8(0x80'u32 or ((cp shr 6) and 0x3F'u32))
        buf[2] = uint8(0x80'u32 or (cp and 0x3F'u32))
        blen = 3
      else:
        buf[0] = uint8(0xF0'u32 or (cp shr 18))
        buf[1] = uint8(0x80'u32 or ((cp shr 12) and 0x3F'u32))
        buf[2] = uint8(0x80'u32 or ((cp shr 6) and 0x3F'u32))
        buf[3] = uint8(0x80'u32 or (cp and 0x3F'u32))
        blen = 4
      for k in 0 ..< blen:
        outStr.add('%')
        outStr.add(hexd[int(buf[k] shr 4)])
        outStr.add(hexd[int(buf[k] and 15'u8)])
  hostStringValue(ctx, outStr)

proc uriHexVal(u: int32): int =
  if u >= '0'.ord and u <= '9'.ord:
    u - '0'.ord
  elif u >= 'a'.ord and u <= 'f'.ord:
    u - 'a'.ord + 10
  elif u >= 'A'.ord and u <= 'F'.ord:
    u - 'A'.ord + 10
  else:
    -1

proc implSysUriDecode*(ctx: Runtime, exception: ptr Value, v: Value,
    component: bool): Value =
  ## `decodeURI`/`decodeURIComponent`: strict UTF-8 percent-decoding
  ## (malformed escapes and invalid sequences throw URIError);
  ## `decodeURI` leaves escapes for reserved characters untouched.
  let s = jsToStringValue(ctx, v)
  if not isStringCellValue(s):
    return throwError(ctx, "URI malformed", exception, "URIError")
  let flat = flattenString(ctx, s)
  let n = stringLength(flat)
  var units: seq[uint16] = @[]
  proc malformed(): Value =
    throwError(ctx, "URI malformed", exception, "URIError")
  var i = 0
  while i < n:
    let u = stringUnitAt(flat, i)
    if u != int32('%'):
      units.add(uint16(u))
      inc i
      continue
    # Gather the consecutive %XX byte run, then decode one UTF-8
    # character from its head (the rest is re-examined next round).
    var bytes: seq[uint8] = @[]
    var j = i
    while j < n and stringUnitAt(flat, j) == int32('%'):
      if j + 2 >= n:
        return malformed()
      let h1 = uriHexVal(stringUnitAt(flat, j + 1))
      let h2 = uriHexVal(stringUnitAt(flat, j + 2))
      if h1 < 0 or h2 < 0:
        return malformed()
      bytes.add(uint8((h1 shl 4) or h2))
      j += 3
    let b0 = bytes[0]
    var cp: uint32
    var need: int
    if b0 < 0x80'u8:
      cp = uint32(b0)
      need = 1
    elif b0 >= 0xC2'u8 and b0 <= 0xDF'u8:
      cp = uint32(b0 and 0x1F'u8)
      need = 2
    elif b0 >= 0xE0'u8 and b0 <= 0xEF'u8:
      cp = uint32(b0 and 0x0F'u8)
      need = 3
    elif b0 >= 0xF0'u8 and b0 <= 0xF4'u8:
      cp = uint32(b0 and 0x07'u8)
      need = 4
    else:
      return malformed()
    if bytes.len < need:
      return malformed()
    for k in 1 ..< need:
      if bytes[k] < 0x80'u8 or bytes[k] > 0xBF'u8:
        return malformed()
      cp = (cp shl 6) or uint32(bytes[k] and 0x3F'u8)
    if (need == 2 and cp < 0x80'u32) or
        (need == 3 and cp < 0x800'u32) or
        (need == 4 and cp < 0x10000'u32) or cp > 0x10FFFF'u32 or
        (cp >= 0xD800'u32 and cp <= 0xDFFF'u32):
      return malformed()
    if not component and need == 1 and cp < 0x80'u32 and
        char(cp) in {';', '/', '?', ':', '@', '&', '=', '+', '$',
          ',', '#'}:
      for k in 0 ..< 3:
        units.add(uint16(stringUnitAt(flat, i + k)))
    elif cp < 0x10000'u32:
      units.add(uint16(cp))
    else:
      let c2 = cp - 0x10000'u32
      units.add(uint16(0xD800'u32 + (c2 shr 10)))
      units.add(uint16(0xDC00'u32 + (c2 and 0x3FF'u32)))
    i += need * 3
  if units.len == 0:
    hostStringValue(ctx, "")
  else:
    newStringUtf16(ctx,
      cast[ptr UncheckedArray[uint16]](addr units[0]), units.len)

# --- Date (minimal subset) ---------------------------------------------
# No Date cell kind in the core: instances are plain objects whose
# shape prototype is Date.prototype and which carry a hidden
# timestamp slot. Supported: `Date()` (current-time string),
# `new Date()` / `new Date(ms)`, `Date.now()`, and the prototype
# methods `getTime`/`valueOf`/`toUTCString`/`toString` (the last is
# the UTC format, a deviation from JS locale strings). String
# construction/parsing is not implemented: non-numeric arguments
# produce an invalid date (NaN), matching JS for unparseable input.

proc epochMsNowF(): float64 =
  getTime().toUnixFloat * 1000.0

proc dateTsKey(rt: Runtime): KeyId =
  ## Hidden own-property key holding the epoch-ms timestamp. The
  ## leading \x01 keeps it out of ordinary JS identifier reach; the
  ## slot is hidden-bit marked so enumeration skips it.
  let s = "\x01carneDateMs"
  internKey(rt, cast[ptr UncheckedArray[char]](addr s[0]), s.len)

proc dateTsOf*(rt: Runtime, obj: Value): tuple[found: bool, ms: float64] =
  ## Timestamp carried by a Date-branded object.
  if not isObjectValue(obj):
    return (false, NaN)
  let found = objectLookupOwn(rt, obj, dateTsKey(rt))
  if found.found and isNumber(found.value):
    (true, toNumberValue(found.value))
  else:
    (false, NaN)

proc isDateValue*(rt: Runtime, obj: Value): bool =
  ## Whether `obj` carries a Date timestamp (the `instanceof Date`
  ## brand check; forgery via the hidden key is a known deviation).
  dateTsOf(rt, obj).found

proc errorNameOf*(rt: Runtime, obj: Value): string =
  ## The `name` brand string of an engine error object ("" when
  ## the value carries no string `name` property).
  if not isObjectValue(obj):
    return ""
  let found = objectLookup(rt, obj, internKeyZ(rt, "name".cstring))
  if found.found and isCell(found.value) and
      kindOfCell(found.value) == cellString:
    asString(rt, found.value)
  else:
    ""

proc isErrorInstanceOf*(rt: Runtime, obj: Value, ctorName: string): bool =
  ## `obj instanceof <ErrorFamily>` by brand: the error's `name`
  ## matches, or any family member when ctorName is "Error".
  let nm = errorNameOf(rt, obj)
  if nm.len == 0:
    return false
  nm == ctorName or (ctorName == "Error" and nm in
    ["TypeError", "RangeError", "SyntaxError", "ReferenceError",
     "URIError", "EvalError"])

proc toPrimitiveValue*(rt: Runtime, ex: ptr Value, v: Value,
    preferString: bool): Value =
  ## OrdinaryToPrimitive: for object/function/array cells, call
  ## `valueOf` then `toString` (number hint; reversed for string
  ## hint) until a primitive comes back. Brand shortcuts: BigInt
  ## wrappers stay as-is (callers convert), Dates yield their
  ## timestamp (their valueOf). On throw, `ex` receives the thrown
  ## value (or a TypeError when both methods return objects) and
  ## emptyValue is returned. Non-objects pass through unchanged.
  if not isCell(v):
    return v
  let kind = kindOfCell(v)
  if kind == cellString:
    return v
  if kind notin {cellObject, cellArray, cellFunction}:
    return v
  if isBigIntValue(rt, v):
    return v
  if kind == cellObject and not preferString:
    let (isDate, ts) = dateTsOf(rt, v)
    if isDate:
      return doubleValue(ts)
  let methods = if preferString: ["toString", "valueOf"]
    else: ["valueOf", "toString"]
  if preferString and kind == cellObject:
    # Plain objects have no Object.prototype.toString in their
    # chain here; JS would find it and produce "[object Object]"
    # before ever consulting valueOf. Emulate when toString is
    # absent but valueOf is present (own or inherited).
    let ts = getProp(rt, v, "toString")
    if isEmpty(ts) or isUndefined(ts):
      let vo = getProp(rt, v, "valueOf")
      if isCell(vo) and kindOfCell(vo) == cellFunction:
        return hostStringValue(rt, "[object Object]")
  var foundAny = false
  for mname in methods:
    let m = getProp(rt, v, mname)
    if isEmpty(m) or isUndefined(m):
      continue
    foundAny = true
    if not (isCell(m) and kindOfCell(m) == cellFunction):
      ex[] = makeJsErrorValue(rt, "TypeError", mname & " is not a function")
      return emptyValue()
    let (res, st) = callJsFunction(rt, m, [], v)
    if st == runUncaughtThrow:
      ex[] = res
      return emptyValue()
    if not isRunOk(st):
      continue
    if isCell(res) and kindOfCell(res) in {cellObject, cellArray,
        cellFunction} and not isBigIntValue(rt, res):
      continue
    return res
  if not foundAny:
    # No conversion methods in the chain (plain objects whose
    # prototype carries none here): the observable JS result is
    # the default string conversion (then NaN for numeric use).
    # Genuine both-return-objects cases still TypeError below.
    return jsToStringValue(rt, v)
  ex[] = makeJsErrorValue(rt, "TypeError",
    "Cannot convert object to primitive value")
  emptyValue()

proc setDateTs(rt: Runtime, obj: Value, ms: float64) =
  let key = dateTsKey(rt)
  discard objectAddProperty(rt, obj, key, doubleValue(ms))
  discard objectSetSlotHidden(rt, obj, key, true)

proc dateFloorDiv(a, b: int64): int64 {.inline.} =
  let q = a div b
  if (a mod b != 0) and ((a < 0) != (b < 0)): q - 1 else: q

proc dateDaysFromCivil(y0: int64, m0: int64, d0: int64): int64 =
  ## Days since epoch for a civil date (Hinnant's inverse).
  var y = y0
  if m0 <= 2:
    dec y
  let era = dateFloorDiv(y, 400)
  let yoe = y - era * 400
  let mp = if m0 > 2: m0 - 3 else: m0 + 9
  let doy = (153 * mp + 2) div 5 + d0 - 1
  let doe = yoe * 365 + yoe div 4 - yoe div 100 + doy
  era * 146097 + doe - 719468

proc dateFields(ms: float64):
    tuple[y, mo, d, wd, hh, mi, ss, msec: int64] =
  ## UTC calendar fields for an epoch-ms value (valid range only;
  ## month is 1-based, weekday Sunday=0).
  let t = int64(trunc(ms))
  let days = dateFloorDiv(t, 86400000'i64)
  var rem = t - days * 86400000'i64
  let hh = rem div 3600000'i64
  rem -= hh * 3600000'i64
  let mi = rem div 60000'i64
  rem -= mi * 60000'i64
  let ss = rem div 1000'i64
  let msec = rem - ss * 1000'i64
  # Civil-from-days (Howard Hinnant's algorithm).
  let z = days + 719468'i64
  let era = dateFloorDiv(z, 146097'i64)
  let doe = z - era * 146097'i64
  let yoe = (doe - doe div 1460 + doe div 36524 - doe div 146096) div 365
  var y = yoe + era * 400
  let doy = doe - (365 * yoe + yoe div 4 - yoe div 100)
  let mp = (5 * doy + 2) div 153
  let d = doy - (153 * mp + 2) div 5 + 1
  let m = if mp < 10: mp + 3 else: mp - 9
  if m <= 2:
    inc y
  let wd = ((days mod 7) + 7 + 4) mod 7
  (y, m, d, wd, hh, mi, ss, msec)

proc dateLocalFields(ms: float64):
    tuple[y, mo, d, wd, hh, mi, ss, msec: int64] =
  ## Local calendar fields via std/times conversion (month
  ## 1-based, weekday Sunday=0 after the Monday-based enum fixup).
  let t = int64(trunc(ms))
  let sec = dateFloorDiv(t, 1000'i64)
  let msecPart = t - sec * 1000'i64
  let dt = initTime(sec, msecPart * 1_000_000'i64).local
  (int64(dt.year), int64(int(dt.month)), int64(dt.monthday),
    int64((int(dt.weekday) + 1) mod 7), int64(dt.hour),
    int64(dt.minute), int64(dt.second), msecPart)

proc dateFieldsToMs(f: tuple[y, mo, d, wd, hh, mi, ss, msec: int64]): float64 =
  ## Epoch ms treating the fields as UTC (inverse of dateFields).
  float64(dateDaysFromCivil(f.y, f.mo, f.d)) * 86400000.0 +
    float64((f.hh * 3600 + f.mi * 60 + f.ss) * 1000 + f.msec)

proc localOffsetMs(approxUtcMs: float64): float64 =
  ## Local-ahead-of-UTC offset in ms at the approximate instant.
  dateFieldsToMs(dateLocalFields(approxUtcMs)) - trunc(approxUtcMs)

proc datePad2(v: int64): string =
  if v >= 0 and v < 10: "0" & $v else: $v

proc dateYearStr(y: int64): string =
  ## RFC3339/UTC-string year: zero-padded 4 digits in range,
  ## signed 6 digits outside (JS expanded-year form).
  if y >= 0 and y <= 9999:
    var ys = $y
    while ys.len < 4:
      ys = "0" & ys
    ys
  elif y > 9999:
    var ys = $y
    while ys.len < 6:
      ys = "0" & ys
    "+" & ys
  else:
    var ys = $(-y)
    while ys.len < 6:
      ys = "0" & ys
    "-" & ys

const dateWdNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
const dateMoNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
  "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

proc dateUtcString(ms: float64): string =
  ## `Thu, 01 Jan 1970 00:00:00 GMT` formatting (UTC fields).
  if ms != ms:
    return "Invalid Date"
  let f = dateFields(ms)
  dateWdNames[int(f.wd)] & ", " & datePad2(f.d) & " " &
    dateMoNames[int(f.mo) - 1] & " " & dateYearStr(f.y) & " " &
    datePad2(f.hh) & ":" & datePad2(f.mi) & ":" & datePad2(f.ss) & " GMT"

proc dateIsLeap(y: int64): bool =
  (y mod 4 == 0) and ((y mod 100 != 0) or (y mod 400 == 0))

proc dateDaysInMonth(y: int64, m: int64): int64 =
  case m
  of 1, 3, 5, 7, 8, 10, 12: 31
  of 4, 6, 9, 11: 30
  of 2: (if dateIsLeap(y): 29 else: 28)
  else: 0

proc dateParse(s0: string): float64 =
  ## JS `Date.parse` subset: ISO 8601 forms (date-only is UTC,
  ## date-time without a zone is local) and RFC 1123 GMT strings
  ## (the `toUTCString` format). Result is epoch ms or NaN.
  let s = s0.strip()
  if s.len == 0:
    return NaN
  # RFC 1123: "Thu, 01 Jan 1970 00:00:00 GMT"
  if ',' in s:
    let parts = s.splitWhitespace()
    if parts.len >= 5:
      var yy = 0'i64
      var okY = true
      let ytok = parts[3]
      if ytok.len == 2:
        var v = 0'i64
        for c in ytok:
          if c notin {'0'..'9'}:
            okY = false
            break
          v = v * 10 + int64(ord(c) - ord('0'))
        yy = if v < 50: v + 2000 else: v + 1900
      else:
        var v = 0'i64
        for c in ytok:
          if c notin {'0'..'9'}:
            okY = false
            break
          v = v * 10 + int64(ord(c) - ord('0'))
        yy = v
      var mo = 0'i64
      for i, mn in dateMoNames:
        if parts[2] == mn:
          mo = int64(i + 1)
      var dayTok = parts[1]
      if dayTok.endsWith(","):
        dayTok = dayTok[0 ..< dayTok.len - 1]
      var dd = 0'i64
      var okD = dayTok.len > 0
      for c in dayTok:
        if c notin {'0'..'9'}:
          okD = false
          break
        dd = dd * 10 + int64(ord(c) - ord('0'))
      let tparts = parts[4].split(':')
      var zoneMs = 0.0
      var zoneOk = true
      if parts.len >= 6:
        let z = parts[5]
        if z in ["GMT", "UT", "UTC", "Z"]:
          zoneMs = 0.0
        elif z.len == 5 and z[0] in {'+', '-'}:
          var zh = 0'i64
          var zm2 = 0'i64
          for c in z[1 .. 2]:
            if c notin {'0'..'9'}: zoneOk = false
            zh = zh * 10 + int64(ord(c) - ord('0'))
          for c in z[3 .. 4]:
            if c notin {'0'..'9'}: zoneOk = false
            zm2 = zm2 * 10 + int64(ord(c) - ord('0'))
          zoneMs = float64(zh * 3600000 + zm2 * 60000)
          if z[0] == '-': zoneMs = -zoneMs
        else:
          zoneOk = false
      if okY and okD and mo >= 1 and zoneOk and tparts.len == 3:
        var hh = -1'i64
        var mi = -1'i64
        var ss = -1'i64
        var okT = true
        block:
          var vals: array[3, int64]
          for i in 0 ..< 3:
            var v = 0'i64
            if tparts[i].len == 0:
              okT = false
              break
            for c in tparts[i]:
              if c notin {'0'..'9'}:
                okT = false
                break
              v = v * 10 + int64(ord(c) - ord('0'))
            vals[i] = v
          if okT:
            hh = vals[0]
            mi = vals[1]
            ss = vals[2]
        if okT and dd >= 1 and dd <= dateDaysInMonth(yy, mo) and
            hh <= 23 and mi <= 59 and ss <= 59:
          let days = dateDaysFromCivil(yy, mo, dd)
          return float64(days) * 86400000.0 +
            float64((hh * 3600 + mi * 60 + ss) * 1000) - zoneMs
    return NaN
  # ISO 8601 subset.
  var i = 0
  var ysign = 1'i64
  var yearDigits = 4
  if i < s.len and s[i] in {'+', '-'}:
    if s[i] == '-':
      ysign = -1
    inc i
    yearDigits = 6
  proc readNum(pos: var int, digits: int): int64 =
    ## Exactly `digits` decimal digits at pos (or -1).
    if pos + digits > s.len:
      return -1
    var v = 0'i64
    for k in 0 ..< digits:
      let c = s[pos + k]
      if c notin {'0'..'9'}:
        return -1
      v = v * 10 + int64(ord(c) - ord('0'))
    pos += digits
    v
  let year = readNum(i, yearDigits)
  if year < 0:
    return NaN
  let y = ysign * year
  var mo = 1'i64
  var dd = 1'i64
  var hh = 0'i64
  var mi = 0'i64
  var ss = 0'i64
  var msec = 0'i64
  var hasTime = false
  if i < s.len and s[i] == '-':
    inc i
    mo = readNum(i, 2)
    if mo < 0:
      return NaN
    if i < s.len and s[i] == '-':
      inc i
      dd = readNum(i, 2)
      if dd < 0:
        return NaN
  if i < s.len and s[i] in {'T', 't', ' '}:
    hasTime = true
    inc i
    hh = readNum(i, 2)
    if hh < 0:
      return NaN
    if i < s.len and s[i] == ':':
      inc i
      mi = readNum(i, 2)
      if mi < 0:
        return NaN
      if i < s.len and s[i] == ':':
        inc i
        ss = readNum(i, 2)
        if ss < 0:
          return NaN
        if i < s.len and s[i] == '.':
          inc i
          var frac = ""
          while i < s.len and s[i] in {'0'..'9'}:
            frac.add(s[i])
            inc i
          if frac.len == 0:
            return NaN
          var f3 = frac[0 ..< min(3, frac.len)]
          while f3.len < 3:
            f3.add('0')
          msec = int64(parseInt(f3))
  var zoneMs = 0.0
  var hasZone = false
  var zoneUtc = false
  if i < s.len:
    if s[i] in {'Z', 'z'}:
      hasZone = true
      zoneUtc = true
      inc i
    elif s[i] in {'+', '-'}:
      let zsign = if s[i] == '-': -1.0 else: 1.0
      inc i
      let zh = readNum(i, 2)
      if zh < 0:
        return NaN
      var zm = 0'i64
      if i < s.len and s[i] == ':':
        inc i
        zm = readNum(i, 2)
        if zm < 0:
          return NaN
      elif i + 1 < s.len:
        zm = readNum(i, 2)
        if zm < 0:
          return NaN
      if zh > 23 or zm > 59:
        return NaN
      hasZone = true
      zoneMs = zsign * float64(zh * 3600000 + zm * 60000)
  if i != s.len:
    return NaN
  if mo < 1 or mo > 12 or dd < 1 or dd > dateDaysInMonth(y, mo) or
      mi > 59 or ss > 59:
    return NaN
  var dayAdj = 0'i64
  if hh == 24:
    if mi != 0 or ss != 0 or msec != 0:
      return NaN
    hh = 0
    dayAdj = 1
  elif hh > 23:
    return NaN
  let days = dateDaysFromCivil(y, mo, dd) + dayAdj
  let fieldMs = float64(days) * 86400000.0 +
    float64((hh * 3600 + mi * 60 + ss) * 1000 + msec)
  if fieldMs != fieldMs or fieldMs > 8640000000000000.0 or
      fieldMs < -8640000000000000.0:
    return NaN
  if not hasTime:
    fieldMs
  elif hasZone:
    if zoneUtc: fieldMs else: fieldMs - zoneMs
  else:
    fieldMs - localOffsetMs(fieldMs - localOffsetMs(fieldMs))

proc dateArgMs(rt: Runtime, args: ptr UncheckedArray[Value], argc: int32): float64 =
  ## Construction argument -> epoch ms: no arg = now, number =
  ## truncated/clipped ms, string = Date.parse subset, else NaN.
  if argc < 1 or args == nil:
    return epochMsNowF()
  let v = args[0]
  if isStringCellValue(v):
    return dateParse(asString(rt, v))
  if not isNumber(v):
    return NaN
  let d = toNumberValue(v)
  if d != d or d == Inf or d == -Inf:
    return NaN
  let t = trunc(d)
  if t > 8640000000000000.0: 8640000000000000.0
  elif t < -8640000000000000.0: -8640000000000000.0
  else: t

proc dateCall(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `Date` constructor cell (`ctx` = ProcessState): under
  ## `__jsNew` the `this` instance carries Date.prototype as its
  ## shape prototype; stamp it and return it. A plain call
  ## returns the current date string (JS semantics).
  let ms = dateArgMs(rt, args, argc)
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  var isNew = false
  if p != nil and isObjectValue(thisValue) and not isEmpty(p.dateProto):
    let parent = shapePrototype(rt, objectShapeId(thisValue))
    isNew = bitsOf(parent) == bitsOf(p.dateProto)
  if isNew:
    discard pushRoot(rt, thisValue)
    setDateTs(rt, thisValue, ms)
    discard popRoot(rt)
    outValue[] = thisValue
  else:
    outValue[] = hostStringValue(rt, dateUtcString(ms))
  hostCallHandled

proc dateNowCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  outValue[] = doubleValue(epochMsNowF())
  hostCallHandled

proc dateMethodResult(rt: Runtime, thisValue: Value,
    outValue: ptr Value, wantString: bool): cint =
  let (found, ms) = dateTsOf(rt, thisValue)
  if not found:
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "this is not a Date object")
    return hostCallThrow
  outValue[] = if wantString:
    hostStringValue(rt, dateUtcString(ms))
  else:
    doubleValue(ms)
  hostCallHandled

proc dateGetTimeCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  dateMethodResult(rt, thisValue, outValue, false)

proc dateValueOfCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  dateMethodResult(rt, thisValue, outValue, false)

proc dateUTCStringCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  dateMethodResult(rt, thisValue, outValue, true)

proc dateToStringCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  # Deviation: JS Date#toString is a locale format; the subset
  # reuses the UTC format (the only format guest code here needs).
  dateMethodResult(rt, thisValue, outValue, true)

proc dateParseCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `Date.parse(string)` static.
  let v = if argc > 0 and args != nil: args[0] else: undefinedValue()
  let s = asString(rt, jsToStringValue(rt, v))
  outValue[] = doubleValue(dateParse(s))
  hostCallHandled

proc dateUtcCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `Date.UTC(year, month[, day[, hh[, mi[, ss[, ms]]]]])` static:
  ## fields are truncated, overflow rolls over (JS MakeDay rules),
  ## years 0..99 map to 1900+year. NaN for missing/invalid inputs.
  if argc < 1 or args == nil:
    outValue[] = doubleValue(NaN)
    return hostCallHandled
  var nums: array[7, float64]
  for i in 0 ..< 7:
    nums[i] = if i < int(argc): toNumberValue(args[i]) else: NaN
  if nums[0] != nums[0] or nums[0] == Inf or nums[0] == -Inf:
    outValue[] = doubleValue(NaN)
    return hostCallHandled
  var y = trunc(nums[0])
  if y >= 0 and y <= 99:
    y += 1900.0
  if abs(y) > 276000.0:
    outValue[] = doubleValue(NaN)
    return hostCallHandled
  let moIn = if argc > 1: trunc(nums[1]) else: 0.0
  let dIn = if argc > 2: trunc(nums[2]) else: 1.0
  let hIn = if argc > 3: trunc(nums[3]) else: 0.0
  let miIn = if argc > 4: trunc(nums[4]) else: 0.0
  let sIn = if argc > 5: trunc(nums[5]) else: 0.0
  let msIn = if argc > 6: trunc(nums[6]) else: 0.0
  if moIn != moIn or dIn != dIn or hIn != hIn or miIn != miIn or
      sIn != sIn or msIn != msIn:
    outValue[] = doubleValue(NaN)
    return hostCallHandled
  let totalMonths = int64(y) * 12 + int64(moIn)
  let ny = dateFloorDiv(totalMonths, 12)
  let nm = totalMonths - ny * 12 + 1
  let days = dateDaysFromCivil(ny, nm, 1) + int64(dIn) - 1
  let result = float64(days) * 86400000.0 +
    (hIn * 3600.0 + miIn * 60.0 + sIn) * 1000.0 + msIn
  outValue[] = doubleValue(
    if result != result or result > 8640000000000000.0 or
        result < -8640000000000000.0: NaN
    else: result)
  hostCallHandled

proc dateGetterCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Kind-encoded prototype getter (ctx = int kind): UTC getters
  ## 1..8, local getters 9..16, getTimezoneOffset 17, toISOString
  ## 18, toDateString 19. Invalid dates read NaN (toISOString
  ## throws RangeError instead).
  let (found, ms) = dateTsOf(rt, thisValue)
  if not found:
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "this is not a Date object")
    return hostCallThrow
  let kind = cast[int](ctx)
  if ms != ms:
    if kind == 18:
      outValue[] = makeJsErrorValue(rt, "RangeError",
        "Invalid time value")
      return hostCallThrow
    outValue[] = if kind == 19:
      hostStringValue(rt, "Invalid Date")
    else:
      doubleValue(NaN)
    return hostCallHandled
  if kind >= 1 and kind <= 8:
    let f = dateFields(ms)
    let val = case kind
      of 1: f.y
      of 2: f.mo - 1
      of 3: f.d
      of 4: f.wd
      of 5: f.hh
      of 6: f.mi
      of 7: f.ss
      else: f.msec
    outValue[] = doubleValue(float64(val))
    return hostCallHandled
  if kind >= 9 and kind <= 16:
    let f = dateLocalFields(ms)
    let val = case kind
      of 9: f.y
      of 10: f.mo - 1
      of 11: f.d
      of 12: f.wd
      of 13: f.hh
      of 14: f.mi
      of 15: f.ss
      else: f.msec
    outValue[] = doubleValue(float64(val))
    return hostCallHandled
  case kind
  of 17:
    let localAsUtc = dateFieldsToMs(dateLocalFields(ms))
    outValue[] = doubleValue((trunc(ms) - localAsUtc) / 60000.0)
  of 18:
    let f = dateFields(ms)
    let msecStr = $f.msec
    let msecPad = if msecStr.len >= 3: msecStr
      elif msecStr.len == 2: "0" & msecStr
      else: "00" & msecStr
    outValue[] = hostStringValue(rt,
      dateYearStr(f.y) & "-" & datePad2(f.mo) & "-" & datePad2(f.d) &
      "T" & datePad2(f.hh) & ":" & datePad2(f.mi) & ":" &
      datePad2(f.ss) & "." & msecPad & "Z")
  of 19:
    let f = dateLocalFields(ms)
    outValue[] = hostStringValue(rt,
      dateWdNames[int(f.wd)] & " " & dateMoNames[int(f.mo) - 1] &
      " " & datePad2(f.d) & " " & dateYearStr(f.y))
  else:
    outValue[] = undefinedValue()
  hostCallHandled

proc buildDateSingleton*(p: ProcessState, rt: Runtime): Value =
  ## Build (once per run) and cache the `Date` constructor cell:
  ## a host function cell whose fnPrototype carries the method
  ## cells, plus the `now` static in the fn-prop side table.
  if p == nil or rt == nil:
    return emptyValue()
  if not isEmpty(p.dateCtor):
    return p.dateCtor
  let ctor = newHostFunctionValue(rt, cast[pointer](p),
    cast[pointer](dateCall))
  if isEmpty(ctor):
    return emptyValue()
  discard pushRoot(rt, ctor)
  let proto = fnPrototype(p, rt, ctor, true)
  if isObjectValue(proto):
    for (mname, mfn) in [
        ("getTime", dateGetTimeCell),
        ("valueOf", dateValueOfCell),
        ("toUTCString", dateUTCStringCell),
        ("toString", dateToStringCell)]:
      let cell = newHostFunctionValue(rt, cast[pointer](p),
        cast[pointer](mfn))
      if not isEmpty(cell):
        setProp(rt, proto, mname, cell)
        fnPropSet(p, rt, cell, "name", newStringValueZ(rt, mname.cstring))
        fnPropSet(p, rt, cell, "length", int32Value(0))
  if isObjectValue(proto):
    for (mname, kind) in [
        ("getUTCFullYear", 1), ("getUTCMonth", 2), ("getUTCDate", 3),
        ("getUTCDay", 4), ("getUTCHours", 5), ("getUTCMinutes", 6),
        ("getUTCSeconds", 7), ("getUTCMilliseconds", 8),
        ("getFullYear", 9), ("getMonth", 10), ("getDate", 11),
        ("getDay", 12), ("getHours", 13), ("getMinutes", 14),
        ("getSeconds", 15), ("getMilliseconds", 16),
        ("getTimezoneOffset", 17), ("toISOString", 18),
        ("toDateString", 19)]:
      let cell = newHostFunctionValue(rt, cast[pointer](kind),
        cast[pointer](dateGetterCell))
      if not isEmpty(cell):
        setProp(rt, proto, mname, cell)
        fnPropSet(p, rt, cell, "name", newStringValueZ(rt, mname.cstring))
        fnPropSet(p, rt, cell, "length", int32Value(0))
  for (sname, scell, slen) in [
      ("parse", dateParseCell, 1'i32),
      ("UTC", dateUtcCell, 7'i32)]:
    let cell = newHostFunctionValue(rt, cast[pointer](p),
      cast[pointer](scell))
    if not isEmpty(cell):
      fnPropSet(p, rt, ctor, sname, cell)
      fnPropSet(p, rt, cell, "name", newStringValueZ(rt, sname.cstring))
      fnPropSet(p, rt, cell, "length", int32Value(slen))
  let nowCell = newHostFunctionValue(rt, cast[pointer](p),
    cast[pointer](dateNowCell))
  if not isEmpty(nowCell):
    fnPropSet(p, rt, ctor, "now", nowCell)
    fnPropSet(p, rt, nowCell, "name", newStringValueZ(rt, "now".cstring))
    fnPropSet(p, rt, nowCell, "length", int32Value(0))
  fnPropSet(p, rt, ctor, "name", newStringValueZ(rt, "Date".cstring))
  fnPropSet(p, rt, ctor, "length", int32Value(7))
  discard popRoot(rt)
  rootAsyncValue(p, rt, ctor)
  p.dateCtor = ctor
  p.dateProto = proto
  ctor

# --- Boxed wrappers (Number/String/Boolean singletons) -------------------

proc buildBigIntSingleton*(p: ProcessState, rt: Runtime): Value

proc cellNumIsNaN(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.}
proc cellNumIsFinite(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.}
proc cellNumIsInteger(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.}
proc cellNumIsSafeInteger(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.}

proc primSlotKey(rt: Runtime, tag: string): KeyId =
  ## Hidden own-property key holding a wrapper's primitive value.
  let s = "\x01carnePrim" & tag
  internKey(rt, cast[ptr UncheckedArray[char]](addr s[0]), s.len)

proc primSlotOf(rt: Runtime, obj: Value, tag: string): tuple[found: bool, v: Value] =
  if not isObjectValue(obj):
    return (false, emptyValue())
  let found = objectLookupOwn(rt, obj, primSlotKey(rt, tag))
  if found.found:
    (true, found.value)
  else:
    (false, emptyValue())

proc setPrimSlot(rt: Runtime, obj: Value, tag: string, v: Value) =
  let key = primSlotKey(rt, tag)
  discard objectAddProperty(rt, obj, key, v)
  discard objectSetSlotHidden(rt, obj, key, true)

proc wrapperIsNew(p: ProcessState, rt: Runtime, thisValue: Value,
    proto: Value): bool =
  ## `new Wrapper()` detection (Date pattern): the `__jsNew`
  ## instance carries the singleton prototype as shape prototype.
  if p == nil or not isObjectValue(thisValue) or isEmpty(proto):
    return false
  bitsOf(shapePrototype(rt, objectShapeId(thisValue))) == bitsOf(proto)

proc numberCtorCall(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  var ex = emptyValue()
  let arg0 = if argc > 0 and args != nil: args[0] else: undefinedValue()
  let prim = toPrimitiveValue(rt, addr ex, arg0, false)
  if not isEmpty(ex):
    outValue[] = ex
    return hostCallThrow
  let num = jsToNumberWithBigInt(rt, prim)
  if p != nil and wrapperIsNew(p, rt, thisValue, p.numberProto):
    discard pushRoot(rt, thisValue)
    setPrimSlot(rt, thisValue, "Num", doubleValue(num))
    discard popRoot(rt)
    outValue[] = thisValue
  else:
    outValue[] = doubleValue(num)
  hostCallHandled

proc stringCtorCall(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  var ex = emptyValue()
  let arg0 = if argc > 0 and args != nil: args[0] else: undefinedValue()
  let prim = toPrimitiveValue(rt, addr ex, arg0, true)
  if not isEmpty(ex):
    outValue[] = ex
    return hostCallThrow
  let s = jsToStringValue(rt, prim)
  if p != nil and wrapperIsNew(p, rt, thisValue, p.stringProto):
    discard pushRoot(rt, thisValue)
    setPrimSlot(rt, thisValue, "Str", s)
    discard popRoot(rt)
    outValue[] = thisValue
  else:
    outValue[] = s
  hostCallHandled

proc booleanCtorCall(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  let arg0 = if argc > 0 and args != nil: args[0] else: undefinedValue()
  let b = isTruthyValue(arg0)
  if p != nil and wrapperIsNew(p, rt, thisValue, p.booleanProto):
    discard pushRoot(rt, thisValue)
    setPrimSlot(rt, thisValue, "Bool", boolValue(b))
    discard popRoot(rt)
    outValue[] = thisValue
  else:
    outValue[] = boolValue(b)
  hostCallHandled

proc numberValueOfCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard args
  discard argc
  let (found, v) = primSlotOf(rt, thisValue, "Num")
  outValue[] = if found: v else: emptyValue()
  hostCallHandled

proc numberToStringCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard args
  discard argc
  let (found, v) = primSlotOf(rt, thisValue, "Num")
  outValue[] = if found:
    hostStringValue(rt, formatJsNumber(jsToNumberValue(v)))
  else:
    hostStringValue(rt, "[object Object]")
  hostCallHandled

proc stringValueOfCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard args
  discard argc
  let (found, v) = primSlotOf(rt, thisValue, "Str")
  outValue[] = if found: v else: emptyValue()
  hostCallHandled

proc booleanValueOfCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard args
  discard argc
  let (found, v) = primSlotOf(rt, thisValue, "Bool")
  outValue[] = if found: v else: emptyValue()
  hostCallHandled

proc booleanToStringCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard args
  discard argc
  let (found, v) = primSlotOf(rt, thisValue, "Bool")
  outValue[] = hostStringValue(rt,
    if found and asBool(v): "true" else: "false")
  hostCallHandled

proc parseIntCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  outValue[] = doubleValue(implSysParseIntValue(rt,
    if argc > 0 and args != nil: args[0] else: undefinedValue(),
    if argc > 1 and args != nil: args[1] else: undefinedValue()))
  hostCallHandled

proc parseFloatCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard thisValue
  outValue[] = doubleValue(implSysParseFloatValue(rt,
    if argc > 0 and args != nil: args[0] else: undefinedValue()))
  hostCallHandled

proc buildWrapperSingleton(p: ProcessState, rt: Runtime, name: string,
    ctorFn: pointer, valueOfFn, toStringFn: pointer,
    statics: seq[tuple[sname: string, sfn: pointer, slen: int32]]
    ): tuple[ctor: Value, proto: Value] =
  ## Shared singleton builder (Date shape): ctor cell + prototype
  ## with valueOf/toString, statics as fn-props, name/length set.
  if p == nil or rt == nil:
    return (emptyValue(), emptyValue())
  let ctor = newHostFunctionValue(rt, cast[pointer](p), ctorFn)
  if isEmpty(ctor):
    return (emptyValue(), emptyValue())
  discard pushRoot(rt, ctor)
  let proto = fnPrototype(p, rt, ctor, true)
  if isObjectValue(proto):
    for (mname, mfn) in [("valueOf", valueOfFn), ("toString", toStringFn)]:
      let cell = newHostFunctionValue(rt, cast[pointer](p), mfn)
      if not isEmpty(cell):
        setProp(rt, proto, mname, cell)
        fnPropSet(p, rt, cell, "name", newStringValueZ(rt, mname.cstring))
        fnPropSet(p, rt, cell, "length", int32Value(0))
  for (sname, sfn, slen) in statics:
    let cell = newHostFunctionValue(rt, cast[pointer](p), sfn)
    if not isEmpty(cell):
      fnPropSet(p, rt, ctor, sname, cell)
      fnPropSet(p, rt, cell, "name", newStringValueZ(rt, sname.cstring))
      fnPropSet(p, rt, cell, "length", int32Value(slen))
  if name == "Number":
    for (cname, cval) in [
        ("MAX_VALUE", doubleValue(1.7976931348623157e308)),
        ("MIN_VALUE", doubleValue(5e-324)),
        ("NaN", doubleValue(0.0 / 0.0)),
        ("POSITIVE_INFINITY", doubleValue(Inf)),
        ("NEGATIVE_INFINITY", doubleValue(-Inf)),
        ("EPSILON", doubleValue(2.220446049250313e-16)),
        ("MAX_SAFE_INTEGER", doubleValue(9007199254740991.0)),
        ("MIN_SAFE_INTEGER", doubleValue(-9007199254740991.0)),
        ("MAX_INTEGER", doubleValue(9007199254740991.0))]:
      fnPropSet(p, rt, ctor, cname, cval)
  fnPropSet(p, rt, ctor, "name", newStringValueZ(rt, name.cstring))
  fnPropSet(p, rt, ctor, "length", int32Value(1))
  discard popRoot(rt)
  rootAsyncValue(p, rt, ctor)
  (ctor, proto)

proc buildNumberSingleton*(p: ProcessState, rt: Runtime): Value =
  ## Lazily built `Number` singleton cell (see buildDateSingleton).
  if p == nil or rt == nil:
    return emptyValue()
  if not isEmpty(p.numberCtor):
    return p.numberCtor
  let (ctor, proto) = buildWrapperSingleton(p, rt, "Number",
    cast[pointer](numberCtorCall), cast[pointer](numberValueOfCell),
    cast[pointer](numberToStringCell),
    @[("parseInt", cast[pointer](parseIntCell), 2'i32),
      ("parseFloat", cast[pointer](parseFloatCell), 1'i32),
      ("isNaN", cast[pointer](cellNumIsNaN), 1'i32),
      ("isFinite", cast[pointer](cellNumIsFinite), 1'i32),
      ("isInteger", cast[pointer](cellNumIsInteger), 1'i32),
      ("isSafeInteger", cast[pointer](cellNumIsSafeInteger), 1'i32)])
  p.numberCtor = ctor
  p.numberProto = proto
  ctor

proc patchSysCells*(p: ProcessState, rt: Runtime, obj: Value, kind: string)

proc buildStringSingleton*(p: ProcessState, rt: Runtime): Value =
  ## Lazily built `String` singleton cell.
  if p == nil or rt == nil:
    return emptyValue()
  if not isEmpty(p.stringCtor):
    return p.stringCtor
  let (ctor, proto) = buildWrapperSingleton(p, rt, "String",
    cast[pointer](stringCtorCall), cast[pointer](stringValueOfCell),
    cast[pointer](stringValueOfCell), @[])
  p.stringCtor = ctor
  p.stringProto = proto
  # Host statics (fromCharCode/fromCodePoint) + prototype members:
  # the global binding is this host singleton, not the patched
  # system-module wrapper, so value-position reads land here.
  patchSysCells(p, rt, ctor, "String")
  ctor

proc buildBooleanSingleton*(p: ProcessState, rt: Runtime): Value =
  ## Lazily built `Boolean` singleton cell.
  if p == nil or rt == nil:
    return emptyValue()
  if not isEmpty(p.booleanCtor):
    return p.booleanCtor
  let (ctor, proto) = buildWrapperSingleton(p, rt, "Boolean",
    cast[pointer](booleanCtorCall), cast[pointer](booleanValueOfCell),
    cast[pointer](booleanToStringCell), @[])
  p.booleanCtor = ctor
  p.booleanProto = proto
  ctor

proc objectCtorCall(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `Object` constructor cell: `new Object()` yields `this`;
  ## `Object(x)` returns objects unchanged and boxes primitives
  ## (number/string/boolean/bigint wrappers); null/undefined
  ## produce a fresh ordinary object.
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  let arg0 = if argc > 0 and args != nil: args[0] else: undefinedValue()
  if p != nil and wrapperIsNew(p, rt, thisValue, p.objectProto):
    outValue[] = thisValue
    return hostCallHandled
  if isCell(arg0) and kindOfCell(arg0) in {cellObject, cellArray,
      cellFunction}:
    outValue[] = arg0
    return hostCallHandled
  if isNull(arg0) or isUndefined(arg0) or isEmpty(arg0):
    outValue[] = if p != nil and not isEmpty(p.objectProto):
      newObjectWithPrototype(rt, p.objectProto)
    else:
      newObjectValue(rt)
    return hostCallHandled
  # Boxed primitives.
  discard pushRoot(rt, arg0)
  if isBigIntValue(rt, arg0):
    discard buildBigIntSingleton(p, rt)
    let obj = newObjectWithPrototype(rt, p.bigIntProto)
    discard pushRoot(rt, obj)
    setBigIntDec(rt, obj, bigIntDecOf(rt, arg0).dec)
    discard popRoot(rt)
    outValue[] = obj
  elif isNumber(arg0):
    discard buildNumberSingleton(p, rt)
    let obj = newObjectWithPrototype(rt, p.numberProto)
    discard pushRoot(rt, obj)
    setPrimSlot(rt, obj, "Num", doubleValue(jsToNumberValue(arg0)))
    discard popRoot(rt)
    outValue[] = obj
  elif isStringCellValue(arg0):
    discard buildStringSingleton(p, rt)
    let obj = newObjectWithPrototype(rt, p.stringProto)
    discard pushRoot(rt, obj)
    setPrimSlot(rt, obj, "Str", arg0)
    discard popRoot(rt)
    outValue[] = obj
  elif isBool(arg0):
    discard buildBooleanSingleton(p, rt)
    let obj = newObjectWithPrototype(rt, p.booleanProto)
    discard pushRoot(rt, obj)
    setPrimSlot(rt, obj, "Bool", boolValue(asBool(arg0)))
    discard popRoot(rt)
    outValue[] = obj
  else:
    outValue[] = arg0
  discard popRoot(rt)
  hostCallHandled

proc objProtoHasOwnCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.}

proc objProtoToStringCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `Object.prototype.toString`: "[object Object]" for plain
  ## receivers (brand-specific results ride their own protos).
  discard ctx
  discard thisValue
  discard args
  discard argc
  outValue[] = hostStringValue(rt, "[object Object]")
  hostCallHandled

proc buildObjectSingleton*(p: ProcessState, rt: Runtime): Value =
  ## Lazily built `Object` singleton cell (statics are patched in
  ## by patchSysCells on first sysObject access, like the other
  ## function singletons).
  if p == nil or rt == nil:
    return emptyValue()
  if not isEmpty(p.objectCtor):
    return p.objectCtor
  let ctor = newHostFunctionValue(rt, cast[pointer](p),
    cast[pointer](objectCtorCall))
  if isEmpty(ctor):
    return emptyValue()
  discard pushRoot(rt, ctor)
  let proto = fnPrototype(p, rt, ctor, true)
  if isObjectValue(proto):
    for (mname, mfn) in [("hasOwnProperty", objProtoHasOwnCell),
        ("toString", objProtoToStringCell)]:
      let mcell = newHostFunctionValue(rt, cast[pointer](p),
        cast[pointer](mfn))
      if not isEmpty(mcell):
        discard pushRoot(rt, mcell)
        setProp(rt, proto, mname, mcell)
        fnPropSet(p, rt, mcell, "name",
          newStringValueZ(rt, mname.cstring))
        fnPropSet(p, rt, mcell, "length", int32Value(1))
        discard popRoot(rt)
  fnPropSet(p, rt, ctor, "name", newStringValueZ(rt, "Object".cstring))
  fnPropSet(p, rt, ctor, "length", int32Value(1))
  discard popRoot(rt)
  rootAsyncValue(p, rt, ctor)
  p.objectCtor = ctor
  p.objectProto = proto
  ctor

proc objectProtoOf(p: ProcessState, rt: Runtime): Value =
  ## The Object.prototype value (lazily builds the singleton).
  if p != nil and not isEmpty(p.objectProto):
    return p.objectProto
  discard buildObjectSingleton(p, rt)
  if p != nil: p.objectProto else: emptyValue()

proc functionProtoCall(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Function.prototype itself: callable, returns undefined.
  discard ctx
  discard thisValue
  discard args
  discard argc
  outValue[] = undefinedValue()
  hostCallHandled

proc functionProtoOf(p: ProcessState, rt: Runtime): Value =
  ## The Function.prototype singleton cell (lazily built, rooted).
  if p != nil and not isEmpty(p.functionProto):
    return p.functionProto
  let cell = newHostFunctionValue(rt, cast[pointer](p),
    cast[pointer](functionProtoCall))
  if isEmpty(cell):
    return emptyValue()
  discard pushRoot(rt, cell)
  if p != nil:
    fnPropSet(p, rt, cell, "name", newStringValueZ(rt, "".cstring))
    fnPropSet(p, rt, cell, "length", int32Value(0))
  discard popRoot(rt)
  if p != nil:
    rootAsyncValue(p, rt, cell)
    p.functionProto = cell
  cell

proc functionCtorCall(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `Function(...)`: dynamic code generation is not supported;
  ## throws like a missing constructor body (documented deviation).
  discard ctx
  discard thisValue
  discard args
  discard argc
  outValue[] = makeJsErrorValue(rt, "TypeError",
    "Function constructor is not supported in the vancode engine")
  hostCallThrow

proc buildFunctionSingleton*(p: ProcessState, rt: Runtime): Value =
  ## Lazily built `Function` singleton cell with `prototype` set to
  ## the Function.prototype cell.
  if p == nil or rt == nil:
    return emptyValue()
  if not isEmpty(p.functionCtor):
    return p.functionCtor
  let ctor = newHostFunctionValue(rt, cast[pointer](p),
    cast[pointer](functionCtorCall))
  if isEmpty(ctor):
    return emptyValue()
  discard pushRoot(rt, ctor)
  fnPropSet(p, rt, ctor, "prototype", functionProtoOf(p, rt))
  fnPropSet(p, rt, ctor, "name", newStringValueZ(rt, "Function".cstring))
  fnPropSet(p, rt, ctor, "length", int32Value(1))
  discard popRoot(rt)
  rootAsyncValue(p, rt, ctor)
  p.functionCtor = ctor
  ctor

proc protoOfValue(p: ProcessState, rt: Runtime, v: Value): Value =
  ## JS `[[Prototype]]` read (`Object.getPrototypeOf` semantics,
  ## minus argument validation): the recorded shape prototype, the
  ## Object.prototype singleton for proto-less objects and
  ## primitives (wrapper prototypes are a documented deviation),
  ## Function.prototype for function cells.
  if isObjectValue(v):
    let proto = shapePrototype(rt, objectShapeId(v))
    if isEmpty(proto):
      return objectProtoOf(p, rt)
    return proto
  if isCell(v) and kindOfCell(v) == cellFunction:
    return functionProtoOf(p, rt)
  objectProtoOf(p, rt)

# --- BigInt (host layer; brand helpers live in hostapi) -------------------

proc implSysBigIntLit*(ctx: Runtime, exception: ptr Value,
    textVal: Value, proto: Value): Value =
  ## Parser-lowered BigInt literal text -> branded value (the lexer
  ## already validated the digits; this canonicalizes via the package).
  let text = if isCell(textVal) and kindOfCell(textVal) == cellString:
      asString(ctx, textVal)
    else:
      jsDisplayString(ctx, textVal)
  let (okParse, decStr) = parseBigIntText(text)
  if not okParse:
    return throwError(ctx, "Cannot convert " & text & " to a BigInt",
      exception, "SyntaxError")
  newBigIntValue(ctx, decStr, proto)

proc expandExponentDecimal(s: string): string =
  ## `formatJsNumber` exponent form (`1.5e+21`) expanded to plain digits
  ## (fractional results keep a `.` so the BigInt parse rejects them).
  let epos = s.find('e')
  if epos < 0:
    return s
  var mant = s[0 ..< epos]
  let exp = parseInt(s[epos + 1 ..< s.len])
  var neg = false
  if mant.startsWith("-"):
    neg = true
    mant = mant[1 ..< mant.len]
  elif mant.startsWith("+"):
    mant = mant[1 ..< mant.len]
  let dot = mant.find('.')
  let digits = mant.replace(".", "")
  let intDigits = if dot >= 0: dot else: mant.len
  let point = intDigits + exp
  var outp = digits
  if point >= digits.len:
    outp &= "0".repeat(point - digits.len)
  elif point > 0:
    outp = digits[0 ..< point] & "." & digits[point ..< digits.len]
  else:
    outp = "0." & "0".repeat(-point) & digits
  if neg: "-" & outp else: outp

proc bigIntFromValueRt(rt: Runtime, proto: Value, v: Value,
    outValue: ptr Value): bool =
  ## `BigInt(v)` conversion; on failure `outValue` holds the JS error
  ## value and the result is false (caller returns hostCallThrow).
  let mint = proc (dec: string): Value {.closure.} =
    newBigIntValue(rt, dec, proto)
  let (foundBig, _) = bigIntDecOf(rt, v)
  if foundBig:
    outValue[] = v
    return true
  if isBool(v):
    outValue[] = mint(if asBool(v): "1" else: "0")
    return true
  if isNumber(v):
    let f = asNumber(v)
    if f != f or f == Inf or f == -Inf or f != trunc(f):
      outValue[] = makeJsErrorValue(rt, "RangeError",
        "The number cannot be converted to a BigInt because it is not an integer")
      return false
    if f >= -9223372036854775808.0 and f < 9223372036854775808.0:
      outValue[] = mint(toString(initBigInt(int64(f))))
      return true
    try:
      let (okParse, decStr) =
        parseBigIntText(expandExponentDecimal(formatJsNumber(f)))
      if okParse:
        outValue[] = mint(decStr)
        return true
    except CatchableError:
      discard
    outValue[] = makeJsErrorValue(rt, "RangeError",
      "The number cannot be converted to a BigInt because it is not an integer")
    return false
  if isCell(v) and kindOfCell(v) == cellString:
    let s = asString(rt, v)
    let (okParse, decStr) = parseBigIntText(s)
    if okParse:
      outValue[] = mint(decStr)
      return true
    outValue[] = makeJsErrorValue(rt, "SyntaxError",
      "Cannot convert " & s & " to a BigInt")
    return false
  if isNull(v):
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "Cannot convert null to a BigInt")
    return false
  if isUndefined(v) or isEmpty(v):
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "Cannot convert undefined to a BigInt")
    return false
  outValue[] = makeJsErrorValue(rt, "TypeError",
    "Cannot convert object to a BigInt")
  false

proc bigIntCallCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `BigInt` constructor cell (`ctx` = ProcessState): plain calls
  ## convert; under `__jsNew` (this carries BigInt.prototype) throws
  ## TypeError, matching JS.
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  if p != nil and isObjectValue(thisValue) and
      not isEmpty(p.bigIntProto):
    let parent = shapePrototype(rt, objectShapeId(thisValue))
    if bitsOf(parent) == bitsOf(p.bigIntProto):
      outValue[] = makeJsErrorValue(rt, "TypeError",
        "BigInt is not a constructor")
      return hostCallThrow
  if argc < 1 or args == nil:
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "Cannot convert undefined to a BigInt")
    return hostCallThrow
  if bigIntFromValueRt(rt,
      if p != nil: p.bigIntProto else: emptyValue(), args[0], outValue):
    hostCallHandled
  else:
    hostCallThrow

proc bigToStringCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `BigInt.prototype.toString([radix])` (package radix conversion).
  discard ctx
  let (foundBig, decBig) = bigIntDecOf(rt, thisValue)
  if not foundBig:
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "BigInt.prototype.toString requires a BigInt receiver")
    return hostCallThrow
  var radix: range[2..36] = 10
  if argc >= 1 and args != nil and not isEmpty(args[0]) and
      not isNullOrUndefined(args[0]):
    if isBigIntValue(rt, args[0]):
      outValue[] = makeJsErrorValue(rt, "TypeError",
        "Cannot convert a BigInt value to a number")
      return hostCallThrow
    let rnum = jsToNumberValue(args[0])
    if rnum != rnum or trunc(rnum) < 2 or trunc(rnum) > 36:
      outValue[] = makeJsErrorValue(rt, "RangeError",
        "toString() radix must be between 2 and 36")
      return hostCallThrow
    radix = range[2..36](int(trunc(rnum)))
  outValue[] = hostStringValue(rt, toString(initBigInt(decBig), radix))
  hostCallHandled

proc bigValueOfCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `BigInt.prototype.valueOf()`: the receiver itself.
  discard ctx
  discard args
  discard argc
  if isBigIntValue(rt, thisValue):
    outValue[] = thisValue
    hostCallHandled
  else:
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "BigInt.prototype.valueOf requires a BigInt receiver")
    hostCallThrow

proc buildBigIntSingleton*(p: ProcessState, rt: Runtime): Value =
  ## Build (once per run) and cache the `BigInt` constructor cell:
  ## a host function cell named "BigInt" with length 1, whose
  ## prototype carries toString/valueOf for branded instances.
  if p == nil or rt == nil:
    return emptyValue()
  if not isEmpty(p.bigIntCtor):
    return p.bigIntCtor
  let ctor = newHostFunctionValue(rt, cast[pointer](p),
    cast[pointer](bigIntCallCell))
  if isEmpty(ctor):
    return emptyValue()
  discard pushRoot(rt, ctor)
  let proto = fnPrototype(p, rt, ctor, true)
  if isObjectValue(proto):
    for (mname, mfn) in [
        ("toString", bigToStringCell),
        ("valueOf", bigValueOfCell)]:
      let cell = newHostFunctionValue(rt, cast[pointer](p),
        cast[pointer](mfn))
      if not isEmpty(cell):
        setProp(rt, proto, mname, cell)
        fnPropSet(p, rt, cell, "name",
          newStringValueZ(rt, mname.cstring))
        fnPropSet(p, rt, cell, "length", int32Value(0))
  fnPropSet(p, rt, ctor, "name", newStringValueZ(rt, "BigInt".cstring))
  fnPropSet(p, rt, ctor, "length", int32Value(1))
  discard popRoot(rt)
  rootAsyncValue(p, rt, ctor)
  p.bigIntCtor = ctor
  p.bigIntProto = proto
  ctor

proc implSysObjCreate*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, proto: Value, props: Value): Value =
  ## Object.create(proto[, descriptors]): a fresh object with the
  ## given shape prototype (null/undefined = none). A second
  ## argument defines properties descriptor-by-descriptor (our
  ## defineProperty semantics). Non-object prototypes throw.
  var protoVal = emptyValue()
  if not isEmpty(proto) and not isNullOrUndefined(proto):
    if not isObjectValue(proto):
      return throwError(ctx,
        "Object prototype may only be an Object or null", exception,
        "TypeError")
    protoVal = proto
  elif isNull(proto):
    # Explicit null prototype: stored verbatim so getPrototypeOf
    # distinguishes it from the default (empty) prototype.
    protoVal = nullValue()
  let obj = newObjectWithPrototype(ctx, protoVal)
  if isEmpty(obj):
    return throwError(ctx, "Object.create failed", exception, "Error")
  discard pushRoot(ctx, obj)
  if isObjectValue(props):
    for entry in propertyEntries(ctx, props):
      let keyVal = hostStringValue(ctx, entry[0])
      discard pushRoot(ctx, keyVal)
      discard pushRoot(ctx, entry[1])
      discard implSysObjDefineProperty(p, ctx, exception, obj, keyVal,
        entry[1])
      discard popRoot(ctx)
      discard popRoot(ctx)
  discard popRoot(ctx)
  obj

proc implSysObjGetPrototypeOf*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, o: Value): Value =
  ## `Object.getPrototypeOf(o)`: the recorded shape prototype
  ## (Object.prototype for proto-less values; see protoOfValue).
  if isEmpty(o) or isNullOrUndefined(o):
    return throwError(ctx,
      "Cannot convert undefined or null to object", exception,
      "TypeError")
  protoOfValue(p, ctx, o)

proc implSysObjSetPrototypeOf*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, o: Value, proto: Value): Value =
  ## `Object.setPrototypeOf(o, proto)`: replaces the shape
  ## prototype of object cells (null clears the chain observably);
  ## function/array cells keep their model and just return `o`
  ## (documented deviation).
  discard p
  let isObj = isObjectValue(o) or (isCell(o) and
    kindOfCell(o) in {cellFunction, cellArray})
  if not isObj:
    return throwError(ctx,
      "Object.setPrototypeOf called on non-object", exception,
      "TypeError")
  let protoOk = isNull(proto) or isObjectValue(proto) or
    (isCell(proto) and kindOfCell(proto) in {cellFunction, cellArray})
  if not protoOk:
    return throwError(ctx,
      "Object prototype may only be an Object or null", exception,
      "TypeError")
  if isObjectValue(o):
    let protoVal = if isNull(proto): nullValue()
      elif isEmpty(proto): emptyValue() else: proto
    setObjectPrototype(ctx, o, protoVal)
  o

proc implSysObjSetProto*(ctx: Runtime, exception: ptr Value,
    obj: Value, proto: Value): Value =
  ## Object-literal `__proto__:` entry: install the shape
  ## prototype on the fresh literal object. Non-object/non-null
  ## prototypes are a TypeError (Annex B literal semantics).
  if not isObjectValue(obj):
    return throwError(ctx, "object prototype may only be set on an object",
      exception, "TypeError")
  if isNull(proto):
    setObjectPrototype(ctx, obj, nullValue())
    return obj
  if isObjectValue(proto):
    setObjectPrototype(ctx, obj, proto)
    return obj
  throwError(ctx, "object prototype may only be an Object or null",
    exception, "TypeError")

proc lockObjectSlots(ctx: Runtime, o: Value, bits: uint8) =
  ## OR `bits` into every own slot kind byte (freeze/seal state).
  for i in 0 ..< objectSlotCount(o):
    let sid = objectShapeId(o)
    let kind = shapeSlotKind(ctx, sid, i)
    if (kind and int(bits)) != int(bits):
      discard objectSetSlotKind(ctx, o, shapeKeyAt(ctx, sid, i),
        kind or int(bits))

proc implSysObjFreeze*(ctx: Runtime, exception: ptr Value, o: Value): Value =
  ## Object.freeze: seal + every slot non-configurable and every
  ## data slot non-writable. Primitives return unchanged (modern
  ## JS); function cells are not locked (documented deviation:
  ## fn props live in the side table, not shape slots).
  if isObjectValue(o):
    lockObjectSlots(ctx, o, 12'u8)
    discard objectSetSealed(ctx, o, true)
  o

proc implSysObjSeal*(ctx: Runtime, exception: ptr Value, o: Value): Value =
  ## Object.seal: sealed + every slot non-configurable.
  if isObjectValue(o):
    lockObjectSlots(ctx, o, 8'u8)
    discard objectSetSealed(ctx, o, true)
  o

proc implSysObjPreventExtensions*(ctx: Runtime, exception: ptr Value,
    o: Value): Value =
  ## Object.preventExtensions: sealed shape only.
  if isObjectValue(o):
    discard objectSetSealed(ctx, o, true)
  o

proc implSysObjIsFrozen*(ctx: Runtime, exception: ptr Value, o: Value): Value =
  if not isObjectValue(o):
    return boolValue(true)
  boolValue(objectIsFrozen(ctx, o))

proc implSysObjIsSealed*(ctx: Runtime, exception: ptr Value, o: Value): Value =
  if not isObjectValue(o):
    return boolValue(true)
  if not objectIsSealed(ctx, o):
    return boolValue(false)
  let sid = objectShapeId(o)
  for i in 0 ..< objectSlotCount(o):
    if (shapeSlotKind(ctx, sid, i) and 8) == 0:
      return boolValue(false)
  boolValue(true)

proc implSysObjIsExtensible*(ctx: Runtime, exception: ptr Value,
    o: Value): Value =
  if not isObjectValue(o):
    return boolValue(false)
  boolValue(not objectIsSealed(ctx, o))

# --- User-class runtime machinery --------------------------------------
# Class metadata objects are plain objects built by the wires
# lowering: {name, cid, base, ctor, __new, methods, statics, ...}.
# Instances carry the meta under a hidden `__class` prop and get
# `methods` as their shape prototype (linked to the base class's
# methods by jsLinkClass), so ordinary property lookup resolves
# inherited methods. Private fields live under mangled own keys
# (`__priv<cid>_<name>`, hidden) with brand checks against the
# `__class` chain.

proc isClassMeta*(rt: Runtime, v: Value): bool =
  ## Whether `v` is a class metadata object (own cid number +
  ## methods object + __new present).
  if not isObjectValue(v):
    return false
  let cidK = internKeyZ(rt, "cid".cstring)
  let cid = objectLookupOwn(rt, v, cidK)
  if not cid.found or not isNumber(cid.value):
    return false
  let methods = objectLookupOwn(rt, v, internKeyZ(rt, "methods".cstring))
  if not methods.found or not isObjectValue(methods.value):
    return false
  objectLookupOwn(rt, v, internKeyZ(rt, "__new".cstring)).found

proc notCallableMessage*(rt: Runtime, v: Value): string =
  ## Node-style diagnostic for invoking a non-callable value: class
  ## constructors name the class, everything else names its type.
  if isClassMeta(rt, v):
    let nm = jsDisplayString(rt, getProp(rt, v, "name"))
    if nm.len > 0:
      return "Class constructor " & nm &
        " cannot be invoked without 'new'"
    return "Class constructor cannot be invoked without 'new'"
  if isNullOrUndefined(v):
    return (if isNull(v): "null" else: "undefined") &
      " is not a function"
  jsDisplayString(rt, jsTypeofValue(rt, v)) & " is not a function"

proc classChainHas*(rt: Runtime, obj: Value, meta: Value): bool =
  ## Whether `obj`'s hidden `__class` chain contains `meta`
  ## (compared by runtime cid), following `base` links.
  if not isObjectValue(obj) or not isClassMeta(rt, meta):
    return false
  let cid = getProp(rt, meta, "cid")
  var cur = objectLookupOwn(rt, obj, internKeyZ(rt, "__class".cstring))
  var guard = 0
  while cur.found and isObjectValue(cur.value) and guard < 10000:
    let ccid = getProp(rt, cur.value, "cid")
    if isNumber(ccid) and bitsOf(ccid) == bitsOf(cid):
      return true
    let nxt = objectLookupOwn(rt, cur.value,
      internKeyZ(rt, "base".cstring))
    if not nxt.found:
      return false
    cur = nxt
    inc guard
  false

proc implSysAllocClass*(ctx: Runtime, exception: ptr Value,
    meta: Value): Value =
  ## `jsAllocClass(meta)`: fresh instance on the meta's methods
  ## object with the hidden `__class` brand prop.
  if not isClassMeta(ctx, meta):
    return throwError(ctx, "value is not a constructor", exception,
      "TypeError")
  let methods = getProp(ctx, meta, "methods")
  let inst = newObjectWithPrototype(ctx, methods)
  if isEmpty(inst):
    return throwError(ctx, "allocation failed", exception, "Error")
  discard pushRoot(ctx, inst)
  let key = internKeyZ(ctx, "__class".cstring)
  discard objectAddProperty(ctx, inst, key, meta)
  discard objectSetSlotHidden(ctx, inst, key, true)
  discard popRoot(ctx)
  inst

proc implSysLinkClass*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, meta: Value): Value =
  ## `jsLinkClass(meta)`: chain prototypes for inheritance:
  ## meta -> base meta (inherited statics resolve through ordinary
  ## property lookup), methods -> base methods, statics -> base
  ## statics. The methods holder doubles as the class's
  ## `prototype` object: it gains own `constructor` (= meta) and
  ## the meta gains own `prototype` (= methods), so
  ## `getPrototypeOf(instance)` (instance proto is methods),
  ## `C.prototype.constructor === C`, and with a null base
  ## `getPrototypeOf(C.prototype) === null` all hold. Base-less
  ## and null-base classes parent the ctor at Function.prototype.
  if isClassMeta(ctx, meta):
    let base = objectLookupOwn(ctx, meta, internKeyZ(ctx, "base".cstring))
    let methods = getProp(ctx, meta, "methods")
    if base.found and isClassMeta(ctx, base.value):
      for slotName in ["methods", "statics"]:
        let mine = getProp(ctx, meta, slotName)
        let theirs = getProp(ctx, base.value, slotName)
        if isObjectValue(mine) and isObjectValue(theirs):
          setObjectPrototype(ctx, mine, theirs)
      setObjectPrototype(ctx, meta, base.value)
    else:
      if isObjectValue(methods):
        let mp = if base.found and isNull(base.value): nullValue()
          else: objectProtoOf(p, ctx)
        setObjectPrototype(ctx, methods, mp)
      setObjectPrototype(ctx, meta, functionProtoOf(p, ctx))
    if isObjectValue(methods):
      discard pushRoot(ctx, methods)
      setProp(ctx, methods, "constructor", meta)
      discard objectSetSlotHidden(ctx, methods,
        internKeyZ(ctx, "constructor".cstring), true)
      setProp(ctx, meta, "prototype", methods)
      discard objectSetSlotHidden(ctx, meta,
        internKeyZ(ctx, "prototype".cstring), true)
      discard popRoot(ctx)
  # Private members are not enumerable: hide mangled slots on the
  # methods/statics objects of this meta.
  for slotName in ["methods", "statics"]:
    let holder = getProp(ctx, meta, slotName)
    if isObjectValue(holder):
      for i in 0 ..< objectSlotCount(holder):
        let sid = objectShapeId(holder)
        let k = shapeKeyAt(ctx, sid, i)
        if keyString(ctx, k).startsWith("__priv"):
          discard objectSetSlotHidden(ctx, holder, k, true)
  undefinedValue()

proc privMangledKey(rt: Runtime, meta: Value, nameVal: Value): KeyId =
  let cid = getProp(rt, meta, "cid")
  let mangled = "__priv" & $int64(toNumberValue(cid)) & "_" &
    jsDisplayString(rt, nameVal)
  internKeyZ(rt, mangled.cstring)

proc privBrandOk(rt: Runtime, recv: Value, meta: Value): bool =
  ## Brand check for private access: the receiver is the declaring
  ## class meta itself (static context) or an instance whose
  ## `__class` chain contains it.
  bitsOf(recv) == bitsOf(meta) or classChainHas(rt, recv, meta)

proc privInvokeAccessor(ctx: Runtime, exception: ptr Value, recv: Value,
    getter: Value, setter: Value, v: Value, isGet: bool): Value =
  ## Invoke a private accessor side with the receiver as `this`.
  ## Throws land in `exception` (callImpl surfaces them); a
  ## successful set yields the assigned value.
  let fn = if isGet: getter else: setter
  if isUndefined(fn) or isEmpty(fn):
    if isGet:
      return undefinedValue()
    return throwError(ctx, "private accessor has no setter",
      exception, "TypeError")
  var argv: seq[Value] = @[]
  if not isGet:
    argv.add(v)
  let (res, st) = callFunction(ctx, fn, argv, recv)
  if st == runUncaughtThrow:
    exception[] = res
    return undefinedValue()
  if isGet:
    if isRunOk(st): res else: undefinedValue()
  else:
    v

proc superBaseMeta(ctx: Runtime, exception: ptr Value,
    base: Value): Value =
  ## Validate a dynamic-super base meta argument (callers pass the
  ## class meta's `base` field value, or a directly evaluated base
  ## ident for unresolved plain-name bases).
  if not isObjectValue(base):
    return throwError(ctx, "'super' is only valid in a derived class",
      exception, "TypeError")
  base

proc implSysSuperGet*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, clsMeta, keyVal, receiver: Value): Value =
  ## `super.m` / `super[k]` read: base-meta methods lookup (accessor
  ## aware, receiver-threaded), receiver fallback for fields.
  let base = superBaseMeta(ctx, exception, clsMeta)
  if isEmpty(base):
    return emptyValue()
  let keyName = jsDisplayString(ctx, keyVal)
  let key = internKeyZ(ctx, keyName.cstring)
  if not isClassMeta(ctx, clsMeta):
    # Object-literal home object: the walk starts at the home
    # object's own prototype (empty shape prototype means
    # Object.prototype, which carries no methods here).
    var homeProto = shapePrototype(ctx, objectShapeId(clsMeta))
    if isEmpty(homeProto):
      homeProto = objectProtoOf(p, ctx)
    if isObjectValue(homeProto):
      let acc = objectLookupAccessor(ctx, homeProto, key)
      if acc.code == 2:
        if isUndefined(acc.get) or isEmpty(acc.get):
          return undefinedValue()
        return privInvokeAccessor(ctx, exception, receiver, acc.get,
          acc.set, undefinedValue(), true)
      let hit = objectLookup(ctx, homeProto, key)
      if hit.found:
        return hit.value
    # No receiver fallback on the home path: super walks the
    # home prototype chain only (a miss is undefined, even when
    # the receiver shadows the name with an own property).
    return undefinedValue()
  else:
    let methods = getProp(ctx, base, "methods")
    if isObjectValue(methods):
      let acc = objectLookupAccessor(ctx, methods, key)
      if acc.code == 2:
        if isUndefined(acc.get) or isEmpty(acc.get):
          return undefinedValue()
        return privInvokeAccessor(ctx, exception, receiver, acc.get,
          acc.set, undefinedValue(), true)
      let hit = objectLookupOwn(ctx, methods, key)
      if hit.found:
        return hit.value
  if isObjectValue(receiver):
    let racc = objectLookupAccessor(ctx, receiver, key)
    if racc.code == 2:
      if isUndefined(racc.get) or isEmpty(racc.get):
        return undefinedValue()
      return privInvokeAccessor(ctx, exception, receiver, racc.get,
        racc.set, undefinedValue(), true)
    let rhit = objectLookup(ctx, receiver, key)
    if rhit.found:
      return rhit.value
  undefinedValue()

proc implSysSuperSet*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, baseArg, keyVal, receiver, v: Value): Value =
  ## `super.m = v`: run the setter found on the home prototype
  ## (object literals) or base-meta methods (classes) with the
  ## receiver as `this`; with no setter, define the property on
  ## the receiver itself. Returns the assigned value.
  let base = superBaseMeta(ctx, exception, baseArg)
  if isEmpty(base):
    return emptyValue()
  let keyName = jsDisplayString(ctx, keyVal)
  let key = internKeyZ(ctx, keyName.cstring)
  var holder = emptyValue()
  if isClassMeta(ctx, baseArg):
    holder = getProp(ctx, baseArg, "methods")
  else:
    holder = shapePrototype(ctx, objectShapeId(baseArg))
    if isEmpty(holder):
      holder = objectProtoOf(p, ctx)
  if isObjectValue(holder):
    let acc = objectLookupAccessor(ctx, holder, key)
    if acc.code == 2:
      return privInvokeAccessor(ctx, exception, receiver, acc.get,
        acc.set, v, false)
  if isObjectValue(receiver):
    discard pushRoot(ctx, receiver)
    discard pushRoot(ctx, v)
    setProp(ctx, receiver, keyName, v)
    discard popRoot(ctx)
    discard popRoot(ctx)
  v

proc superPackedArgs(ctx: Runtime, arr: Value): seq[Value] =
  ## Unpack a parser-packed argument array for super calls.
  discard ctx
  if isArrayValue(arr):
    for i in 0 ..< arrayLength(arr):
      result.add(arrayGet(arr, i))

proc implSysSuperCall*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, clsMeta, keyVal, receiver, argsArr: Value): Value =
  ## `super.m(args...)` dynamic form: look up, then call with receiver.
  let fn = implSysSuperGet(p, ctx, exception, clsMeta, keyVal, receiver)
  if not isEmpty(exception[]):
    return emptyValue()
  let (res, st) = callFunction(ctx, fn, superPackedArgs(ctx, argsArr),
    receiver)
  if st == runUncaughtThrow:
    exception[] = res
    return emptyValue()
  if isRunOk(st):
    return res
  throwError(ctx, "super method is not callable", exception, "TypeError")

proc implSysSuperCtorCall*(ctx: Runtime, exception: ptr Value,
    clsMeta, derivedMeta, thisValue, argsArr: Value): Value =
  ## Derived `super(args...)` dynamic form: the base meta's ctor proc
  ## called with the new instance as `this` (result discarded by the
  ## statement lowering, like the direct path).
  let base = superBaseMeta(ctx, exception, clsMeta)
  if isEmpty(base):
    return emptyValue()
  let ctorFn = getProp(ctx, base, "ctor")
  # Member ctor procs take hidden `__this`/`__newTarget` slots
  # first (the direct emitSuperCall path packs them the same way);
  # `__newTarget` is the derived class (`new.target` in the base).
  var ctorArgs: seq[Value] = @[thisValue, derivedMeta]
  for a in superPackedArgs(ctx, argsArr):
    ctorArgs.add(a)
  let (res, st) = callFunction(ctx, ctorFn, ctorArgs, thisValue)
  if st == runUncaughtThrow:
    exception[] = res
    return emptyValue()
  if isRunOk(st):
    return res
  throwError(ctx, "base constructor is not callable", exception,
    "TypeError")

proc implSysPrivIn*(ctx: Runtime, exception: ptr Value,
    meta, nameVal, recv: Value): Value =
  ## `#x in obj`: true when the receiver carries this class's brand
  ## for the named private element (declared field/method/accessor).
  if isNullOrUndefined(recv) or isEmpty(recv):
    return throwError(ctx,
      "cannot use 'in' operator to search for a private member in " &
      "null or undefined", exception, "TypeError")
  if not (isObjectValue(recv) or
      (isCell(recv) and kindOfCell(recv) in {cellFunction, cellArray})):
    return boolValue(false)
  if not privBrandOk(ctx, recv, meta):
    return boolValue(false)
  let key = privMangledKey(ctx, meta, nameVal)
  if objectLookupOwn(ctx, recv, key).found:
    return boolValue(true)
  var curMeta = meta
  var guard = 0
  while isClassMeta(ctx, curMeta) and guard < 10000:
    inc guard
    for holderName in ["methods", "statics"]:
      let holder = getProp(ctx, curMeta, holderName)
      if isObjectValue(holder):
        if objectAccessorOwn(ctx, holder, key).code == 2:
          return boolValue(true)
        if objectLookupOwn(ctx, holder, key).found:
          return boolValue(true)
    let nxt = objectLookupOwn(ctx, curMeta,
      internKeyZ(ctx, "base".cstring))
    if not nxt.found:
      break
    curMeta = nxt.value
  boolValue(false)

proc valueArg(args: ptr UncheckedArray[Value], argc: int32, idx: int): Value
proc genStateOf(rt: Runtime, obj: Value): tuple[found: bool, st: int32]
proc genIsAsyncGen(rt: Runtime, obj: Value): bool
proc iterResultObject(ctx: Runtime, exception: ptr Value, res: Value): Value
proc implSysIteratorClose*(ctx: Runtime, exception: ptr Value, v: Value): Value

# --- Iterable materialization, Set/Map, iterators -------------------------
# The protocol key is the legacy "@@iterator" string (no Symbol global
# in the subset yet): host materialization and user `@@iterator`
# methods share it. Set/Map store entries in hidden array slots (the
# BigInt/Date brand pattern); iterators snapshot their items at
# creation (live-view iteration during mutation is a deviation).

proc iterStateKey(rt: Runtime): KeyId =
  let s = "\x01carneIterState"
  internKey(rt, cast[ptr UncheckedArray[char]](addr s[0]), s.len)

proc setItemsKey(rt: Runtime): KeyId =
  let s = "\x01carneSetItems"
  internKey(rt, cast[ptr UncheckedArray[char]](addr s[0]), s.len)

proc mapItemsKey(rt: Runtime): KeyId =
  let s = "\x01carneMapItems"
  internKey(rt, cast[ptr UncheckedArray[char]](addr s[0]), s.len)

proc lookupMethodValue(ctx: Runtime, exception: ptr Value, obj: Value,
    keyName: string): Value =
  ## Property read with accessor invocation (protocol method lookup:
  ## `@@iterator`, `next`); undefined when absent or not object-like.
  if not (isObjectValue(obj) or
      (isCell(obj) and kindOfCell(obj) in {cellFunction, cellArray})):
    return undefinedValue()
  let key = internKeyZ(ctx, keyName.cstring)
  let acc = objectLookupAccessor(ctx, obj, key)
  if acc.code == 2:
    if isUndefined(acc.get) or isEmpty(acc.get):
      return undefinedValue()
    return privInvokeAccessor(ctx, exception, obj, acc.get, acc.set,
      undefinedValue(), true)
  let hit = objectLookup(ctx, obj, key)
  if hit.found:
    return hit.value
  undefinedValue()

proc lookupStepProp(ctx: Runtime, exception: ptr Value, obj: Value,
    name: string): Value =
  ## Accessor-invoking property read for iterator step results:
  ## `done`/`value` may be getters (possibly throwing); a throw
  ## lands in `exception`. Raw lookup would loop forever on a
  ## poisoned step result whose `done` never reads true.
  if not (isObjectValue(obj) or
      (isCell(obj) and kindOfCell(obj) in {cellFunction, cellArray})):
    return undefinedValue()
  let key = internKeyZ(ctx, name.cstring)
  let acc = objectLookupAccessor(ctx, obj, key)
  if acc.code == 2:
    if isUndefined(acc.get) or isEmpty(acc.get):
      return undefinedValue()
    return privInvokeAccessor(ctx, exception, obj, acc.get, acc.set,
      undefinedValue(), true)
  let hit = objectLookup(ctx, obj, key)
  if hit.found:
    return hit.value
  undefinedValue()

proc pushStringCodePoints(rt: Runtime, arr, v: Value) =
  ## Pushes v's code points (surrogate pairs combined, lone
  ## surrogates kept single) onto arr. Caller roots arr.
  let units = stringUnitsOf(rt, v)
  var i = 0
  while i < units.len:
    var grp: array[2, int32]
    var n = 1
    grp[0] = units[i]
    if units[i] >= 0xD800 and units[i] <= 0xDBFF and i + 1 < units.len and
        units[i + 1] >= 0xDC00 and units[i + 1] <= 0xDFFF:
      grp[1] = units[i + 1]
      n = 2
    let cv = stringFromUnits(rt, grp[0 ..< n])
    discard pushRoot(rt, cv)
    arrayPush(arr, cv)
    discard popRoot(rt)
    i += n

proc acquireIterator(ctx: Runtime, exception: ptr Value, v: Value): Value =
  ## `@@iterator` acquisition shared by materialization and
  ## pattern pulls: calls the method and validates the result
  ## object (`next` is validated per step by the drain loop).
  let iterFn = lookupMethodValue(ctx, exception, v, "@@iterator")
  if not isEmpty(exception[]):
    return emptyValue()
  if not (isCell(iterFn) and kindOfCell(iterFn) == cellFunction):
    return throwError(ctx, "value is not iterable", exception, "TypeError")
  let (iterRes, iterSt) = callFunction(ctx, iterFn, @[], v)
  if iterSt == runUncaughtThrow:
    exception[] = iterRes
    return emptyValue()
  if not isRunOk(iterSt):
    return throwError(ctx, "value is not iterable", exception, "TypeError")
  if isEmpty(iterResultObject(ctx, exception, iterRes)):
    return emptyValue()
  iterRes

proc drainIterator(ctx: Runtime, exception: ptr Value, iterRes: Value,
    maxPulls: int32): Value =
  ## Pull step values into a fresh array. `maxPulls < 0` drains to
  ## done; otherwise pulls at most that many values and closes the
  ## iterator when it has not reported done (array-pattern early
  ## completion, per IteratorBindingInitialization).
  let arr = newArrayValue(ctx, 0)
  discard pushRoot(ctx, arr)
  discard pushRoot(ctx, iterRes)
  var doneSeen = false
  var pulled: int32 = 0
  while true:
    if maxPulls >= 0 and pulled >= maxPulls:
      break
    let nextFn = lookupMethodValue(ctx, exception, iterRes, "next")
    if not isEmpty(exception[]):
      discard popRoot(ctx)
      discard popRoot(ctx)
      return emptyValue()
    if not (isCell(nextFn) and kindOfCell(nextFn) == cellFunction):
      discard popRoot(ctx)
      discard popRoot(ctx)
      return throwError(ctx, "iterator.next is not a function",
        exception, "TypeError")
    let (step, stepSt) = callFunction(ctx, nextFn, @[], iterRes)
    if stepSt == runUncaughtThrow:
      exception[] = step
      discard popRoot(ctx)
      discard popRoot(ctx)
      return emptyValue()
    if not isRunOk(stepSt):
      discard popRoot(ctx)
      discard popRoot(ctx)
      return throwError(ctx, "iterator.next is not a function",
        exception, "TypeError")
    if isEmpty(iterResultObject(ctx, exception, step)):
      discard popRoot(ctx)
      discard popRoot(ctx)
      return emptyValue()
    let doneV = lookupStepProp(ctx, exception, step, "done")
    if not isEmpty(exception[]):
      discard popRoot(ctx)
      discard popRoot(ctx)
      return emptyValue()
    if isTruthyValue(doneV):
      doneSeen = true
      break
    let valV = lookupStepProp(ctx, exception, step, "value")
    if not isEmpty(exception[]):
      discard popRoot(ctx)
      discard popRoot(ctx)
      return emptyValue()
    discard pushRoot(ctx, valV)
    discard pushRoot(ctx, step)
    arrayPush(arr, valV)
    discard popRoot(ctx)
    discard popRoot(ctx)
    inc pulled
  if maxPulls >= 0 and not doneSeen:
    discard implSysIteratorClose(ctx, exception, iterRes)
    if not isEmpty(exception[]):
      discard popRoot(ctx)
      discard popRoot(ctx)
      return emptyValue()
  discard popRoot(ctx)
  discard popRoot(ctx)
  arr

proc implSysIterableToArray*(ctx: Runtime, exception: ptr Value,
    v: Value): Value =
  ## Materialize an iterable into an array for of-loops: arrays pass
  ## through by identity (live length reads in the desugar), strings
  ## by rune, protocol iterables by `@@iterator`/`next` consumption.
  ## Non-iterables throw TypeError.
  if isArrayValue(v):
    return v
  if genIsAsyncGen(ctx, v):
    # Async generators are not sync-iterable (the for-await desugar
    # drives them through the iterator branch instead). Sync
    # generators fall through to protocol consumption below (their
    # @@iterator returns themselves); the for-of desugar branches
    # on __sysIsGenerator before ever materializing them, so
    # infinite generators are not exhausted upfront there.
    return throwError(ctx, "value is not iterable", exception,
      "TypeError")
  if isStringCellValue(v):
    let arr = newArrayValue(ctx, 0)
    discard pushRoot(ctx, arr)
    pushStringCodePoints(ctx, arr, v)
    discard popRoot(ctx)
    return arr
  let iterRes = acquireIterator(ctx, exception, v)
  if not isEmpty(exception[]):
    return emptyValue()
  drainIterator(ctx, exception, iterRes, -1)

proc tryIterableToArray(rt: Runtime, v: Value,
    outValue: ptr Value): tuple[ok: bool, arr: Value] =
  ## Direct-call variant of the iterable materializer for host cells
  ## not running under `callImpl`: HostThrow from the impl layer
  ## becomes the exception value in `outValue`.
  var ex = emptyValue()
  try:
    let arr = implSysIterableToArray(rt, addr ex, v)
    if not isEmpty(ex):
      outValue[] = ex
      return (false, emptyValue())
    (true, arr)
  except HostThrow as e:
    outValue[] = e.value
    (false, emptyValue())

proc brandedItems(rt: Runtime, obj: Value, key: KeyId): Value =
  ## Hidden items array of a branded object (empty sentinel when the
  ## receiver is not branded there).
  if not isObjectValue(obj):
    return emptyValue()
  let found = objectLookupOwn(rt, obj, key)
  if found.found and isArrayValue(found.value):
    found.value
  else:
    emptyValue()

proc stampBrandedItems(rt: Runtime, obj: Value, key: KeyId, items: Value) =
  discard pushRoot(rt, obj)
  discard pushRoot(rt, items)
  discard objectAddProperty(rt, obj, key, items)
  discard objectSetSlotHidden(rt, obj, key, true)
  discard popRoot(rt)
  discard popRoot(rt)

proc strictValueEq(rt: Runtime, a, b: Value): bool =
  ## Set/Map key equality: SameValueZero (NaN matches NaN) over the
  ## strict-equality rules (BigInt by value).
  if isNumber(a) and isNumber(b):
    let fa = asNumber(a)
    let fb = asNumber(b)
    if fa != fa and fb != fb:
      return true
  let (bigH, bigEq) = jsBigIntStrictEq(rt, a, b)
  if bigH:
    return bigEq
  jsStrictEqValue(a, b)

proc setHasItem(rt: Runtime, items, v: Value): bool =
  for i in 0 ..< arrayLength(items):
    if strictValueEq(rt, arrayGet(items, i), v):
      return true
  false

proc setAddItem(rt: Runtime, items, v: Value) =
  if not setHasItem(rt, items, v):
    arrayPush(items, v)

proc setDeleteItem(rt: Runtime, items, v: Value): bool =
  for i in 0 ..< arrayLength(items):
    if strictValueEq(rt, arrayGet(items, i), v):
      for j in i ..< arrayLength(items) - 1:
        arraySet(items, j, arrayGet(items, j + 1))
      arraySetLength(items, arrayLength(items) - 1)
      return true
  false

proc mapFindIdx(rt: Runtime, items, k: Value): int =
  for i in 0 ..< arrayLength(items):
    let pair = arrayGet(items, i)
    if isArrayValue(pair) and arrayLength(pair) >= 2 and
        strictValueEq(rt, arrayGet(pair, 0), k):
      return i
  -1

proc mapSetItem(rt: Runtime, items, k, v: Value) =
  let idx = mapFindIdx(rt, items, k)
  if idx >= 0:
    arraySet(arrayGet(items, idx), 1, v)
    return
  let pair = newArrayValue(rt, 0)
  discard pushRoot(rt, pair)
  discard pushRoot(rt, k)
  discard pushRoot(rt, v)
  arrayPush(pair, k)
  arrayPush(pair, v)
  discard popRoot(rt)
  discard popRoot(rt)
  arrayPush(items, pair)
  discard popRoot(rt)

proc snapshotArray(rt: Runtime, src: Value): Value =
  ## Shallow copy of an array value (iterator snapshots).
  let arr = newArrayValue(rt, 0)
  discard pushRoot(rt, arr)
  if isArrayValue(src):
    for i in 0 ..< arrayLength(src):
      let el = arrayGet(src, i)
      discard pushRoot(rt, el)
      arrayPush(arr, el)
      discard popRoot(rt)
  discard popRoot(rt)
  arr

proc iterNextCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Iterator `next()`: shared-prototype cell over [items, index]
  ## state arrays (Set/Map/generator iteration snapshots).
  discard ctx
  discard args
  discard argc
  let state = brandedItems(rt, thisValue, iterStateKey(rt))
  if isEmpty(state):
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "Iterator.prototype.next called on incompatible receiver")
    return hostCallThrow
  let items = arrayGet(state, 0)
  let idx = int(jsToNumberValue(arrayGet(state, 1)))
  var val = undefinedValue()
  var done = true
  if idx < arrayLength(items):
    val = arrayGet(items, idx)
    arraySet(state, 1, int32Value(int32(idx + 1)))
    done = false
  let res = newObjectValue(rt)
  discard pushRoot(rt, res)
  discard pushRoot(rt, val)
  setProp(rt, res, "value", val)
  setProp(rt, res, "done", boolValue(done))
  discard popRoot(rt)
  discard popRoot(rt)
  outValue[] = res
  hostCallHandled

proc iterSelfCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Iterator `@@iterator()`: returns the receiver itself.
  discard ctx
  discard args
  discard argc
  if isEmpty(brandedItems(rt, thisValue, iterStateKey(rt))):
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "Iterator.prototype called on incompatible receiver")
    return hostCallThrow
  outValue[] = thisValue
  hostCallHandled

proc iterProtoOf(p: ProcessState, rt: Runtime): Value =
  ## Shared iterator prototype (next + @@iterator cells), built once
  ## per run and rooted through the ProcessState field.
  if p != nil and not isEmpty(p.iterProto):
    return p.iterProto
  let proto = newObjectValue(rt)
  if isEmpty(proto):
    return emptyValue()
  discard pushRoot(rt, proto)
  let nextCell = newHostFunctionValue(rt, nil,
    cast[pointer](iterNextCell))
  if not isEmpty(nextCell):
    setProp(rt, proto, "next", nextCell)
    if p != nil:
      fnPropSet(p, rt, nextCell, "name",
        newStringValueZ(rt, "next".cstring))
      fnPropSet(p, rt, nextCell, "length", int32Value(0))
  let selfCell = newHostFunctionValue(rt, nil,
    cast[pointer](iterSelfCell))
  if not isEmpty(selfCell):
    setProp(rt, proto, "@@iterator", selfCell)
  discard popRoot(rt)
  if p != nil:
    rootAsyncValue(p, rt, proto)
    p.iterProto = proto
  proto

proc makeIterator(p: ProcessState, rt: Runtime, items: Value): Value =
  ## Branded iterator over a snapshot items array ([items, index]
  ## state in one hidden slot).
  let proto = iterProtoOf(p, rt)
  let it = if isObjectValue(proto): newObjectWithPrototype(rt, proto)
    else: newObjectValue(rt)
  let state = newArrayValue(rt, 0)
  discard pushRoot(rt, it)
  discard pushRoot(rt, state)
  discard pushRoot(rt, items)
  arrayPush(state, items)
  arrayPush(state, int32Value(0))
  discard popRoot(rt)
  discard objectAddProperty(rt, it, iterStateKey(rt), state)
  discard objectSetSlotHidden(rt, it, iterStateKey(rt), true)
  discard popRoot(rt)
  discard popRoot(rt)
  it

proc brandedReceiver(rt: Runtime, outValue: ptr Value, thisValue: Value,
    key: KeyId, who: string): Value =
  ## Items array of a branded receiver; empty with the TypeError
  ## already in `outValue` (caller returns hostCallThrow).
  let items = brandedItems(rt, thisValue, key)
  if isEmpty(items):
    outValue[] = makeJsErrorValue(rt, "TypeError",
      who & " called on incompatible receiver")
  items

proc setCtorCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `new Set([iterable])` body (host cell; plain calls throw).
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  if p == nil or isEmpty(p.setProto) or not isObjectValue(thisValue) or
      bitsOf(shapePrototype(rt, objectShapeId(thisValue))) !=
        bitsOf(p.setProto):
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "Constructor Set requires 'new'")
    return hostCallThrow
  let items = newArrayValue(rt, 0)
  stampBrandedItems(rt, thisValue, setItemsKey(rt), items)
  if argc >= 1 and args != nil and not isNullOrUndefined(args[0]) and
      not isEmpty(args[0]):
    let (iterOk, arr) = tryIterableToArray(rt, args[0], outValue)
    if not iterOk:
      return hostCallThrow
    for i in 0 ..< arrayLength(arr):
      setAddItem(rt, items, arrayGet(arr, i))
  outValue[] = thisValue
  hostCallHandled

proc mapCtorCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `new Map([entries])` body (host cell; plain calls throw).
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  if p == nil or isEmpty(p.mapProto) or not isObjectValue(thisValue) or
      bitsOf(shapePrototype(rt, objectShapeId(thisValue))) !=
        bitsOf(p.mapProto):
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "Constructor Map requires 'new'")
    return hostCallThrow
  let items = newArrayValue(rt, 0)
  stampBrandedItems(rt, thisValue, mapItemsKey(rt), items)
  if argc >= 1 and args != nil and not isNullOrUndefined(args[0]) and
      not isEmpty(args[0]):
    let (iterOk, arr) = tryIterableToArray(rt, args[0], outValue)
    if not iterOk:
      return hostCallThrow
    for i in 0 ..< arrayLength(arr):
      let pair = arrayGet(arr, i)
      if not isArrayValue(pair) or arrayLength(pair) < 2:
        outValue[] = makeJsErrorValue(rt, "TypeError",
          "Iterator value is not an entry object")
        return hostCallThrow
      mapSetItem(rt, items, arrayGet(pair, 0), arrayGet(pair, 1))
  outValue[] = thisValue
  hostCallHandled

proc setAddCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  let items = brandedReceiver(rt, outValue, thisValue, setItemsKey(rt),
    "Set.prototype.add")
  if isEmpty(items):
    return hostCallThrow
  setAddItem(rt, items, valueArg(args, argc, 0))
  outValue[] = thisValue
  hostCallHandled

proc setHasCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  let items = brandedReceiver(rt, outValue, thisValue, setItemsKey(rt),
    "Set.prototype.has")
  if isEmpty(items):
    return hostCallThrow
  outValue[] = boolValue(setHasItem(rt, items, valueArg(args, argc, 0)))
  hostCallHandled

proc setDeleteCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  let items = brandedReceiver(rt, outValue, thisValue, setItemsKey(rt),
    "Set.prototype.delete")
  if isEmpty(items):
    return hostCallThrow
  outValue[] = boolValue(setDeleteItem(rt, items,
    valueArg(args, argc, 0)))
  hostCallHandled

proc setClearCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard args
  discard argc
  let items = brandedReceiver(rt, outValue, thisValue, setItemsKey(rt),
    "Set.prototype.clear")
  if isEmpty(items):
    return hostCallThrow
  arraySetLength(items, 0)
  outValue[] = undefinedValue()
  hostCallHandled

proc setForEachCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  let items = brandedReceiver(rt, outValue, thisValue, setItemsKey(rt),
    "Set.prototype.forEach")
  if isEmpty(items):
    return hostCallThrow
  let cb = valueArg(args, argc, 0)
  if not (isCell(cb) and kindOfCell(cb) == cellFunction):
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "Set.prototype.forEach callback is not a function")
    return hostCallThrow
  let thisArg = valueArg(args, argc, 1)
  let snap = snapshotArray(rt, items)
  for i in 0 ..< arrayLength(snap):
    let v = arrayGet(snap, i)
    let (res, st) = callFunction(rt, cb, @[v, v, thisValue], thisArg)
    discard p
    if st == runUncaughtThrow:
      outValue[] = res
      return hostCallThrow
    if not isRunOk(st):
      outValue[] = makeJsErrorValue(rt, "TypeError",
        "Set.prototype.forEach callback invocation failed")
      return hostCallThrow
  outValue[] = undefinedValue()
  hostCallHandled

proc setValuesCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard args
  discard argc
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  let items = brandedReceiver(rt, outValue, thisValue, setItemsKey(rt),
    "Set.prototype.values")
  if isEmpty(items):
    return hostCallThrow
  outValue[] = makeIterator(p, rt, snapshotArray(rt, items))
  hostCallHandled

proc setEntriesCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard args
  discard argc
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  let items = brandedReceiver(rt, outValue, thisValue, setItemsKey(rt),
    "Set.prototype.entries")
  if isEmpty(items):
    return hostCallThrow
  let snap = newArrayValue(rt, 0)
  discard pushRoot(rt, snap)
  for i in 0 ..< arrayLength(items):
    let v = arrayGet(items, i)
    let pair = newArrayValue(rt, 0)
    discard pushRoot(rt, pair)
    discard pushRoot(rt, v)
    arrayPush(pair, v)
    arrayPush(pair, v)
    discard popRoot(rt)
    arrayPush(snap, pair)
    discard popRoot(rt)
  outValue[] = makeIterator(p, rt, snap)
  discard popRoot(rt)
  hostCallHandled

proc mapGetCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  let items = brandedReceiver(rt, outValue, thisValue, mapItemsKey(rt),
    "Map.prototype.get")
  if isEmpty(items):
    return hostCallThrow
  let idx = mapFindIdx(rt, items, valueArg(args, argc, 0))
  outValue[] = if idx >= 0: arrayGet(arrayGet(items, idx), 1)
    else: undefinedValue()
  hostCallHandled

proc mapSetCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  let items = brandedReceiver(rt, outValue, thisValue, mapItemsKey(rt),
    "Map.prototype.set")
  if isEmpty(items):
    return hostCallThrow
  mapSetItem(rt, items, valueArg(args, argc, 0), valueArg(args, argc, 1))
  outValue[] = thisValue
  hostCallHandled

proc mapHasCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  let items = brandedReceiver(rt, outValue, thisValue, mapItemsKey(rt),
    "Map.prototype.has")
  if isEmpty(items):
    return hostCallThrow
  outValue[] = boolValue(mapFindIdx(rt, items,
    valueArg(args, argc, 0)) >= 0)
  hostCallHandled

proc mapDeleteCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  let items = brandedReceiver(rt, outValue, thisValue, mapItemsKey(rt),
    "Map.prototype.delete")
  if isEmpty(items):
    return hostCallThrow
  let idx = mapFindIdx(rt, items, valueArg(args, argc, 0))
  if idx < 0:
    outValue[] = boolValue(false)
    return hostCallHandled
  for j in idx ..< arrayLength(items) - 1:
    arraySet(items, j, arrayGet(items, j + 1))
  arraySetLength(items, arrayLength(items) - 1)
  outValue[] = boolValue(true)
  hostCallHandled

proc mapClearCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard args
  discard argc
  let items = brandedReceiver(rt, outValue, thisValue, mapItemsKey(rt),
    "Map.prototype.clear")
  if isEmpty(items):
    return hostCallThrow
  arraySetLength(items, 0)
  outValue[] = undefinedValue()
  hostCallHandled

proc mapForEachCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  let items = brandedReceiver(rt, outValue, thisValue, mapItemsKey(rt),
    "Map.prototype.forEach")
  if isEmpty(items):
    return hostCallThrow
  let cb = valueArg(args, argc, 0)
  if not (isCell(cb) and kindOfCell(cb) == cellFunction):
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "Map.prototype.forEach callback is not a function")
    return hostCallThrow
  let thisArg = valueArg(args, argc, 1)
  let snap = snapshotArray(rt, items)
  for i in 0 ..< arrayLength(snap):
    let pair = arrayGet(snap, i)
    let (res, st) = callFunction(rt, cb,
      @[arrayGet(pair, 1), arrayGet(pair, 0), thisValue], thisArg)
    if st == runUncaughtThrow:
      outValue[] = res
      return hostCallThrow
    if not isRunOk(st):
      outValue[] = makeJsErrorValue(rt, "TypeError",
        "Map.prototype.forEach callback invocation failed")
      return hostCallThrow
  outValue[] = undefinedValue()
  hostCallHandled

proc mapEntriesCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard args
  discard argc
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  let items = brandedReceiver(rt, outValue, thisValue, mapItemsKey(rt),
    "Map.prototype.entries")
  if isEmpty(items):
    return hostCallThrow
  outValue[] = makeIterator(p, rt, snapshotArray(rt, items))
  hostCallHandled

proc mapKeysCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard args
  discard argc
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  let items = brandedReceiver(rt, outValue, thisValue, mapItemsKey(rt),
    "Map.prototype.keys")
  if isEmpty(items):
    return hostCallThrow
  let snap = newArrayValue(rt, 0)
  discard pushRoot(rt, snap)
  for i in 0 ..< arrayLength(items):
    let kv = arrayGet(arrayGet(items, i), 0)
    discard pushRoot(rt, kv)
    arrayPush(snap, kv)
    discard popRoot(rt)
  outValue[] = makeIterator(p, rt, snap)
  discard popRoot(rt)
  hostCallHandled

proc mapValuesCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard args
  discard argc
  let p = if ctx != nil: cast[ProcessState](ctx) else: nil
  let items = brandedReceiver(rt, outValue, thisValue, mapItemsKey(rt),
    "Map.prototype.values")
  if isEmpty(items):
    return hostCallThrow
  let snap = newArrayValue(rt, 0)
  discard pushRoot(rt, snap)
  for i in 0 ..< arrayLength(items):
    let vv = arrayGet(arrayGet(items, i), 1)
    discard pushRoot(rt, vv)
    arrayPush(snap, vv)
    discard popRoot(rt)
  outValue[] = makeIterator(p, rt, snap)
  discard popRoot(rt)
  hostCallHandled

proc sizeGetCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `size` accessor body (`ctx` kind: 0 = Set, 1 = Map).
  discard args
  discard argc
  let isMap = cast[int](ctx) != 0
  let key = if isMap: mapItemsKey(rt) else: setItemsKey(rt)
  let who = if isMap: "Map.prototype.size" else: "Set.prototype.size"
  let items = brandedReceiver(rt, outValue, thisValue, key, who)
  if isEmpty(items):
    return hostCallThrow
  outValue[] = int32Value(int32(arrayLength(items)))
  hostCallHandled

proc buildSetSingleton*(p: ProcessState, rt: Runtime): Value =
  ## Cached `Set` constructor cell with prototype methods (Date
  ## pattern): instances are branded plain objects (hidden items).
  if p == nil or rt == nil:
    return emptyValue()
  if not isEmpty(p.setCtor):
    return p.setCtor
  let ctor = newHostFunctionValue(rt, cast[pointer](p),
    cast[pointer](setCtorCell))
  if isEmpty(ctor):
    return emptyValue()
  discard pushRoot(rt, ctor)
  let proto = fnPrototype(p, rt, ctor, true)
  if isObjectValue(proto):
    let valuesCell = newHostFunctionValue(rt, cast[pointer](p),
      cast[pointer](setValuesCell))
    for (mname, mfn) in [
        ("add", setAddCell), ("has", setHasCell),
        ("delete", setDeleteCell), ("clear", setClearCell),
        ("forEach", setForEachCell),
        ("entries", setEntriesCell)]:
      let cell = newHostFunctionValue(rt, cast[pointer](p),
        cast[pointer](mfn))
      if not isEmpty(cell):
        setProp(rt, proto, mname, cell)
        fnPropSet(p, rt, cell, "name", newStringValueZ(rt, mname.cstring))
        fnPropSet(p, rt, cell, "length", int32Value(1))
    if not isEmpty(valuesCell):
      setProp(rt, proto, "values", valuesCell)
      setProp(rt, proto, "keys", valuesCell)
      setProp(rt, proto, "@@iterator", valuesCell)
      fnPropSet(p, rt, valuesCell, "name",
        newStringValueZ(rt, "values".cstring))
      fnPropSet(p, rt, valuesCell, "length", int32Value(0))
    let sizeCell = newHostFunctionValue(rt, cast[pointer](0),
      cast[pointer](sizeGetCell))
    if not isEmpty(sizeCell):
      discard objectDefineAccessor(rt, proto,
        internKeyZ(rt, "size".cstring), sizeCell, undefinedValue())
  fnPropSet(p, rt, ctor, "name", newStringValueZ(rt, "Set".cstring))
  fnPropSet(p, rt, ctor, "length", int32Value(0))
  discard popRoot(rt)
  rootAsyncValue(p, rt, ctor)
  p.setCtor = ctor
  p.setProto = proto
  ctor

proc buildMapSingleton*(p: ProcessState, rt: Runtime): Value =
  ## Cached `Map` constructor cell with prototype methods (Date
  ## pattern): instances are branded plain objects (hidden pairs).
  if p == nil or rt == nil:
    return emptyValue()
  if not isEmpty(p.mapCtor):
    return p.mapCtor
  let ctor = newHostFunctionValue(rt, cast[pointer](p),
    cast[pointer](mapCtorCell))
  if isEmpty(ctor):
    return emptyValue()
  discard pushRoot(rt, ctor)
  let proto = fnPrototype(p, rt, ctor, true)
  if isObjectValue(proto):
    for (mname, mfn) in [
        ("get", mapGetCell), ("set", mapSetCell),
        ("has", mapHasCell), ("delete", mapDeleteCell),
        ("clear", mapClearCell), ("forEach", mapForEachCell),
        ("entries", mapEntriesCell), ("keys", mapKeysCell),
        ("values", mapValuesCell)]:
      let cell = newHostFunctionValue(rt, cast[pointer](p),
        cast[pointer](mfn))
      if not isEmpty(cell):
        setProp(rt, proto, mname, cell)
        fnPropSet(p, rt, cell, "name", newStringValueZ(rt, mname.cstring))
        fnPropSet(p, rt, cell, "length", int32Value(1))
    let entriesCell = getProp(rt, proto, "entries")
    if isObjectValue(proto) and not isEmpty(entriesCell):
      setProp(rt, proto, "@@iterator", entriesCell)
    let sizeCell = newHostFunctionValue(rt, cast[pointer](1),
      cast[pointer](sizeGetCell))
    if not isEmpty(sizeCell):
      discard objectDefineAccessor(rt, proto,
        internKeyZ(rt, "size".cstring), sizeCell, undefinedValue())
  fnPropSet(p, rt, ctor, "name", newStringValueZ(rt, "Map".cstring))
  fnPropSet(p, rt, ctor, "length", int32Value(0))
  discard popRoot(rt)
  rootAsyncValue(p, rt, ctor)
  p.mapCtor = ctor
  p.mapProto = proto
  ctor

# --- Generators -------------------------------------------------------------
# Generator objects are branded plain objects (hidden fn/args/this/
# handle/state slots) on a shared prototype (next/return/throw +
# @@iterator). Bodies compile as plain procs whose `yield` suspends
# via jsOpYield; the driver starts them lazily through the loader
# starter (executeFunctionSuspended) and resumes through the
# resumer (mode 0 sent value, 1 throw, 2 return completion). The
# yielded value rides the promises yieldedValues table by handle.

proc genKey(rt: Runtime, suffix: string): KeyId =
  let s = "\x01carneGen" & suffix
  internKey(rt, cast[ptr UncheckedArray[char]](addr s[0]), s.len)

proc genSlotOf(rt: Runtime, obj: Value, suffix: string):
    tuple[found: bool, val: Value] =
  if not isObjectValue(obj):
    return (false, emptyValue())
  let found = objectLookupOwn(rt, obj, genKey(rt, suffix))
  if found.found: (true, found.value) else: (false, emptyValue())

proc stampGenSlot(rt: Runtime, obj: Value, suffix: string, val: Value) =
  discard pushRoot(rt, obj)
  discard pushRoot(rt, val)
  let key = genKey(rt, suffix)
  discard objectAddProperty(rt, obj, key, val)
  discard objectSetSlotHidden(rt, obj, key, true)
  discard popRoot(rt)
  discard popRoot(rt)

proc genResultObj(rt: Runtime, v: Value, done: bool): Value =
  result = newObjectValue(rt)
  discard pushRoot(rt, result)
  discard pushRoot(rt, v)
  setProp(rt, result, "value", v)
  setProp(rt, result, "done", boolValue(done))
  discard popRoot(rt)
  discard popRoot(rt)

proc genStateOf(rt: Runtime, obj: Value): tuple[found: bool, st: int32] =
  let (found, val) = genSlotOf(rt, obj, "State")
  if not found:
    return (false, 0'i32)
  (true, int32(jsToNumberValue(val)))

proc genSettledValue(p: ProcessState, promise: Value):
    tuple[found: bool, rejected: bool, v: Value] =
  ## Settled value of a host promise entry (generator bodies run as
  ## coroutines, so terminal driver results arrive as the minted
  ## orphan promise rather than the body's return value).
  if p == nil:
    return (false, false, emptyValue())
  let (id, ok) = jsPromises.entryByValue(p, promise)
  if not ok or id notin p.promises:
    return (false, false, emptyValue())
  let e = p.promises[id]
  (true, e.state == psRejected, e.value)

proc genDriveSync(p: ProcessState, rt: Runtime, thisValue: Value, mode: int32,
    sent: Value, outValue: ptr Value): cint =
  ## Shared next/throw/return driver (mode 0/1/2): state machine
  ## created -> suspended <-> running -> completed over the parked
  ## context handle.
  let (foundState, st) = genStateOf(rt, thisValue)
  if not foundState:
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "generator method called on incompatible receiver")
    return hostCallThrow
  if st == 2:
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "generator is already running")
    return hostCallThrow
  if st == 3:
    if mode == 1:
      outValue[] = sent
      return hostCallThrow
    outValue[] = genResultObj(rt,
      if mode == 2: sent else: undefinedValue(), true)
    return hostCallHandled
  if st == 0:
    if mode == 1:
      stampGenSlot(rt, thisValue, "State", int32Value(3))
      outValue[] = sent
      return hostCallThrow
    if mode == 2:
      stampGenSlot(rt, thisValue, "State", int32Value(3))
      outValue[] = genResultObj(rt, sent, true)
      return hostCallHandled
  if p == nil or p.starter == nil or p.resumer == nil:
    outValue[] = makeJsErrorValue(rt, "Error",
      "generator driver unavailable")
    return hostCallThrow
  stampGenSlot(rt, thisValue, "State", int32Value(2))
  var res: tuple[result: Value, status: int32, handle: uint64]
  var oldHandle = 0'u64
  if st == 0:
    let fnVal = genSlotOf(rt, thisValue, "Fn").val
    let thisVal = genSlotOf(rt, thisValue, "This").val
    let arrV = genSlotOf(rt, thisValue, "Args").val
    var items: seq[Value] = @[]
    if genSlotOf(rt, thisValue, "Kind").val == int32Value(1):
      # Class-method bodies: (__this, userArgs...) slot convention.
      items.add(thisVal)
      if isArrayValue(arrV):
        for i in 0 ..< arrayLength(arrV):
          items.add(arrayGet(arrV, i))
    else:
      # Function bodies: (__genThis, __genArgsArray) convention.
      items.add(thisVal)
      items.add(arrV)
    res = p.starter(fnVal, items, thisVal)
  else:
    oldHandle = uint64(jsToNumberValue(
      genSlotOf(rt, thisValue, "Handle").val))
    if p != nil:
      p.genResumeStack.add((thisValue, mode, sent))
    res = p.resumer(oldHandle, mode, sent)
    if p != nil and p.genResumeStack.len > 0:
      p.genResumeStack.setLen(p.genResumeStack.len - 1)
  if res.status == runSuspended:
    stampGenSlot(rt, thisValue, "State", int32Value(1))
    stampGenSlot(rt, thisValue, "Handle", doubleValue(float64(res.handle)))
    var yielded = undefinedValue()
    if res.handle in p.yieldedValues:
      yielded = p.yieldedValues[res.handle]
      p.yieldedValues.del(res.handle)
    outValue[] = genResultObj(rt, yielded, false)
    return hostCallHandled
  stampGenSlot(rt, thisValue, "State", int32Value(3))
  let termHandle = if oldHandle != 0: oldHandle else: res.handle
  if termHandle != 0 and termHandle in p.suspendedTasks:
    p.suspendedTasks.del(termHandle)
  if res.status == runUncaughtThrow:
    var thrown = res.result
    if jsPromises.isPromiseValue(p, thrown):
      let (fFound, _, fVal) = genSettledValue(p, thrown)
      if fFound:
        thrown = fVal
    outValue[] = thrown
    return hostCallThrow
  if res.status == runReturn or res.status == runDone:
    var retVal = res.result
    if jsPromises.isPromiseValue(p, retVal):
      let (fFound, fRej, fVal) = genSettledValue(p, retVal)
      if fFound and not fRej:
        retVal = fVal
    outValue[] = genResultObj(rt, retVal, true)
    return hostCallHandled
  outValue[] = makeJsErrorValue(rt, "Error",
    "generator execution failed (status " & $res.status & ")")
  hostCallThrow

proc genIsAsyncGen(rt: Runtime, obj: Value): bool =
  ## Whether a branded generator object is an async generator.
  let (found, val) = genSlotOf(rt, obj, "Async")
  found and val == int32Value(1)

proc genUnwrapTerminal(p: ProcessState, resVal: Value): Value =
  ## Coroutine terminal results arrive as the orphan promise; read
  ## back its settled value.
  if jsPromises.isPromiseValue(p, resVal):
    let (fFound, _, fVal) = genSettledValue(p, resVal)
    if fFound:
      return fVal
  resVal

proc genSettlePending(p: ProcessState, rt: Runtime, genObj: Value,
    rejected: bool, v: Value) =
  ## Settle the pending consumer promise of an async generator.
  let (found, pendVal) = genSlotOf(rt, genObj, "Pending")
  if not found or isEmpty(pendVal):
    return
  stampGenSlot(rt, genObj, "Pending", emptyValue())
  jsPromises.settlePromise(p, rt, pendVal, rejected, v)

proc genSegmentOutcome(p: ProcessState, rt: Runtime, genObj: Value,
    res: tuple[result: Value, status: int32, handle: uint64],
    oldHandle: uint64): bool =
  ## Segment-end handling (shared by the synchronous pump and the
  ## resume hook): stamps state, settles the pending consumer
  ## promise on yield/completion. Returns true when settled.
  if res.status == runSuspended:
    stampGenSlot(rt, genObj, "State", int32Value(1))
    stampGenSlot(rt, genObj, "Handle",
      doubleValue(float64(res.handle)))
    p.genByHandle[res.handle] = genObj
    if res.handle in p.yieldedValues:
      let yielded = p.yieldedValues[res.handle]
      p.yieldedValues.del(res.handle)
      genSettlePending(p, rt, genObj, false,
        genResultObj(rt, yielded, false))
      return true
    return false
  stampGenSlot(rt, genObj, "State", int32Value(3))
  let termHandle = if oldHandle != 0: oldHandle else: res.handle
  if termHandle != 0 and termHandle in p.suspendedTasks:
    p.suspendedTasks.del(termHandle)
  if termHandle != 0 and termHandle in p.genByHandle:
    p.genByHandle.del(termHandle)
  stampGenSlot(rt, genObj, "Handle", emptyValue())
  if res.status == runUncaughtThrow:
    genSettlePending(p, rt, genObj, true,
      genUnwrapTerminal(p, res.result))
  elif res.status == runReturn or res.status == runDone:
    genSettlePending(p, rt, genObj, false,
      genResultObj(rt, genUnwrapTerminal(p, res.result), true))
  else:
    genSettlePending(p, rt, genObj, true, makeJsErrorValue(rt, "Error",
      "generator execution failed (status " & $res.status & ")"))
  true

proc genDriveSegment(p: ProcessState, rt: Runtime, genObj: Value,
    mode: int32, sent: Value): bool =
  ## One synchronous segment for an async-generator request (the
  ## pending consumer promise was already stamped by the caller).
  let (foundState, st) = genStateOf(rt, genObj)
  discard foundState
  stampGenSlot(rt, genObj, "State", int32Value(2))
  var res: tuple[result: Value, status: int32, handle: uint64]
  var oldHandle = 0'u64
  if st == 0:
    let fnVal = genSlotOf(rt, genObj, "Fn").val
    let thisVal = genSlotOf(rt, genObj, "This").val
    let arrV = genSlotOf(rt, genObj, "Args").val
    var items: seq[Value] = @[]
    if genSlotOf(rt, genObj, "Kind").val == int32Value(1):
      items.add(thisVal)
      if isArrayValue(arrV):
        for i in 0 ..< arrayLength(arrV):
          items.add(arrayGet(arrV, i))
    else:
      items.add(thisVal)
      items.add(arrV)
    res = p.starter(fnVal, items, thisVal)
  else:
    oldHandle = uint64(jsToNumberValue(
      genSlotOf(rt, genObj, "Handle").val))
    if p != nil:
      p.genResumeStack.add((genObj, mode, sent))
    res = p.resumer(oldHandle, mode, sent)
    if p != nil and p.genResumeStack.len > 0:
      p.genResumeStack.setLen(p.genResumeStack.len - 1)
  genSegmentOutcome(p, rt, genObj, res, oldHandle)

proc genPumpQueue(p: ProcessState, rt: Runtime, genObj: Value) =
  ## Drive queued async-generator requests while each settles
  ## synchronously (loop, not recursion, for long queues).
  while true:
    let (foundQ, qArr) = genSlotOf(rt, genObj, "Queue")
    if not foundQ or not isArrayValue(qArr) or arrayLength(qArr) == 0:
      return
    let req = arrayGet(qArr, 0)
    for j in 0 ..< arrayLength(qArr) - 1:
      arraySet(qArr, j, arrayGet(qArr, j + 1))
    arraySetLength(qArr, arrayLength(qArr) - 1)
    let mode = int32(jsToNumberValue(arrayGet(req, 0)))
    let sent = arrayGet(req, 1)
    let promObj = arrayGet(req, 2)
    stampGenSlot(rt, genObj, "Pending", promObj)
    let (foundSt, stVal) = genSlotOf(rt, genObj, "State")
    if foundSt and int32(jsToNumberValue(stVal)) == 3:
      # Completed while requests were queued: settle them like
      # genDriveAsync does for late requests (driving a segment
      # would resume a cleared handle).
      if mode == 1:
        jsPromises.settlePromise(p, rt, promObj, true, sent)
      else:
        jsPromises.settlePromise(p, rt, promObj, false,
          genResultObj(rt, if mode == 2: sent else: undefinedValue(),
            true))
      continue
    if not genDriveSegment(p, rt, genObj, mode, sent):
      return

proc genAfterSegment(p: ProcessState, rt: Runtime, handle: uint64,
    result: Value, status: int32) =
  ## `genResumeHook` body: a parked async segment ended (yield,
  ## await-park, completion, or throw) under the promise resumer.
  if p == nil or handle notin p.genByHandle:
    return
  let genObj = p.genByHandle[handle]
  let settled = genSegmentOutcome(p, rt, genObj,
    (result: result, status: status, handle: handle), handle)
  if settled:
    genPumpQueue(p, rt, genObj)

proc genDriveAsync(p: ProcessState, rt: Runtime, thisValue: Value,
    mode: int32, sent: Value, outValue: ptr Value): cint =
  ## Async-generator next/throw/return: every request returns a
  ## promise settling at the next yield/completion; requests made
  ## while one is in flight queue in order.
  let (foundState, st) = genStateOf(rt, thisValue)
  if not foundState:
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "generator method called on incompatible receiver")
    return hostCallThrow
  if p != nil and p.genResumeHook == nil:
    p.genResumeHook = genAfterSegment
  let promObj = jsPromises.newPendingPromise(p, rt)
  if st == 3:
    if mode == 1:
      jsPromises.settlePromise(p, rt, promObj, true, sent)
    else:
      jsPromises.settlePromise(p, rt, promObj, false,
        genResultObj(rt, if mode == 2: sent else: undefinedValue(),
          true))
    outValue[] = promObj
    return hostCallHandled
  if st == 0 and mode != 0:
    stampGenSlot(rt, thisValue, "State", int32Value(3))
    if mode == 1:
      jsPromises.settlePromise(p, rt, promObj, true, sent)
    else:
      jsPromises.settlePromise(p, rt, promObj, false,
        genResultObj(rt, sent, true))
    outValue[] = promObj
    return hostCallHandled
  let (pendFound, pendVal) = genSlotOf(rt, thisValue, "Pending")
  if pendFound and not isEmpty(pendVal):
    var qArr = genSlotOf(rt, thisValue, "Queue").val
    if not isArrayValue(qArr):
      qArr = newArrayValue(rt, 0)
      stampGenSlot(rt, thisValue, "Queue", qArr)
    let req = newArrayValue(rt, 0)
    discard pushRoot(rt, req)
    discard pushRoot(rt, qArr)
    discard pushRoot(rt, promObj)
    arrayPush(req, int32Value(mode))
    arrayPush(req, sent)
    arrayPush(req, promObj)
    arrayPush(qArr, req)
    discard popRoot(rt)
    discard popRoot(rt)
    discard popRoot(rt)
    outValue[] = promObj
    return hostCallHandled
  if p == nil or p.starter == nil or p.resumer == nil:
    jsPromises.settlePromise(p, rt, promObj, true,
      makeJsErrorValue(rt, "Error", "generator driver unavailable"))
    outValue[] = promObj
    return hostCallHandled
  stampGenSlot(rt, thisValue, "Pending", promObj)
  discard genDriveSegment(p, rt, thisValue, mode, sent)
  genPumpQueue(p, rt, thisValue)
  outValue[] = promObj
  hostCallHandled

proc genDrive(p: ProcessState, rt: Runtime, thisValue: Value, mode: int32,
    sent: Value, outValue: ptr Value): cint =
  ## next/throw/return dispatch: sync generators drive inline,
  ## async generators return per-request promises.
  if genIsAsyncGen(rt, thisValue):
    genDriveAsync(p, rt, thisValue, mode, sent, outValue)
  else:
    genDriveSync(p, rt, thisValue, mode, sent, outValue)

proc genNextCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  genDrive(cast[ProcessState](ctx), rt, thisValue, 0,
    valueArg(args, argc, 0), outValue)

proc genThrowCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  genDrive(cast[ProcessState](ctx), rt, thisValue, 1,
    valueArg(args, argc, 0), outValue)

proc genReturnCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  genDrive(cast[ProcessState](ctx), rt, thisValue, 2,
    valueArg(args, argc, 0), outValue)

proc genSelfCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard args
  discard argc
  if not genStateOf(rt, thisValue).found:
    outValue[] = makeJsErrorValue(rt, "TypeError",
      "generator @@iterator called on incompatible receiver")
    return hostCallThrow
  outValue[] = thisValue
  hostCallHandled

proc genProtoOf(p: ProcessState, rt: Runtime): Value =
  ## Shared generator prototype (next/return/throw + @@iterator),
  ## built once per run and rooted on the ProcessState.
  if p != nil and not isEmpty(p.genProto):
    return p.genProto
  let proto = newObjectValue(rt)
  if isEmpty(proto):
    return emptyValue()
  discard pushRoot(rt, proto)
  for (mname, mfn, mlen) in [
      ("next", genNextCell, 0'i32), ("return", genReturnCell, 1'i32),
      ("throw", genThrowCell, 1'i32)]:
    let cell = newHostFunctionValue(rt, cast[pointer](p),
      cast[pointer](mfn))
    if not isEmpty(cell):
      setProp(rt, proto, mname, cell)
      if p != nil:
        fnPropSet(p, rt, cell, "name", newStringValueZ(rt, mname.cstring))
        fnPropSet(p, rt, cell, "length", int32Value(mlen))
  let selfCell = newHostFunctionValue(rt, nil,
    cast[pointer](genSelfCell))
  if not isEmpty(selfCell):
    setProp(rt, proto, "@@iterator", selfCell)
  discard popRoot(rt)
  if p != nil:
    rootAsyncValue(p, rt, proto)
    p.genProto = proto
  proto

proc implSysGenCreate*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, fnVal, thisVal, argsArr: Value,
    kind: int32 = 0, isAsyncGen: bool = false): Value =
  ## Factory target for generator functions (kind 0: body proc takes
  ## `__genThis` + raw args array) and class generator methods
  ## (kind 1: member proc takes `__this` + user args). Mints the
  ## branded generator object in `created` state (body starts on
  ## first `next()` through the starter).
  let proto = genProtoOf(p, ctx)
  let obj = if isObjectValue(proto): newObjectWithPrototype(ctx, proto)
    else: newObjectValue(ctx)
  if isEmpty(obj):
    return throwError(ctx, "generator allocation failed", exception,
      "Error")
  stampGenSlot(ctx, obj, "Fn", fnVal)
  stampGenSlot(ctx, obj, "Args", argsArr)
  stampGenSlot(ctx, obj, "This", thisVal)
  stampGenSlot(ctx, obj, "State", int32Value(0))
  stampGenSlot(ctx, obj, "Kind", int32Value(kind))
  stampGenSlot(ctx, obj, "Async",
    int32Value(if isAsyncGen: 1 else: 0))
  obj

proc implSysIteratorOf*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, v: Value): Value =
  ## `yield*` operand: the value itself when it is an iterator
  ## (has a callable `next`), else its `@@iterator` result.
  ## Arrays/strings take the branded-iterator machinery directly
  ## (their prototypes carry no @@iterator cell in this engine).
  if isArrayValue(v):
    return makeIterator(p, ctx, v)
  if isStringCellValue(v):
    let arr = newArrayValue(ctx, 0)
    if isEmpty(arr):
      return throwError(ctx, "iterator allocation failed", exception,
        "Error")
    discard pushRoot(ctx, arr)
    pushStringCodePoints(ctx, arr, v)
    discard popRoot(ctx)
    return makeIterator(p, ctx, arr)
  let nextFn = lookupMethodValue(ctx, exception, v, "next")
  if not isEmpty(exception[]):
    return emptyValue()
  if isCell(nextFn) and kindOfCell(nextFn) == cellFunction:
    return v
  let iterFn = lookupMethodValue(ctx, exception, v, "@@iterator")
  if not isEmpty(exception[]):
    return emptyValue()
  if not (isCell(iterFn) and kindOfCell(iterFn) == cellFunction):
    return throwError(ctx, "value is not iterable", exception,
      "TypeError")
  let (res, st) = callFunction(ctx, iterFn, @[], v)
  if st == runUncaughtThrow:
    exception[] = res
    return emptyValue()
  if not isRunOk(st):
    return throwError(ctx, "iterator.next is not a function",
      exception, "TypeError")
  res

proc implSysIsGenerator*(ctx: Runtime, exception: ptr Value,
    v: Value): Value =
  ## Brand test for the for-of desugar branch (generators drive the
  ## iterator loop; everything else takes the indexed loop).
  discard exception
  boolValue(genStateOf(ctx, v).found)

proc implSysIsAsyncGenerator*(ctx: Runtime, exception: ptr Value,
    v: Value): Value =
  ## Async brand test for the for-await desugar branch.
  discard exception
  boolValue(genIsAsyncGen(ctx, v))

proc implSysGetIterator*(ctx: Runtime, exception: ptr Value,
    v: Value): Value =
  ## The iterator for a for-of/for-await header value: generators
  ## and async generators are their own iterators; other protocol
  ## iterables go through @@iterator (result validated, next
  ## callable). Throws through `exception`.
  if genStateOf(ctx, v).found or genIsAsyncGen(ctx, v):
    return v
  let iterFn = lookupMethodValue(ctx, exception, v, "@@iterator")
  if not isEmpty(exception[]):
    return emptyValue()
  if not (isCell(iterFn) and kindOfCell(iterFn) == cellFunction):
    return throwError(ctx, "value is not iterable", exception, "TypeError")
  let (iterRes, iterSt) = callFunction(ctx, iterFn, @[], v)
  if iterSt == runUncaughtThrow:
    exception[] = iterRes
    return emptyValue()
  if not isRunOk(iterSt):
    return throwError(ctx, "value is not iterable", exception, "TypeError")
  if isEmpty(iterResultObject(ctx, exception, iterRes)):
    return emptyValue()
  let nextFn = lookupMethodValue(ctx, exception, iterRes, "next")
  if not isEmpty(exception[]):
    return emptyValue()
  if not (isCell(nextFn) and kindOfCell(nextFn) == cellFunction):
    return throwError(ctx, "iterator.next is not a function",
      exception, "TypeError")
  iterRes

proc implSysIsProtocolIterable*(ctx: Runtime, exception: ptr Value,
    v: Value): Value =
  ## Branch test for the for-of desugar: protocol iterables other
  ## than arrays/strings/generators drive live (materializing an
  ## infinite iterator would hang). Lookup only: @@iterator is
  ## not invoked here (its call count is observable).
  if isArrayValue(v) or isStringCellValue(v) or
      genStateOf(ctx, v).found or genIsAsyncGen(ctx, v):
    return boolValue(false)
  let iterFn = lookupMethodValue(ctx, exception, v, "@@iterator")
  if not isEmpty(exception[]):
    return emptyValue()
  boolValue(isCell(iterFn) and kindOfCell(iterFn) == cellFunction)

proc implSysIteratorClose*(ctx: Runtime, exception: ptr Value,
    v: Value): Value =
  ## Iterator close on abrupt for-of exit: call `return()` when the
  ## iterator provides one (generator finally blocks run there).
  let retFn = lookupMethodValue(ctx, exception, v, "return")
  if not isEmpty(exception[]):
    return emptyValue()
  if isCell(retFn) and kindOfCell(retFn) == cellFunction:
    let (res, st) = callFunction(ctx, retFn, @[], v)
    if st == runUncaughtThrow:
      exception[] = res
      return emptyValue()
    if not isRunOk(st):
      return throwError(ctx, "iterator return is not callable",
        exception, "TypeError")
    if isEmpty(iterResultObject(ctx, exception, res)):
      return emptyValue()
    return res
  undefinedValue()

proc iterResultObject(ctx: Runtime, exception: ptr Value,
    res: Value): Value =
  ## Validate an iterator-protocol result (must be an object).
  if not (isObjectValue(res) or (isCell(res) and
      kindOfCell(res) in {cellArray, cellFunction})):
    return throwError(ctx, "iterator result is not an object",
      exception, "TypeError")
  res

proc implSysYieldStarThrow*(ctx: Runtime, exception: ptr Value,
    it: Value, errVal: Value): Value =
  ## `yield*` throw forwarding: call the inner iterator's `throw`
  ## with the outer throw value. A missing/non-callable `throw`
  ## closes the inner iterator (its `return()`, when present) and
  ## raises TypeError; an abrupt inner throw propagates as-is.
  let thr = lookupMethodValue(ctx, exception, it, "throw")
  if not isEmpty(exception[]):
    return emptyValue()
  if not (isCell(thr) and kindOfCell(thr) == cellFunction):
    discard implSysIteratorClose(ctx, exception, it)
    if not isEmpty(exception[]):
      return emptyValue()
    return throwError(ctx, "iterator throw method is not callable",
      exception, "TypeError")
  let (res, st) = callFunction(ctx, thr, @[errVal], it)
  if st == runUncaughtThrow:
    exception[] = res
    return emptyValue()
  if not isRunOk(st):
    return throwError(ctx, "iterator throw method is not callable",
      exception, "TypeError")
  iterResultObject(ctx, exception, res)

proc implSysYieldStarReturn*(ctx: Runtime, exception: ptr Value,
    it: Value, retVal: Value): Value =
  ## `yield*` return forwarding: call the inner iterator's
  ## `return` with the outer return value; a missing/non-callable
  ## `return` completes delegation with `{value: retVal,
  ## done: true}`. An abrupt inner return propagates as-is.
  let ret = lookupMethodValue(ctx, exception, it, "return")
  if not isEmpty(exception[]):
    return emptyValue()
  if not (isCell(ret) and kindOfCell(ret) == cellFunction):
    return genResultObj(ctx, retVal, true)
  let (res, st) = callFunction(ctx, ret, @[retVal], it)
  if st == runUncaughtThrow:
    exception[] = res
    return emptyValue()
  if not isRunOk(st):
    return throwError(ctx, "iterator return method is not callable",
      exception, "TypeError")
  iterResultObject(ctx, exception, res)

proc implSysGenResumeInfo*(p: ProcessState, ctx: Runtime,
    exception: ptr Value): Value =
  ## `[mode, value]` of the innermost live generator drive (mode
  ## 0 next / 1 throw / 2 return), read by the `yield*` desugar's
  ## finally when a return completion lands on its yield.
  discard exception
  let arr = newArrayValue(ctx, 0)
  if isEmpty(arr):
    return arr
  discard pushRoot(ctx, arr)
  if p != nil and p.genResumeStack.len > 0:
    let top = p.genResumeStack[^1]
    discard pushRoot(ctx, top.val)
    arrayPush(arr, int32Value(top.mode))
    arrayPush(arr, top.val)
    discard popRoot(ctx)
  else:
    arrayPush(arr, int32Value(0))
    arrayPush(arr, undefinedValue())
  discard popRoot(ctx)
  arr

proc implSysTaggedParts*(p: ProcessState, ctx: Runtime,
    exception: ptr Value, cooked, raw: Value): Value =
  ## Tagged-template strings array: attach `raw` via the array
  ## expando side table (core property writes ignore expandos on
  ## array cells; freezing is a documented deviation).
  discard exception
  if isArrayValue(cooked) and isArrayValue(raw):
    if p != nil:
      arrPropSet(p, ctx, cooked, "raw", raw)
    else:
      setProp(ctx, cooked, "raw", raw)
  cooked

proc implSysPrivGet*(ctx: Runtime, exception: ptr Value,
    recv: Value, meta: Value, nameVal: Value): Value =
  ## `this.#x` read with brand check (same-class instances may
  ## access each other's privates, like JS).
  if isEmpty(recv) or isNullOrUndefined(recv):
    return throwError(ctx,
      "cannot read private member of null or undefined", exception,
      "TypeError")
  if not privBrandOk(ctx, recv, meta):
    return throwError(ctx,
      "cannot read private member from an object whose class did " &
      "not declare it", exception, "TypeError")
  let key = privMangledKey(ctx, meta, nameVal)
  let found = objectLookupOwn(ctx, recv, key)
  if found.found:
    if isCell(found.value) and kindOfCell(found.value) == cellAccessor:
      let desc = objectAccessorOwn(ctx, recv, key)
      return privInvokeAccessor(ctx, exception, recv, desc.get,
        desc.set, undefinedValue(), true)
    return found.value
  # Private methods/accessors live on the class-chain
  # methods/statics objects under the same mangled key (brand check
  # already passed above).
  var curMeta = meta
  var guard = 0
  while isClassMeta(ctx, curMeta) and guard < 10000:
    for holderName in ["methods", "statics"]:
      let holder = getProp(ctx, curMeta, holderName)
      if isObjectValue(holder):
        let desc = objectAccessorOwn(ctx, holder, key)
        if desc.code == 2:
          return privInvokeAccessor(ctx, exception, recv, desc.get,
            desc.set, undefinedValue(), true)
        let hit = objectLookupOwn(ctx, holder, key)
        if hit.found:
          return hit.value
    let nxt = objectLookupOwn(ctx, curMeta,
      internKeyZ(ctx, "base".cstring))
    if not nxt.found:
      break
    curMeta = nxt.value
    inc guard
  undefinedValue()

proc implSysPrivSet*(ctx: Runtime, exception: ptr Value,
    recv: Value, meta: Value, nameVal: Value, v: Value): Value =
  ## `this.#x = v` with the same brand check; yields the value.
  if isEmpty(recv) or isNullOrUndefined(recv):
    return throwError(ctx,
      "cannot write private member of null or undefined", exception,
      "TypeError")
  if not privBrandOk(ctx, recv, meta):
    return throwError(ctx,
      "cannot write private member from an object whose class did " &
      "not declare it", exception, "TypeError")
  let key = privMangledKey(ctx, meta, nameVal)
  # A private accessor on the class chain intercepts the write
  # (it wins over data storage, which JS forbids coexisting anyway).
  var curMeta = meta
  var guard = 0
  while isClassMeta(ctx, curMeta) and guard < 10000:
    for holderName in ["methods", "statics"]:
      let holder = getProp(ctx, curMeta, holderName)
      if isObjectValue(holder):
        let desc = objectAccessorOwn(ctx, holder, key)
        if desc.code == 2:
          return privInvokeAccessor(ctx, exception, recv, desc.get,
            desc.set, v, false)
    let nxt = objectLookupOwn(ctx, curMeta,
      internKeyZ(ctx, "base".cstring))
    if not nxt.found:
      break
    curMeta = nxt.value
    inc guard
  discard objectAddProperty(ctx, recv, key, v)
  discard objectSetSlotHidden(ctx, recv, key, true)
  v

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
    let arr = newArrayValue(ctx, 0)
    discard pushRoot(ctx, arr)
    pushStringCodePoints(ctx, arr, flat)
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
  module.noWrapperLines()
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
      implsysObjAssign(module.ctx.process, ctx, exception, target, srcs)

    module.registerFn sysObjHasOwn(o: Value, k: Value):
      ## Object.hasOwn(obj, key) -> boolean
      implsysObjHasOwn(module.ctx.process, ctx, exception, o, k)

    module.registerFn sysObjFromEntries(a: Value):
      ## Object.fromEntries(entries) -> object
      implsysObjFromEntries(ctx, exception, a)

    module.registerFn sysObjDefineProperty(o: Value, k: Value, d: Value):
      ## Object.defineProperty(obj, key, descriptor) -> obj
      implsysObjDefineProperty(module.ctx.process, ctx, exception, o, k, d)

    module.registerFn sysObjGetOwnPropertyDescriptor(o: Value, k: Value):
      ## Object.getOwnPropertyDescriptor(obj, key) -> descriptor | undefined
      implsysObjGetOwnPropertyDescriptor(module.ctx.process, ctx,
        exception, o, k)

    module.registerFn sysObjCreate(proto: Value, props: Value):
      ## Object.create(proto[, descriptors]) -> object
      implsysObjCreate(module.ctx.process, ctx, exception, proto, props)

    module.registerFn sysObjFreeze(o: Value):
      ## Object.freeze(obj) -> obj
      implsysObjFreeze(ctx, exception, o)

    module.registerFn sysObjSeal(o: Value):
      ## Object.seal(obj) -> obj
      implsysObjSeal(ctx, exception, o)

    module.registerFn sysObjPreventExtensions(o: Value):
      ## Object.preventExtensions(obj) -> obj
      implsysObjPreventExtensions(ctx, exception, o)

    module.registerFn sysObjIsFrozen(o: Value):
      ## Object.isFrozen(obj) -> boolean
      implsysObjIsFrozen(ctx, exception, o)

    module.registerFn sysObjIsSealed(o: Value):
      ## Object.isSealed(obj) -> boolean
      implsysObjIsSealed(ctx, exception, o)

    module.registerFn sysObjIsExtensible(o: Value):
      ## Object.isExtensible(obj) -> boolean
      implsysObjIsExtensible(ctx, exception, o)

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
  floor: undefined,
  ceil: undefined,
  round: undefined,
  trunc: undefined,
  abs: undefined,
  sqrt: undefined,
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
  parse: undefined,
  stringify: undefined
};
const __sysObjectProtoObj = {
  hasOwnProperty: function(k) { return __native_sysObjHasOwn(this, k); }
};
const __sysObjectObj = {
  keys: undefined,
  values: undefined,
  entries: undefined,
  assign: undefined,
  hasOwn: undefined,
  is: undefined,
  prototype: __sysObjectProtoObj,
  fromEntries: undefined,
  defineProperty: undefined,
  getOwnPropertyDescriptor: undefined,
  create: undefined,
  freeze: undefined,
  seal: undefined,
  preventExtensions: undefined,
  isFrozen: undefined,
  isSealed: undefined,
  isExtensible: undefined,
};
const __sysArrayObj = function(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15) { return __native_newArray(arguments); };
const __sysStringObj = {};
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
  isWorker: __native_sysProcessIsWorker()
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

proc mathMaxCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard thisValue
  var best = -Inf
  if args != nil:
    for i in 0 ..< int(argc):
      let d = jsToNumberValue(args[i])
      if d != d:
        outValue[] = doubleValue(d)
        return hostCallHandled
      best = max(best, d)
  outValue[] = doubleValue(best)
  hostCallHandled

proc mathMinCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard thisValue
  var best = Inf
  if args != nil:
    for i in 0 ..< int(argc):
      let d = jsToNumberValue(args[i])
      if d != d:
        outValue[] = doubleValue(d)
        return hostCallHandled
      best = min(best, d)
  outValue[] = doubleValue(best)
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
  let p = cast[ProcessState](ctx)
  discard thisValue
  let t = valueArg(args, argc, 0)
  let packed = packArgs(rt, args, argc, 1)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjAssign(p, c, ex, t, packed))

proc cellObjHasOwn(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = cast[ProcessState](ctx)
  discard thisValue
  let a = valueArg(args, argc, 0)
  let b = valueArg(args, argc, 1)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjHasOwn(p, c, ex, a, b))

proc objProtoHasOwnCell(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `Object.prototype.hasOwnProperty(k)`: receiver is `thisValue`.
  let p = cast[ProcessState](ctx)
  let k = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implsysObjHasOwn(p, c, ex, thisValue, k))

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

proc cellObjDefineProperty(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = cast[ProcessState](ctx)
  let o = valueArg(args, argc, 0)
  let k = valueArg(args, argc, 1)
  let d = valueArg(args, argc, 2)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjDefineProperty(p, c, ex, o, k, d))

proc cellObjGetOwnPropertyDescriptor(ctx: pointer, rt: Runtime,
    thisValue: Value, args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = cast[ProcessState](ctx)
  let o = valueArg(args, argc, 0)
  let k = valueArg(args, argc, 1)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjGetOwnPropertyDescriptor(p, c, ex, o, k))

proc cellObjCreate(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = cast[ProcessState](ctx)
  let proto = valueArg(args, argc, 0)
  let props = valueArg(args, argc, 1)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjCreate(p, c, ex, proto, props))

proc cellObjGetPrototypeOf(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = cast[ProcessState](ctx)
  let o = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjGetPrototypeOf(p, c, ex, o))

proc cellObjSetPrototypeOf(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let p = cast[ProcessState](ctx)
  let o = valueArg(args, argc, 0)
  let proto = valueArg(args, argc, 1)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjSetPrototypeOf(p, c, ex, o, proto))

proc cellParseInt(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  outValue[] = doubleValue(implSysParseIntValue(rt,
    valueArg(args, argc, 0), valueArg(args, argc, 1)))
  hostCallHandled

proc cellParseFloat(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  outValue[] = doubleValue(implSysParseFloatValue(rt,
    valueArg(args, argc, 0)))
  hostCallHandled

proc cellIsNaN(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let d = jsToNumberWithBigInt(rt, valueArg(args, argc, 0))
  outValue[] = boolValue(d != d)
  hostCallHandled

proc cellIsFinite(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let d = jsToNumberWithBigInt(rt, valueArg(args, argc, 0))
  outValue[] = boolValue(d == d and d != Inf and d != -Inf)
  hostCallHandled

proc cellEncodeURI(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysUriEncode(c, ex, v, false))

proc cellEncodeURIComponent(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysUriEncode(c, ex, v, true))

proc cellDecodeURI(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysUriDecode(c, ex, v, false))

proc cellDecodeURIComponent(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let v = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysUriDecode(c, ex, v, true))

proc cellNumberConv(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `Number(x)` conversion body for the callable Number global.
  outValue[] = doubleValue(jsToNumberWithBigInt(rt,
    valueArg(args, argc, 0)))
  hostCallHandled

proc cellBooleanConv(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `Boolean(x)` conversion body for the callable Boolean global.
  outValue[] = boolValue(argc >= 1 and args != nil and
    isTruthyValue(args[0]))
  hostCallHandled

proc cellStringConv(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## `String(x)` conversion body for the callable String global
  ## (direct `String(x)` call sites keep the parser toStr shape).
  outValue[] = jsToStringValue(rt, valueArg(args, argc, 0))
  hostCallHandled

proc singletonFunctionCell*(p: ProcessState, rt: Runtime, name: string,
    singleton: Value): Value =
  ## Callable global for the wrapper-object singletons (Number,
  ## Boolean, String): a host conversion cell carrying the
  ## singleton's own statics as fn-props, so `Number.parseInt`,
  ## `typeof Number`, and `Number(x)` all behave as in JS.
  if rt == nil:
    return emptyValue()
  let cellFn = case name
    of "Number": cast[pointer](cellNumberConv)
    of "Boolean": cast[pointer](cellBooleanConv)
    of "String": cast[pointer](cellStringConv)
    else: cast[pointer](nil)
  if cellFn == nil:
    return emptyValue()
  result = newHostFunctionValue(rt, nil, cellFn)
  if p != nil and not isEmpty(result):
    fnPropSet(p, rt, result, "name", newStringValueZ(rt, name.cstring))
    fnPropSet(p, rt, result, "length", int32Value(1))
    if isObjectValue(singleton):
      for entry in propertyEntries(rt, singleton):
        fnPropSet(p, rt, result, entry[0], entry[1])

proc conversionCell*(p: ProcessState, rt: Runtime, name: string): Value =
  ## Host cell for a global conversion function (parseInt family),
  ## installed by the loader as a real-name module global variable
  ## binding: values, `typeof`, and direct calls all resolve
  ## through the ordinary global, with user bindings shadowing it
  ## per JS single-binding semantics.
  if rt == nil:
    return emptyValue()
  let (cellFn, len) = case name
    of "parseInt": (cast[pointer](cellParseInt), 2'i32)
    of "parseFloat": (cast[pointer](cellParseFloat), 1'i32)
    of "isNaN": (cast[pointer](cellIsNaN), 1'i32)
    of "isFinite": (cast[pointer](cellIsFinite), 1'i32)
    of "encodeURI": (cast[pointer](cellEncodeURI), 1'i32)
    of "encodeURIComponent": (cast[pointer](cellEncodeURIComponent), 1'i32)
    of "decodeURI": (cast[pointer](cellDecodeURI), 1'i32)
    of "decodeURIComponent": (cast[pointer](cellDecodeURIComponent), 1'i32)
    else: (cast[pointer](nil), 0'i32)
  if cellFn == nil:
    return emptyValue()
  result = newHostFunctionValue(rt, nil, cellFn)
  if p != nil and not isEmpty(result):
    fnPropSet(p, rt, result, "name", newStringValueZ(rt, name.cstring))
    fnPropSet(p, rt, result, "length", int32Value(len))

proc cellObjFreeze(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let o = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjFreeze(c, ex, o))

proc cellObjSeal(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let o = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjSeal(c, ex, o))

proc cellObjPreventExtensions(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let o = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjPreventExtensions(c, ex, o))

proc cellObjIsFrozen(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let o = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjIsFrozen(c, ex, o))

proc cellObjIsSealed(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let o = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjIsSealed(c, ex, o))

proc cellObjIsExtensible(ctx: pointer, rt: Runtime, thisValue: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  let o = valueArg(args, argc, 0)
  callImpl(rt, outValue,
    proc (c: Runtime, ex: ptr Value): Value {.closure.} =
      implSysObjIsExtensible(c, ex, o))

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
  proc install(name: string, cellFn: MathCellProc, len: int32 = 1) =
    let cell = newHostFunctionValue(rt, nil, cast[pointer](cellFn))
    setProp(rt, mathObj, name, cell)
    if p != nil and not isEmpty(cell):
      fnPropSet(p, rt, cell, "name", newStringValueZ(rt, name.cstring))
      fnPropSet(p, rt, cell, "length", int32Value(len))
  install("floor", mathFloorCell)
  install("ceil", mathCeilCell)
  install("abs", mathAbsCell)
  install("sqrt", mathSqrtCell)
  install("round", mathRoundCell)
  install("trunc", mathTruncCell)
  install("max", mathMaxCell, 2)
  install("min", mathMinCell, 2)

proc populateBuiltinPrototype*(p: ProcessState, rt: Runtime, obj: Value,
    kind: string)
  ## Forward declaration: defined after the classlib import below
  ## (it needs the Js*Members tables and `makeUnboundMethod`).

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
    let cell = newHostFunctionValue(rt, cast[pointer](p),
      cast[pointer](cellFn))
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
    install("defineProperty", cellObjDefineProperty, 3)
    install("getOwnPropertyDescriptor",
      cellObjGetOwnPropertyDescriptor, 2)
    install("create", cellObjCreate, 1)
    install("getPrototypeOf", cellObjGetPrototypeOf, 1)
    install("setPrototypeOf", cellObjSetPrototypeOf, 2)
    install("freeze", cellObjFreeze, 1)
    install("seal", cellObjSeal, 1)
    install("preventExtensions", cellObjPreventExtensions, 1)
    install("isFrozen", cellObjIsFrozen, 1)
    install("isSealed", cellObjIsSealed, 1)
    install("isExtensible", cellObjIsExtensible, 1)
  of "Array":
    install("isArray", cellArrayIsArray, 1)
    install("from", cellArrayFrom, 1)
    populateBuiltinPrototype(p, rt, obj, "Array")
  of "String":
    install("fromCharCode", cellStrFromCharCode, 1)
    install("fromCodePoint", cellStrFromCodePoint, 1)
    populateBuiltinPrototype(p, rt, obj, "String")
  of "Number":
    populateBuiltinPrototype(p, rt, obj, "Number")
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
  proc v3(f: proc (ctx: Runtime, ex: ptr Value, a, b, c: Value): Value {.closure.}):
      HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      let rt = cast[Runtime](rtPtr)
      let a = valueArg(args, argc, 0)
      let b = valueArg(args, argc, 1)
      let c = valueArg(args, argc, 2)
      callImpl(rt, outValue,
        proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
          f(ctx, ex, a, b, c))
  result = @[
    ("__native_sysObjKeys", 1, v1(implSysObjKeys)),
    ("__native_sysObjValues", 1, v1(implSysObjValues)),
    ("__native_sysObjEntries", 1, v1(implSysObjEntries)),
    ("__native_sysObjHasOwn", 2,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let a = valueArg(args, argc, 0)
        let b = valueArg(args, argc, 1)
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysObjHasOwn(p, ctx, ex, a, b))),
    ("__native_sysObjFromEntries", 1, v1(implSysObjFromEntries)),
    ("__native_sysObjIs", 2, v2(implSysObjIs)),
    ("__native_sysObjDefineProperty", 3,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let a = valueArg(args, argc, 0)
        let b = valueArg(args, argc, 1)
        let c = valueArg(args, argc, 2)
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysObjDefineProperty(p, ctx, ex, a, b, c))),
    ("__native_sysObjGetOwnPropertyDescriptor", 2,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let a = valueArg(args, argc, 0)
        let b = valueArg(args, argc, 1)
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysObjGetOwnPropertyDescriptor(p, ctx, ex, a, b))),
    ("__native_sysObjCreate", 2,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let a = valueArg(args, argc, 0)
        let b = valueArg(args, argc, 1)
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysObjCreate(p, ctx, ex, a, b))),
    ("__native_sysObjGetPrototypeOf", 1,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let a = valueArg(args, argc, 0)
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysObjGetPrototypeOf(p, ctx, ex, a))),
    ("__native_sysObjSetPrototypeOf", 2,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let a = valueArg(args, argc, 0)
        let b = valueArg(args, argc, 1)
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysObjSetPrototypeOf(p, ctx, ex, a, b))),
    ("__native_sysObjFreeze", 1, v1(implSysObjFreeze)),
    ("__native_sysObjSeal", 1, v1(implSysObjSeal)),
    ("__native_sysObjPreventExtensions", 1,
      v1(implSysObjPreventExtensions)),
    ("__native_sysObjIsFrozen", 1, v1(implSysObjIsFrozen)),
    ("__native_sysObjIsSealed", 1, v1(implSysObjIsSealed)),
    ("__native_sysObjIsExtensible", 1, v1(implSysObjIsExtensible)),
    ("__native_sysObjAssign", 2,
      proc (rtPtr: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint {.closure.} =
        let rt = cast[Runtime](rtPtr)
        let t = valueArg(args, argc, 0)
        # The parser packs the sources into the second argument.
        let srcs = valueArg(args, argc, 1)
        callImpl(rt, outValue,
          proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
            implSysObjAssign(p, ctx, ex, t, srcs)))]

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
      case name
      of "Number":
        outValue[] = buildNumberSingleton(p, rt)
      of "String":
        outValue[] = buildStringSingleton(p, rt)
      of "Boolean":
        outValue[] = buildBooleanSingleton(p, rt)
      of "Object":
        outValue[] = buildObjectSingleton(p, rt)
      else:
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
    let rt = cast[Runtime](rtPtr)
    if argc < 1 or args == nil:
      outValue[] = doubleValue(0.0)
    else:
      outValue[] = doubleValue(jsToNumberWithBigInt(rt, args[0]))
    hostCallHandled

  proc booleanConv(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard rtPtr
    outValue[] = boolValue(argc >= 1 and args != nil and
      isTruthyValue(args[0]))
    hostCallHandled

  proc isNaNImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    if argc < 1 or args == nil:
      outValue[] = boolValue(true)
    else:
      let d = jsToNumberWithBigInt(rt, args[0])
      outValue[] = boolValue(d != d)
    hostCallHandled

  proc isFiniteImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    if argc < 1 or args == nil:
      outValue[] = boolValue(false)
    else:
      let d = jsToNumberWithBigInt(rt, args[0])
      outValue[] = boolValue(d == d and d != Inf and d != -Inf)
    hostCallHandled

  proc parseFloatImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    outValue[] = doubleValue(implSysParseFloatValue(rt,
      if argc > 0 and args != nil: args[0] else: undefinedValue()))
    hostCallHandled

  proc parseIntImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    outValue[] = doubleValue(implSysParseIntValue(rt,
      if argc > 0 and args != nil: args[0] else: undefinedValue(),
      if argc > 1 and args != nil: args[1] else: undefinedValue()))
    hostCallHandled

  result.add(("__sysNumberConv", numberConv))
  result.add(("__sysBooleanConv", booleanConv))
  result.add(("__sysIsNaN", isNaNImpl))
  result.add(("__sysIsFinite", isFiniteImpl))
  result.add(("__sysParseFloat", parseFloatImpl))
  result.add(("__sysParseInt", parseIntImpl))

  proc bigIntLitImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let t = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysBigIntLit(ctx, ex, t,
          if p != nil: p.bigIntProto else: emptyValue()))

  result.add(("__sysBigInt", bigIntLitImpl))

  proc packRestImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    ## `__sysPackRest(arguments, fromIndex)`: trailing-arguments array
    ## for rest parameters (parser prologue). Non-array receivers pack
    ## as empty (the wires always materialize a real array).
    let rt = cast[Runtime](rtPtr)
    let arr = valueArg(args, argc, 0)
    let fromIdx = int(jsToNumberValue(valueArg(args, argc, 1)))
    var items: seq[Value] = @[]
    if isArrayValue(arr):
      for i in max(fromIdx, 0) ..< arrayLength(arr):
        items.add(arrayGet(arr, i))
    outValue[] = jsArray(rt, items)
    hostCallHandled

  result.add(("__sysPackRest", packRestImpl))

  proc iterableToArrayImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let v = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysIterableToArray(ctx, ex, v))

  result.add(("__sysIterableToArray", iterableToArrayImpl))

  proc genCreateImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let fnVal = valueArg(args, argc, 0)
    let thisVal = valueArg(args, argc, 1)
    let argsArr = valueArg(args, argc, 2)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysGenCreate(p, ctx, ex, fnVal, thisVal, argsArr))

  result.add(("__sysGenCreate", genCreateImpl))

  proc genCreateMImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let fnVal = valueArg(args, argc, 0)
    let thisVal = valueArg(args, argc, 1)
    let argsArr = valueArg(args, argc, 2)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysGenCreate(p, ctx, ex, fnVal, thisVal, argsArr, 1))

  result.add(("__sysGenCreateM", genCreateMImpl))

  proc genCreateAImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let fnVal = valueArg(args, argc, 0)
    let thisVal = valueArg(args, argc, 1)
    let argsArr = valueArg(args, argc, 2)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysGenCreate(p, ctx, ex, fnVal, thisVal, argsArr, 0, true))

  result.add(("__sysGenCreateA", genCreateAImpl))

  proc genCreateMAImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let fnVal = valueArg(args, argc, 0)
    let thisVal = valueArg(args, argc, 1)
    let argsArr = valueArg(args, argc, 2)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysGenCreate(p, ctx, ex, fnVal, thisVal, argsArr, 1, true))

  result.add(("__sysGenCreateMA", genCreateMAImpl))

  proc iteratorOfImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let v = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysIteratorOf(p, ctx, ex, v))

  result.add(("__sysIteratorOf", iteratorOfImpl))

  proc objSetProtoImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let o = valueArg(args, argc, 0)
    let pr = valueArg(args, argc, 1)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysObjSetProto(ctx, ex, o, pr))

  result.add(("__sysObjSetProto", objSetProtoImpl))

  proc taggedPartsImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let cooked = valueArg(args, argc, 0)
    let raw = valueArg(args, argc, 1)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysTaggedParts(p, ctx, ex, cooked, raw))

  result.add(("__sysTaggedParts", taggedPartsImpl))

  proc isGeneratorImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let v = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysIsGenerator(ctx, ex, v))

  result.add(("__sysIsGenerator", isGeneratorImpl))

  proc isAsyncGeneratorImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let v = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysIsAsyncGenerator(ctx, ex, v))

  result.add(("__sysIsAsyncGenerator", isAsyncGeneratorImpl))

  proc iteratorCloseImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let v = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysIteratorClose(ctx, ex, v))

  result.add(("__sysIteratorClose", iteratorCloseImpl))

  proc getIteratorImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let v = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysGetIterator(ctx, ex, v))

  result.add(("__sysGetIterator", getIteratorImpl))

  proc isProtocolIterableImpl(rtPtr: pointer,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let v = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysIsProtocolIterable(ctx, ex, v))

  result.add(("__sysIsProtocolIterable", isProtocolIterableImpl))

  proc yieldStarThrowImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let v = valueArg(args, argc, 0)
    let e = valueArg(args, argc, 1)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysYieldStarThrow(ctx, ex, v, e))

  result.add(("__sysYieldStarThrow", yieldStarThrowImpl))

  proc yieldStarReturnImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let v = valueArg(args, argc, 0)
    let e = valueArg(args, argc, 1)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysYieldStarReturn(ctx, ex, v, e))

  result.add(("__sysYieldStarReturn", yieldStarReturnImpl))

  proc genResumeInfoImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard args
    discard argc
    let rt = cast[Runtime](rtPtr)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysGenResumeInfo(p, ctx, ex))

  result.add(("__sysGenResumeInfo", genResumeInfoImpl))

  # User-class runtime procs (called by generated code under their
  # real names; registered per module like the __sys* globals).
  proc allocClassImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let m = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysAllocClass(ctx, ex, m))

  proc linkClassImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let m = valueArg(args, argc, 0)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysLinkClass(p, ctx, ex, m))

  proc privGetImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let o = valueArg(args, argc, 0)
    let m = valueArg(args, argc, 1)
    let k = valueArg(args, argc, 2)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysPrivGet(ctx, ex, o, m, k))

  proc privSetImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let o = valueArg(args, argc, 0)
    let m = valueArg(args, argc, 1)
    let k = valueArg(args, argc, 2)
    let v = valueArg(args, argc, 3)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysPrivSet(ctx, ex, o, m, k, v))

  result.add(("jsAllocClass", allocClassImpl))
  result.add(("jsLinkClass", linkClassImpl))
  result.add(("jsPrivGet", privGetImpl))
  result.add(("jsPrivSet", privSetImpl))

  proc privInImpl(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    let meta = valueArg(args, argc, 0)
    let nv = valueArg(args, argc, 1)
    let recv = valueArg(args, argc, 2)
    callImpl(rt, outValue,
      proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
        implSysPrivIn(ctx, ex, meta, nv, recv))

  result.add(("jsPrivIn", privInImpl))
  # Dynamic-super host procs dispatch by name via the builtin table
  # (superGetBuiltinImpl etc.), not this registry.

  proc uriEncodeProc(component: bool): HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      let rt = cast[Runtime](rtPtr)
      let v = valueArg(args, argc, 0)
      callImpl(rt, outValue,
        proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
          implSysUriEncode(ctx, ex, v, component))

  proc uriDecodeProc(component: bool): HostProcImpl =
    result = proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      let rt = cast[Runtime](rtPtr)
      let v = valueArg(args, argc, 0)
      callImpl(rt, outValue,
        proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
          implSysUriDecode(ctx, ex, v, component))

  result.add(("__sysEncodeURIComponent", uriEncodeProc(true)))
  result.add(("__sysEncodeURI", uriEncodeProc(false)))
  result.add(("__sysDecodeURIComponent", uriDecodeProc(true)))
  result.add(("__sysDecodeURI", uriDecodeProc(false)))

  proc dateAccessor(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    let rt = cast[Runtime](rtPtr)
    outValue[] = buildDateSingleton(p, rt)
    hostCallHandled

  result.add(("__sysDate", dateAccessor))

  proc errorCtorAccessor(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    ## `__sysErrorCtor(name)`: the singleton Error-family ctor cell
    ## (parser rewrites bare `TypeError` etc. reads to this call).
    let rt = cast[Runtime](rtPtr)
    let nm = if argc > 0 and args != nil:
      asString(rt, jsToStringValue(rt, args[0]))
    else:
      "Error"
    outValue[] = errorCtorValue(rt, nm)
    hostCallHandled

  result.add(("__sysErrorCtor", errorCtorAccessor))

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

proc asciiSliceValue(rt: Runtime, s: string, a, b: int): Value =
  ## ASCII range of `s` as a string cell without an intermediate
  ## substring allocation; non-ASCII ranges take the full encode.
  for i in a ..< b:
    if s[i] >= '\x80':
      return hostStringValue(rt, s[a ..< b])
  if b <= a:
    return hostStringValue(rt, "")
  newStringValue(rt, cast[ptr UncheckedArray[char]](unsafeAddr s[a]),
    b - a)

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
  outValue[] = asciiSliceValue(rt, s, a, b)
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
  outValue[] = asciiSliceValue(rt, s, a, min(s.len, a + count))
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
  unicodeSets: bool

proc rxFlagsFromBits(bits: int): RxFlags =
  result.global = (bits and int(rxFlagGlobal)) != 0
  result.ignoreCase = (bits and int(rxFlagIgnoreCase)) != 0
  result.multiline = (bits and int(rxFlagMultiline)) != 0
  result.dotAll = (bits and int(rxFlagDotAll)) != 0
  result.sticky = (bits and int(rxFlagSticky)) != 0
  result.unicode = (bits and int(rxFlagUnicode)) != 0
  result.hasIndices = (bits and int(rxFlagHasIndices)) != 0
  result.unicodeSets = (bits and int(rxFlagUnicodeSets)) != 0

proc rxFlagsBits(f: RxFlags): uint8 =
  if f.global: result = result or rxFlagGlobal
  if f.ignoreCase: result = result or rxFlagIgnoreCase
  if f.multiline: result = result or rxFlagMultiline
  if f.dotAll: result = result or rxFlagDotAll
  if f.sticky: result = result or rxFlagSticky
  if f.unicode: result = result or rxFlagUnicode
  if f.hasIndices: result = result or rxFlagHasIndices
  if f.unicodeSets: result = result or rxFlagUnicodeSets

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

proc jsEscapeClassBrackets(pat: string): string =
  ## JS character classes have no nested/POSIX forms: an unescaped
  ## `[` inside a class is a literal. The openparser compiler reads
  ## it as a PCRE nested-class opener instead, which rejects (or
  ## misreads) real-world JS patterns like the escape-regex class
  ## `[.*+?^${}()|[\]\\]`. Escape unescaped in-class brackets so the
  ## compiled meaning is the JS one; matching behavior is identical
  ## (`\[` in a class is a literal `[` either way).
  result = ""
  var inClass = false
  var firstInClass = false
    ## `]` immediately after `[` or `[^` is a literal, not the close.
  var i = 0
  while i < pat.len:
    let c = pat[i]
    if c == '\\':
      result.add(c)
      inc i
      if i < pat.len:
        result.add(pat[i])
        inc i
      firstInClass = false
      continue
    if not inClass:
      if c == '[':
        inClass = true
        firstInClass = true
      result.add(c)
      inc i
      continue
    if c == ']' and not firstInClass:
      inClass = false
      result.add(c)
      inc i
      continue
    if c == '[':
      result.add('\\')
      result.add(c)
      firstInClass = false
      inc i
      continue
    if c != '^' or not firstInClass:
      firstInClass = false
    result.add(c)
    inc i

# --- Unicode property / set-operation translation -----------------------
# With the u or v flag, `\p{...}`/`\P{...}` escapes and (for v)
# class set operations are evaluated over codepoint range sets
# here and rewritten to plain classes of \x{...} ranges the regex
# VM understands. Non-ASCII matching stays byte-oriented in the VM
# (documented engine deviation); ASCII behavior is exact.

proc utf8DecodeAt(s: string, i: int): tuple[cp: int32, size: int]

type RxRange = tuple[lo, hi: int32]

const rxWhiteSpaceRanges: array[10, RxRange] = [
  (0x09'i32, 0x0D'i32), (0x20'i32, 0x20'i32), (0x85'i32, 0x85'i32),
  (0xA0'i32, 0xA0'i32), (0x1680'i32, 0x1680'i32),
  (0x2000'i32, 0x200A'i32), (0x2028'i32, 0x2029'i32),
  (0x202F'i32, 0x202F'i32), (0x205F'i32, 0x205F'i32),
  (0x3000'i32, 0x3000'i32)]

proc rxNormRanges(rs: seq[RxRange]): seq[RxRange] =
  if rs.len == 0:
    return @[]
  var sorted = rs
  sorted.sort(proc (a, b: RxRange): int =
    if a.lo != b.lo: int(a.lo - b.lo) else: int(a.hi - b.hi))
  result = @[sorted[0]]
  for r in sorted[1 ..< sorted.len]:
    let last = result[^1]
    if r.lo <= last.hi + 1:
      if r.hi > last.hi:
        result[^1] = (last.lo, r.hi)
    else:
      result.add(r)

proc rxUnionRanges(a, b: seq[RxRange]): seq[RxRange] =
  rxNormRanges(a & b)

proc rxIntersectRanges(a, b: seq[RxRange]): seq[RxRange] =
  var i, j = 0
  while i < a.len and j < b.len:
    let lo = max(a[i].lo, b[j].lo)
    let hi = min(a[i].hi, b[j].hi)
    if lo <= hi:
      result.add((lo, hi))
    if a[i].hi < b[j].hi: inc i else: inc j

proc rxSubtractRanges(a, b: seq[RxRange]): seq[RxRange] =
  for r in a:
    var parts = @[r]
    for s in b:
      var kept: seq[RxRange] = @[]
      for p in parts:
        if s.hi < p.lo or s.lo > p.hi:
          kept.add(p)
        else:
          if p.lo < s.lo:
            kept.add((p.lo, s.lo - 1))
          if s.hi < p.hi:
            kept.add((s.hi + 1, p.hi))
      parts = kept
      if parts.len == 0:
        break
    result.add(parts)

proc rxComplementRanges(a: seq[RxRange]): seq[RxRange] =
  var nextLo: int32 = 0
  for r in rxNormRanges(a):
    if r.lo > nextLo:
      result.add((nextLo, r.lo - 1))
    nextLo = max(nextLo, r.hi + 1)
    if nextLo > 0x10FFFF:
      return
  if nextLo <= 0x10FFFF:
    result.add((nextLo, 0x10FFFF'i32))

proc rxRangesText(rs: seq[RxRange]): string =
  # Unpadded hex: the regex lexer misreads zero-padded \x{...}
  # escapes in classes (observed compile rejection).
  proc hexOf(v: int32): string =
    if v == 0:
      return "0"
    var x = v
    var rev = ""
    while x > 0:
      rev.add("0123456789ABCDEF"[x and 0xF])
      x = x shr 4
    for i in countdown(rev.len - 1, 0):
      result.add(rev[i])
  for r in rs:
    if r.lo == r.hi:
      result.add("\\x{" & hexOf(r.lo) & "}")
    else:
      result.add("\\x{" & hexOf(r.lo) & "}-\\x{" & hexOf(r.hi) & "}")

proc rxNormalizePropName(s: string): string =
  ## Loose Unicode property-name matching: case-insensitive and
  ## ignoring spaces, underscores, and hyphens.
  for c in s:
    if c in {' ', '_', '-', '\t'}:
      continue
    result.add(c.toLowerAscii())

proc rxPropertyRanges(raw: string): tuple[ok: bool, rs: seq[RxRange]] =
  ## Ranges for a `\p{...}` body (or single-char property name).
  var name = raw.strip()
  var value = name
  let eq = name.find('=')
  if eq >= 0:
    let key = rxNormalizePropName(name[0 ..< eq])
    value = name[eq + 1 ..< name.len]
    if key in ["gc", "generalcategory"]:
      discard
    else:
      # Script/binary properties beyond the supported set.
      return (false, @[])
  let norm = rxNormalizePropName(value)
  case norm
  of "ascii":
    return (true, @[(0'i32, 0x7F'i32)])
  of "whitespace":
    return (true, @rxWhiteSpaceRanges)
  of "assigned":
    return (true, rxComplementRanges(unicodePropertyRanges("cn")))
  else:
    let rs = unicodePropertyRanges(norm)
    if rs.len > 0:
      return (true, rs)
  (false, @[])

proc rxParseVClass(pat: string, idx: var int):
    tuple[ok: bool, rs: seq[RxRange], msg: string]

proc rxHexVal(c: char): int =
  case c
  of '0' .. '9': int(c) - int('0')
  of 'a' .. 'f': int(c) - int('a') + 10
  of 'A' .. 'F': int(c) - int('A') + 10
  else: -1

proc rxEscapeClassRanges(c: char): seq[RxRange] =
  ## Unicode-aware \d \s \w sets for v-mode classes.
  case c
  of 'd': result = unicodePropertyRanges("nd")
  of 's': result = @rxWhiteSpaceRanges
  of 'w':
    result = unicodePropertyRanges("alphabetic")
    result = rxUnionRanges(result, unicodePropertyRanges("m"))
    result = rxUnionRanges(result, unicodePropertyRanges("nd"))
    result = rxUnionRanges(result, unicodePropertyRanges("pc"))
    result = rxUnionRanges(result, @[(0x200C'i32, 0x200D'i32)])
  else: discard

proc rxParseVItem(pat: string, idx: var int):
    tuple[ok: bool, rs: seq[RxRange], single: bool, cp: int32, msg: string] =
  ## One v-mode class item at `idx`: escape, nested class, or a
  ## single char (UTF-8 decoded). `single`/`cp` mark range
  ## endpoints.
  if idx >= pat.len:
    return (false, @[], false, 0, "unterminated character class")
  let c = pat[idx]
  if c == '[':
    let (ok, rs, msg) = rxParseVClass(pat, idx)
    return (ok, rs, false, 0, msg)
  if c == '\\':
    if idx + 1 >= pat.len:
      return (false, @[], false, 0, "trailing \\ in character class")
    let e = pat[idx + 1]
    inc idx, 2
    case e
    of 'p', 'P':
      var pname = ""
      if idx < pat.len and pat[idx] == '{':
        let close = pat.find('}', idx)
        if close < 0:
          return (false, @[], false, 0, "unterminated Unicode property")
        pname = pat[idx + 1 ..< close]
        idx = close + 1
      elif idx < pat.len:
        pname = $pat[idx]
        inc idx
      else:
        return (false, @[], false, 0, "incomplete Unicode property")
      let (ok, rs) = rxPropertyRanges(pname)
      if not ok:
        return (false, @[], false, 0,
          "invalid Unicode property name: " & pname)
      return (true, if e == 'P': rxComplementRanges(rs) else: rs,
        false, 0, "")
    of 'd', 's', 'w':
      return (true, rxEscapeClassRanges(e), false, 0, "")
    of 'D', 'S', 'W':
      return (true, rxComplementRanges(
        rxEscapeClassRanges(e.toLowerAscii())), false, 0, "")
    of 'x', 'u':
      var cp: int32 = 0
      if idx < pat.len and pat[idx] == '{':
        if e == 'x':
          return (false, @[], false, 0, "invalid \\x escape")
        let close = pat.find('}', idx)
        if close < 0:
          return (false, @[], false, 0, "unterminated \\u escape")
        let hex = pat[idx + 1 ..< close]
        if hex.len == 0:
          return (false, @[], false, 0, "empty \\u escape")
        for h in hex:
          let d = rxHexVal(h)
          if d < 0:
            return (false, @[], false, 0, "invalid \\u escape")
          cp = int32(int(cp) * 16 + d)
          if cp > 0x10FFFF:
            return (false, @[], false, 0, "\\u escape out of range")
        idx = close + 1
      else:
        let need = if e == 'x': 2 else: 4
        if idx + need > pat.len:
          return (false, @[], false, 0, "incomplete escape")
        for k in 0 ..< need:
          let d = rxHexVal(pat[idx + k])
          if d < 0:
            return (false, @[], false, 0, "invalid escape")
          cp = int32(int(cp) * 16 + d)
        idx += need
      return (true, @[(cp, cp)], true, cp, "")
    of 'n': return (true, @[(10'i32, 10'i32)], true, 10, "")
    of 'r': return (true, @[(13'i32, 13'i32)], true, 13, "")
    of 't': return (true, @[(9'i32, 9'i32)], true, 9, "")
    of 'f': return (true, @[(12'i32, 12'i32)], true, 12, "")
    of 'v': return (true, @[(11'i32, 11'i32)], true, 11, "")
    of '0': return (true, @[(0'i32, 0'i32)], true, 0, "")
    else:
      let cp = int32(uint8(e))
      return (true, @[(cp, cp)], true, cp, "")
  let (cp, size) = utf8DecodeAt(pat, idx)
  inc idx, size
  (true, @[(cp, cp)], true, cp, "")

proc rxParseVUnion(pat: string, idx: var int):
    tuple[ok: bool, rs: seq[RxRange], msg: string] =
  ## Items until `]` or a set operator at this level.
  var rs: seq[RxRange] = @[]
  var first = true
  while idx < pat.len:
    let c = pat[idx]
    if c == ']':
      break
    if not first and c in {'&', '~', '-'} and idx + 1 < pat.len and
        pat[idx + 1] == c:
      break
    let (ok, itemRs, single, cp, msg) = rxParseVItem(pat, idx)
    if not ok:
      return (false, @[], msg)
    first = false
    var item = itemRs
    if single and idx < pat.len and pat[idx] == '-' and
        idx + 1 < pat.len and pat[idx + 1] != ']' and
        pat[idx + 1] != '-':
      inc idx
      let (ok2, _, single2, cp2, msg2) = rxParseVItem(pat, idx)
      if not ok2:
        return (false, @[], msg2)
      if not single2:
        return (false, @[], "invalid character class range")
      if cp2 < cp:
        return (false, @[], "character class range out of order")
      item = @[(cp, cp2)]
    rs = rxUnionRanges(rs, item)
  (true, rs, "")

proc rxParseVExpr(pat: string, idx: var int):
    tuple[ok: bool, rs: seq[RxRange], msg: string] =
  ## Set expression: union operands joined by &&, --, ~~ (left
  ## associative, equal precedence).
  let (ok0, rs0, msg0) = rxParseVUnion(pat, idx)
  if not ok0:
    return (false, @[], msg0)
  var rs = rs0
  while idx + 1 < pat.len and pat[idx] == pat[idx + 1] and
      pat[idx] in {'&', '-', '~'}:
    let op = pat[idx]
    inc idx, 2
    let (ok, rhs, msg) = rxParseVUnion(pat, idx)
    if not ok:
      return (false, @[], msg)
    case op
    of '&': rs = rxIntersectRanges(rs, rhs)
    of '-': rs = rxSubtractRanges(rs, rhs)
    else: rs = rxUnionRanges(rxSubtractRanges(rs, rhs), rhs)
  (true, rs, "")

proc rxParseVClass(pat: string, idx: var int):
    tuple[ok: bool, rs: seq[RxRange], msg: string] =
  ## `[` already at `idx`: parse a full v-mode class (negation
  ## applied) and advance past the closing `]`.
  inc idx
  var neg = false
  if idx < pat.len and pat[idx] == '^':
    neg = true
    inc idx
  let (ok, rs, msg) = rxParseVExpr(pat, idx)
  if not ok:
    return (false, @[], msg)
  if idx >= pat.len or pat[idx] != ']':
    return (false, @[], "unterminated character class")
  inc idx
  (true, if neg: rxComplementRanges(rs) else: rs, "")

proc rxTranslateUnicode(pat: string, flags: RxFlags):
    tuple[ok: bool, text: string, msg: string] =
  ## Rewrite \p escapes (and v-mode class sets) in `pat` to plain
  ## range classes. Only called with the u or v flag set.
  var result = ""
  var i = 0
  var inClass = false
  var firstInClass = false
  while i < pat.len:
    let c = pat[i]
    if c == '\\' and i + 1 < pat.len and pat[i + 1] in {'p', 'P'}:
      let negated = pat[i + 1] == 'P'
      var j = i + 2
      var pname = ""
      if j < pat.len and pat[j] == '{':
        let close = pat.find('}', j)
        if close < 0:
          return (false, "", "unterminated Unicode property")
        pname = pat[j + 1 ..< close]
        j = close + 1
      elif j < pat.len:
        pname = $pat[j]
        inc j
      else:
        return (false, "", "incomplete Unicode property")
      let (ok, rs0) = rxPropertyRanges(pname)
      if not ok:
        return (false, "", "invalid Unicode property name: " & pname)
      if inClass:
        let rs = if negated: rxComplementRanges(rs0) else: rs0
        result.add(rxRangesText(rs))
      else:
        result.add("[")
        if negated:
          result.add('^')
        result.add(rxRangesText(rs0))
        result.add(']')
      i = j
      firstInClass = false
      continue
    if c == '[' and not inClass:
      if flags.unicodeSets:
        var j = i
        let (ok, rs, msg) = rxParseVClass(pat, j)
        if not ok:
          return (false, "", msg)
        if rs.len == 0:
          # Empty set: match nothing (inverted full range).
          result.add("[^\\x{0}-\\x{10FFFF}]")
        else:
          result.add("[")
          result.add(rxRangesText(rs))
          result.add(']')
        i = j
        continue
      inClass = true
      firstInClass = true
      result.add(c)
      inc i
      continue
    if c == ']' and inClass and not firstInClass:
      inClass = false
      result.add(c)
      inc i
      continue
    if c == '\\' and i + 1 < pat.len:
      result.add(pat[i])
      result.add(pat[i + 1])
      i += 2
      firstInClass = false
      continue
    result.add(c)
    if inClass and not (firstInClass and c == '^'):
      firstInClass = false
    inc i
  (true, result, "")

var rxProgramCache = initTable[string, Program]()

proc rxProgram(pat: string, flags: RxFlags): tuple[ok: bool,
    prog: Program, msg: string] =
  let key = $int(rxFlagsBits(flags)) & "\0" & pat
  if rxProgramCache.hasKey(key):
    return (true, rxProgramCache[key], "")
  var patText = pat
  if flags.unicode or flags.unicodeSets:
    let (tok, translated, tmsg) = rxTranslateUnicode(pat, flags)
    if not tok:
      return (false, Program(), tmsg)
    patText = translated
  let res = tryCompile(jsEscapeClassBrackets(patText), rxOpts(flags))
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

proc rxGroupNames(rt: Runtime, v: Value, flags: RxFlags): seq[string] =
  ## Capture-group names for a pattern value (cache hit on the
  ## already-compiled program; "" entries for unnamed groups).
  let pat = if isRegExpValue(v): asString(rt, regexPattern(v))
    else: asString(rt, jsToStringValue(rt, v))
  let (ok, prog, _) = rxProgram(pat, flags)
  if ok: prog.groupNames else: @[]

proc buildMatchArray(p: ProcessState, rt: Runtime, subj: Value,
    text: string, maps: tuple[byteToUnit: seq[int], unitToByte: seq[int]],
    m: MatchResult, hasIndices: bool, groupNames: seq[string]): Value =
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
  proc unitAt(bytePos: int): int =
    maps.byteToUnit[clamp(bytePos, 0, text.len)]
  proc spanOf(lo, hi: int, matched: bool): Value =
    if not matched:
      return undefinedValue()
    let pair = newArrayValue(rt, 2)
    discard pushRoot(rt, pair)
    arrayPush(pair, int32Value(int32(unitAt(lo))))
    arrayPush(pair, int32Value(int32(unitAt(hi))))
    discard popRoot(rt)
    pair
  proc nameOf(gi: int): string =
    if gi - 1 < groupNames.len: groupNames[gi - 1] else: ""
  var hasNamed = false
  for gi in 1 .. nGroups:
    if nameOf(gi).len > 0:
      hasNamed = true
      break
  # `groups` object (named captures) or undefined.
  if hasNamed:
    let groups = newObjectValue(rt)
    discard pushRoot(rt, groups)
    for gi in 1 .. nGroups:
      let nm = nameOf(gi)
      if nm.len > 0:
        let g = m.group(gi)
        let v = if g.matched:
          hostStringValue(rt, rxSlice(text, g.start, g.stop))
        else:
          undefinedValue()
        discard pushRoot(rt, v)
        setProp(rt, groups, nm, v)
        discard popRoot(rt)
    arrPropSet(p, rt, arr, "groups", groups)
    discard popRoot(rt)
  else:
    arrPropSet(p, rt, arr, "groups", undefinedValue())
  # `indices` array ([start, end] unit pairs) with the d flag.
  if hasIndices:
    let indices = newArrayValue(rt, 1 + nGroups)
    discard pushRoot(rt, indices)
    proc pushSpan(lo, hi: int, matched: bool) =
      let v = spanOf(lo, hi, matched)
      discard pushRoot(rt, v)
      arrayPush(indices, v)
      discard popRoot(rt)
    pushSpan(m.start, m.stop, m.matched)
    for gi in 1 .. nGroups:
      let g = m.group(gi)
      pushSpan(g.start, g.stop, g.matched)
    if hasNamed:
      let igroups = newObjectValue(rt)
      discard pushRoot(rt, igroups)
      for gi in 1 .. nGroups:
        let nm = nameOf(gi)
        if nm.len > 0:
          let g = m.group(gi)
          let v = spanOf(g.start, g.stop, g.matched)
          discard pushRoot(rt, v)
          setProp(rt, igroups, nm, v)
          discard popRoot(rt)
      arrPropSet(p, rt, indices, "groups", igroups)
      discard popRoot(rt)
    else:
      arrPropSet(p, rt, indices, "groups", undefinedValue())
    arrPropSet(p, rt, arr, "indices", indices)
    discard popRoot(rt)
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
  outValue[] = buildMatchArray(p, rt, subjStr, text, maps, m,
    flags.hasIndices, rxGroupNames(rt, rx, flags))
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
  outValue[] = buildMatchArray(p, rt, subj, text, maps, m,
    flags.hasIndices, rxGroupNames(rt, args[1], flags))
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
  if sep.len == 0:
    # JS split("") yields UTF-16 code units (lone surrogates stay
    # single-unit strings), not host-string bytes or code points.
    let units = stringUnitsOf(rt, args[0])
    var upto = units.len
    if limit > 0 and upto > limit:
      upto = limit
    let arr = newArrayValue(rt, upto)
    discard pushRoot(rt, arr)
    for i in 0 ..< upto:
      let one: array[1, int32] = [units[i]]
      let pv = stringFromUnits(rt, one)
      discard pushRoot(rt, pv)
      arrayPush(arr, pv)
      discard popRoot(rt)
    discard popRoot(rt)
    outValue[] = arr
    return 1
  var parts: seq[string] = @[]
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
  var s = asString(rt, args[0])
  var ascii = true
  for i in 0 ..< s.len:
    let c = s[i]
    if c >= '\x80':
      ascii = false
      break
    if c in 'a' .. 'z':
      s[i] = char(ord(c) - 32)
  if not ascii:
    s = toUpper(asString(rt, args[0]))
  outValue[] = hostStringValue(rt, s)
  return 1

proc strLowerImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  var s = asString(rt, args[0])
  var ascii = true
  for i in 0 ..< s.len:
    let c = s[i]
    if c >= '\x80':
      ascii = false
      break
    if c in 'A' .. 'Z':
      s[i] = char(ord(c) + 32)
  if not ascii:
    s = toLower(asString(rt, args[0]))
  outValue[] = hostStringValue(rt, s)
  return 1

proc isJsWhitespaceUnit(u: int32): bool {.inline.} =
  ## ECMAScript WhiteSpace + LineTerminator code units (all BMP).
  (u >= 0x0009 and u <= 0x000D) or u == 0x0020 or u == 0x00A0 or
    u == 0x1680 or (u >= 0x2000 and u <= 0x200A) or
    u == 0x2028 or u == 0x2029 or u == 0x202F or u == 0x205F or
    u == 0x3000 or u == 0xFEFF

proc jsTrimValue(rt: Runtime, v: Value,
    leading, trailing: bool): Value =
  ## Trims JS whitespace by code unit (Nim `strip` is ASCII-only).
  let units = stringUnitsOf(rt, v)
  var lo = 0
  var hi = units.len
  if leading:
    while lo < hi and isJsWhitespaceUnit(units[lo]):
      inc lo
  if trailing:
    while hi > lo and isJsWhitespaceUnit(units[hi - 1]):
      dec hi
  stringFromUnits(rt, units[lo ..< hi])

proc strTrimImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = jsTrimValue(rt, args[0], true, true)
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
  outValue[] = boolValue(pos + w.len <= s.len and
    (w.len == 0 or cmpMem(unsafeAddr s[pos], unsafeAddr w[0],
      w.len) == 0))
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
  outValue[] = boolValue(w.len <= endPos and
    (w.len == 0 or cmpMem(unsafeAddr s[endPos - w.len], unsafeAddr w[0],
      w.len) == 0))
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
  let one = asString(rt, args[0])
  var s = if count > 0 and one.len * count <= 64 * 1024 * 1024:
    newStringOfCap(one.len * count)
  else:
    ""
  for i in 0 ..< count:
    s.add(one)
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
  let maxPulls = if argc >= 2: int32(jsToNumberValue(args[1])) else: -1
  if maxPulls < 0:
    let (matOk, mat) = tryIterableToArray(rt, src, outValue)
    if not matOk:
      return hostCallThrow
    outValue[] = mat
    return 1
  # Pull-limited consumption for patterns without a rest element:
  # pull at most `maxPulls` values, then close (an infinite
  # iterator must not be drained). Sync generators are their own
  # iterator; async generators are not sync-iterable.
  if genIsAsyncGen(rt, src):
    return throwJsError(rt, outValue, "TypeError",
      "value is not iterable")
  var ex = emptyValue()
  try:
    let iterRes = if genStateOf(rt, src).found: src
      else: acquireIterator(rt, addr ex, src)
    if not isEmpty(ex):
      outValue[] = ex
      return hostCallThrow
    let arr = drainIterator(rt, addr ex, iterRes, maxPulls)
    if not isEmpty(ex):
      outValue[] = ex
      return hostCallThrow
    outValue[] = arr
    return 1
  except HostThrow as e:
    outValue[] = e.value
    return hostCallThrow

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
  let (matOk, mat) = tryIterableToArray(rt, src, outValue)
  if not matOk:
    return hostCallThrow
  let arr = newArrayValue(rt, arrayLength(mat))
  discard pushRoot(rt, arr)
  discard pushRoot(rt, mat)
  for i in 0 ..< arrayLength(mat):
    let e = arrayGet(mat, i)
    if isEmpty(e) or isDeleted(e):
      arrayPush(arr, undefinedValue())
    else:
      arrayPush(arr, e)
  discard popRoot(rt)
  discard popRoot(rt)
  outValue[] = arr
  return 1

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
  var thrownEx = emptyValue()
  for entry in propertyEntries(rt, src, true, addr thrownEx):
    if not isEmpty(thrownEx):
      discard popRoot(rt)
      outValue[] = thrownEx
      return hostCallThrow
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
  var thrownEx = emptyValue()
  for entry in propertyEntries(rt, src, true, addr thrownEx):
    if not isEmpty(thrownEx):
      outValue[] = thrownEx
      return hostCallThrow
    discard pushRoot(rt, entry[1])
    setPropValue(rt, acc, entry[0], entry[1])
    discard popRoot(rt)
  outValue[] = acc
  return 1

proc deletePropImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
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
    if off >= 0 and
        (shapeSlotKind(rt, objectShapeId(target), off) and 8) != 0:
      # Non-configurable property: delete fails (returns false).
      outValue[] = boolValue(false)
      return 1
    if off >= 0:
      # Deleting clears the accessor/hidden slot-kind bits too, so a
      # later assignment recreates a plain enumerable data property.
      discard objectClearAccessor(rt, target, k)
      discard objectSetSlotHidden(rt, target, k, false)
      objectSet(target, off, undefinedValue())
    outValue[] = boolValue(true)
    return 1
  if isArrayValue(target):
    if key == "length":
      outValue[] = boolValue(false)
      return 1
    if p != nil and arrAccessorGet(p, target, key).found:
      discard arrAccessorClear(p, target, key)
      let aidx = parseIndexKey(key)
      if aidx >= 0 and aidx < arrayLength(target):
        arraySet(target, aidx, emptyValue())
      outValue[] = boolValue(true)
      return 1
    let idx = parseIndexKey(key)
    if idx >= 0 and idx < arrayLength(target):
      arraySet(target, idx, emptyValue())
    elif p != nil:
      discard arrPropClear(p, target, key)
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

proc arrProtoSliceImpl(p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  ## `Array.prototype.slice` proper (the cell installed on the Array
  ## prototype): JS generic slice always returns a real Array, even
  ## for typed-array/string receivers, unlike the direct-method
  ## `jsSlice` which preserves the receiver kind. Delegates to
  ## jsSliceImpl then converts bytes/string results to arrays.
  var tmp = emptyValue()
  let code = jsSliceImpl(p, rt, args, argc, addr tmp)
  if code == 0:
    return 0
  if code == hostCallThrow:
    outValue[] = tmp
    return code
  if isBytesValue(tmp):
    let arr = newArrayValue(rt, bytesLength(tmp))
    discard pushRoot(rt, arr)
    discard pushRoot(rt, tmp)
    for i in 0 ..< bytesLength(tmp):
      arrayPush(arr, int32Value(int32(bytesGet(tmp, i))))
    discard popRoot(rt)
    discard popRoot(rt)
    outValue[] = arr
    return 1
  if isStringCellValue(tmp):
    let units = stringUnitsOf(rt, tmp)
    let arr = newArrayValue(rt, units.len)
    discard pushRoot(rt, arr)
    discard pushRoot(rt, tmp)
    for u in units:
      let one: seq[int32] = @[u]
      arrayPush(arr, stringFromUnits(rt, one))
    discard popRoot(rt)
    discard popRoot(rt)
    outValue[] = arr
    return 1
  if isUndefined(tmp) and argc >= 1 and args != nil and
      (isNumber(args[0]) or isBool(args[0])):
    # Generic slice on a primitive wrapper: length 0.
    outValue[] = newArrayValue(rt, 0)
    return 1
  outValue[] = tmp
  code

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
  if backwards:
    var i = min(start, hayLen - needleLen)
    while i >= 0:
      var ok = true
      for k in 0 ..< needleLen:
        if stringUnitAt(hayFlat, i + k) != stringUnitAt(needleFlat, k):
          ok = false
          break
      if ok:
        return i
      dec i
  else:
    var i = max(0, start)
    while i + needleLen <= hayLen:
      var ok = true
      for k in 0 ..< needleLen:
        if stringUnitAt(hayFlat, i + k) != stringUnitAt(needleFlat, k):
          ok = false
          break
      if ok:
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
    var start = if argc > 2 and not (isEmpty(args[2]) or isNullOrUndefined(args[2])):
      toIntIndex(args[2]) else: 0
    # ASCII fast path: byte index == code-unit index, one decode
    # each and an in-process substring scan (no per-unit FFI).
    let hay = asString(rt, v)
    let needle = asString(rt, jsToStringValue(rt, args[1]))
    var ascii = true
    for c in hay:
      if c >= '\x80':
        ascii = false
        break
    if ascii:
      for c in needle:
        if c >= '\x80':
          ascii = false
          break
    if ascii:
      start = clamp(start, 0, hay.len)
      outValue[] = int32Value(int32(
        if needle.len == 0: start else: strutils.find(hay, needle, start)))
      return 1
    let hayFlat = flattenString(rt, v)
    let needleFlat = flattenString(rt, jsToStringValue(rt, args[1]))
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
  outValue[] = jsTrimValue(rt, args[0], true, false)
  return 1

proc strTrimLeftImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = jsTrimValue(rt, args[0], true, false)
  return 1

proc strTrimEndImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = jsTrimValue(rt, args[0], false, true)
  return 1

proc strTrimRightImpl(p: ProcessState, rt: Runtime,
  args: ptr UncheckedArray[Value], argc: int32,
  outValue: ptr Value): cint =
  discard p
  if argc < 1 or not isStringCellValue(args[0]):
    return 0
  outValue[] = jsTrimValue(rt, args[0], false, true)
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
  block:
    # String wrappers carry their primitive in a hidden slot;
    # answer directly instead of recursing through the generic
    # toString method OrdinaryToPrimitive would find on the
    # populated String.prototype.
    let (foundPrim, primVal) = primSlotOf(rt, args[0], "Str")
    if foundPrim:
      outValue[] = primVal
      return 1
  var ex = emptyValue()
  let prim = toPrimitiveValue(rt, addr ex, args[0], true)
  if not isEmpty(ex):
    outValue[] = ex
    return hostCallThrow
  outValue[] = jsToStringValue(rt, prim)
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
    let rt = cast[Runtime](rtPtr)
    var parts: seq[string] = @[]
    if argc >= 1 and args != nil and isArrayValue(args[0]):
      for i in 0 ..< arrayLength(args[0]):
        parts.add(jsDisplayString(rt, arrayGet(args[0], i)))
    let line = parts.join(" ")
    if p != nil and p.printBuffer.len < 262144:
      p.printBuffer.add(line)
      p.printBuffer.add('\n')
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
        notCallableMessage(rt, args[0]))
      recordCurrentThrowLoc(rt, outValue[])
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

  proc isWorkerProc(rtPtr: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.} =
    discard rtPtr
    discard args
    discard argc
    outValue[] = boolValue(p != nil and p.isWorkerProcess)
    hostCallHandled

  result.add(("__native_sysProcessArgv", argvProc))
  result.add(("__native_sysProcessEnv", envProc))
  result.add(("__native_sysProcessExit", exitProc))
  result.add(("__native_sysProcessIsWorker", isWorkerProc))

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

# --- Builtin impl registry (std/tables) --------------------------------
# Write-once at startup, read-only afterwards, shared across runs and
# threads without locks. The generic `__native_callProto` dispatcher
# (declared on the system module by the loader) re-enters this table
# for bound-method calls created by `jsGetMethod` fallback.

import ./classlib

# Fixed (name, impl) pairs for the builtin table; built once at
# startup (module-level let), iterated by `buildBuiltinTable` below.
proc superGetBuiltinImpl(p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  ## By-name host dispatch (`__jsSuperGet` via the builtin table).
  discard p
  callImpl(rt, outValue,
    proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
      implSysSuperGet(p, ctx, ex, valueArg(args, argc, 0),
        valueArg(args, argc, 1), valueArg(args, argc, 2)))

proc superCallBuiltinImpl(p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  ## By-name host dispatch (`__jsSuperCall` via the builtin table).
  discard p
  callImpl(rt, outValue,
    proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
      implSysSuperCall(p, ctx, ex, valueArg(args, argc, 0),
        valueArg(args, argc, 1), valueArg(args, argc, 2),
        valueArg(args, argc, 3)))

proc superSetBuiltinImpl(p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  ## By-name host dispatch (`__jsSuperSet` via the builtin table).
  discard p
  callImpl(rt, outValue,
    proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
      implSysSuperSet(p, ctx, ex, valueArg(args, argc, 0),
        valueArg(args, argc, 1), valueArg(args, argc, 2),
        valueArg(args, argc, 3)))

proc superCtorCallBuiltinImpl(p: ProcessState, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  ## By-name host dispatch (`__jsSuperCtorCall` via the builtin table).
  discard p
  callImpl(rt, outValue,
    proc (ctx: Runtime, ex: ptr Value): Value {.closure.} =
      implSysSuperCtorCall(ctx, ex, valueArg(args, argc, 0),
        valueArg(args, argc, 1), valueArg(args, argc, 2),
        valueArg(args, argc, 3)))

let builtinPairs: array[74, tuple[name: string, impl: BuiltinImpl]] = [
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
  ("arrProtoSlice", arrProtoSliceImpl),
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
  ("dvSetFloat64", dvSetImpl(8, true)),
  ("__jsSuperGet", superGetBuiltinImpl),
  ("__jsSuperCall", superCallBuiltinImpl),
  ("__jsSuperSet", superSetBuiltinImpl),
  ("__jsSuperCtorCall", superCtorCallBuiltinImpl)]
proc buildBuiltinTable(): Table[string, BuiltinImpl] =
  result = initTable[string, BuiltinImpl]()
  for (name, impl) in builtinPairs:
    result[name] = impl
  # Coverage: every classlib member row with an impl must resolve.
  for c in classlib.JsBuiltinClasses:
    for m in c.members:
      if m.impl.len > 0 and not result.hasKey(m.impl):
        raise newException(CatchableError,
          "libsystem: missing builtin impl " & m.impl)

var builtinTable* = buildBuiltinTable()

proc builtinImpl*(name: string): BuiltinImpl =
  ## Table lookup for the adapter hook's remaining name dispatch.
  if builtinTable.hasKey(name):
    builtinTable[name]
  else:
    nil

proc buildProtoTable(className: string): Table[string, string] =
  result = initTable[string, string]()
  for c in classlib.JsBuiltinClasses:
    if c.name == className:
      for m in c.members:
        # String#toString is identity (handled without the table);
        # Number#toString needs the shared toStr impl (radix).
        if m.impl.len > 0 and
            not (className == "String" and m.impl == "toStr"):
          result[m.jsName] = m.impl

var arrProtoTable = buildProtoTable("Array")
var strProtoTable = buildProtoTable("String")
var numProtoTable = buildProtoTable("Number")

var dvProtoTable = initTable[string, string]()
for (jsName, implName) in [("getInt8", "dvGetInt8"), ("getUint8", "dvGetUint8"),
    ("getInt16", "dvGetInt16"), ("getUint16", "dvGetUint16"),
    ("getInt32", "dvGetInt32"), ("getUint32", "dvGetUint32"),
    ("getFloat32", "dvGetFloat32"), ("getFloat64", "dvGetFloat64"),
    ("setInt8", "dvSetInt8"), ("setUint8", "dvSetUint8"),
    ("setInt16", "dvSetInt16"), ("setUint16", "dvSetUint16"),
    ("setInt32", "dvSetInt32"), ("setUint32", "dvSetUint32"),
    ("setFloat32", "dvSetFloat32"), ("setFloat64", "dvSetFloat64")]:
  dvProtoTable[jsName] = implName

var bytesProtoTable = initTable[string, string]()
for (jsName, implName) in [("subarray", "bytesSubarray"),
    ("set", "bytesSet"), ("slice", "jsSlice"), ("fill", "arrFill"),
    ("join", "arrJoin"), ("indexOf", "jsIndexOf"),
    ("lastIndexOf", "jsLastIndexOf"), ("includes", "jsIncludes"),
    ("at", "jsAt"), ("reverse", "arrReverse"), ("sort", "arrSort"),
    ("toString", "bytesToString")]:
  bytesProtoTable[jsName] = implName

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

proc populateBuiltinPrototype*(p: ProcessState, rt: Runtime, obj: Value,
    kind: string) =
  ## Install shared unbound method cells as own properties of a
  ## builtin singleton's prototype object (`Array.prototype.slice`
  ## and friends read as values, e.g.
  ## `Array.prototype.slice.call(arguments)`): core property reads
  ## on the prototype object cannot reach the method-dispatch
  ## table, so the cells must be own properties to be readable.
  if p == nil or rt == nil or not isCell(obj) or
      kindOfCell(obj) != cellFunction:
    return
  let proto = fnPrototype(p, rt, obj, true)
  if isEmpty(proto) or not isObjectValue(proto):
    return
  let members = case kind
    of "Array": JsArrayMembers
    of "String": JsStringMembers
    of "Number": JsNumberMembers
    else: seq[JsMember](@[])
  if members.len == 0:
    return
  discard pushRoot(rt, proto)
  for m in members:
    # Array.prototype.slice is the generic slice (always a real
    # Array); the direct-method impl preserves receiver kind.
    let implName = if kind == "Array" and m.jsName == "slice":
      "arrProtoSlice"
    else:
      m.impl
    let cell = makeUnboundMethod(p, rt, m.jsName, implName)
    if not isEmpty(cell):
      setProp(rt, proto, m.jsName, cell)
  discard popRoot(rt)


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
  of "unicodeSets":
    (true, boolValue((bits and int(rxFlagUnicodeSets)) != 0))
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
      let acc = fnAccessorGet(p, args[0], keyName)
      if acc.found:
        if isUndefined(acc.get) or isEmpty(acc.get):
          outValue[] = undefinedValue()
          return 1
        let (res, status) = callFunction(rt, acc.get, @[], args[0])
        if status == runUncaughtThrow:
          outValue[] = res
          return hostCallThrow
        if isRunOk(status):
          outValue[] = res
          return 1
        return 0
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
    if p != nil:
      let aacc = arrAccessorGet(p, args[0], keyName)
      if aacc.found:
        if isUndefined(aacc.get) or isEmpty(aacc.get):
          outValue[] = undefinedValue()
          return 1
        let (res, status) = callFunction(rt, aacc.get, @[], args[0])
        if status == runUncaughtThrow:
          outValue[] = res
          return hostCallThrow
        if isRunOk(status):
          outValue[] = res
          return 1
        return 0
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
