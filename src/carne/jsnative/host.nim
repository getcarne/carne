# Carne native JS: host bindings (console.log/print, JS operators, toStr).
#
# VanCode base already emits builtin number `+ - * / %` and `== != < <= > >=`
# for matching static types. The host fills JS gaps that have no builtin:
# - `toStr(v: any) -> string` (JS String(v) coercion for console.log/templates)
# - `echo(x: string)` (console.log desugar target; writes to stdout)
# - `+` for string combos (JS concat; numbers stay on the builtin path)
# - `==`/`!=` for mixed/string cases (strict equality)
# - `**` (pow), `len` (for-of desugar), `optGet`/`optIdx` (`?.` chains)
#
# Type errors in `len` raise a CatchableError (surfaced as CarneError,
# matching JS TypeError). Every other proc is total: failures yield
# nil/false instead. Raising is safe here because each run uses a fresh
# VM that is discarded when interpretation aborts.
#
# Upstream gap (vancode): when both static operand types are `any`
# (e.g. untyped function params), the gradual substitution emits the
# int-family opcode. At runtime that crashes or misbehaves for strings
# (`f("a","b")` with `a+b` inside). Tracked for a dynamic-dispatch fix
# in vancode; meanwhile prefer union-typed or literal-shaped values.

import std/[math, strutils, tables]
import pkg/vancode/interpreter/[ast, chunk, codegen, sym, value, vm]
import pkg/vancode/interpreter/stdlib/[syslib, utils]
import pkg/openparser/json as ojson

proc jsToDisplayString*(v: Value): string =
  if v == nil:
    return "undefined"
  case v.typeId
  of tyNil: "undefined"
  of tyBool: $v.boolVal
  of tyInt: $v.intVal
  of tyFloat:
    # JS prints integral floats without decimals (3, not 3.0)
    if v.floatVal == trunc(v.floatVal) and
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

proc toUint32(v: Value): uint32 =
  ## JS ToUint32 (modulo 2^32, unsigned).
  let n = jsToNum(v)
  if n != n or n == Inf or n == -Inf or n == 0.0:
    return 0
  uint32(n - floor(n / 4294967296.0) * 4294967296.0)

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
  ## covers `& | ^ << >> >>>` (see installJsHost registrations).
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

proc makeCmp(op: string): ForeignProc =  ## Dynamic relational fallback. Both-strings compare lexicographically,
  ## otherwise ToNumber (NaN comparisons are false, per JS).
  result = proc (args: StackView, argc: int): Value =
    if argc < 2:
      return initValue(false)
    let a = args[0]
    let b = args[1]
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

proc installJsHost*(script: Script, module: Module) =
  module.initSystemTypes()
  script.initSystemOps(module)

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

  # JS `+`: string concat when either side is a string, numeric add
  # otherwise (bool/nil coerce via ToNumber). Builtins cover statically
  # numeric pairs; this is the dynamic/static-mixed path.
  let jsPlus = proc (args: StackView, argc: int): Value =
    try:
      if argc < 2:
        return initValue("undefined")
      let a = args[0]
      let b = args[1]
      let aStr = a != nil and a.typeId == tyString
      let bStr = b != nil and b.typeId == tyString
      if aStr or bStr:
        result = initValue(jsToDisplayString(a) & jsToDisplayString(b))
      else:
        # numeric add as float (declared ttyString, but this path only
        # runs for dynamic/static-mixed operands; a float mistyped as
        # string fails loudly downstream instead of silently)
        result = initValue(jsToNum(a) + jsToNum(b))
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

  # Dynamic arithmetic fallbacks (`- * %` for non-statically-numeric
  # pairs; `/` always desugars to `jsDiv`). Without these, operations
  # like `nilVal - 1` degrade to stranded stack values (silent wrong
  # results).
  for op in ["-", "*", "%"]:
    forceAddProc(script, module, op,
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
        return nil
      except CatchableError:
        return nil
  )

  # `optIdx(o, i)`: dynamic index read for `?.[` chains. Arrays index by
  # int (out of range -> nil); objects accept int/stringified keys.
  script.addProc(module, "optIdx",
    @[paramDef("o", ttyAny), paramDef("i", ttyAny)], ttyAny,
    proc (args: StackView, argc: int): Value =
      try:
        if argc < 2 or args[0] == nil:
          return nil
        let o = args[0]
        let idx = args[1]
        if o.typeId == tyArrayObject and o.objectVal != nil and
            idx != nil and idx.typeId == tyInt:
          let n = idx.intVal
          if n >= 0 and n < o.objectVal.fields.len:
            return o.objectVal.fields[n].toValue()
          return nil
        if o.typeId == tyObjectStorage and o.objectVal != nil and idx != nil:
          let key =
            case idx.typeId
            of tyInt: $idx.intVal
            of tyString:
              if idx.stringVal == nil: "" else: idx.stringVal[]
            else: return nil
          for i, k in o.objectVal.keys.pairs:
            if k == key:
              return o.objectVal.fields[i].toValue()
          return nil
        return nil
      except CatchableError:
        return nil
  )
