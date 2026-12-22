# JavaScript dialect for the vanjit runtime.
#
# This module is Carne's JS layer on top of the generic vanjit backend
# (`vanjit/codegen`, `vanjit/runtime`):
# - JS semantics: coercions, equality, formatting, string conversion
# - the JS extension hook (`jsExtensionHook`) implementing JS opcodes
#   and the non-number fallbacks for core arithmetic/comparison ops
# - the JS host hook (`jsHostCallHook`) implementing Math/String/
#   Array/Object builtins and console output
# Compile-time JS lowering lives in `vanjit_wires.nim`, registered
# with the generic backend through Voodoo anchors before the backend
# is analyzed. Import order matters: `./vanjit_wires` must come first.

import std/[random, strutils, math, unicode, tables, os]

import pkg/openparser/json as ojson

import ./vanjit_wires
import vanjit/abi/value
import vanjit/abi/types
import vanjit/abi/instr
import vanjit/frontend/codegen
import vanjit/ffi/client
import ./hostapi
import ./modules as jsModules
import ./promises as jsPromises
import ./libsystem

proc decodeStringBytes(v: Value): string =
  result = ""
  if isCell(v) and kindOfCell(v) == cellString:
    var i = 0
    let len = stringLength(v)
    while i < len:
      let u = stringUnitAt(v, i)
      if u >= 0xD800 and u <= 0xDBFF and i + 1 < len:
        let lo = stringUnitAt(v, i + 1)
        if lo >= 0xDC00 and lo <= 0xDFFF:
          result &= toUTF8(Rune(0x10000 + ((u - 0xD800) shl 10) + (lo - 0xDC00)))
          i += 2
          continue
      if u >= 0xD800 and u <= 0xDFFF:
        result &= toUTF8(Rune(0xFFFD))
      else:
        result &= toUTF8(Rune(u))
      inc i

proc stringBytes(rt: Runtime, v: Value): string =
  ## Decode a vanjit string cell (Latin-1 bytes or UTF-16 units) to a
  ## host UTF-8 string, flattening ropes first. Lone surrogates decode
  ## to U+FFFD.
  if isCell(v) and kindOfCell(v) == cellString:
    return decodeStringBytes(flattenString(rt, v))
  ""

proc stringBytesRaw(v: Value): string =
  ## Decode without flattening; used where no runtime handle is available.
  decodeStringBytes(v)

proc fastStrCharCodeAt(rt: Runtime, args: ptr UncheckedArray[Value],
    argc: int32, outValue: ptr Value): cint {.cdecl.} =
  if argc < 2 or args == nil or not isStringCellValue(args[0]):
    return 0
  let d = jsToNumberValue(args[1])
  if d != d or d < 0.0 or d != trunc(d) or d > 2147483647.0:
    outValue[] = doubleValue(0.0 / 0.0)
  else:
    let unit = stringCharCodeAt(rt, args[0], int64(d))
    if unit < 0:
      outValue[] = doubleValue(0.0 / 0.0)
    else:
      outValue[] = doubleValue(float64(unit))
  1

proc fastStrCharAt(rt: Runtime, args: ptr UncheckedArray[Value],
    argc: int32, outValue: ptr Value): cint {.cdecl.} =
  if argc < 2 or args == nil or not isStringCellValue(args[0]):
    return 0
  let d = jsToNumberValue(args[1])
  if d != d or d < 0.0 or d != trunc(d) or d > 2147483647.0:
    outValue[] = hostStringValue(rt, "")
    return 1
  let v = stringCharAt(rt, args[0], int64(d))
  if v == emptyValue():
    outValue[] = hostStringValue(rt, "")
  else:
    outValue[] = v
  1

proc processStateOf(hookCtx: pointer): ProcessState =
  if hookCtx == nil:
    return nil
  cast[ProcessState](hookCtx)

proc jsResolveHostCall(hookCtx: pointer, rt: Runtime, callee: Value,
    argc: int32): HostFastProc {.cdecl.} =
  discard hookCtx
  discard argc
  if not isStringCellValue(callee):
    return nil
  case stringBytes(rt, callee)
  of "strCharCodeAt": result = fastStrCharCodeAt
  of "strCharAt": result = fastStrCharAt
  else: result = nil

proc jsResolveHostIntrinsic(hookCtx: pointer, rt: Runtime, callee: Value,
    argc: int32): HostIntrinsic {.cdecl.} =
  discard hookCtx
  if not isStringCellValue(callee):
    return hiNone
  if argc == 2:
    case stringBytes(rt, callee)
    of "strCharCodeAt": result = hiStringCharCodeAt
    of "strCharAt": result = hiStringCharAt
    else: result = hiNone
    return
  if argc != 1:
    return hiNone
  case stringBytes(rt, callee)
  else: result = hiNone

proc jsHostCallHook(hookCtx: pointer, rt: Runtime, callee: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard hookCtx
  if not isStringCellValue(callee):
    return 0
  let name = stringBytes(rt, callee)
  case name
  of "__jsNew":
    # `new F(args...)`: build the instance on F's prototype object,
    # call F with this=instance, apply the JS return-override rule
    # (object/function returns win). Throws propagate verbatim.
    if argc < 1 or args == nil or not isCell(args[0]) or
        kindOfCell(args[0]) != cellFunction:
      return throwJsError(rt, outValue, "TypeError",
        "value is not a constructor")
    let p = processStateOf(hookCtx)
    let fn = args[0]
    var proto = undefinedValue()
    if p != nil:
      proto = fnPrototype(p, rt, fn, true)
    let obj = newObjectWithPrototype(rt, proto)
    discard pushRoot(rt, obj)
    discard pushRoot(rt, fn)
    var argv: seq[Value] = @[]
    for i in 1 ..< int(argc):
      argv.add(args[i])
    let (res, status) = callJsFunction(rt, fn, argv, obj)
    discard popRoot(rt)
    discard popRoot(rt)
    if status == runUncaughtThrow:
      outValue[] = res
      return hostCallThrow
    if status notin {runDone, runReturn, runSuspended}:
      return throwJsError(rt, outValue, "Error",
        "constructor invocation failed")
    if isCell(res) and kindOfCell(res) in {cellObject, cellArray,
        cellFunction}:
      outValue[] = res
    else:
      outValue[] = obj
    return 1
  of "jsInstanceof":
    # Promise special case (user-class instanceof stays with the
    # deferred class lowering): true iff the RHS is this run's
    # Promise constructor object and the LHS is a tracked promise.
    # The "Date"/"Uint8Array" names (passed as strings by the
    # parser) are always false: no such values exist in the subset.
    if argc >= 2 and args != nil and hookCtx != nil:
      let p = cast[ProcessState](hookCtx)
      if not isEmpty(p.promiseCtorObj) and
          bitsOf(args[1]) == bitsOf(p.promiseCtorObj):
        outValue[] = boolValue(jsPromises.isPromiseValue(p, args[0]))
        return 1
      if isCell(args[1]) and kindOfCell(args[1]) == cellFunction:
        # Plain constructor: walk the LHS shape-prototype chain for
        # the RHS's `.prototype` object.
        let proto = fnPrototype(p, rt, args[1], false)
        var result = false
        if not isEmpty(proto) and not isUndefined(proto):
          var cur = args[0]
          for step in 0 ..< 10000:
            discard step
            if not isCell(cur) or kindOfCell(cur) != cellObject:
              break
            let parent = shapePrototype(rt, objectShapeId(cur))
            if isEmpty(parent) or isUndefined(parent):
              break
            if bitsOf(parent) == bitsOf(proto):
              result = true
              break
            cur = parent
        outValue[] = boolValue(result)
        return 1
      if isStringCellValue(args[1]):
        let ctorName = jsDisplayString(rt, args[1])
        if ctorName in ["Date", "Uint8Array", "String", "Number",
            "Boolean", "Function"]:
          # No boxed/Date/typed-array values exist in the subset.
          outValue[] = boolValue(false)
          return 1
        if ctorName == "Array":
          outValue[] = boolValue(isArrayValue(args[0]))
          return 1
        if ctorName == "Object":
          outValue[] = boolValue(isObjectValue(args[0]) or
            isArrayValue(args[0]) or
            (isCell(args[0]) and kindOfCell(args[0]) == cellFunction))
          return 1
    return 0
  of "jsGetMethod":
    if argc < 2 or args == nil or not isCell(args[0]):
      return 0
    let keyName = jsDisplayString(rt, args[1])
    if kindOfCell(args[0]) == cellObject:
      let key = if keyName.len == 0:
        internKeyZ(rt, "".cstring)
      else:
        internKey(rt, cast[ptr UncheckedArray[char]](addr keyName[0]), keyName.len)
      let found = objectLookup(rt, args[0], key)
      outValue[] = if found.found: found.value else: undefinedValue()
      return 1
    if kindOfCell(args[0]) == cellFunction:
      let p = processStateOf(hookCtx)
      if keyName == "prototype":
        outValue[] = if p != nil:
          fnPrototype(p, rt, args[0], true) else: undefinedValue()
        return 1
      if p != nil:
        let (found, v) = fnPropGet(p, args[0], keyName)
        outValue[] = if found: v else: undefinedValue()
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
      let implName = libsystem.protoImplFor(args[0], keyName)
      if implName.len > 0:
        let bound = libsystem.makeBoundMethod(
          processStateOf(hookCtx), rt, args[0], implName)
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
      let implName = libsystem.protoImplFor(args[0], keyName)
      if implName.len > 0:
        let bound = libsystem.makeBoundMethod(
          processStateOf(hookCtx), rt, args[0], implName)
        if not isEmpty(bound):
          outValue[] = bound
          return 1
      outValue[] = undefinedValue()
      return 1
    return 0
  of "jsIn":
    # `k in obj`: own-property presence (prototype chain ignored,
    # like objHasOwn); arrays/strings by index or "length".
    if argc < 2 or args == nil:
      outValue[] = boolValue(false)
      return 1
    let keyName = jsDisplayString(rt, args[0])
    let base = args[1]
    var present = false
    if isObjectValue(base):
      let key = if keyName.len == 0:
        internKeyZ(rt, "".cstring)
      else:
        internKey(rt, cast[ptr UncheckedArray[char]](addr keyName[0]),
          keyName.len)
      let found = objectLookup(rt, base, key)
      present = found.found and not isEmpty(found.value) and
        not isDeleted(found.value)
    elif isArrayValue(base):
      if keyName == "length":
        present = true
      else:
        let idx = parseIndexKey(keyName)
        if idx >= 0 and idx < arrayLength(base):
          let v = arrayGet(base, idx)
          present = not isEmpty(v) and not isDeleted(v)
    elif isStringCellValue(base):
      if keyName == "length":
        present = true
      else:
        let idx = parseIndexKey(keyName)
        present = idx >= 0 and idx < stringLength(base)
    outValue[] = boolValue(present)
    return 1
  else:
    # Libsystem registry (prototype/member impls moved from here).
    let impl = libsystem.builtinImpl(name)
    if impl != nil:
      return impl(processStateOf(hookCtx), rt, args, argc, outValue)
    return 0
proc jsAsyncMint(hookCtx: pointer, rt: Runtime,
    outValue: ptr Value): cint {.cdecl.} =
  ## Backend async hook: mint the promise for one async call.
  let p = cast[ProcessState](hookCtx)
  if p == nil:
    return 0
  jsPromises.mintAsyncPromise(p, rt, outValue)

proc jsAsyncSettle(hookCtx: pointer, rt: Runtime, promise: Value,
    rejected: int32, val: Value): cint {.cdecl.} =
  ## Backend async hook: settle a finished async call's promise.
  let p = cast[ProcessState](hookCtx)
  if p != nil:
    jsPromises.settlePromise(p, rt, promise, rejected != 0, val)
  1

proc jsAsyncSuspended(hookCtx: pointer, rt: Runtime,
    suspended: pointer): cint {.cdecl.} =
  ## Backend async hook: an async root parked at an await point.
  let p = cast[ProcessState](hookCtx)
  if p != nil:
    jsPromises.registerSuspendedTask(p, rt, suspended)
  1

proc jsExtensionHook(hookCtx: pointer, rt: Runtime, execCtxPtr: pointer,
    instrPtr: ptr Instr, outValue: ptr Value): cint {.cdecl.} =
  if rt == nil or execCtxPtr == nil or instrPtr == nil:
    return 0
  let instr = instrPtr[]
  let runtime = rt
  let slots = frameSlots(execCtxPtr)
  if slots == nil:
    return 0
  template slot(idx: int32): Value =
    (if idx >= 0: slots[int(idx)] else: emptyValue())

  case instr.op
  of jsOpAwait:
    let p = cast[ProcessState](hookCtx)
    if p != nil:
      jsPromises.awaitOperand(p, runtime, execCtxPtr,
        slot(instr.a), instr.dst)
    outValue[] = emptyValue()
    return 1
  of jsOpThis:
    outValue[] = contextThis(execCtxPtr)
    return 1
  of jsOpArguments:
    # `arguments`: length is the call's actual argc; elements come
    # from frame slots (extras beyond the parameter count were not
    # copied into this frame by the call path and read undefined).
    let argc = contextArgc(execCtxPtr)
    let fc = frameCount(execCtxPtr)
    let arr = newArrayValue(runtime, argc)
    discard pushRoot(runtime, arr)
    for i in 0 ..< argc:
      var v = undefinedValue()
      if i < fc:
        let sv = slots[i]
        if not isEmpty(sv):
          v = sv
      arrayPush(arr, v)
    discard popRoot(runtime)
    outValue[] = arr
    return 1
  of jsOpTypeof:
    outValue[] = jsTypeofValue(runtime, slot(instr.a))
    return 1
  of jsOpStrictEq:
    outValue[] = boolValue(jsStrictEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of jsOpStrictNe:
    outValue[] = boolValue(not jsStrictEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of jsOpLooseEq:
    outValue[] = boolValue(jsLooseEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of jsOpLooseNe:
    outValue[] = boolValue(not jsLooseEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of jsOpPow:
    outValue[] = doubleValue(pow(jsToNumberValue(slot(instr.a)),
      jsToNumberValue(slot(instr.b))))
    return 1
  of jsOpNeg:
    outValue[] = doubleValue(-jsToNumberValue(slot(instr.a)))
    return 1
  of jsOpNot:
    outValue[] = boolValue(not isTruthyValue(slot(instr.a)))
    return 1
  of jsOpToNumber:
    outValue[] = doubleValue(jsToNumberValue(slot(instr.a)))
    return 1
  of jsOpToString:
    outValue[] = jsToStringValue(runtime, slot(instr.a))
    return 1
  of opEq:
    outValue[] = boolValue(jsStrictEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of opGetIndex:
    let base = slot(instr.a)
    let index = slot(instr.b)
    if isObjectValue(base):
      let keyName = jsDisplayString(runtime, index)
      let key = if keyName.len == 0:
        internKeyZ(runtime, "".cstring)
      else:
        internKey(runtime, cast[ptr UncheckedArray[char]](addr keyName[0]),
          keyName.len)
      let found = objectLookup(runtime, base, key)
      if found.found and not isEmpty(found.value) and
          not isDeleted(found.value) and not isUndefined(found.value):
        outValue[] = found.value
      else:
        outValue[] = undefinedValue()
      return 1
    if isCell(base) and kindOfCell(base) == cellFunction:
      let keyName = jsDisplayString(runtime, index)
      let p = processStateOf(hookCtx)
      if keyName == "prototype":
        outValue[] = if p != nil:
          fnPrototype(p, runtime, base, true) else: undefinedValue()
        return 1
      if p != nil:
        let (found, v) = fnPropGet(p, base, keyName)
        outValue[] = if found: v else: undefinedValue()
        return 1
      outValue[] = undefinedValue()
      return 1
    if isArrayValue(base) or isStringCellValue(base):
      if isNumber(index):
        let d = jsToNumberValue(index)
        if d != d or d != trunc(d) or d < 0.0:
          outValue[] = undefinedValue()
          return 1
        let idx = int(d)
        if isArrayValue(base):
          if idx < arrayLength(base):
            let v = arrayGet(base, idx)
            outValue[] = if isEmpty(v) or isDeleted(v): undefinedValue() else: v
          else:
            outValue[] = undefinedValue()
        else:
          if idx < stringLength(base):
            outValue[] = stringCharAt(runtime, base, int64(idx))
          else:
            outValue[] = undefinedValue()
        return 1
      let keyName = jsDisplayString(runtime, index)
      if keyName == "length":
        outValue[] = int32Value(int32(if isArrayValue(base):
          arrayLength(base) else: stringLength(base)))
        return 1
      let idx = parseIndexKey(keyName)
      if idx >= 0:
        if isArrayValue(base):
          if idx < arrayLength(base):
            let v = arrayGet(base, idx)
            outValue[] = if isEmpty(v) or isDeleted(v): undefinedValue() else: v
          else:
            outValue[] = undefinedValue()
        else:
          if idx < stringLength(base):
            outValue[] = stringCharAt(runtime, base, int64(idx))
          else:
            outValue[] = undefinedValue()
        return 1
      let implName = libsystem.protoImplFor(base, keyName)
      if implName.len > 0:
        let bound = libsystem.makeBoundMethod(
          processStateOf(hookCtx), runtime, base, implName)
        if not isEmpty(bound):
          outValue[] = bound
          return 1
      outValue[] = undefinedValue()
      return 1
    if isEmpty(base) or isNullOrUndefined(base):
      # Nil-safe reads end to end (`o?.[k]` on nullish bases).
      outValue[] = undefinedValue()
      return 1
    return 0
  of opGetProperty:
    # Non-object bases reach here (objects are handled by the VM):
    # nil-safe undefined, function-cell side-table props, plus
    # array/string length and indices.
    let base = slot(instr.a)
    if isEmpty(base) or isNullOrUndefined(base):
      outValue[] = undefinedValue()
      return 1
    if isCell(base) and kindOfCell(base) == cellFunction:
      let keyName = keyString(runtime, instr.key)
      let p = processStateOf(hookCtx)
      if keyName == "prototype":
        outValue[] = if p != nil:
          fnPrototype(p, runtime, base, true) else: undefinedValue()
        return 1
      if p != nil:
        let (found, v) = fnPropGet(p, base, keyName)
        outValue[] = if found: v else: undefinedValue()
        return 1
      outValue[] = undefinedValue()
      return 1
    if isArrayValue(base) or isStringCellValue(base):
      let keyName = keyString(runtime, instr.key)
      if keyName == "length":
        outValue[] = int32Value(int32(if isArrayValue(base):
          arrayLength(base) else: stringLength(base)))
        return 1
      let idx = parseIndexKey(keyName)
      if idx >= 0:
        if isArrayValue(base):
          if idx < arrayLength(base):
            let v = arrayGet(base, idx)
            outValue[] = if isEmpty(v) or isDeleted(v):
              undefinedValue() else: v
          else:
            outValue[] = undefinedValue()
        else:
          if idx < stringLength(base):
            outValue[] = stringCharAt(runtime, base, int64(idx))
          else:
            outValue[] = undefinedValue()
        return 1
      let implName = libsystem.protoImplFor(base, keyName)
      if implName.len > 0:
        let bound = libsystem.makeBoundMethod(
          processStateOf(hookCtx), runtime, base, implName)
        if not isEmpty(bound):
          outValue[] = bound
          return 1
      outValue[] = undefinedValue()
      return 1
    return 0
  of opSetIndex:
    let base = slot(instr.a)
    let index = slot(instr.b)
    if isObjectValue(base):
      let keyName = jsDisplayString(runtime, index)
      let key = if keyName.len == 0:
        internKeyZ(runtime, "".cstring)
      else:
        internKey(runtime, cast[ptr UncheckedArray[char]](addr keyName[0]),
          keyName.len)
      discard objectAddProperty(runtime, base, key, slot(instr.dst))
      return 1
    if isArrayValue(base):
      if isStringCellValue(index):
        let keyName = stringBytes(runtime, index)
        if keyName == "length":
          let n = max(0, toIntIndex(slot(instr.dst)))
          arraySetLength(base, n)
          return 1
        let idx = parseIndexKey(keyName)
        if idx >= 0:
          if idx >= arrayLength(base):
            arraySetLength(base, idx + 1)
          arraySet(base, idx, slot(instr.dst))
          return 1
        return 0
      if not isNumber(index):
        return 0
      let d = jsToNumberValue(index)
      if d != d or d != trunc(d) or d < 0.0 or d > float64(high(int32)):
        return 0
      let idx = int(d)
      if idx >= arrayLength(base):
        arraySetLength(base, idx + 1)
      arraySet(base, idx, slot(instr.dst))
      return 1
    return 0
  of opSetProperty:
    # Function-cell property writes land in the side table (cells
    # have no own-property storage); everything else keeps the
    # previous unhandled behavior.
    let base = slot(instr.a)
    if isCell(base) and kindOfCell(base) == cellFunction:
      let p = processStateOf(hookCtx)
      if p == nil:
        return 0
      fnPropSet(p, runtime, base, keyString(runtime, instr.key),
        slot(instr.dst))
      return 1
    return 0
  of opAddNumber:
    outValue[] = jsAddValues(runtime, slot(instr.a), slot(instr.b))
    return 1
  of opSubNumber, opMulNumber, opDivNumber, opModNumber:
    outValue[] = jsArithValues(instr.op, slot(instr.a), slot(instr.b))
    return 1
  of opBitAnd, opBitOr, opBitXor, opShl, opShr, opUShr:
    let ia = jsToInt32Value(slot(instr.a))
    let ib = jsToInt32Value(slot(instr.b))
    let sh = uint32(ib) and 31'u32
    outValue[] = case instr.op
      of opBitAnd: int32Value(ia and ib)
      of opBitOr: int32Value(ia or ib)
      of opBitXor: int32Value(ia xor ib)
      of opShl: int32Value(cast[int32](cast[uint32](ia) shl sh))
      of opShr: int32Value(ashr(ia, int(sh)))
      else: doubleValue(float64(cast[uint32](ia) shr sh))
    return 1
  of opBitNot:
    outValue[] = int32Value(not jsToInt32Value(slot(instr.a)))
    return 1
  of opLt, opLe, opGt, opGe:
    let a = slot(instr.a)
    let b = slot(instr.b)
    var cmp = 0
    if isStringCellValue(a) and isStringCellValue(b):
      cmp = cmpNimStr(stringBytes(rt, a), stringBytes(rt, b))
    else:
      let fa = jsToNumberValue(a)
      let fb = jsToNumberValue(b)
      cmp = if fa < fb: -1 elif fa > fb: 1 else: 0
      if fa != fa or fb != fb:
        outValue[] = boolValue(false)
        return 1
    outValue[] = boolValue(case instr.op
      of opLt: cmp < 0
      of opLe: cmp <= 0
      of opGt: cmp > 0
      else: cmp >= 0)
    return 1
  else:
    return 0

proc jsFormatThrown(rt: Runtime, v: Value): string =
  if isCell(v) and kindOfCell(v) == cellObject:
    let nameKey = internKeyZ(rt, "name".cstring)
    let msgKey = internKeyZ(rt, "message".cstring)
    let n = objectLookup(rt, v, nameKey)
    let m = objectLookup(rt, v, msgKey)
    if m.found:
      if n.found:
        return jsDisplayString(rt, n.value) & ": " & jsDisplayString(rt, m.value)
      return jsDisplayString(rt, m.value)
  jsDisplayString(rt, v)

proc runJsVanjit*(code: string, allowExprResult: bool = true,
    sourceURL = "<vanjit>", baseDir = "",
    compat = false,
    argv: seq[string] = @[]): tuple[output: string, status: int32,
      uncaught: string, exitCode: int] =
  ## Parse, compile, load, and run a JS subset program through the vanjit
  ## native library with native CommonJS module support. Returns the
  ## display string of the completion value on return/done when
  ## `allowExprResult` is true, and the formatted thrown value when the
  ## program ends with an uncaught throw.
  let res = jsModules.runJsModuleProgram(code, sourceURL, baseDir,
    allowExprResult, compat, "", jsDisplayString, jsFormatThrown,
    jsExtensionHook, jsHostCallHook, jsResolveHostCall,
    cast[pointer](jsResolveHostIntrinsic), argv,
    jsAsyncMint, jsAsyncSettle, jsAsyncSuspended)
  (res.output, res.status, res.uncaught, res.exitCode)
