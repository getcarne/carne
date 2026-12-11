# Carne native JS: builtin JS classes as data.
#
# Single source of truth for the JS-visible standard library surface.
# The parser resolves `Math.*`, `Object.*`, `Array.*`, `JSON.*` statics
# and every prototype method through this table (no hardcoded class or
# method lists in the parser); the host registers the same `impl`
# names. `impl` names are internal (never JS-visible); what matters is
# that every table row names a registered host proc, which
# `tests/test_classlib.nim` checks row by row (resolution + JSC
# parity), so adding a builtin means adding a row, not a branch.
#
# Out of scope (kept where they are): global functions (`parseInt`,
# `Number`, `isNaN`, ...), operators and pattern helpers (`jsAdd`,
# `optIdx`, `patRoot`, ...), `console`/`process` namespaces, and the
# `Error` constructors (already data-driven through the host's
# `makeJsError` loop; the family names live here for `instanceof`).

import std/strutils

type
  JsRetTy* = enum
    retUnknown, retFloat, retBool, retString, retInt
    ## Static result type for the int-fast-path lattice (drives the
    ## parser's `inferTy`; unknown forces host dispatch, the safe
    ## direction).

  JsDesugarKind* = enum
    dkPlain       ## hostCall(impl, recv, args, total): nil-pad/truncate
    dkPush        ## `push`: 0 args -> `jsLenOf(recv)`; else seq2-chained `arrPush`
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
    arity: int       ## exact host arity INCLUDING receiver (-1 = variadic fold)
    kind: JsDesugarKind
    ret: JsRetTy

  JsStaticKind* = enum
    skCall    ## plain host call, exact arity, no receiver
    skFold    ## variadic left fold (`Math.max`/`Math.min`)
    skConst   ## float literal (`Math.PI`, `Math.E`)

  JsStatic* = tuple
    jsName, impl: string
    arity: int       ## exact host arity (-1 = variadic fold)
    kind: JsStaticKind
    constVal: float  ## only for skConst
    ret: JsRetTy

  JsClass* = tuple
    name: string
    statics: seq[JsStatic]
    members: seq[JsMember]

const
  JsArrayMembers*: seq[JsMember] = @[
    (jsName: "push", impl: "arrPush", arity: 2, kind: dkPush,
      ret: retInt),
    (jsName: "pop", impl: "arrPop", arity: 1, kind: dkPop,
      ret: retUnknown),
    (jsName: "slice", impl: "jsSlice", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "concat", impl: "jsConcat", arity: -1, kind: dkFold,
      ret: retUnknown),
    (jsName: "join", impl: "arrJoin", arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "indexOf", impl: "jsIndexOf", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "lastIndexOf", impl: "jsLastIndexOf", arity: 3,
      kind: dkPlain, ret: retUnknown),
    (jsName: "includes", impl: "jsIncludes", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "reverse", impl: "arrReverse", arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "shift", impl: "arrShift", arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "unshift", impl: "arrUnshift", arity: 2, kind: dkPackRest,
      ret: retUnknown),
    (jsName: "at", impl: "jsAt", arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "fill", impl: "arrFill", arity: 4, kind: dkPlain,
      ret: retUnknown),
    (jsName: "splice", impl: "arrSplice", arity: 4, kind: dkSplice,
      ret: retUnknown),
    (jsName: "sort", impl: "arrSort", arity: 1, kind: dkSort,
      ret: retUnknown),
  ]

  JsStringMembers*: seq[JsMember] = @[
    # Twins share the array/string combined host procs (the receiver
    # type is statically unknown, so dispatch is runtime).
    (jsName: "slice", impl: "jsSlice", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "concat", impl: "jsConcat", arity: -1, kind: dkFold,
      ret: retUnknown),
    (jsName: "indexOf", impl: "jsIndexOf", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "lastIndexOf", impl: "jsLastIndexOf", arity: 3,
      kind: dkPlain, ret: retUnknown),
    (jsName: "includes", impl: "jsIncludes", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "at", impl: "jsAt", arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "charAt", impl: "strCharAt", arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "charCodeAt", impl: "strCharCodeAt", arity: 2,
      kind: dkPlain, ret: retUnknown),
    (jsName: "substring", impl: "strSubstring", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "substr", impl: "strSubstr", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "split", impl: "strSplit", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "toUpperCase", impl: "strUpper", arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "toLowerCase", impl: "strLower", arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trim", impl: "strTrim", arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trimStart", impl: "strTrimStart", arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trimLeft", impl: "strTrimStart", arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trimEnd", impl: "strTrimEnd", arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "trimRight", impl: "strTrimEnd", arity: 1, kind: dkPlain,
      ret: retUnknown),
    (jsName: "startsWith", impl: "strStartsWith", arity: 3,
      kind: dkPlain, ret: retUnknown),
    (jsName: "endsWith", impl: "strEndsWith", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "repeat", impl: "strRepeat", arity: 2, kind: dkPlain,
      ret: retUnknown),
    (jsName: "padStart", impl: "strPadStart", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "padEnd", impl: "strPadEnd", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "replace", impl: "strReplace", arity: 3, kind: dkPlain,
      ret: retUnknown),
    (jsName: "toString", impl: "toStr", arity: 1, kind: dkPlain,
      ret: retString),
  ]

  JsCallbackMethods*: seq[string] = @[
    "map", "filter", "forEach", "find", "findIndex", "every", "some",
    "reduce", "reduceRight", "flatMap",
  ]
    ## Callback-taking methods: always a loud "callback" error (first-
    ## class callbacks cannot round-trip through the VM yet).

  JsMathStatics*: seq[JsStatic] = @[
    (jsName: "floor", impl: "Math_floor", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "ceil", impl: "Math_ceil", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "round", impl: "Math_round", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "trunc", impl: "Math_trunc", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "abs", impl: "Math_abs", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "sqrt", impl: "Math_sqrt", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "cbrt", impl: "Math_cbrt", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "exp", impl: "Math_exp", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "log", impl: "Math_log", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "log10", impl: "Math_log10", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "log2", impl: "Math_log2", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "sin", impl: "Math_sin", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "cos", impl: "Math_cos", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "tan", impl: "Math_tan", arity: 1, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "max", impl: "Math_max", arity: -1, kind: skFold,
      constVal: 0.0, ret: retFloat),
    (jsName: "min", impl: "Math_min", arity: -1, kind: skFold,
      constVal: 0.0, ret: retFloat),
    (jsName: "pow", impl: "Math_pow", arity: 2, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "random", impl: "Math_random", arity: 0, kind: skCall,
      constVal: 0.0, ret: retFloat),
    (jsName: "PI", impl: "", arity: 0, kind: skConst,
      constVal: 3.141592653589793, ret: retFloat),
    (jsName: "E", impl: "", arity: 0, kind: skConst,
      constVal: 2.718281828459045, ret: retFloat),
  ]

  JsObjectStatics*: seq[JsStatic] = @[
    (jsName: "keys", impl: "objKeys", arity: 1, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "values", impl: "objValues", arity: 1, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "entries", impl: "objEntries", arity: 1, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "assign", impl: "objAssign", arity: 2, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "hasOwn", impl: "objHasOwn", arity: 2, kind: skCall,
      constVal: 0.0, ret: retBool),
    (jsName: "fromEntries", impl: "objFromEntries", arity: 1,
      kind: skCall, constVal: 0.0, ret: retUnknown),
  ]

  JsArrayStatics*: seq[JsStatic] = @[
    (jsName: "isArray", impl: "jsIsArray", arity: 1, kind: skCall,
      constVal: 0.0, ret: retBool),
  ]

  JsJsonStatics*: seq[JsStatic] = @[
    (jsName: "parse", impl: "jsonParse", arity: 1, kind: skCall,
      constVal: 0.0, ret: retUnknown),
    (jsName: "stringify", impl: "jsonStringify", arity: 1, kind: skCall,
      constVal: 0.0, ret: retString),
  ]

  JsBuiltinClasses*: seq[JsClass] = @[
    (name: "Object", statics: JsObjectStatics, members: @[]),
    (name: "Array", statics: JsArrayStatics,
      members: JsArrayMembers),
    (name: "String", statics: @[], members: JsStringMembers),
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
  (false, (jsName: "", impl: "", arity: 0, kind: skCall, constVal: 0.0,
    ret: retUnknown))

proc findProtoMember*(name: string): tuple[found: bool, m: JsMember] =
  ## Look up a prototype method name across all builtin classes
  ## (first hit wins; twins share impls so order is irrelevant).
  for c in JsBuiltinClasses:
    for m in c.members:
      if m.jsName == name:
        return (true, m)
  (false, (jsName: "", impl: "", arity: 0, kind: dkPlain,
    ret: retUnknown))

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
