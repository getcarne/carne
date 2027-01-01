# JavaScript dialect for the vancode runtime.
#
# This module is Carne's JS layer on top of the generic vancode backend
# (`vancode/codegen`, `vancode/runtime`):
# - JS semantics: coercions, equality, formatting, string conversion
# - the JS extension hook (`jsExtensionHook`) implementing JS opcodes
#   and the non-number fallbacks for core arithmetic/comparison ops
# - the JS host hook (`jsHostCallHook`) implementing Math/String/
#   Array/Object builtins and console output
# Compile-time JS lowering lives in `vancode_wires.nim`, registered
# with the generic backend through Voodoo anchors before the backend
# is analyzed. Import order matters: `./vancode_wires` must come first.

import std/[math, unicode, tables]

import pkg/openparser/json as ojson

import ./vancode_wires
import vancode/abi/value
import vancode/abi/types
import vancode/abi/instr
import vancode/frontend/codegen
import vancode/ffi/client
when defined(vancodeStaticLink):
  # Release builds compile the backend in-process; this anchor
  # import pulls vancode/backend/embed (the C ABI entry points
  # the FFI client declares) into the program.
  import vancode/backend/embed

import ./hostapi
import ./modules as jsModules
import ./promises as jsPromises
import ./libsystem

proc stringBytes(rt: Runtime, v: Value): string =
  ## Decode a vancode string cell (Latin-1 bytes or UTF-16 units) to a
  ## host UTF-8 string, flattening ropes first. Lone surrogates decode
  ## to U+FFFD.
  if isCell(v) and kindOfCell(v) == cellString:
    return decodeStringBytes(rt, v)
  ""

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

proc fnAccessorGetInvoke(runtime: Runtime, p: ProcessState, base: Value,
    keyName: string, outValue: ptr Value): tuple[handled: bool, code: cint] =
  ## Function-cell accessor read (defineProperty targets are cells
  ## with side-table storage): handled=false when no accessor is
  ## registered, so callers fall through to the data side table.
  let acc = fnAccessorGet(p, base, keyName)
  if not acc.found:
    return (false, 0)
  if isUndefined(acc.get) or isEmpty(acc.get):
    outValue[] = undefinedValue()
    return (true, 1)
  let (res, status) = callFunction(runtime, acc.get, @[], base)
  if status == runUncaughtThrow:
    outValue[] = res
    return (true, hostCallThrow)
  if isRunOk(status):
    outValue[] = res
    return (true, 1)
  (true, 0)

proc fnAccessorSetInvoke(runtime: Runtime, p: ProcessState, base: Value,
    keyName: string, value: Value,
    outValue: ptr Value): tuple[handled: bool, code: cint] =
  ## Function-cell accessor write; a missing setter drops the write
  ## (sloppy semantics, matching the object-cell paths).
  let acc = fnAccessorGet(p, base, keyName)
  if not acc.found:
    return (false, 0)
  if isUndefined(acc.set) or isEmpty(acc.set):
    return (true, 1)
  let (res, status) = callFunction(runtime, acc.set, [value], base)
  if status == runUncaughtThrow:
    outValue[] = res
    return (true, hostCallThrow)
  if isRunOk(status):
    return (true, 1)
  (true, 0)

proc arrAccessorGetInvoke(runtime: Runtime, p: ProcessState, base: Value,
    keyName: string, outValue: ptr Value): tuple[handled: bool, code: cint] =
  ## Array-cell accessor read (defineProperty targets are cells with
  ## side-table storage): handled=false when no accessor is
  ## registered, so callers fall through to the element/expando.
  let acc = arrAccessorGet(p, base, keyName)
  if not acc.found:
    return (false, 0)
  if isUndefined(acc.get) or isEmpty(acc.get):
    outValue[] = undefinedValue()
    return (true, 1)
  let (res, status) = callFunction(runtime, acc.get, @[], base)
  if status == runUncaughtThrow:
    outValue[] = res
    return (true, hostCallThrow)
  if isRunOk(status):
    outValue[] = res
    return (true, 1)
  (true, 0)

proc arrAccessorSetInvoke(runtime: Runtime, p: ProcessState, base: Value,
    keyName: string, value: Value,
    outValue: ptr Value): tuple[handled: bool, code: cint] =
  ## Array-cell accessor write; a missing setter drops the write
  ## (sloppy semantics, matching the object-cell paths).
  let acc = arrAccessorGet(p, base, keyName)
  if not acc.found:
    return (false, 0)
  if isUndefined(acc.set) or isEmpty(acc.set):
    return (true, 1)
  let (res, status) = callFunction(runtime, acc.set, [value], base)
  if status == runUncaughtThrow:
    outValue[] = res
    return (true, hostCallThrow)
  if isRunOk(status):
    return (true, 1)
  (true, 0)

var internKeysRt {.threadvar.}: pointer
var internKeyThis, internKeyEmpty, internKeyName, internKeyMessage
  {.threadvar.}: KeyId
  ## Per-runtime cache of the hot interned keys below (re-interning
  ## hashes the name on every hook call otherwise). Keyed by the
  ## runtime pointer; a new runtime re-interns once.

proc internKeysFor(rt: Runtime) {.inline.} =
  if internKeysRt != cast[pointer](rt):
    internKeyThis = internKeyZ(rt, "this".cstring)
    internKeyEmpty = internKeyZ(rt, "".cstring)
    internKeyName = internKeyZ(rt, "name".cstring)
    internKeyMessage = internKeyZ(rt, "message".cstring)
    internKeysRt = cast[pointer](rt)

proc thisKey(rt: Runtime): KeyId {.inline.} =
  internKeysFor(rt)
  internKeyThis

proc emptyKey(rt: Runtime): KeyId {.inline.} =
  internKeysFor(rt)
  internKeyEmpty

proc nameKey(rt: Runtime): KeyId {.inline.} =
  internKeysFor(rt)
  internKeyName

proc messageKey(rt: Runtime): KeyId {.inline.} =
  internKeysFor(rt)
  internKeyMessage

proc jsResolveHostCall(hookCtx: pointer, rt: Runtime, callee: Value,
    argc: int32): HostFastProc {.cdecl.} =
  discard hookCtx
  discard argc
  if not isStringCellValue(callee):
    return nil
  case stringBytes(rt, callee)
  of "strCharCodeAt": result = fastStrCharCodeAt
  of "strCharAt": result = fastStrCharAt
  of "arrPush":
    result = cast[HostFastProc](cast[pointer](libsystem.arrPushFast))
  of "arrPop":
    result = cast[HostFastProc](cast[pointer](libsystem.arrPopFast))
  else: result = nil

proc fastStrCharCodeAt2(ctx: pointer, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  fastStrCharCodeAt(rt, args, argc, outValue)

proc fastStrCharAt2(ctx: pointer, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  fastStrCharAt(rt, args, argc, outValue)

proc hostFastTrampoline2(ctx: pointer, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Ctx-carrying fast entry for registered host procs: ctx is the
  ## boxed closure (ProcessState.hostFastBoxes).
  if ctx == nil:
    return hostCallUnhandled
  let boxed = cast[HostFastBox](ctx)
  if boxed == nil or boxed.impl == nil:
    return hostCallUnhandled
  boxed.impl(cast[pointer](rt), args, argc, outValue)

proc jsResolveHostCall2(hookCtx: pointer, rt: Runtime, callee: Value,
    argc: int32, outCtx: ptr pointer): HostFastProc2 {.cdecl.} =
  ## Ctx-carrying fast-entry resolver: string-named builtin impls map
  ## to the existing cdecl fast procs; int32 host-id callees resolve
  ## to a trampoline over the registered closure (boxed once per id).
  discard argc
  if outCtx != nil:
    outCtx[] = nil
  if isInt32(callee):
    let p = processStateOf(hookCtx)
    if p == nil or p.script == nil:
      return nil
    let id = asInt32(callee)
    if id < 0 or id >= p.script.hostProcs.len:
      return nil
    let impl = p.script.hostProcs[int(id)].impl
    if impl == nil:
      return nil
    var boxed = p.hostFastBoxes.getOrDefault(id)
    if boxed == nil:
      boxed = HostFastBox(impl: impl)
      p.hostFastBoxes[id] = boxed
    if outCtx != nil:
      outCtx[] = cast[pointer](boxed)
    return cast[HostFastProc2](cast[pointer](hostFastTrampoline2))
  if not isStringCellValue(callee):
    return nil
  case stringBytes(rt, callee)
  of "strCharCodeAt":
    result = cast[HostFastProc2](cast[pointer](fastStrCharCodeAt2))
  of "strCharAt":
    result = cast[HostFastProc2](cast[pointer](fastStrCharAt2))
  of "arrPush":
    result = cast[HostFastProc2](cast[pointer](libsystem.arrPushFast2))
  of "arrPop":
    result = cast[HostFastProc2](cast[pointer](libsystem.arrPopFast2))
  else:
    result = nil

proc jsResolveHostIntrinsic(hookCtx: pointer, rt: Runtime, callee: Value,
    argc: int32): HostIntrinsic {.cdecl.} =
  if isInt32(callee):
    # Registered host proc call (callee slot holds the host id):
    # resolve the registered name through the run's script.
    if argc != 1:
      return hiNone
    let p = processStateOf(hookCtx)
    if p == nil or p.script == nil:
      return hiNone
    let id = asInt32(callee)
    if id < 0 or id >= p.script.hostProcs.len:
      return hiNone
    case p.script.hostProcs[int(id)].name
    of "__native_sysMathFloor": return hiFloorDouble
    of "__native_sysMathCeil": return hiCeilDouble
    of "__native_sysMathAbs": return hiAbsDouble
    of "__native_sysMathSqrt": return hiSqrtDouble
    of "__native_sysMathTrunc": return hiTruncDouble
    else: return hiNone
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
  of "sysMathFloor", "__native_sysMathFloor": result = hiFloorDouble
  of "sysMathCeil", "__native_sysMathCeil": result = hiCeilDouble
  of "sysMathAbs", "__native_sysMathAbs": result = hiAbsDouble
  of "sysMathSqrt", "__native_sysMathSqrt": result = hiSqrtDouble
  of "sysMathTrunc", "__native_sysMathTrunc": result = hiTruncDouble
  else: result = hiNone

proc setRegExpLastIndexFrom(v: Value, src: Value) =
  ## JS lastIndex write: ToIntegerOrInfinity clamped to 0..2^53-1.
  let d = jsToNumberValue(src)
  var n = if d != d: 0.0 else: trunc(d)
  if n < 0.0:
    n = 0.0
  if n > 9007199254740991.0:
    n = 9007199254740991.0
  setRegexLastIndex(v, int64(n))

proc jsNewImpl(hookCtx: pointer, rt: Runtime, callee: Value,
    argv: seq[Value], outValue: ptr Value): cint =
  ## Shared `new` construction for `__jsNew` (variadic arguments) and
  ## `__jsNewArgs` (spread-packed argument array): build the instance
  ## on the callee's prototype, call with this=instance, apply the
  ## JS return-override rule. User-class metas take the generated
  ## `__new` maker proc instead (allocation + fields + ctor live
  ## there). Throws propagate verbatim.
  if libsystem.isClassMeta(rt, callee):
    let newFn = getProp(rt, callee, "__new")
    discard pushRoot(rt, callee)
    discard pushRoot(rt, newFn)
    let (res, status) = callJsFunction(rt, newFn, argv, emptyValue())
    discard popRoot(rt)
    discard popRoot(rt)
    if status == runUncaughtThrow:
      outValue[] = res
      return hostCallThrow
    if not isRunOkOrSuspended(status):
      return throwJsError(rt, outValue, "Error",
        "constructor invocation failed")
    outValue[] = res
    return 1
  if not isCell(callee) or kindOfCell(callee) != cellFunction:
    return throwJsError(rt, outValue, "TypeError",
      "value is not a constructor")
  let p = processStateOf(hookCtx)
  let fn = callee
  var proto = undefinedValue()
  if p != nil:
    proto = fnPrototype(p, rt, fn, true)
  let obj = newObjectWithPrototype(rt, proto)
  discard pushRoot(rt, obj)
  discard pushRoot(rt, fn)
  let (res, status) = callJsFunction(rt, fn, argv, obj,
    isNewTarget = true)
  discard popRoot(rt)
  discard popRoot(rt)
  if status == runUncaughtThrow:
    outValue[] = res
    return hostCallThrow
  if not isRunOkOrSuspended(status):
    return throwJsError(rt, outValue, "Error",
      "constructor invocation failed")
  if isCell(res) and kindOfCell(res) in {cellObject, cellArray,
      cellFunction, cellUint8Array, cellArrayBuffer}:
    outValue[] = res
  else:
    outValue[] = obj
  return 1

proc jsHostCallHook(hookCtx: pointer, rt: Runtime, callee: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  discard hookCtx
  if not isStringCellValue(callee):
    return 0
  let name = stringBytes(rt, callee)
  case name
  of "__jsConstAssign":
    # Assignment to a `const` binding (wires emit after RHS eval).
    return throwJsError(rt, outValue, "TypeError",
      "Assignment to constant variable.")
  of "__jsNew":
    # `new F(args...)`: callee followed by the call arguments.
    if argc < 1 or args == nil:
      return throwJsError(rt, outValue, "TypeError",
        "value is not a constructor")
    var argv: seq[Value] = @[]
    for i in 1 ..< int(argc):
      argv.add(args[i])
    return jsNewImpl(hookCtx, rt, args[0], argv, outValue)
  of "__jsNewArgs":
    # `new F(...args)`: callee + pre-packed argument array (parser
    # spread packing); holes read as undefined, like JS.
    if argc < 2 or args == nil or not isArrayValue(args[1]):
      return throwJsError(rt, outValue, "TypeError",
        "value is not a constructor")
    var argv: seq[Value] = @[]
    for i in 0 ..< arrayLength(args[1]):
      let v = arrayGet(args[1], i)
      argv.add(if isEmpty(v) or isDeleted(v): undefinedValue() else: v)
    return jsNewImpl(hookCtx, rt, args[0], argv, outValue)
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
      if isCell(args[1]) and kindOfCell(args[1]) == cellObject and
          libsystem.isClassMeta(rt, args[1]):
        outValue[] = boolValue(libsystem.classChainHas(rt, args[0],
          args[1]))
        return 1
      if isCell(args[1]) and kindOfCell(args[1]) == cellFunction:
        # Error-family singleton ctors: brand check by error name.
        let (intrName, _) = hostFnIntrinsic(rt, args[1])
        if intrName.len > 0 and intrName in
            ["Error", "TypeError", "RangeError", "SyntaxError",
             "ReferenceError", "URIError", "EvalError"]:
          outValue[] = boolValue(libsystem.isErrorInstanceOf(rt, args[0],
            intrName))
          return 1
        # Plain constructor: walk the LHS shape-prototype chain for
        # the RHS's `.prototype` object.
        let proto = fnPrototype(p, rt, args[1], false)
        var found = false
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
              found = true
              break
            cur = parent
        outValue[] = boolValue(found)
        return 1
      if isStringCellValue(args[1]):
        let ctorName = jsDisplayString(rt, args[1])
        if ctorName == "Date":
          outValue[] = boolValue(libsystem.isDateValue(rt, args[0]))
          return 1
        if ctorName in ["String", "Number",
            "Boolean", "Function"]:
          # No boxed values exist in the subset.
          outValue[] = boolValue(false)
          return 1
        if ctorName == "Uint8Array":
          outValue[] = boolValue(isBytesValue(args[0]) and
            not bytesClamped(args[0]))
          return 1
        if ctorName == "Uint8ClampedArray":
          outValue[] = boolValue(isBytesValue(args[0]) and
            bytesClamped(args[0]))
          return 1
        if ctorName == "ArrayBuffer":
          outValue[] = boolValue(isArrayBufferValue(args[0]))
          return 1
        if ctorName == "RegExp":
          outValue[] = boolValue(isRegExpValue(args[0]))
          return 1
        if ctorName == "DataView":
          outValue[] = boolValue(isDataViewValue(args[0]))
          return 1
        if ctorName == "Array":
          outValue[] = boolValue(isArrayValue(args[0]))
          return 1
        if ctorName == "Object":
          outValue[] = boolValue(isObjectValue(args[0]) or
            isArrayValue(args[0]) or isBytesValue(args[0]) or
            isArrayBufferValue(args[0]) or
            (isCell(args[0]) and kindOfCell(args[0]) == cellFunction))
          return 1
        if ctorName in ["Error", "TypeError", "RangeError",
            "SyntaxError", "ReferenceError", "URIError", "EvalError"]:
          outValue[] = boolValue(libsystem.isErrorInstanceOf(rt,
            args[0], ctorName))
          return 1
    return 0
  of "jsGetMethod":
    libsystem.jsGetMethodImpl(processStateOf(hookCtx), rt, args, argc, outValue)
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
        emptyKey(rt)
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
    elif isBytesValue(base):
      if keyName in ["length", "byteLength", "byteOffset", "buffer"]:
        present = true
      else:
        let idx = parseIndexKey(keyName)
        present = idx >= 0 and idx < bytesLength(base)
    elif isArrayBufferValue(base):
      present = keyName == "byteLength"
    elif isRegExpValue(base):
      present = libsystem.regexpPropValue(rt, base, keyName).found
    elif isDataViewValue(base):
      present = libsystem.dataviewPropValue(base, keyName).found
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

  let hookP = processStateOf(hookCtx)
  let bigProto = if hookP != nil: hookP.bigIntProto else: emptyValue()

  template primOf(v: Value, preferString: bool): Value =
    ## OrdinaryToPrimitive with throw propagation (returns from
    ## the hook with hostCallThrow on conversion failure).
    var ex = emptyValue()
    let pv = libsystem.toPrimitiveValue(runtime, addr ex, v, preferString)
    if not isEmpty(ex):
      outValue[] = ex
      return hostCallThrow
    pv

  case instr.op
  of jsOpAwait:
    let p = cast[ProcessState](hookCtx)
    if p != nil:
      jsPromises.awaitOperand(p, runtime, execCtxPtr,
        slot(instr.a), instr.dst)
    outValue[] = emptyValue()
    return 1
  of jsOpYield:
    let p = cast[ProcessState](hookCtx)
    if p != nil:
      jsPromises.yieldOperand(p, runtime, execCtxPtr,
        slot(instr.a), instr.dst)
    outValue[] = emptyValue()
    return 1
  of opCustom:
    # Registered kinds never reach the hook (tiers implement
    # them inline); this is the unregistered fallback,
    # resolved by comparing the identifier key.
    if uint32(instr.key) == uint32(thisKey(runtime)):
      outValue[] = contextThis(execCtxPtr)
      return 1
    return 0
  of jsOpArguments:
    # `arguments`: length is the call's actual argc. Declared params
    # come from frame slots [0, paramCount); extras beyond that are
    # stashed past the canonical frame (heap.fillCallArgs) so they
    # survive locals/temps reuse in every tier.
    let argc = contextArgc(execCtxPtr)
    let pc = contextParamCount(execCtxPtr)
    let fs = contextFrameSize(execCtxPtr)
    let fc = frameCount(execCtxPtr)
    let arr = newArrayValue(runtime, argc)
    discard pushRoot(runtime, arr)
    for i in 0 ..< argc:
      var v = undefinedValue()
      let srcIdx = if i < pc: i else: fs + (i - pc)
      if srcIdx >= 0 and srcIdx < fc:
        let sv = slots[srcIdx]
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
    let (bEqH, bEq) = jsBigIntStrictEq(runtime, slot(instr.a),
      slot(instr.b))
    outValue[] = boolValue(if bEqH: bEq else:
      jsStrictEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of jsOpStrictNe:
    let (bNeH, bNe) = jsBigIntStrictEq(runtime, slot(instr.a),
      slot(instr.b))
    outValue[] = boolValue(if bNeH: not bNe else:
      not jsStrictEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of jsOpLooseEq:
    let (bLoH, bLo) = jsBigIntLooseEq(runtime, slot(instr.a),
      slot(instr.b))
    outValue[] = boolValue(if bLoH: bLo else:
      jsLooseEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of jsOpLooseNe:
    let (bLnH, bLn) = jsBigIntLooseEq(runtime, slot(instr.a),
      slot(instr.b))
    outValue[] = boolValue(if bLnH: not bLn else:
      not jsLooseEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of jsOpPow:
    let pa = primOf(slot(instr.a), false)
    let pb = primOf(slot(instr.b), false)
    let powSt = jsBigIntPow(runtime, bigProto, pa, pb, outValue)
    if powSt != 0:
      return powSt
    outValue[] = doubleValue(pow(jsToNumberValue(pa),
      jsToNumberValue(pb)))
    return 1
  of jsOpNeg, opNegNumber:
    # Non-number negation coercion (core opNegNumber delegates here;
    # numeric operands never reach the hook).
    let pa = primOf(slot(instr.a), false)
    let negSt = jsBigIntUnary(runtime, bigProto, instr.op, pa, outValue)
    if negSt != 0:
      return negSt
    outValue[] = doubleValue(-jsToNumberValue(pa))
    return 1
  of jsOpNot:
    outValue[] = boolValue(not isTruthyValue(slot(instr.a)))
    return 1
  of jsOpToNumber:
    # Unary `+`: ToNumber on a BigInt is a TypeError in JS (`Number(x)`
    # takes the libsystem conversion path instead).
    if isBigIntValue(runtime, slot(instr.a)):
      return throwJsError(runtime, outValue, "TypeError",
        "Cannot convert a BigInt value to a number")
    outValue[] = doubleValue(jsToNumberValue(primOf(slot(instr.a), false)))
    return 1
  of jsOpToString:
    outValue[] = jsToStringValue(runtime, primOf(slot(instr.a), true))
    return 1
  of opEq:
    let (bEqH, bEq) = jsBigIntStrictEq(runtime, slot(instr.a),
      slot(instr.b))
    outValue[] = boolValue(if bEqH: bEq else:
      jsStrictEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of opNe:
    let (bNeH, bNe) = jsBigIntStrictEq(runtime, slot(instr.a),
      slot(instr.b))
    outValue[] = boolValue(if bNeH: not bNe else:
      not jsStrictEqValue(slot(instr.a), slot(instr.b)))
    return 1
  of opCall:
    # The core interpreter reaches the extension hook for opCall only
    # when the callee has no script code block and no host entry:
    # undefined from a missing method, numbers, null, and other
    # non-callable values. JS semantics are a catchable TypeError,
    # not a hard runtime error (hostCallThrow routes through the
    # VM's normal exception handling in every tier).
    let callee = slot(instr.a)
    if isCell(callee) and kindOfCell(callee) == cellFunction:
      return 0
    let code = throwJsError(runtime, outValue, "TypeError",
      libsystem.notCallableMessage(runtime, callee))
    # The hook knows the exact instruction site; the context pc
    # captured inside throwJsError may lag it under JIT tiers.
    recordThrowLocAt(runtime, execCtxPtr, int(instr.site), outValue[])
    return code
  of opGetLength:
    let base = slot(instr.a)
    if isCell(base) and kindOfCell(base) == cellFunction:
      let p = processStateOf(hookCtx)
      if p != nil:
        let (found, v) = fnPropGet(p, base, "length")
        if found:
          outValue[] = v
          return 1
      # Script functions carry their declared parameter count in
      # the code block (no side-table prop is minted for them).
      let pc = functionParamCount(runtime, base)
      if pc >= 0:
        outValue[] = int32Value(int32(pc))
        return 1
    return 0
  of opGetIndex:
    let base = slot(instr.a)
    let index = slot(instr.b)
    if isObjectValue(base):
      let keyName = jsDisplayString(runtime, index)
      let key = if keyName.len == 0:
        emptyKey(runtime)
      else:
        internKey(runtime, cast[ptr UncheckedArray[char]](addr keyName[0]),
          keyName.len)
      let acc = objectLookupAccessor(runtime, base, key)
      if acc.code == 2:
        # Bracket reads invoke getters like dot reads (core path).
        if isUndefined(acc.get) or isEmpty(acc.get):
          outValue[] = undefinedValue()
          return 1
        let (res, status) = callFunction(runtime, acc.get, @[], base)
        if status == runUncaughtThrow:
          outValue[] = res
          return hostCallThrow
        if isRunOk(status):
          outValue[] = res
          return 1
        return 0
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
        let accRes = fnAccessorGetInvoke(runtime, p, base, keyName,
          outValue)
        if accRes.handled:
          return accRes.code
        let (found, v) = fnPropGet(p, base, keyName)
        if found:
          outValue[] = v
          return 1
        if keyName in ["call", "apply"]:
          let bound = libsystem.makeCallMethod(p, runtime, base,
            keyName == "apply")
          if not isEmpty(bound):
            outValue[] = bound
            return 1
      if keyName == "name":
        let (hn, _) = hostFnIntrinsic(runtime, base)
        if hn.len > 0:
          outValue[] = hostStringValue(runtime, hn)
          return 1
        let nm = functionName(runtime, base)
        if nm.len > 0:
          outValue[] = hostStringValue(runtime, nm)
          return 1
      if keyName == "length":
        let pc = functionParamCount(runtime, base)
        if pc >= 0:
          outValue[] = int32Value(int32(pc))
          return 1
      outValue[] = undefinedValue()
      return 1
    if isArrayValue(base) or isStringCellValue(base) or isBytesValue(base):
      if isNumber(index):
        let d = jsToNumberValue(index)
        if d != d or d != trunc(d) or d < 0.0:
          outValue[] = undefinedValue()
          return 1
        let idx = int(d)
        if isArrayValue(base):
          let pArrN = processStateOf(hookCtx)
          if pArrN != nil:
            let accResN = arrAccessorGetInvoke(runtime, pArrN, base,
              $idx, outValue)
            if accResN.handled:
              return accResN.code
          if idx < arrayLength(base):
            let v = arrayGet(base, idx)
            outValue[] = if isEmpty(v) or isDeleted(v): undefinedValue() else: v
          else:
            outValue[] = undefinedValue()
        elif isBytesValue(base):
          if idx < bytesLength(base):
            outValue[] = int32Value(int32(bytesGet(base, idx)))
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
          arrayLength(base) elif isBytesValue(base): bytesLength(base)
          else: stringLength(base)))
        return 1
      if isBytesValue(base) and keyName == "byteLength":
        outValue[] = int32Value(int32(bytesLength(base)))
        return 1
      if isBytesValue(base) and keyName == "byteOffset":
        outValue[] = int32Value(int32(bytesByteOffset(base)))
        return 1
      if isBytesValue(base) and keyName == "buffer":
        outValue[] = bytesBuffer(base)
        return 1
      if isArrayValue(base):
        let pArrS = processStateOf(hookCtx)
        if pArrS != nil:
          let accResS = arrAccessorGetInvoke(runtime, pArrS, base,
            keyName, outValue)
          if accResS.handled:
            return accResS.code
      let idx = parseIndexKey(keyName)
      if idx >= 0:
        if isArrayValue(base):
          if idx < arrayLength(base):
            let v = arrayGet(base, idx)
            outValue[] = if isEmpty(v) or isDeleted(v): undefinedValue() else: v
          else:
            outValue[] = undefinedValue()
        elif isBytesValue(base):
          if idx < bytesLength(base):
            outValue[] = int32Value(int32(bytesGet(base, idx)))
          else:
            outValue[] = undefinedValue()
        else:
          if idx < stringLength(base):
            outValue[] = stringCharAt(runtime, base, int64(idx))
          else:
            outValue[] = undefinedValue()
        return 1
      if isArrayValue(base):
        let pArr2 = processStateOf(hookCtx)
        if pArr2 != nil:
          let (foundExp2, expVal2) = arrPropGet(pArr2, base, keyName)
          if foundExp2:
            outValue[] = expVal2
            return 1
      let implName = libsystem.protoImplFor(base, keyName)
      if implName.len > 0:
        let bound = libsystem.makeUnboundMethod(processStateOf(hookCtx), runtime, keyName, implName)
        if not isEmpty(bound):
          outValue[] = bound
          return 1
      outValue[] = undefinedValue()
      return 1
    if isDataViewValue(base):
      let keyName = jsDisplayString(runtime, index)
      let (foundDv, dvVal) = libsystem.dataviewPropValue(base, keyName)
      if foundDv:
        outValue[] = dvVal
        return 1
      let implName = libsystem.protoImplFor(base, keyName)
      if implName.len > 0:
        let bound = libsystem.makeUnboundMethod(processStateOf(hookCtx), runtime, keyName, implName)
        if not isEmpty(bound):
          outValue[] = bound
          return 1
      outValue[] = undefinedValue()
      return 1
    if isRegExpValue(base):
      let keyName = jsDisplayString(runtime, index)
      let (foundRx, rxVal) = libsystem.regexpPropValue(runtime, base, keyName)
      if foundRx:
        outValue[] = rxVal
        return 1
      let implName = libsystem.protoImplFor(base, keyName)
      if implName.len > 0:
        let bound = libsystem.makeUnboundMethod(processStateOf(hookCtx), runtime, keyName, implName)
        if not isEmpty(bound):
          outValue[] = bound
          return 1
      outValue[] = undefinedValue()
      return 1
    if isArrayBufferValue(base):
      if jsDisplayString(runtime, index) == "byteLength":
        outValue[] = int32Value(int32(arrayBufferLength(base)))
      else:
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
        let accRes = fnAccessorGetInvoke(runtime, p, base, keyName,
          outValue)
        if accRes.handled:
          return accRes.code
        let (found, v) = fnPropGet(p, base, keyName)
        if found:
          outValue[] = v
          return 1
        if keyName in ["call", "apply"]:
          let bound = libsystem.makeCallMethod(p, runtime, base,
            keyName == "apply")
          if not isEmpty(bound):
            outValue[] = bound
            return 1
      if keyName == "name":
        let (hn, _) = hostFnIntrinsic(runtime, base)
        if hn.len > 0:
          outValue[] = hostStringValue(runtime, hn)
          return 1
        let nm = functionName(runtime, base)
        if nm.len > 0:
          outValue[] = hostStringValue(runtime, nm)
          return 1
      if keyName == "length":
        let pc = functionParamCount(runtime, base)
        if pc >= 0:
          outValue[] = int32Value(int32(pc))
          return 1
      outValue[] = undefinedValue()
      return 1
    if isArrayValue(base) or isStringCellValue(base) or isBytesValue(base):
      let keyName = keyString(runtime, instr.key)
      if keyName == "length":
        outValue[] = int32Value(int32(if isArrayValue(base):
          arrayLength(base) elif isBytesValue(base): bytesLength(base)
          else: stringLength(base)))
        return 1
      if isBytesValue(base) and keyName == "byteLength":
        outValue[] = int32Value(int32(bytesLength(base)))
        return 1
      if isBytesValue(base) and keyName == "byteOffset":
        outValue[] = int32Value(int32(bytesByteOffset(base)))
        return 1
      if isBytesValue(base) and keyName == "buffer":
        outValue[] = bytesBuffer(base)
        return 1
      if isArrayValue(base):
        let pArrS = processStateOf(hookCtx)
        if pArrS != nil:
          let accResS = arrAccessorGetInvoke(runtime, pArrS, base,
            keyName, outValue)
          if accResS.handled:
            return accResS.code
      let idx = parseIndexKey(keyName)
      if idx >= 0:
        if isArrayValue(base):
          if idx < arrayLength(base):
            let v = arrayGet(base, idx)
            outValue[] = if isEmpty(v) or isDeleted(v):
              undefinedValue() else: v
          else:
            outValue[] = undefinedValue()
        elif isBytesValue(base):
          if idx < bytesLength(base):
            outValue[] = int32Value(int32(bytesGet(base, idx)))
          else:
            outValue[] = undefinedValue()
        else:
          if idx < stringLength(base):
            outValue[] = stringCharAt(runtime, base, int64(idx))
          else:
            outValue[] = undefinedValue()
        return 1
      if isArrayValue(base):
        let pArr2 = processStateOf(hookCtx)
        if pArr2 != nil:
          let (foundExp2, expVal2) = arrPropGet(pArr2, base, keyName)
          if foundExp2:
            outValue[] = expVal2
            return 1
      let implName = libsystem.protoImplFor(base, keyName)
      if implName.len > 0:
        let bound = libsystem.makeUnboundMethod(processStateOf(hookCtx), runtime, keyName, implName)
        if not isEmpty(bound):
          outValue[] = bound
          return 1
      outValue[] = undefinedValue()
      return 1
    if isDataViewValue(base):
      let keyName = keyString(runtime, instr.key)
      let (foundDv, dvVal) = libsystem.dataviewPropValue(base, keyName)
      if foundDv:
        outValue[] = dvVal
        return 1
      let implName = libsystem.protoImplFor(base, keyName)
      if implName.len > 0:
        let bound = libsystem.makeUnboundMethod(processStateOf(hookCtx), runtime, keyName, implName)
        if not isEmpty(bound):
          outValue[] = bound
          return 1
      outValue[] = undefinedValue()
      return 1
    if isRegExpValue(base):
      let keyName = keyString(runtime, instr.key)
      let (foundRx, rxVal) = libsystem.regexpPropValue(runtime, base, keyName)
      if foundRx:
        outValue[] = rxVal
        return 1
      let implName = libsystem.protoImplFor(base, keyName)
      if implName.len > 0:
        let bound = libsystem.makeUnboundMethod(processStateOf(hookCtx), runtime, keyName, implName)
        if not isEmpty(bound):
          outValue[] = bound
          return 1
      outValue[] = undefinedValue()
      return 1
    if isArrayBufferValue(base):
      if keyString(runtime, instr.key) == "byteLength":
        outValue[] = int32Value(int32(arrayBufferLength(base)))
      else:
        outValue[] = undefinedValue()
      return 1
    if isNumber(base) or isBool(base):
      # Primitive prototype fallback (mirrors jsGetMethod): bound
      # builtin methods for number/bool receivers.
      let keyName = keyString(runtime, instr.key)
      let implName = if isNumber(base):
          libsystem.protoImplFor(base, keyName)
        elif keyName == "toString": "toStr"
        else: ""
      if implName.len > 0:
        let bound = libsystem.makeUnboundMethod(processStateOf(hookCtx), runtime, keyName, implName)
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
        emptyKey(runtime)
      else:
        internKey(runtime, cast[ptr UncheckedArray[char]](addr keyName[0]),
          keyName.len)
      let acc = objectLookupAccessor(runtime, base, key)
      if acc.code == 2:
        # Bracket writes invoke setters like dot writes (core path);
        # a missing setter silently drops the write (sloppy mode).
        if isUndefined(acc.set) or isEmpty(acc.set):
          return 1
        let (res, status) = callFunction(runtime, acc.set,
          [slot(instr.dst)], base)
        if status == runUncaughtThrow:
          outValue[] = res
          return hostCallThrow
        if isRunOk(status):
          return 1
        return 0
      let lk = objectLookupSlotKind(runtime, base, key)
      if lk >= 0 and (lk and 1) == 0 and (lk and 4) != 0:
        # Non-writable data slot: bracket write dropped (sloppy).
        return 1
      discard objectAddProperty(runtime, base, key, slot(instr.dst))
      return 1
    if isArrayValue(base):
      if isStringCellValue(index):
        let keyName = stringBytes(runtime, index)
        if keyName == "length":
          let n = max(0, toIntIndex(slot(instr.dst)))
          arraySetLength(base, n)
          return 1
        let pArrS = processStateOf(hookCtx)
        if pArrS != nil:
          let accResS = arrAccessorSetInvoke(runtime, pArrS, base,
            keyName, slot(instr.dst), outValue)
          if accResS.handled:
            return accResS.code
        let idx = parseIndexKey(keyName)
        if idx >= 0:
          if idx >= arrayLength(base):
            arraySetLength(base, idx + 1)
          arraySet(base, idx, slot(instr.dst))
          return 1
        let pArr3 = processStateOf(hookCtx)
        if pArr3 != nil:
          arrPropSet(pArr3, runtime, base, keyName, slot(instr.dst))
          return 1
        return 0
      if not isNumber(index):
        return 0
      let d = jsToNumberValue(index)
      if d != d or d != trunc(d) or d < 0.0 or d > float64(high(int32)):
        return 0
      let idx = int(d)
      let pArrN = processStateOf(hookCtx)
      if pArrN != nil:
        let accResN = arrAccessorSetInvoke(runtime, pArrN, base, $idx,
          slot(instr.dst), outValue)
        if accResN.handled:
          return accResN.code
      if idx >= arrayLength(base):
        arraySetLength(base, idx + 1)
      arraySet(base, idx, slot(instr.dst))
      return 1
    if isRegExpValue(base):
      if isStringCellValue(index) and
          stringBytes(runtime, index) == "lastIndex":
        setRegExpLastIndexFrom(base, slot(instr.dst))
      return 1
    if isBytesValue(base):
      # JS silently ignores out-of-bounds and non-index stores on
      # typed arrays (including length/expando writes).
      if isNumber(index):
        let d = jsToNumberValue(index)
        if d == d and d == trunc(d) and d >= 0.0 and
            d < float64(bytesLength(base)):
          storeByteAt(base, int(d), slot(instr.dst))
        return 1
      if isStringCellValue(index):
        let idx = parseIndexKey(stringBytes(runtime, index))
        if idx >= 0 and idx < bytesLength(base):
          storeByteAt(base, idx, slot(instr.dst))
        return 1
      return 1
    if isArrayBufferValue(base):
      return 1
    if isCell(base) and kindOfCell(base) == cellFunction:
      # Bracket writes on function cells mirror the dot-write side
      # table path below (`exports["x"] = ...`).
      let p = processStateOf(hookCtx)
      if p == nil:
        return 0
      let keyName = jsDisplayString(runtime, index)
      let accRes = fnAccessorSetInvoke(runtime, p, base, keyName,
        slot(instr.dst), outValue)
      if accRes.handled:
        return accRes.code
      fnPropSet(p, runtime, base, keyName, slot(instr.dst))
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
      let keyName = keyString(runtime, instr.key)
      let accRes = fnAccessorSetInvoke(runtime, p, base, keyName,
        slot(instr.dst), outValue)
      if accRes.handled:
        return accRes.code
      fnPropSet(p, runtime, base, keyName, slot(instr.dst))
      return 1
    if isArrayValue(base):
      let pArr4 = processStateOf(hookCtx)
      if pArr4 == nil:
        return 0
      let keyName4 = keyString(runtime, instr.key)
      if keyName4 == "length":
        arraySetLength(base, max(0, toIntIndex(slot(instr.dst))))
        return 1
      let accRes4 = arrAccessorSetInvoke(runtime, pArr4, base, keyName4,
        slot(instr.dst), outValue)
      if accRes4.handled:
        return accRes4.code
      arrPropSet(pArr4, runtime, base, keyName4, slot(instr.dst))
      return 1
    if isRegExpValue(base):
      if keyString(runtime, instr.key) == "lastIndex":
        setRegExpLastIndexFrom(base, slot(instr.dst))
      return 1
    if isBytesValue(base) or isArrayBufferValue(base):
      # Typed array / ArrayBuffer property writes are silently
      # ignored in sloppy semantics (length is read-only, expandos
      # do not stick).
      return 1
    return 0
  of opAddNumber:
    let pa = primOf(slot(instr.a), false)
    let pb = primOf(slot(instr.b), false)
    let addSt = jsBigIntBinary(runtime, bigProto, instr.op, pa, pb, outValue)
    if addSt != 0:
      return addSt
    outValue[] = jsAddValues(runtime, pa, pb)
    return 1
  of opSubNumber, opMulNumber, opDivNumber, opModNumber:
    let pa = primOf(slot(instr.a), false)
    let pb = primOf(slot(instr.b), false)
    let arithSt = jsBigIntBinary(runtime, bigProto, instr.op, pa, pb,
      outValue)
    if arithSt != 0:
      return arithSt
    outValue[] = jsArithValues(instr.op, pa, pb)
    return 1
  of opBitAnd, opBitOr, opBitXor, opShl, opShr, opUShr:
    let pa = primOf(slot(instr.a), false)
    let pb = primOf(slot(instr.b), false)
    let bitSt = jsBigIntBinary(runtime, bigProto, instr.op, pa, pb, outValue)
    if bitSt != 0:
      return bitSt
    let ia = jsToInt32Value(pa)
    let ib = jsToInt32Value(pb)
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
    let pa = primOf(slot(instr.a), false)
    let notSt = jsBigIntUnary(runtime, bigProto, instr.op, pa, outValue)
    if notSt != 0:
      return notSt
    outValue[] = int32Value(not jsToInt32Value(pa))
    return 1
  of opLt, opLe, opGt, opGe:
    let pa = primOf(slot(instr.a), false)
    let pb = primOf(slot(instr.b), false)
    var cmp = 0
    let (bCmpH, bCmp, bUnordered) = jsBigIntCompare(runtime, pa, pb)
    if bCmpH:
      if bUnordered:
        outValue[] = boolValue(false)
        return 1
      cmp = bCmp
    else:
      if isStringCellValue(pa) and isStringCellValue(pb):
        cmp = cmpNimStr(stringBytes(rt, pa), stringBytes(rt, pb))
      else:
        let fa = jsToNumberValue(pa)
        let fb = jsToNumberValue(pb)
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
    let nameKey = nameKey(rt)
    let msgKey = messageKey(rt)
    let n = objectLookup(rt, v, nameKey)
    let m = objectLookup(rt, v, msgKey)
    if m.found:
      if n.found:
        return jsDisplayString(rt, n.value) & ": " & jsDisplayString(rt, m.value)
      return jsDisplayString(rt, m.value)
  jsDisplayString(rt, v)

proc runJavaScript*(code: string, allowExprResult: bool = true,
    sourceURL = "<vancode>", baseDir = "",
    compat = false, stdHome = "",
    argv: seq[string] = @[]): tuple[output: string, status: int32,
      uncaught: string, exitCode: int, loopCreated: bool,
      printed: string] =
  ## Parse, compile, load, and run a JS subset program through the vancode
  ## native library with native CommonJS module support. Returns the
  ## display string of the completion value on return/done when
  ## `allowExprResult` is true, and the formatted thrown value when the
  ## program ends with an uncaught throw.
  let res = jsModules.runJsModuleProgram(code, sourceURL, baseDir,
    allowExprResult, compat, stdHome, jsDisplayString, jsFormatThrown,
    jsExtensionHook, jsHostCallHook, jsResolveHostCall,
    cast[pointer](jsResolveHostIntrinsic), argv,
    jsAsyncMint, jsAsyncSettle, jsAsyncSuspended,
    resolve2 = jsResolveHostCall2)
  (res.output, res.status, res.uncaught, res.exitCode, res.loopCreated,
    res.printed)
