# Carne native JS: builtin JS classes as data.
#
# Single source of truth for the JS-visible standard library surface.
# The parser resolves `Math.*`, `Object.*`, `Array.*`, `JSON.*` statics
# and every prototype method through this table (no hardcoded class or
# method lists in the parser); `libsystem` registers the same `impl`
# names with the recorded `params`/`retTy` signatures. `impl` names
# are internal (never JS-visible); what matters is that every table
# row names a host proc the lookup provides, which
# `tests/test_classlib.nim` checks row by row (resolution + JSC
# parity), so adding a builtin means adding a row, not a branch.
#
# Out of scope (kept where they are): global functions (`parseInt`,
# `Number`, `isNaN`, ...), operators (core `opcDynOp` plus the
# generic fallbacks in `registerJsOperators`), pattern/spread shape
# ops (core `opcPatOp`), `console`/`process` namespaces, and the
# `Error` constructors (already data-driven through the host's
# `makeJsError` loop; the family names live here for `instanceof`).
#
# The registry section at the bottom (cids, bases, ctor kinds,
# `validateRegistry`) makes this a proper class registry with the same
# identity shape as user-class metadata; `libsystem.loadLibrary`
# validates it on every native run.

# NOTE: `vancode_wires` stays the first import (extension-before-import,
# like every module that pulls the vancode AST): `extendEnum NodeKind`
# has to run before `vancode/ast` is analyzed.
import ./vancode_wires
import std/strutils

type
  JsHostTy* = enum
    ## Declared host return type recorded in the builtin tables. This
    ## replaces the old VanCode `TypeKind` dependency: the vancode
    ## backend is dynamically typed, so the table carries the fact
    ## without an old-VM symbol system.
    ttyAny, ttyInt, ttyFloat, ttyBool, ttyString, ttyArray, ttyJson

  JsRetTy* = enum
    retUnknown, retFloat, retBool, retString, retInt
    ## Static result type for the int-fast-path lattice (drives the
    ## parser's `inferTy`; unknown forces host dispatch, the safe
    ## direction).

  JsDesugarKind* = enum
    dkPlain       ## hostCall(impl, recv, args, total): nil-pad/truncate
    dkPush        ## `push`: 0 args -> length read; else tuple-chained `arrPush`
    dkPop         ## `arrPop(recv)`, args dropped (like JS)
    dkPackRest    ## `unshift`: pack callArgs into one array literal arg
    dkSplice      ## `splice`: start/del/items packing into 3 args
    dkFold        ## left-assoc fold of a 2-arity impl (`concat`,
                  ## `Math.max`/`Math.min`); 0-arg `concat` copies via
                  ## `jsSlice`, 0-arg max/min yield -/+Infinity,
                  ## 1 arg is identity
    dkSort        ## `sort`: a comparator arg is a loud error; else 0-arity call
    dkCallbackReject ## `map`/`filter`/…: always a loud "callback" error
    dkAssignPack  ## `Object.assign`: pack sources into one array arg

  JsMember* = tuple
    jsName: string   ## JS-visible method name
    impl: string     ## host proc name (internal, never JS-visible)
    params: seq[string] ## host param names in order (all `ttyAny`)
    retTy: JsHostTy  ## exact declared host return type (`ret` below is
                     ## the coarser static-analysis lattice)
    arity: int       ## exact host arity INCLUDING receiver (-1 = variadic fold)
    kind: JsDesugarKind
    ret: JsRetTy

  JsMethod* = JsMember
    ## Canonical name going forward (`JsMember` kept for compat).

  JsStaticKind* = enum
    skCall    ## plain host call, exact arity, no receiver
    skFold    ## variadic left fold (`Math.max`/`Math.min`)
    skConst   ## float literal (`Math.PI`, `Math.E`)
    skPack    ## variadic, args packed into one array argument
              ## (`String.fromCharCode`, like `Object.assign` sources)

  JsStatic* = tuple
    jsName, impl: string
    params: seq[string] ## host param names in order (all `ttyAny`)
    retTy: JsHostTy  ## exact declared host return type (skConst: float
                     ## literal type, kept for uniformity)
    arity: int       ## exact host arity (-1 = variadic fold)
    kind: JsStaticKind
    constVal: float  ## only for skConst
    ret: JsRetTy

  JsClass* = tuple
    name: string
    statics: seq[JsStatic]
    members: seq[JsMember]

  JsClassDef* = JsClass
    ## Canonical name going forward (`JsClass` kept for compat).

  JsCtorKind* = enum
    ckCallable  ## plain call and `new` both build the value (Error family;
                ## `String`/`Number`/`Boolean` coercions, whose `new`
                ## boxing stays an unsupported silent-degradation gap)
    ckLoud      ## construction rejected loudly (Array/Object: use literals)
    ckNone      ## no construction (namespaces Math/JSON; Function)

const
  JsArrayMembers*: seq[JsMember] = @[
    (jsName: "push", impl: "arrPush", params: @["a", "v"], retTy: ttyInt, arity: 2, kind: dkPush,
      ret: retInt),
    (jsName: "pop", impl: "arrPop", params: @["a"], retTy: ttyAny, arity: 1, kind: dkPop,
      ret: retUnknown),
    (jsName: "slice", impl: "jsSlice", params: @["v", "a", "b"], retTy: ttyAny, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "concat", impl: "jsConcat", params: @["v", "w"], retTy: ttyAny, arity: -1, kind: dkFold,
      ret: retUnknown),
    (jsName: "join", impl: "arrJoin", params: @["a", "s"], retTy: ttyString, arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "indexOf", impl: "jsIndexOf", params: @["v", "w", "p"], retTy: ttyInt, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "lastIndexOf", impl: "jsLastIndexOf", params: @["v", "w", "p"], retTy: ttyInt, arity: 3,
      kind: dkPlain, ret: retUnknown),
    (jsName: "includes", impl: "jsIncludes", params: @["v", "w", "p"], retTy: ttyBool, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "reverse", impl: "arrReverse", params: @["a"], retTy: ttyArray, arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "shift", impl: "arrShift", params: @["a"], retTy: ttyAny, arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "unshift", impl: "arrUnshift", params: @["a", "items"], retTy: ttyInt, arity: 2, kind: dkPackRest,
      ret: retUnknown),
    (jsName: "at", impl: "jsAt", params: @["v", "i"], retTy: ttyAny, arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "fill", impl: "arrFill", params: @["a", "v", "s", "e"], retTy: ttyArray, arity: 4, kind: dkPlain,
      ret: retUnknown),
    (jsName: "splice", impl: "arrSplice", params: @["a", "s", "d", "items"], retTy: ttyArray, arity: 4, kind: dkSplice,
      ret: retUnknown),
    (jsName: "sort", impl: "arrSort", params: @["a"], retTy: ttyArray, arity: 1, kind: dkSort,
      ret: retUnknown),
  ]

  JsStringMembers*: seq[JsMember] = @[
    # Twins share the array/string combined host procs (the receiver
    # type is statically unknown, so dispatch is runtime).
    (jsName: "slice", impl: "jsSlice", params: @["v", "a", "b"], retTy: ttyAny, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "concat", impl: "jsConcat", params: @["v", "w"], retTy: ttyAny, arity: -1, kind: dkFold,
      ret: retUnknown),
    (jsName: "indexOf", impl: "jsIndexOf", params: @["v", "w", "p"], retTy: ttyInt, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "lastIndexOf", impl: "jsLastIndexOf", params: @["v", "w", "p"], retTy: ttyInt, arity: 3,
      kind: dkPlain, ret: retUnknown),
    (jsName: "includes", impl: "jsIncludes", params: @["v", "w", "p"], retTy: ttyBool, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "at", impl: "jsAt", params: @["v", "i"], retTy: ttyAny, arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "charAt", impl: "strCharAt", params: @["s", "i"], retTy: ttyString, arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "charCodeAt", impl: "strCharCodeAt", params: @["s", "i"], retTy: ttyInt, arity: 2,
      kind: dkPlain, ret: retUnknown),
    (jsName: "substring", impl: "strSubstring", params: @["s", "a", "b"], retTy: ttyString, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "substr", impl: "strSubstr", params: @["s", "a", "b"], retTy: ttyString, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "split", impl: "strSplit", params: @["s", "d", "l"], retTy: ttyArray, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "toUpperCase", impl: "strUpper", params: @["s"], retTy: ttyString, arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "toLowerCase", impl: "strLower", params: @["s"], retTy: ttyString, arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trim", impl: "strTrim", params: @["s"], retTy: ttyString, arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trimStart", impl: "strTrimStart", params: @["s"], retTy: ttyString, arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trimLeft", impl: "strTrimStart", params: @["s"], retTy: ttyString, arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trimEnd", impl: "strTrimEnd", params: @["s"], retTy: ttyString, arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trimRight", impl: "strTrimEnd", params: @["s"], retTy: ttyString, arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "startsWith", impl: "strStartsWith", params: @["s", "w", "p"], retTy: ttyBool, arity: 3,
      kind: dkPlain, ret: retUnknown),
    (jsName: "endsWith", impl: "strEndsWith", params: @["s", "w", "e"], retTy: ttyBool, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "repeat", impl: "strRepeat", params: @["s", "c"], retTy: ttyString, arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "padStart", impl: "strPadStart", params: @["s", "l", "p"], retTy: ttyString, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "padEnd", impl: "strPadEnd", params: @["s", "l", "p"], retTy: ttyString, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "replace", impl: "strReplace", params: @["s", "w", "r"], retTy: ttyString, arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "match", impl: "strMatch", params: @["s", "w"], retTy: ttyArray, arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "search", impl: "strSearch", params: @["s", "w"], retTy: ttyInt, arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "toString", impl: "toStr", params: @["v", "r"], retTy: ttyString, arity: 2, kind: dkPlain,
      ret: retString),
  ]

  JsNumberMembers*: seq[JsMember] = @[
    # `toString` shares the string row impl (runtime dispatch on the
    # receiver: strings ignore the radix, numbers honor it).
    (jsName: "toString", impl: "toStr", params: @["v", "r"], retTy: ttyString, arity: 2, kind: dkPlain,
      ret: retString),
    (jsName: "toFixed", impl: "numToFixed", params: @["v", "d"], retTy: ttyString, arity: 2, kind: dkPlain,
      ret: retString),
  ]

  JsCallbackMethods*: seq[string] = @[
    "map", "filter", "forEach", "find", "findIndex", "every", "some",
    "reduce", "reduceRight", "flatMap",
  ]
    ## Callback-taking methods: always a loud "callback" error (first-
    ## class callbacks cannot round-trip through the VM yet).

proc mathStaticHostName*(jsName: string): string =
  ## Registered host proc name for a direct `Math.<jsName>(...)` call,
  ## or "" when the name is not a desugared static. Mirrors the
  ## skCall rows of JsMathStatics (plus atan, which the table lacks).
  case jsName
  of "floor": result = "__native_sysMathFloor"
  of "ceil": result = "__native_sysMathCeil"
  of "round": result = "__native_sysMathRound"
  of "trunc": result = "__native_sysMathTrunc"
  of "abs": result = "__native_sysMathAbs"
  of "sqrt": result = "__native_sysMathSqrt"
  of "cbrt": result = "__native_sysMathCbrt"
  of "exp": result = "__native_sysMathExp"
  of "log": result = "__native_sysMathLog"
  of "log10": result = "__native_sysMathLog10"
  of "log2": result = "__native_sysMathLog2"
  of "sin": result = "__native_sysMathSin"
  of "cos": result = "__native_sysMathCos"
  of "tan": result = "__native_sysMathTan"
  of "atan": result = "__native_sysMathAtan"
  of "pow": result = "__native_sysMathPow"
  of "atan2": result = "__native_sysMathAtan2"
  of "random": result = "__native_sysMathRandom"
  else: result = ""

proc staticHostCall*(cls, jsName: string): tuple[hostName: string,
    packMode: int, arity: int] =
  ## Direct host proc, argument packing, and declared arity for a
  ## builtin static call (`Object.keys(x)` etc.), or ("", 0, 0) when
  ## the name is not a desugared static. `packMode` 0 passes arguments
  ## as written (padded/truncated to `arity`), 1 packs all arguments
  ## into one array argument, and 2 keeps the first argument and
  ## packs the rest (`Object.assign` sources).
  case cls
  of "Math":
    let host = mathStaticHostName(jsName)
    let arity = if host.len == 0: 0
      elif jsName in ["pow", "atan2"]: 2
      elif jsName == "random": 0
      else: 1
    result = (host, 0, arity)
  of "JSON":
    case jsName
    of "parse": result = ("__native_sysJsonParse", 0, 1)
    of "stringify": result = ("__native_sysJsonStringify", 0, 1)
    else: result = ("", 0, 0)
  of "Object":
    case jsName
    of "keys": result = ("__native_sysObjKeys", 0, 1)
    of "values": result = ("__native_sysObjValues", 0, 1)
    of "entries": result = ("__native_sysObjEntries", 0, 1)
    of "assign": result = ("__native_sysObjAssign", 2, 2)
    of "hasOwn": result = ("__native_sysObjHasOwn", 0, 2)
    of "fromEntries": result = ("__native_sysObjFromEntries", 0, 1)
    of "is": result = ("__native_sysObjIs", 0, 2)
    of "defineProperty": result = ("__native_sysObjDefineProperty", 0, 3)
    of "getOwnPropertyDescriptor": result = ("__native_sysObjGetOwnPropertyDescriptor", 0, 2)
    of "create": result = ("__native_sysObjCreate", 0, 2)
    of "getPrototypeOf": result = ("__native_sysObjGetPrototypeOf", 0, 1)
    of "setPrototypeOf": result = ("__native_sysObjSetPrototypeOf", 0, 2)
    of "freeze": result = ("__native_sysObjFreeze", 0, 1)
    of "seal": result = ("__native_sysObjSeal", 0, 1)
    of "preventExtensions": result = ("__native_sysObjPreventExtensions", 0, 1)
    of "isFrozen": result = ("__native_sysObjIsFrozen", 0, 1)
    of "isSealed": result = ("__native_sysObjIsSealed", 0, 1)
    of "isExtensible": result = ("__native_sysObjIsExtensible", 0, 1)
    else: result = ("", 0, 0)
  of "Array":
    case jsName
    of "isArray": result = ("__native_sysArrayIsArray", 0, 1)
    of "from": result = ("__native_sysArrayFrom", 0, 1)
    else: result = ("", 0, 0)
  of "String":
    case jsName
    of "fromCharCode": result = ("__native_sysStrFromCharCode", 1, 1)
    of "fromCodePoint": result = ("__native_sysStrFromCodePoint", 1, 1)
    else: result = ("", 0, 0)
  of "Number":
    case jsName
    of "parseInt": result = ("__sysParseInt", 0, 2)
    of "parseFloat": result = ("__sysParseFloat", 0, 1)
    of "isInteger": result = ("__native_sysNumIsInteger", 0, 1)
    of "isSafeInteger": result = ("__native_sysNumIsSafeInteger", 0, 1)
    of "isFinite": result = ("__native_sysNumIsFinite", 0, 1)
    of "isNaN": result = ("__native_sysNumIsNaN", 0, 1)
    else: result = ("", 0, 0)
  else:
    result = ("", 0, 0)

const
  JsMathStatics*: seq[JsStatic] = @[
    (jsName: "floor", impl: "Math_floor", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "ceil", impl: "Math_ceil", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "round", impl: "Math_round", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "trunc", impl: "Math_trunc", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "abs", impl: "Math_abs", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "sqrt", impl: "Math_sqrt", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "cbrt", impl: "Math_cbrt", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "exp", impl: "Math_exp", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "log", impl: "Math_log", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "log10", impl: "Math_log10", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "log2", impl: "Math_log2", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "sin", impl: "Math_sin", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "cos", impl: "Math_cos", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "tan", impl: "Math_tan", params: @["x"], retTy: ttyFloat, arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "max", impl: "Math_max", params: @["a", "b"], retTy: ttyFloat, arity: -1, kind: skFold,
      constVal: 0.0, ret: retFloat),
    (jsName: "min", impl: "Math_min", params: @["a", "b"], retTy: ttyFloat, arity: -1, kind: skFold,
      constVal: 0.0, ret: retFloat),
    (jsName: "pow", impl: "Math_pow", params: @["a", "b"], retTy: ttyFloat, arity: 2, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "atan2", impl: "Math_atan2", params: @["y", "x"], retTy: ttyFloat, arity: 2, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "random", impl: "Math_random", params: @[], retTy: ttyFloat, arity: 0, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "PI", impl: "", params: @[], retTy: ttyFloat, arity: 0, kind: skConst,
      constVal: 3.141592653589793, ret: retFloat),
    (jsName: "E", impl: "", params: @[], retTy: ttyFloat, arity: 0, kind: skConst,
      constVal: 2.718281828459045, ret: retFloat),
  ]

  JsObjectStatics*: seq[JsStatic] = @[
    (jsName: "keys", impl: "objKeys", params: @["o"], retTy: ttyArray, arity: 1, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "values", impl: "objValues", params: @["o"], retTy: ttyArray, arity: 1, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "entries", impl: "objEntries", params: @["o"], retTy: ttyArray, arity: 1, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "assign", impl: "objAssign", params: @["t", "s"], retTy: ttyAny, arity: 2, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "hasOwn", impl: "objHasOwn", params: @["o", "k"], retTy: ttyBool, arity: 2, kind: skCall,
      constVal: 0.0, ret: retBool),
    (jsName: "fromEntries", impl: "objFromEntries", params: @["a"], retTy: ttyAny, arity: 1,
      kind: skCall, constVal: 0.0, ret: retUnknown),
    (jsName: "defineProperty", impl: "objDefineProperty", params: @["o", "k", "d"], retTy: ttyAny, arity: 3,
      kind: skCall, constVal: 0.0, ret: retUnknown),
    (jsName: "getOwnPropertyDescriptor", impl: "objGetOwnPropertyDescriptor", params: @["o", "k"], retTy: ttyAny, arity: 2,
      kind: skCall, constVal: 0.0, ret: retUnknown),
    (jsName: "create", impl: "objCreate", params: @["o", "p"], retTy: ttyAny, arity: 2,
      kind: skCall, constVal: 0.0, ret: retUnknown),
    (jsName: "getPrototypeOf", impl: "", params: @["o"], retTy: ttyAny, arity: 1,
      kind: skCall, constVal: 0.0, ret: retUnknown),
    (jsName: "setPrototypeOf", impl: "", params: @["o", "p"], retTy: ttyAny, arity: 2,
      kind: skCall, constVal: 0.0, ret: retUnknown),
    (jsName: "freeze", impl: "objFreeze", params: @["o"], retTy: ttyAny, arity: 1,
      kind: skCall, constVal: 0.0, ret: retUnknown),
    (jsName: "seal", impl: "objSeal", params: @["o"], retTy: ttyAny, arity: 1,
      kind: skCall, constVal: 0.0, ret: retUnknown),
    (jsName: "preventExtensions", impl: "objPreventExtensions", params: @["o"], retTy: ttyAny, arity: 1,
      kind: skCall, constVal: 0.0, ret: retUnknown),
    (jsName: "isFrozen", impl: "objIsFrozen", params: @["o"], retTy: ttyBool, arity: 1,
      kind: skCall, constVal: 0.0, ret: retBool),
    (jsName: "isSealed", impl: "objIsSealed", params: @["o"], retTy: ttyBool, arity: 1,
      kind: skCall, constVal: 0.0, ret: retBool),
    (jsName: "isExtensible", impl: "objIsExtensible", params: @["o"], retTy: ttyBool, arity: 1,
      kind: skCall, constVal: 0.0, ret: retBool),
  ]

  JsArrayStatics*: seq[JsStatic] = @[
    (jsName: "isArray", impl: "jsIsArray", params: @["v"], retTy: ttyBool, arity: 1, kind: skCall,
      constVal: 0.0, ret: retBool),
  ]

  JsStringStatics*: seq[JsStatic] = @[
    (jsName: "fromCharCode", impl: "strFromCharCode", params: @["codes"], retTy: ttyString, arity: 1,
      kind: skPack, constVal: 0.0, ret: retString),
  ]

  JsJsonStatics*: seq[JsStatic] = @[
    (jsName: "parse", impl: "jsonParse", params: @["s"], retTy: ttyJson, arity: 1, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "stringify", impl: "jsonStringify", params: @["v"], retTy: ttyAny, arity: 1, kind: skCall,
      constVal: 0.0, ret: retString),
  ]

  JsBuiltinClasses*: seq[JsClass] = @[
    (name: "Object", statics: JsObjectStatics, members: @[]),
    (name: "Array", statics: JsArrayStatics,
      members: JsArrayMembers),
    (name: "String", statics: JsStringStatics, members: JsStringMembers),
    (name: "Number", statics: @[], members: JsNumberMembers),
    (name: "Math", statics: JsMathStatics, members: @[]),
    (name: "JSON", statics: JsJsonStatics, members: @[]),
  ]
    ## `members` overlap deliberately: twins share one host impl
    ## (the receiver type is statically unknown; dispatch is runtime).

  JsErrorCtors* = ["Error", "TypeError", "RangeError", "SyntaxError",
    "ReferenceError", "URIError", "EvalError"]
    ## Matches the host's `makeJsError` loop and the `instanceof`
    ## family check.

  JsOtherBuiltinCtors* = ["Function", "String", "Number", "Boolean"]
    ## `instanceof` builtins with no value semantics here (no boxed
    ## values; functions are always false for `instanceof Function` on
    ## non-procs… always-false like JSC for primitives).

proc findClass*(name: string): tuple[found: bool, cls: JsClass] =
  ## Look up a builtin class by its JS name.
  for c in JsBuiltinClasses:
    if c.name == name:
      return (true, c)
  (false, (name: "", statics: @[], members: @[]))

proc findStatic*(cls, name: string): tuple[found: bool, st: JsStatic] =
  ## Look up `Cls.member` in the class table.
  for c in JsBuiltinClasses:
    if c.name == cls:
      for s in c.statics:
        if s.jsName == name:
          return (true, s)
  (false, (jsName: "", impl: "", params: @[], retTy: ttyFloat, arity: 0, kind: skCall, constVal: 0.0,
    ret: retUnknown))

proc findProtoMember*(name: string): tuple[found: bool, m: JsMember] =
  ## Look up a prototype method name across all builtin classes
  ## (first hit wins; twins share impls so order is irrelevant).
  for c in JsBuiltinClasses:
    for m in c.members:
      if m.jsName == name:
        return (true, m)
  (false, (jsName: "", impl: "", params: @[], retTy: ttyFloat, arity: 0, kind: dkPlain,
    ret: retUnknown))

proc findBuiltinStatic*(name: string): tuple[found: bool, st: JsStatic] =
  ## Look up a static name across all builtin classes (first hit wins;
  ## statics are distinct, so order is irrelevant). Drives dynamic
  ## static calls through an alias (`let A = Array; A.isArray(..)`):
  ## the impl is known from the name alone, so no receiver is passed
  ## (like the literal `Array.isArray` path, which never evaluates a
  ## receiver). Consts are included in the search but callers must
  ## exclude them (no impl to call, like `Math.PI()` throwing).
  for c in JsBuiltinClasses:
    for s in c.statics:
      if s.jsName == name:
        return (true, s)
  (false, (jsName: "", impl: "", params: @[], retTy: ttyFloat, arity: 0,
    kind: skCall, constVal: 0.0, ret: retUnknown))

proc isBuiltinProtoMethod*(name: string): bool =
  ## Whether `name` has a builtin desugar (method-call sites route
  ## through `desugarCall`; anything else dispatches dynamically).
  findProtoMember(name).found or name in JsCallbackMethods

proc isBuiltinCtor*(name: string): bool =
  ## `instanceof` builtins: table classes plus the always-false
  ## primitives/Function and the Error family.
  for c in JsBuiltinClasses:
    if c.name == name:
      return true
  name in JsOtherBuiltinCtors or name in JsErrorCtors

proc hostImplNames*(): seq[string] =
  ## Every host proc name the table references (for cross-checks: the
  ## parser's purity lattice must cover all of them).
  for c in JsBuiltinClasses:
    for s in c.statics:
      if s.impl.len > 0 and s.impl notin result:
        result.add(s.impl)
    for m in c.members:
      if m.impl notin result:
        result.add(m.impl)

proc isTableHostImpl*(lowered: string): bool =
  ## Whether a lowercased name is a host impl referenced by the class
  ## table (drives the JIT purity gate).
  for c in JsBuiltinClasses:
    for s in c.statics:
      if s.impl.toLowerAscii() == lowered:
        return true
    for m in c.members:
      if m.impl.toLowerAscii() == lowered:
        return true
  false

proc inferRet*(implLower: string): JsRetTy =
  ## Static result type for a (lowercased) host impl name, or
  ## `retUnknown` when the table says nothing (dynamic dispatch, the
  ## safe direction).
  for c in JsBuiltinClasses:
    for s in c.statics:
      if s.impl.toLowerAscii() == implLower:
        return s.ret
    for m in c.members:
      if m.impl.toLowerAscii() == implLower:
        return m.ret
  retUnknown

# --- Class registry: identity, hierarchy, construction ----------------
#
# The tables above describe the callable surface; this section makes
# the table a proper class registry by giving every builtin class an
# identity (cid), a hierarchy (base), and a construction rule. The
# shape mirrors the user-class runtime metadata (`wires.genClassDef`
# emits name/cid/base/ctor/__new/methods/statics);
# `host.registerBuiltinClassObjects` materializes the objects with that
# shape (`jsGetMethod`/`jsGetStatic`/`jsInstanceof` walk it, with
# builtin value-kind checks via `jsBuiltinInstanceof`).
#
# Cid reservation: user-class brands are `line * 1_000_000 + col`
# (source positions, so always >= 1_000_000). Builtin cids live below
# that split and can never collide.

proc builtinCid*(name: string): int64 =
  ## Registry identity for a builtin class name, or 0 when unknown.
  case name
  of "Object": 1
  of "Array": 2
  of "String": 3
  of "Math": 4
  of "JSON": 5
  of "Error": 6
  of "TypeError": 7
  of "RangeError": 8
  of "SyntaxError": 9
  of "ReferenceError": 10
  of "URIError": 11
  of "EvalError": 12
  of "Function": 13
  of "Number": 14
  of "Boolean": 15
  else: 0

proc builtinBase*(name: string): string =
  ## Direct base class name, or "" for none. `Array` extends `Object`
  ## (like JS); each Error subtype extends `Error`; namespaces and
  ## primitives have no base.
  case name
  of "Array": "Object"
  of "TypeError", "RangeError", "SyntaxError", "ReferenceError",
      "URIError", "EvalError":
    "Error"
  else: ""

proc builtinCtorKind*(name: string): JsCtorKind =
  ## How `new Name(...)` (and plain calls) behave. Unknown names are
  ## `ckNone` (no construction), like the Math/JSON namespaces.
  case name
  of "Error", "TypeError", "RangeError", "SyntaxError",
      "ReferenceError", "URIError", "EvalError",
      "String", "Number", "Boolean":
    ckCallable
  of "Array", "Object":
    ckLoud
  else:
    ckNone

proc allBuiltinCtorNames*(): seq[string] =
  ## Every known builtin constructor name: table classes, the Error
  ## family, and the primitive/Function builtins (deduped; `String`
  ## is deliberately in both the table and the primitives list).
  for c in JsBuiltinClasses:
    if c.name notin result:
      result.add(c.name)
  for n in JsErrorCtors:
    if n notin result:
      result.add(n)
  for n in JsOtherBuiltinCtors:
    if n notin result:
      result.add(n)

proc validateRegistry*() =
  ## Static consistency of the registry; raises `CatchableError` on
  ## drift (called by `libsystem.loadLibrary`, so a bad table fails
  ## every native run loudly instead of miscompiling silently).
  const maxBuiltinCid = 1_000_000
  var seenCids: seq[int64] = @[]
  for nm in allBuiltinCtorNames():
    let cid = builtinCid(nm)
    if cid <= 0:
      raise newException(CatchableError,
        "classlib: builtin class without cid: " & nm)
    if cid >= maxBuiltinCid:
      raise newException(CatchableError,
        "classlib: builtin cid collides with user brands: " & nm)
    if cid in seenCids:
      raise newException(CatchableError,
        "classlib: duplicate builtin cid for: " & nm)
    seenCids.add(cid)
    let base = builtinBase(nm)
    if base.len > 0 and builtinCid(base) == 0:
      raise newException(CatchableError,
        "classlib: unknown base `" & base & "` for: " & nm)
  for c in JsBuiltinClasses:
    var staticNames: seq[string] = @[]
    for s in c.statics:
      if s.jsName in staticNames:
        raise newException(CatchableError,
          "classlib: duplicate static `" & c.name & "." & s.jsName & "`")
      staticNames.add(s.jsName)
      case s.kind
      of skConst:
        if s.impl.len > 0:
          raise newException(CatchableError,
            "classlib: const static carries an impl: " & c.name & "." &
            s.jsName)
        if s.params.len != 0:
          raise newException(CatchableError,
            "classlib: const static carries params: " & c.name & "." &
            s.jsName)
      of skFold:
        if s.arity != -1:
          raise newException(CatchableError,
            "classlib: fold static needs arity -1: " & c.name & "." &
            s.jsName)
        if s.params.len != 2:
          raise newException(CatchableError,
            "classlib: fold static needs 2 pairwise params: " & c.name &
            "." & s.jsName)
      of skCall:
        if s.arity < 0:
          raise newException(CatchableError,
            "classlib: static needs arity >= 0: " & c.name & "." &
            s.jsName)
        if s.params.len != s.arity:
          raise newException(CatchableError,
            "classlib: static params/arity mismatch: " & c.name & "." &
            s.jsName)
      of skPack:
        if s.arity != 1 or s.params.len != 1:
          raise newException(CatchableError,
            "classlib: pack static needs one array param: " & c.name &
            "." & s.jsName)
      if s.kind != skConst and s.impl.len == 0:
        raise newException(CatchableError,
          "classlib: static without impl: " & c.name & "." & s.jsName)
    var memberNames: seq[string] = @[]
    for m in c.members:
      if m.jsName in memberNames:
        raise newException(CatchableError,
          "classlib: duplicate member `" & c.name & "#" & m.jsName & "`")
      memberNames.add(m.jsName)
      if m.impl.len == 0:
        raise newException(CatchableError,
          "classlib: member without impl: " & c.name & "#" & m.jsName)
      if m.kind == dkFold:
        if m.arity != -1:
          raise newException(CatchableError,
            "classlib: fold member needs arity -1: " & c.name & "#" &
            m.jsName)
        if m.params.len != 2:
          raise newException(CatchableError,
            "classlib: fold member needs 2 pairwise params: " & c.name &
            "#" & m.jsName)
      elif m.arity < 1:
        raise newException(CatchableError,
          "classlib: member needs arity >= 1 (receiver): " & c.name &
          "#" & m.jsName)
      else:
        if m.params.len != m.arity:
          raise newException(CatchableError,
            "classlib: member params/arity mismatch: " & c.name & "#" &
            m.jsName)
  for cb in JsCallbackMethods:
    if findProtoMember(cb).found:
      raise newException(CatchableError,
        "classlib: callback method also has a builtin desugar: " & cb)
  for e in JsErrorCtors:
    for c in JsBuiltinClasses:
      if c.name == e:
        raise newException(CatchableError,
          "classlib: Error ctor collides with a table class: " & e)
    if e in JsOtherBuiltinCtors:
      raise newException(CatchableError,
        "classlib: Error ctor collides with a primitive builtin: " & e)
