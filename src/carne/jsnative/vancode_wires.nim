# Carne JS: Voodoo extension for the vancode backend.
#
# Import order is load-bearing: `extendEnum NodeKind` must run before
# `vancode/ast` is analyzed, and the `extendModule`/`extendCaseStmt`
# registrations must run before `vancode/codegen` is analyzed. Every
# module that pulls the vancode backend must import this module FIRST
# (the same discipline the old VanCode wires used). This module itself
# imports no vancode modules for exactly that reason.
#
# What is registered here:
# - JS AST node kinds (`nkJsCallInd`, class shapes) on the extensible
#   vancode `NodeKind`.
# - JS extension opcodes and lowering helpers injected into
#   `vancode/codegen.nim` through `extendModule`. The opcode constants
#   become part of that module and are re-exported to Carne's JS
#   runtime hook module through it.
# - Guard branches for the generic backend anchors: binary/unary
#   operator spellings, builtin/method call lowering, and the
#   `undefined` identifier plus indirect-call chains.

import pkg/voodoo/extensibles

const
  VanCodeCodegenModule* = "vancode/frontend/codegen.nim"

block extendVanCodeForJs:
  extendEnum NodeKind:
    nkJsCallInd
    nkJsCallIndOwn
      # Dynamic method call that must dispatch through own properties first,
      # never through the builtin method table (CommonJS namespaces).
    nkJsCallIndPriv
      # `recv.#m(args...)`: nkJsCallInd shape [privGetCall, recv, args...]
      # but the callee comes from the brand-checked jsPrivGet host
      # call; argument layout matches jsDispatch (receiver before
      # the argument block, excluded from declared params).
    nkClassCtor
      # [formalParams, body]
    nkClassField
      # [nameIdent, staticBool, privateBool, init|empty]
    # nkClassDef/nkClassMethod/nkClassAccessor/nkClassStaticBlock
    # are core AST kinds (generic scope analysis walks them).
    nkJsNew
      # [calleeIdent, args...]
    nkJsSuperCtor
      # [baseIdent|empty, args...]
    nkJsSuperMethod
      # [baseIdent|empty, nameIdent, args...]
    nkJsSuperCtorDyn
      # [clsIdent|empty, args...] (expression-base `super(...)`)
    nkJsSuperMethodDyn
      # [clsIdent|empty, nameIdent|nkBracket, args...]
    nkJsSuperGet
      # [clsIdent|empty, nameIdent|nkBracket] (dynamic super read)
    nkJsSuperHomeGet
      # [homeIdent, nameIdent|nkBracket] (object-literal super read:
      # host walk starts at the home object's own prototype)
    nkJsSuperHomeMethod
      # [homeIdent, nameIdent|nkBracket, args...] (object-literal
      # super call)

  extendModule VanCodeCodegenModule:
    const
      jsOpTypeof* = OpcodeId(2002)
      jsOpStrictEq* = OpcodeId(2003)
      jsOpStrictNe* = OpcodeId(2004)
      jsOpLooseEq* = OpcodeId(2005)
      jsOpPow* = OpcodeId(2006)
      jsOpNeg* = OpcodeId(2007)
      jsOpNot* = OpcodeId(2008)
      jsOpToNumber* = OpcodeId(2009)
      jsOpToString* = OpcodeId(2010)
      jsOpLooseNe* = OpcodeId(2011)
      jsOpAwait* = OpcodeId(2012)
        ## Await: suspends the current async context on the operand
        ## promise (adapter-side reaction registration + status).
      jsOpArguments* = OpcodeId(2013)
        ## Materializes the `arguments` array from the current frame
        ## (length from the call's actual argc).
      jsOpYield* = OpcodeId(2016)
        ## Generator yield: suspends the current context delivering
        ## the operand value to the driver (adapter-side parking;
        ## resume delivers the sent value into dst).
      ## (`this` reads emit `opCustom` keyed "this", bound to the
      ## generic ckEntryThis kind at runtime boot; the env check
      ## in jsExprGuard still routes class-lowered `this` consts.)

    proc jsBuiltinImplForMethod(name: string): string =
      case name
      of "push": result = "arrPush"
      of "pop": result = "arrPop"
      of "join": result = "arrJoin"
      of "reverse": result = "arrReverse"
      of "shift": result = "arrShift"
      of "unshift": result = "arrUnshift"
      of "fill": result = "arrFill"
      of "splice": result = "arrSplice"
      of "sort": result = "arrSort"
      of "slice": result = "jsSlice"
      of "concat": result = "jsConcat"
      of "indexOf": result = "jsIndexOf"
      of "lastIndexOf": result = "jsLastIndexOf"
      of "includes": result = "jsIncludes"
      of "at": result = "jsAt"
      of "charAt": result = "strCharAt"
      of "charCodeAt": result = "strCharCodeAt"
      of "substring": result = "strSubstring"
      of "substr": result = "strSubstr"
      of "split": result = "strSplit"
      of "toUpperCase": result = "strUpper"
      of "toLowerCase": result = "strLower"
      of "trim": result = "strTrim"
      of "trimStart", "trimLeft": result = "strTrimStart"
      of "trimEnd", "trimRight": result = "strTrimEnd"
      of "startsWith": result = "strStartsWith"
      of "endsWith": result = "strEndsWith"
      of "repeat": result = "strRepeat"
      of "padStart": result = "strPadStart"
      of "padEnd": result = "strPadEnd"
      of "replace": result = "strReplace"
      of "match": result = "strMatch"
      of "search": result = "strSearch"
      of "toFixed": result = "numToFixed"
      else: result = ""

    proc jsEmitBinary(gen: VanCodeCodeGen, ext: OpcodeId,
        left, right: Node): tuple[handled: bool, slot: int] =
      let a = gen.compileExpr(left)
      let b = gen.compileExpr(right)
      let dst = gen.allocSlot()
      gen.emit(ext, int32(dst), int32(a), int32(b))
      gen.freeSlot(b)
      gen.freeSlot(a)
      (true, dst)

    proc jsThrowConstAssign(gen: VanCodeCodeGen, ln, col: int): int
    proc jsLogicalAssignIdent(gen: VanCodeCodeGen, op: string,
        left, right: Node): tuple[handled: bool, slot: int]

    proc jsBinaryGuard*(gen: VanCodeCodeGen, op: string,
        left, right: Node): tuple[handled: bool, slot: int] =
      case op
      of "||=", "&&=", "??=":
        if left.kind == nkIdent:
          result = gen.jsLogicalAssignIdent(op, left, right)
        else:
          result = (false, -1)
      of "**": result = gen.jsEmitBinary(jsOpPow, left, right)
      of "===": result = gen.jsEmitBinary(opEq, left, right)
      of "!==": result = gen.jsEmitBinary(opNe, left, right)
      of "==": result = gen.jsEmitBinary(jsOpLooseEq, left, right)
      of "!=": result = gen.jsEmitBinary(jsOpLooseNe, left, right)
      else: result = (false, -1)

    proc jsIsConstTarget(gen: VanCodeCodeGen, name: string): bool =
      ## Whether `name` currently binds a `const`: local env entries
      ## via the frontend's envConst table, globals via their Sym
      ## kind. Captured bindings are not tracked yet.
      if name in gen.capturedNames:
        return false
      let key = envKey(name)
      if key in gen.env:
        return key in gen.envConst and gen.envConst[key]
      if gen.module != nil:
        # Mirrors codegen's selectVarSym (defined below the injection
        # point, so not callable from here).
        let s = gen.module.sym(name)
        if s != nil:
          if s.kind in skVars:
            return s.kind == skConst
          if s.kind == skChoice:
            for ch in s.choices:
              if ch.kind in skVars:
                return ch.kind == skConst
      false

    proc jsUpdateOp(gen: VanCodeCodeGen, op: string, target: Node,
        postfix: bool): tuple[handled: bool, slot: int] =
      ## `++`/`--` update through a once-compiled target address:
      ## ident (local/captured/global slot), bracket base+index, or
      ## dot base+key are each compiled exactly once, the old value
      ## is loaded through the address, the new value stored back
      ## through the same slots, and old (postfix) or new (prefix)
      ## is the result. Operator resolution follows the vancode
      ## model: the op identifier dispatches here like a call.
      let arithOp = if op == "++": opAddNumber
        elif op == "--": opSubNumber
        else: OpcodeId(0)
      if arithOp == OpcodeId(0):
        return (false, -1)
      var baseSlot = -1
      var indexSlot = -1
      var propKey = KeyId(0)
      var identName = ""
      var isIdent = false
      var isBracket = false
      case target.kind
      of nkIdent:
        isIdent = true
        identName = target.ident
      of nkBracket:
        if target.len < 2:
          return (false, -1)
        isBracket = true
        baseSlot = gen.compileExpr(target[0])
        indexSlot = gen.compileExpr(target[1])
      of nkDot:
        if target.len < 2:
          return (false, -1)
        baseSlot = gen.compileExpr(target[0])
        propKey = gen.internName(target[1].ident)
      else:
        return (false, -1)
      var oldSlot = gen.allocSlot()
      if isIdent:
        # Load through the normal ident path (local copy, capture
        # load, or global load) into a fresh temp slot.
        gen.freeSlot(oldSlot)
        oldSlot = gen.compileExpr(target)
      elif isBracket:
        gen.emit(opGetIndex, int32(oldSlot), int32(baseSlot),
          int32(indexSlot))
      else:
        gen.emit(opGetProperty, int32(oldSlot), int32(baseSlot), -1, 0,
          propKey)
      if isIdent and gen.jsIsConstTarget(identName):
        # `constx++`: numeric conversion still happens (spec order),
        # then the store throws instead of writing back.
        let numSlot = gen.allocSlot()
        let oneSlot = gen.allocSlot()
        gen.emit(opLoadInt32, int32(oneSlot), -1, -1, 1)
        let newSlot = gen.allocSlot()
        gen.emit(jsOpToNumber, int32(numSlot), int32(oldSlot), -1)
        gen.emit(arithOp, int32(newSlot), int32(numSlot), int32(oneSlot))
        gen.freeSlot(oldSlot)
        gen.freeSlot(oneSlot)
        discard gen.jsThrowConstAssign(target.ln, target.col)
        if postfix:
          return (true, numSlot)
        gen.freeSlot(numSlot)
        return (true, newSlot)
      # Fast path: numeric old values increment in core ops (the
      # common case in loops, and the only way the optimizing tier
      # accepts the function: an unconditional jsOpToNumber extension
      # op would decline it). Non-numbers take the JS ToNumber
      # conversion in the cold fallback block (a string target
      # increments numerically, it does not concat).
      let numSlot = gen.allocSlot()
      let oneSlot = gen.allocSlot()
      gen.emit(opLoadInt32, int32(oneSlot), -1, -1, 1)
      let newSlot = gen.allocSlot()
      template storeNew() =
        if isIdent:
          if identName in gen.capturedNames:
            gen.emit(opStoreCapture, int32(newSlot), int32(gen.envSlot),
              -1, 0, gen.internName(identName))
          elif identName in gen.env:
            gen.emit(opMove, int32(gen.env[identName]), int32(newSlot), -1)
          else:
            let gslot = gen.globalSlotFor(identName)
            gen.emit(opStoreGlobal, int32(newSlot), int32(gslot), -1, 0,
              gen.internName(identName))
        elif isBracket:
          gen.emit(opSetIndex, int32(newSlot), int32(baseSlot),
            int32(indexSlot))
        else:
          gen.emit(opSetProperty, int32(newSlot), int32(baseSlot), -1, 0,
            propKey)
      let isNumSlot = gen.allocSlot()
      gen.emit(opIsNumber, int32(isNumSlot), int32(oldSlot), -1)
      let fallbackPatch = gen.emit(opJumpIfFalse, -1, int32(isNumSlot),
        -1, -1)
      gen.freeSlot(isNumSlot)
      gen.emit(opMove, int32(numSlot), int32(oldSlot), -1)
      gen.emit(arithOp, int32(newSlot), int32(numSlot), int32(oneSlot))
      storeNew()
      let endPatch = gen.emit(opJump, -1, -1, -1, -1)
      gen.patchJump(fallbackPatch, gen.instrs.len)
      # NOTE: this fallback shape is load-bearing for the optimizing
      # tier's layout on plain-counter loops (measured 259ms vs
      # ~355ms on fizzbuzz_count for any variant with extra blocks
      # or ops here), so BigInt `++`/`--` intentionally take the
      # ToNumber throw below instead of a BigInt-aware step.
      gen.emit(jsOpToNumber, int32(numSlot), int32(oldSlot), -1)
      gen.emit(arithOp, int32(newSlot), int32(numSlot), int32(oneSlot))
      storeNew()
      gen.patchJump(endPatch, gen.instrs.len)
      gen.freeSlot(oldSlot)
      gen.freeSlot(oneSlot)
      if isBracket:
        gen.freeSlot(indexSlot)
        gen.freeSlot(baseSlot)
      elif not isIdent:
        gen.freeSlot(baseSlot)
      if postfix:
        (true, numSlot)
      else:
        gen.freeSlot(numSlot)
        (true, newSlot)

    proc jsPostfixGuard*(gen: VanCodeCodeGen, op: string,
        target: Node): tuple[handled: bool, slot: int] =
      gen.jsUpdateOp(op, target, true)

    proc jsUnaryGuard*(gen: VanCodeCodeGen, op: string,
        operand: Node): tuple[handled: bool, slot: int] =
      if op in ["++", "--"]:
        return gen.jsUpdateOp(op, operand, false)
      let ext = case op
        of "typeof": jsOpTypeof
        of "!", "not": opNot
        of "-": opNegNumber
        of "+": jsOpToNumber
        else: OpcodeId(0)
      if ext == OpcodeId(0):
        return (false, -1)
      let operandSlot = gen.compileExpr(operand)
      let dst = gen.allocSlot()
      gen.emit(ext, int32(dst), int32(operandSlot), -1)
      gen.freeSlot(operandSlot)
      (true, dst)

    proc jsHostCall(gen: VanCodeCodeGen, impl: string,
        argNodes: seq[Node]): int =
      let argc = argNodes.len
      let argBase = if argc > 0: gen.allocBlock(argc) else: 0
      for i in 0 ..< argc:
        let argSlot = gen.compileExpr(argNodes[i])
        gen.emit(opMove, int32(argBase + i), int32(argSlot), -1)
        gen.freeSlot(argSlot)
      let calleeSlot = gen.allocSlot()
      gen.emitLoadStringConst(calleeSlot, impl)
      result = gen.allocSlot()
      gen.emit(opCallHost, int32(result), int32(calleeSlot),
        int32(argBase), int64(argc))
      if argc > 0:
        gen.freeBlock(argBase, argc)
      gen.freeSlot(calleeSlot)

    proc jsThrowConstAssign(gen: VanCodeCodeGen, ln, col: int): int =
      ## Emit the assignment-to-const runtime throw (RHS/target value
      ## already evaluated by the caller, per spec order). The host
      ## call never returns normally; the undefined load keeps the
      ## slot accounting total for the unreachable fallthrough.
      gen.curLoc = packLoc(ln, col)
      discard gen.jsHostCall("__jsConstAssign", @[])
      result = gen.allocSlot()
      gen.emitLoadConst(result, undefinedValue())

    proc jsLogicalAssignIdent(gen: VanCodeCodeGen, op: string,
        left, right: Node): tuple[handled: bool, slot: int] =
      ## `x ||= e` / `x &&= e` / `x ??= e` (ident target only; the
      ## parser keeps the op node): evaluate `x`, skip RHS+store when
      ## short-circuited (so a const target does not throw then),
      ## otherwise evaluate RHS, store or throw-for-const. Completion
      ## is the stored value, or the current `x` when skipped.
      let name = left.ident
      let aSlot = gen.compileExpr(left)
      result = (true, gen.allocSlot())
      gen.emit(opMove, int32(result.slot), int32(aSlot), -1)
      var skipPatch = -1
      case op
      of "||=":
        skipPatch = gen.emit(opJumpIfTrue, -1, int32(aSlot), -1, -1)
      of "&&=":
        skipPatch = gen.emit(opJumpIfFalse, -1, int32(aSlot), -1, -1)
      else: # "??=": skip unless `x == nil` (loose: null or undefined)
        let eqSlot = gen.compileExpr(ast.newTree(nkInfix,
          ast.newIdent("=="), left, ast.newNil()))
        skipPatch = gen.emit(opJumpIfFalse, -1, int32(eqSlot), -1, -1)
        gen.freeSlot(eqSlot)
      let bSlot = gen.compileExpr(right)
      if gen.jsIsConstTarget(name):
        discard gen.jsThrowConstAssign(left.ln, left.col)
      else:
        if name in gen.capturedNames:
          gen.emit(opStoreCapture, int32(bSlot), int32(gen.envSlot),
            -1, 0, gen.internName(name))
        elif envKey(name) in gen.env:
          gen.emit(opMove, int32(gen.env[envKey(name)]), int32(bSlot), -1)
          gen.envSet[envKey(name)] = true
        else:
          let gslot = gen.globalSlotFor(name)
          gen.emit(opStoreGlobal, int32(bSlot), int32(gslot), -1, 0,
            gen.internName(name))
        gen.emit(opMove, int32(result.slot), int32(bSlot), -1)
      gen.patchJump(skipPatch, gen.instrs.len)
      gen.freeSlot(bSlot)
      gen.freeSlot(aSlot)

    proc jsMethodCallee(gen: VanCodeCodeGen, node: Node,
        recvSlot: int): int =
      ## Callee slot for a jsDispatch-shaped method call (`node[0]` is
      ## the jsGetMethod call, `node[1]` the receiver temp): static
      ## method names load the property directly (baked key, shape
      ## ICs apply); dynamic keys fall back to the runtime lookup.
      if node[0].len >= 3 and node[0][2].kind == nkString:
        result = gen.allocSlot()
        let mname = node[0][2].stringVal
        if mname == "length":
          gen.emit(opGetLength, int32(result), int32(recvSlot), -1)
        else:
          gen.emit(opGetProperty, int32(result), int32(recvSlot), -1, 0,
            gen.internName(mname))
        gen.exprType = nil
      else:
        result = gen.compileExpr(node[0])

    proc jsCallGuard*(gen: VanCodeCodeGen, node: Node):
        tuple[handled: bool, slot: int] =
      if node.len < 1:
        return (false, -1)
      # Indirect method chain: nkJsCallInd[nkCall(jsGetMethod, recv, name),
      # recv, args...]. Builtin method names lower to host calls with the
      # receiver prepended (host impls take it first); other method
      # values are called with just the JS arguments (node[1], the
      # receiver temp bound by jsDispatch for single evaluation, is
      # not an argument: JS method calls do not shift parameters).
      if node.kind == nkJsCallInd and node.len >= 2 and
          node[0].kind == nkCall and node[0].len >= 3 and
          node[0][0].kind == nkIdent and node[0][0].ident == "jsGetMethod":
        let impl = if node[0][2].kind == nkString:
            jsBuiltinImplForMethod(node[0][2].stringVal)
          else:
            ""
        if impl.len > 0:
          var argNodes: seq[Node] = @[node[1]]
          for i in 2 ..< node.len:
            argNodes.add(node[i])
          return (true, gen.jsHostCall(impl, argNodes))
        let recvSlot = gen.compileExpr(node[1])
        let callee = gen.jsMethodCallee(node, recvSlot)
        let argc = max(0, node.len - 2)
        let argBase = gen.allocBlock(argc + 1)
        gen.emit(opMove, int32(argBase), int32(recvSlot), -1)
        gen.freeSlot(recvSlot)
        for i in 0 ..< argc:
          let argSlot = gen.compileExpr(node[i + 2])
          gen.emit(opMove, int32(argBase + 1 + i), int32(argSlot), -1)
          gen.freeSlot(argSlot)
        result = (true, gen.allocSlot())
        gen.emit(opCall, int32(result.slot), int32(callee),
          int32(argBase + 1), int64(argc),
          flags = instrFlagIsCall or instrFlagThisBeforeArgs)
        gen.freeBlock(argBase, argc + 1)
        gen.freeSlot(callee)
        return result
      if node.kind == nkJsCallIndPriv and node.len >= 2:
        # Same layout as the jsGetMethod branch above: receiver in
        # the slot before the argument block (thisValue), declared
        # params filled from the user arguments only.
        let recvSlot = gen.compileExpr(node[1])
        let callee = gen.compileExpr(node[0])
        let argc = max(0, node.len - 2)
        let argBase = gen.allocBlock(argc + 1)
        gen.emit(opMove, int32(argBase), int32(recvSlot), -1)
        gen.freeSlot(recvSlot)
        for i in 0 ..< argc:
          let argSlot = gen.compileExpr(node[i + 2])
          gen.emit(opMove, int32(argBase + 1 + i), int32(argSlot), -1)
          gen.freeSlot(argSlot)
        result = (true, gen.allocSlot())
        gen.emit(opCall, int32(result.slot), int32(callee),
          int32(argBase + 1), int64(argc),
          flags = instrFlagIsCall or instrFlagThisBeforeArgs)
        gen.freeBlock(argBase, argc + 1)
        gen.freeSlot(callee)
        return result
      if node.kind == nkJsCallIndOwn:
        # CommonJS namespace method: always look up the own field first.
        # Builtin method names (`join`, `push`, ...) must not hijack it.
        # Same jsDispatch shape as above: node[1] is the receiver
        # temp, not an argument.
        let recvSlot = gen.compileExpr(node[1])
        let callee = gen.jsMethodCallee(node, recvSlot)
        let argc = max(0, node.len - 2)
        let argBase = gen.allocBlock(argc + 1)
        gen.emit(opMove, int32(argBase), int32(recvSlot), -1)
        gen.freeSlot(recvSlot)
        for i in 0 ..< argc:
          let argSlot = gen.compileExpr(node[i + 2])
          gen.emit(opMove, int32(argBase + 1 + i), int32(argSlot), -1)
          gen.freeSlot(argSlot)
        result = (true, gen.allocSlot())
        gen.emit(opCall, int32(result.slot), int32(callee),
          int32(argBase + 1), int64(argc),
          flags = instrFlagIsCall or instrFlagThisBeforeArgs)
        gen.freeBlock(argBase, argc + 1)
        gen.freeSlot(callee)
        return result
      if node.kind == nkJsCallInd:
        # Plain indirect call through an evaluated callee expression.
        let callee = gen.compileExpr(node[0])
        let argc = node.len - 1
        let argBase = if argc > 0: gen.allocBlock(argc) else: callee
        for i in 0 ..< argc:
          let argSlot = gen.compileExpr(node[i + 1])
          gen.emit(opMove, int32(argBase + i), int32(argSlot), -1)
          gen.freeSlot(argSlot)
        result = (true, gen.allocSlot())
        gen.emit(opCall, int32(result.slot), int32(callee),
          int32(argBase), int64(argc))
        if argc > 0:
          gen.freeBlock(argBase, argc)
        gen.freeSlot(callee)
        return result
      if node[0].kind == nkDot and node[0].len == 2:
        let impl = jsBuiltinImplForMethod(keyNameOf(node[0][1]))
        if impl.len > 0:
          var argNodes: seq[Node] = @[node[0][0]]
          for i in 1 ..< node.len:
            argNodes.add(node[i])
          return (true, gen.jsHostCall(impl, argNodes))
      if node[0].kind == nkIdent and node[0].ident in [
          "toStr",
          "arrPush", "arrPop", "arrJoin",
          "arrReverse", "arrShift", "arrUnshift", "arrFill", "arrSplice",
          "arrSort", "jsSlice", "jsConcat", "jsIndexOf", "jsLastIndexOf",
          "jsIncludes", "jsAt",
          "strCharAt", "strCharCodeAt", "strSubstring", "strSubstr",
          "strSplit", "strUpper", "strLower", "strTrim", "strTrimStart",
          "strTrimLeft", "strTrimEnd", "strTrimRight", "strStartsWith",
          "strEndsWith", "strRepeat", "strPadStart", "strPadEnd", "strReplace",
          "strMatch", "strSearch", "numToFixed",
          "jsInstanceof", "objKeys", "len",
          "processArgv", "processExit", "processEnv"]:
        var argNodes: seq[Node] = @[]
        for i in 1 ..< node.len:
          argNodes.add(node[i])
        return (true, gen.jsHostCall(node[0].ident, argNodes))
      (false, -1)

    var jsClassRegistry = initTable[string, tuple[line: int64, col: int64]]()
      ## Class name (module-id prefixed) -> declaration position, for
      ## super resolution (ctor/method proc names derive from it).

    proc jsClassKey(gen: VanCodeCodeGen, name: string): string =
      (if gen.module != nil: $gen.module.id & "/" else: "") & name

    proc jsClassOf(gen: VanCodeCodeGen, name: string):
        tuple[line: int64, col: int64, ok: bool] =
      let key = jsClassKey(gen, name)
      if key in jsClassRegistry:
        let (l, c) = jsClassRegistry[key]
        (l, c, true)
      else:
        (0, 0, false)

    proc jsMkIdent(name: string): Node =
      ## Fresh ident node (generated trees are never shared between
      ## uses: codegen mutates nodes during lowering).
      ast.newIdent(name)

    proc jsMkLet(name: string, val: Node): Node =
      ast.newTree(nkLet, ast.newTree(nkBlock,
        ast.newTree(nkIdentDefs, ast.newIdent(name), ast.newEmpty(), val)))

    proc jsMkCall(name: string, args: varargs[Node]): Node =
      result = ast.newTree(nkCall, ast.newIdent(name))
      for a in args: result.add(a)

    proc jsClassBase(line, col: int64): string =
      ## Shared `__cls<L>_<C>` prefix for one class declaration.
      "__cls" & $line & "_" & $col

    proc jsCid(line, col: int64): int64 =
      ## Runtime brand id packed from the class-name source position
      ## (unique per declaration, no parser state).
      line * 1_000_000 + col

    proc jsContainsYield(n: Node): bool =
      ## Any `yield` under `n` outside nested function/class bodies
      ## (those yields belong to their own generators).
      if n == nil:
        return false
      case n.kind
      of nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString, nkRegex,
          nkIdent, nkVarTy, nkDocComment:
        return false
      of nkClassDef, nkProc, nkCoroutine, nkIterator:
        return false
      of nkYield:
        return true
      else:
        for i in 0 ..< n.len:
          if jsContainsYield(n[i]): return true
        return false

    proc jsMemberProcName(line, col: int64, isStatic: bool, name: string,
        accKind: string = ""): string =
      jsClassBase(line, col) & "_" &
        (if isStatic: "s" else: "m") & accKind & "_" & name

    proc jsBindRefs(body: Node, clsName, baseName: string,
        inCtor, inStatic: bool, sawSuper: var bool) =
      ## Bind the context-free `super`/private placeholders the parser
      ## emitted: fill bases from this class, validate positions by
      ## which member body is being walked. Nested class bodies are
      ## skipped (their own lowering handles them when their statement
      ## compiles). Leaves are guarded explicitly: generic `.children`
      ## access raises on leaf kinds.
      case body.kind
      of nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString, nkRegex,
          nkIdent, nkVarTy, nkDocComment:
        return
      of nkClassDef:
        return
      of nkJsSuperCtor:
        if body.len == 0 or body[0].kind != nkEmpty:
          return # already bound (nested lowering ran first)
        if not inCtor:
          unsupported(body, "`super()` is only valid in a constructor " &
            "in the vancode engine (run without --vancode to use " &
            "JavaScriptCore)")
        if baseName.len == 0:
          unsupported(body, "'super' is only valid in a derived class " &
            "in the vancode engine (run without --vancode to use " &
            "JavaScriptCore)")
        body[0] = ast.newIdent(baseName)
        sawSuper = true
      of nkJsSuperCtorDyn:
        if body.len == 0 or body[0].kind != nkEmpty:
          return # already bound (nested lowering ran first)
        if not inCtor:
          unsupported(body, "`super()` is only valid in a constructor " &
            "in the vancode engine (run without --vancode to use " &
            "JavaScriptCore)")
        if baseName.len == 0:
          unsupported(body, "'super' is only valid in a derived class " &
            "in the vancode engine (run without --vancode to use " &
            "JavaScriptCore)")
        body[0] = ast.newIdent(clsName)
        sawSuper = true
      of nkJsSuperMethod, nkJsSuperMethodDyn, nkJsSuperGet:
        if body.len < 2 or body[0].kind != nkEmpty or
            body[1].kind notin {nkIdent, nkBracket}:
          return # already bound or malformed (leave for codegen)
        if inStatic:
          unsupported(body, "`super.` in static members is not " &
            "supported in the vancode engine (run without --vancode " &
            "to use JavaScriptCore)")
        if baseName.len == 0:
          unsupported(body, "'super' is only valid in a derived class " &
            "in the vancode engine (run without --vancode to use " &
            "JavaScriptCore)")
        body[0] = ast.newIdent(
          if body.kind == nkJsSuperMethod: baseName else: clsName)
      of nkCall:
        if body.len == 4 and body[0].kind == nkIdent and
            body[0].ident == "jsPrivIn" and body[1].kind == nkEmpty:
          # `#x in obj` placeholder: bind the class, then walk the
          # receiver expression for nested placeholders.
          body[1] = ast.newIdent(clsName)
          for i in 3 ..< body.len:
            jsBindRefs(body[i], clsName, baseName, inCtor, inStatic,
              sawSuper)
        elif body.len == 4 and body[0].kind == nkIdent and
            body[0].ident == "jsPrivGet" and body[2].kind == nkEmpty:
          # `.#x` placeholder: bind the class; the host brand-checks the
          # receiver at runtime (same-class instances may access each
          # other's privates, like JS).
          body[2] = ast.newIdent(clsName)
        elif body.len == 5 and body[0].kind == nkIdent and
            body[0].ident == "jsPrivSet" and body[2].kind == nkEmpty:
          # `.#x = v` placeholder (parser rewrote the read): same
          # binding; falls through to the child walk below so a nested
          # read on the right-hand side gets its own binding too.
          body[2] = ast.newIdent(clsName)
          for i in 3 ..< body.len:
            jsBindRefs(body[i], clsName, baseName, inCtor, inStatic,
              sawSuper)
        else:
          for i in 0 ..< body.len:
            jsBindRefs(body[i], clsName, baseName, inCtor, inStatic,
              sawSuper)
      else:
        for i in 0 ..< body.len:
          jsBindRefs(body[i], clsName, baseName, inCtor, inStatic,
            sawSuper)

    proc jsClassMemberProc(gen: VanCodeCodeGen, params: Node, body: Node,
        procName: string, scriptLevel: bool, isAsync: bool = false,
        isGen: bool = false, isCtor: bool = false) =
      ## Lower one class member to a proc: hidden `__this` first
      ## parameter, then the member's own params, and a `const this`
      ## binding at the top of the body (arrows inherit it through
      ## the env check in the `this` guard). Ctors additionally take
      ## a hidden `__newTarget` slot (the derived-class meta,
      ## supplied by the maker and by `super()` call sites).
      var formal = ast.newTree(nkFormalParams, ast.newIdent("any"))
      formal.add(ast.newTree(nkIdentDefs, ast.newIdent("__this"),
        ast.newIdent("any"), ast.newEmpty()))
      if isCtor:
        formal.add(ast.newTree(nkIdentDefs, ast.newIdent("__newTarget"),
          ast.newIdent("any"), ast.newEmpty()))
      for i in 1 ..< params.len:
        formal.add(params[i])
      var blk = ast.newTree(nkBlock)
      blk.add(ast.newTree(nkConst, ast.newTree(nkBlock,
        ast.newTree(nkIdentDefs, ast.newIdent("this"), ast.newEmpty(),
          ast.newIdent("__this")))))
      for s in body:
        blk.add(s)
      let procNode = ast.newTree(
        if isAsync or isGen: nkCoroutine else: nkProc,
        ast.newIdent(procName), ast.newEmpty(), formal, blk)
      gen.preRegisterProc(procNode, scriptLevel)
      gen.compileStmt(procNode, scriptLevel)

    proc jsMethodEntryKey(m: Node, cid: int64): Node =
      ## Object-literal key node for a method: private methods live
      ## under the host-mangled `__priv<cid>_<name>` key (the same
      ## key `jsPrivGet` computes), everything else by plain name.
      if m.len > 4 and m[4].boolVal:
        ast.newStringLit("__priv" & $cid & "_" & m[0].ident)
      else:
        ast.newIdent(m[0].ident)

    proc jsAccessorEntry(a: Node, procName: string, cid: int64): Node =
      ## `nkObjAccessor` entry for one class accessor member proc
      ## (private accessors live under the mangled privates key).
      ast.newTree(nkObjAccessor,
        if a[2].boolVal:
          ast.newStringLit("__priv" & $cid & "_" & a[0].ident)
        else:
          ast.newIdent(a[0].ident),
        if a[3].boolVal: ast.newIdent(procName) else: ast.newEmpty(),
        if a[3].boolVal: ast.newEmpty() else: ast.newIdent(procName))

    proc jsAccessorProcName(line, col: int64, isStatic: bool, name: string,
        accKind: string): string =
      jsMemberProcName(line, col, isStatic, name, accKind)

    proc jsMemberName(m: Node, idx: int): string =
      ## Proc-name component for a member: plain name, or a unique
      ## placeholder for computed names (real key resolved at runtime).
      ## Private members get a `priv_` prefix: `#x` and `x` would
      ## otherwise generate the same proc name and collide in the
      ## module proc registry (wrapper calls then land on the
      ## wrong member body).
      if m[0].kind == nkBracket: "computed" & $idx
      else:
        # Private flag position differs by member kind (method
        # node: [name, static, formal, body, priv, ...]; accessor
        # and field nodes carry it at index 2).
        let priv = if m.kind == nkClassMethod: m[4].boolVal
          else: m[2].boolVal
        (if priv: "priv_" else: "") & m[0].ident

    proc memberHasRestPack(n: Node, depth = 0): bool =
      ## Whether a member body packs a rest parameter (either
      ## prologue shape calls `__sysPackRest`). Forwarding wrappers
      ## must pass the full argument list through, not just the
      ## declared slots (which would truncate trailing arguments).
      ## False positives (a user call to the internal name) only cost
      ## the slower forwarding path, never correctness.
      if n == nil or depth > 6:
        return false
      if n.kind in {nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString,
          nkRegex, nkIdent, nkVarTy, nkDocComment}:
        return false
      if n.kind == nkCall and n.len >= 1 and n[0].kind == nkIdent and
          n[0].ident == "__sysPackRest":
        return true
      for i in 0 ..< n.len:
        if memberHasRestPack(n[i], depth + 1):
          return true

    proc memberUsesArguments(n: Node, depth = 0): bool =
      ## Whether a member body reads `arguments` (declared-slot
      ## forwarding would truncate trailing actuals).
      if n == nil or depth > 6:
        return false
      if n.kind in {nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString,
          nkRegex, nkVarTy, nkDocComment}:
        return false
      if n.kind == nkIdent:
        return n.ident == "arguments"
      if n.kind in {nkProc, nkCoroutine}:
        return false
      for i in 0 ..< n.len:
        if memberUsesArguments(n[i], depth + 1):
          return true

    proc jsClassMemberWrapper(gen: VanCodeCodeGen, params: Node,
        memberName, wrapperName: string, scriptLevel: bool,
        isGen: bool = false, isAsync: bool = false,
        memberBody: Node = nil) =
      ## `wrapperName(params...) { return memberName(this, params...); }`
      ## Stored in methods/statics objects: dynamic dispatch passes
      ## the receiver as `thisValue`, not as an argument, so the
      ## this-first member procs need this delegating shim (super
      ## calls and the ctor use the member procs directly).
      ## Generator members turn the wrapper into the factory proc:
      ## it mints the generator object around the body proc instead
      ## of calling it (defaults already evaluated by the wrapper
      ## prologue in that case, a timing deviation from JS).
      var formal = ast.newTree(nkFormalParams, ast.newIdent("any"))
      for i in 1 ..< params.len:
        formal.add(params[i])
      var call: Node
      if isGen:
        var argArr: Node
        if memberHasRestPack(memberBody):
          # The generator prologue reads the raw argument array by
          # index; declared-slot packing would truncate the tail.
          argArr = ast.newTree(nkCall, ast.newIdent("__sysPackRest"),
            ast.newIdent("arguments"), ast.newIntLit(0))
        else:
          var arr = ast.newTree(nkArray)
          for i in 1 ..< params.len:
            arr.add(ast.newIdent(params[i][0].ident))
          argArr = arr
        call = ast.newTree(nkCall,
          ast.newIdent(if isAsync: "__sysGenCreateMA"
            else: "__sysGenCreateM"),
          ast.newIdent(memberName), ast.newIdent("this"), argArr)
      elif memberHasRestPack(memberBody) or
          memberUsesArguments(memberBody):
        # Rest tail / `arguments` reads: forward every argument
        # through the apply wrapper (declared-slot forwarding
        # truncates). The packed array prepends `this` for the
        # member proc's hidden slot.
        let packedAll = ast.newTree(nkPatOp, ast.newIdent("arrConcat"),
          ast.newTree(nkArray, ast.newIdent("this")),
          ast.newTree(nkCall, ast.newIdent("__sysPackRest"),
            ast.newIdent("arguments"), ast.newIntLit(0)))
        let wrap = ast.newTree(nkCall, ast.newIdent("jsGetMethod"),
          ast.newIdent(memberName), ast.newStringLit("apply"))
        call = ast.newTree(nkCall, wrap, ast.newIdent("this"), packedAll)
      else:
        call = ast.newTree(nkCall, ast.newIdent(memberName))
        call.add(ast.newIdent("this"))
        for i in 1 ..< params.len:
          call.add(ast.newIdent(params[i][0].ident))
      let blk = ast.newTree(nkBlock, ast.newTree(nkReturn, call))
      let procNode = ast.newTree(nkProc, ast.newIdent(wrapperName),
        ast.newEmpty(), formal, blk)
      gen.preRegisterProc(procNode, scriptLevel)
      gen.compileStmt(procNode, scriptLevel)

    proc genClassDef(gen: VanCodeCodeGen, node: Node, scriptLevel: bool) =
      ## Lower `class Name [extends Base] { ... }` to bytecode:
      ##   __cls<cid>_ctor        constructor (fields + body, `this`)
      ##   __cls<cid>_m_<name>    instance methods (`_mg_`/`_mset_` getters/setters)
      ##   __cls<cid>_s_<name>    static methods (`_sg_`/`_sset_`)
      ##   __cls<cid>_new         allocation + ctor + return handling
      ##   let Name = { ... }     the runtime class object (meta)
      let nameNode = node[0]
      let baseNode = node[1]
      let line = node[2].intVal
      let col = node[3].intVal
      let clsName = if nameNode.kind == nkIdent: nameNode.ident
        else: "__clsAnon" & $line & "_" & $col
      let metaNameStr = if nameNode.kind == nkIdent: clsName else: ""
      let baseName = if baseNode.kind == nkIdent: baseNode.ident else: ""
      let baseIsExpr = baseNode.kind notin {nkEmpty, nkIdent}
      let baseIsNull = baseNode.kind == nkNil
        ## `class C extends null`: no super constructor exists, so
        ## the ctor runs without a super call (return-override is
        ## honored by the maker; `this` stays initialized here —
        ## the spec TDZ-`this` ReferenceError is a known deviation).
      let bindBaseName = if baseNode.kind == nkIdent: baseName
        elif baseNode.kind == nkEmpty: "" else: clsName
      let cid = jsCid(line, col)
      let base = jsClassBase(line, col)
      var ctorMember: Node = nil
      var instanceFields: seq[Node] = @[]
      var staticFields: seq[Node] = @[]
      var instanceMethods: seq[Node] = @[]
      var staticMethods: seq[Node] = @[]
      var instanceAccessors: seq[Node] = @[]
      var staticAccessors: seq[Node] = @[]
      var staticBlocks: seq[Node] = @[]
      for i in 4 ..< node.len:
        case node[i].kind
        of nkClassCtor: ctorMember = node[i]
        of nkClassField:
          if node[i][1].boolVal: staticFields.add(node[i])
          else: instanceFields.add(node[i])
        of nkClassMethod:
          if node[i][1].boolVal: staticMethods.add(node[i])
          else: instanceMethods.add(node[i])
        of nkClassAccessor:
          if node[i][1].boolVal: staticAccessors.add(node[i])
          else: instanceAccessors.add(node[i])
        of nkClassStaticBlock:
          staticBlocks.add(node[i])
        else: discard

      # Record the declaration position for super resolution, and
      # pre-declare the class binding (`nil` for now): member bodies
      # reference it (`new SameClass()`, statics) and compile before
      # the meta object exists. Assigned the real meta below.
      jsClassRegistry[jsClassKey(gen, clsName)] = (line, col)
      gen.compileStmt(jsMkLet(clsName, ast.newNil()), scriptLevel)

      let ctorName = base & "_ctor"
      let newName = base & "_new"

      # Bind `super`/private placeholders in member bodies (positions
      # validated per member kind; nested classes skipped).
      var sawSuper = false
      var dummy = false
      if ctorMember != nil:
        for s in ctorMember[1]:
          jsBindRefs(s, clsName, bindBaseName, true, false, sawSuper)
        if bindBaseName.len > 0 and not sawSuper and not baseIsNull:
          unsupported(node, "derived class constructor must call " &
            "`super()` in the vancode engine (run without --vancode " &
            "to use JavaScriptCore)")
      for m in instanceMethods:
        for s in m[3]:
          jsBindRefs(s, clsName, bindBaseName, false, false, dummy)
      for m in staticMethods:
        for s in m[3]:
          jsBindRefs(s, clsName, bindBaseName, false, true, dummy)
      for a in instanceAccessors:
        for s in a[5]:
          jsBindRefs(s, clsName, bindBaseName, false, false, dummy)
      for a in staticAccessors:
        for s in a[5]:
          jsBindRefs(s, clsName, bindBaseName, false, true, dummy)
      for f in instanceFields:
        if f[3].kind != nkEmpty:
          jsBindRefs(f[3], clsName, bindBaseName, false, false, dummy)
      for f in staticFields:
        if f[3].kind != nkEmpty:
          jsBindRefs(f[3], clsName, bindBaseName, false, true, dummy)
      for b in staticBlocks:
        for s in b[0]:
          jsBindRefs(s, clsName, bindBaseName, false, true, dummy)

      # Instance-field computed names evaluate at definition time,
      # not in the ctor: hoist yield-bearing ones into temps here
      # (enclosing proc) so generator suspension survives (R1b).
      for fi, f in instanceFields:
        if f[0].kind == nkBracket and f[0].len >= 1 and
            jsContainsYield(f[0][0]):
          let tmpName = base & "_fk" & $fi
          let fkSlot = gen.compileExpr(ast.newTree(nkInfix,
            ast.newIdent("="), ast.newIdent(tmpName), f[0][0]))
          gen.freeSlot(fkSlot)
          f[0][0] = ast.newIdent(tmpName)

      # Instance field initializers: `this.x = init` (private fields go
      # through the brand-checked setter with the raw name; the host
      # mangles it with the runtime `cid`). Field init expressions may
      # use `this`; they run inside the constructor proc below.
      var initStmts: seq[Node] = @[]
      for f in instanceFields:
        let isPriv = f[2].boolVal
        var initN = f[3]
        if initN.kind == nkEmpty: initN = ast.newNil()
        if isPriv:
          initStmts.add(jsMkCall("jsPrivSet", jsMkIdent("this"),
            ast.newIdent(clsName), ast.newStringLit(f[0].ident), initN))
        elif f[0].kind == nkBracket:
          initStmts.add(ast.newTree(nkInfix, ast.newIdent("="),
            ast.newTree(nkBracket, jsMkIdent("this"), f[0][0]),
            initN))
        else:
          initStmts.add(ast.newTree(nkInfix, ast.newIdent("="),
            ast.newTree(nkDot, jsMkIdent("this"),
              ast.newIdent(f[0].ident)),
            initN))

      var ctorFormal: Node = nil
      var ctorInner: seq[Node] = @[]
      if ctorMember != nil:
        ctorFormal = ctorMember[0]
        for s in ctorMember[1]: ctorInner.add(s)
      else:
        ctorFormal = ast.newTree(nkFormalParams, ast.newIdent("any"))

      # Fields initialize right after `super()` in derived classes,
      # right at the top otherwise (JS field-init order).
      var ctorBody = ast.newTree(nkBlock)
      if baseNode.kind == nkEmpty or baseIsNull:
        if baseIsNull and ctorMember == nil:
          # Default derived ctor forwards to `super(...)`; with a
          # null superclass that is a TypeError at construction.
          ctorBody.add(ast.newTree(nkThrow, ast.newTree(nkCall,
            ast.newIdent("TypeError"),
            ast.newStringLit("super constructor is not callable"))))
        else:
          for s in initStmts: ctorBody.add(s)
          for s in ctorInner: ctorBody.add(s)
          if baseIsNull:
            # Reached only by falling off the end (explicit
            # returns exit earlier): spec TDZ-`this` completion.
            ctorBody.add(ast.newTree(nkThrow, ast.newTree(nkCall,
              ast.newIdent("ReferenceError"),
              ast.newStringLit("this is not defined"))))
      else:
        var superIdx = -1
        for i, s in ctorInner:
          if s.kind in {nkJsSuperCtor, nkJsSuperCtorDyn}:
            superIdx = i
            break
        if superIdx < 0:
          # Default derived constructor: forward all arguments to
          # the base constructor through the dynamic host path
          # (genJsSuperCtorDyn packs `arguments` past the hidden
          # slots). The parser only allows this shape for default
          # ctors and requires explicit `super()` otherwise.
          var dynCall = ast.newTree(nkJsSuperCtorDyn,
            ast.newIdent(clsName), ast.newIdent("arguments"))
          ctorBody.add(dynCall)
        else:
          for i in 0 .. superIdx:
            ctorBody.add(ctorInner[i])
        for s in initStmts: ctorBody.add(s)
        if superIdx >= 0:
          for i in superIdx + 1 ..< ctorInner.len:
            ctorBody.add(ctorInner[i])

      gen.jsClassMemberProc(ctorFormal, ctorBody, ctorName, scriptLevel,
        isCtor = true)

      for i in 4 ..< node.len:
        let m = node[i]
        case m.kind
        of nkClassMethod:
          let mpn = jsMemberProcName(line, col, m[1].boolVal,
            jsMemberName(m, i))
          gen.jsClassMemberProc(m[2], m[3], mpn, scriptLevel,
            m.len > 5 and m[5].boolVal, m.len > 6 and m[6].boolVal)
          gen.jsClassMemberWrapper(m[2], mpn, mpn & "_w", scriptLevel,
            m.len > 6 and m[6].boolVal, m.len > 5 and m[5].boolVal,
            memberBody = m[3])
        of nkClassAccessor:
          let mpn = jsAccessorProcName(line, col, m[1].boolVal,
            jsMemberName(m, i), if m[3].boolVal: "g" else: "set")
          gen.jsClassMemberProc(m[4], m[5], mpn, scriptLevel)
          gen.jsClassMemberWrapper(m[4], mpn, mpn & "_w", scriptLevel,
            memberBody = m[5])
        else: discard

      # The runtime class object: a plain object, so every dynamic path
      # (`jsGetMethod`, `instanceof`, property reads) works on it with
      # no special value kinds. Static fields/methods/accessors are
      # own properties too (inherited ones resolve through the meta
      # prototype link installed by `jsLinkClass`).
      var methodsObj = ast.newTree(nkObjectStorage)
      for i in 4 ..< node.len:
        let m = node[i]
        if m.kind == nkClassMethod and not m[1].boolVal and
            m[0].kind != nkBracket:
          methodsObj.add(ast.newTree(nkColon, jsMethodEntryKey(m, cid),
            ast.newIdent(jsMemberProcName(line, col, false,
              jsMemberName(m, i)) & "_w")))
        elif m.kind == nkClassAccessor and not m[1].boolVal and
            m[0].kind != nkBracket:
          methodsObj.add(jsAccessorEntry(m,
            jsAccessorProcName(line, col, false, jsMemberName(m, i),
              if m[3].boolVal: "g" else: "set") & "_w", cid))
      var staticsObj = ast.newTree(nkObjectStorage)
      for i in 4 ..< node.len:
        let m = node[i]
        if m.kind == nkClassMethod and m[1].boolVal and
            m[0].kind != nkBracket:
          staticsObj.add(ast.newTree(nkColon, jsMethodEntryKey(m, cid),
            ast.newIdent(jsMemberProcName(line, col, true,
              jsMemberName(m, i)) & "_w")))
        elif m.kind == nkClassAccessor and m[1].boolVal and
            m[0].kind != nkBracket:
          staticsObj.add(jsAccessorEntry(m,
            jsAccessorProcName(line, col, true, jsMemberName(m, i),
              if m[3].boolVal: "g" else: "set") & "_w", cid))

      let meta = ast.newTree(nkObjectStorage)
      meta.add(ast.newTree(nkColon, ast.newIdent("name"),
        ast.newStringLit(metaNameStr)))
      meta.add(ast.newTree(nkColon, ast.newIdent("cid"),
        ast.newIntLit(cid)))
      meta.add(ast.newTree(nkColon, ast.newIdent("base"),
        if baseNode.kind == nkEmpty: ast.newNil() else: baseNode))
      meta.add(ast.newTree(nkColon, ast.newIdent("ctor"),
        ast.newIdent(ctorName)))
      meta.add(ast.newTree(nkColon, ast.newIdent("__new"),
        ast.newIdent(newName)))
      meta.add(ast.newTree(nkColon, ast.newIdent("methods"), methodsObj))
      meta.add(ast.newTree(nkColon, ast.newIdent("statics"), staticsObj))
      for i in 4 ..< node.len:
        let m = node[i]
        if m.kind == nkClassField and m[1].boolVal and
            m[0].kind != nkBracket:
          let fname = m[0].ident
          var initN = m[3]
          if initN.kind == nkEmpty: initN = ast.newNil()
          meta.add(ast.newTree(nkColon,
            if m[2].boolVal:
              ast.newStringLit("__priv" & $cid & "_" & fname)
            else:
              ast.newIdent(fname), initN))
        elif m.kind == nkClassMethod and m[1].boolVal and
            m[0].kind != nkBracket:
          meta.add(ast.newTree(nkColon, jsMethodEntryKey(m, cid),
            ast.newIdent(jsMemberProcName(line, col, true,
              jsMemberName(m, i)) & "_w")))
        elif m.kind == nkClassAccessor and m[1].boolVal and
            m[0].kind != nkBracket:
          meta.add(jsAccessorEntry(m,
            jsAccessorProcName(line, col, true, jsMemberName(m, i),
              if m[3].boolVal: "g" else: "set") & "_w", cid))

      # `new` target, compiled before the meta object so the runtime
      # class object captures the maker proc value. Allocates, runs
      # fields+ctor, honors constructor object returns (JS
      # [[Construct]]), else yields the instance.
      var newFormal = ast.newTree(nkFormalParams, ast.newIdent("any"))
      for i in 1 ..< ctorFormal.len:
        newFormal.add(ctorFormal[i])
      var newBody = ast.newTree(nkBlock)
      newBody.add(jsMkLet("__inst",
        jsMkCall("jsAllocClass", ast.newIdent(clsName))))
      var ctorCall: Node
      if memberHasRestPack(ctorBody) or ctorMember == nil or
          memberUsesArguments(ctorBody):
        # Rest tail: forward every argument through the apply
        # wrapper (declared-slot forwarding truncates). The packed
        # array prepends the instance for the ctor's hidden slot.
        let packedAll = ast.newTree(nkPatOp, ast.newIdent("arrConcat"),
          ast.newTree(nkArray, ast.newIdent("__inst"),
            ast.newIdent(clsName)),
          ast.newTree(nkCall, ast.newIdent("__sysPackRest"),
            ast.newIdent("arguments"), ast.newIntLit(0)))
        let wrap = ast.newTree(nkCall, ast.newIdent("jsGetMethod"),
          ast.newIdent(ctorName), ast.newStringLit("apply"))
        ctorCall = ast.newTree(nkCall, wrap, ast.newIdent("__inst"),
          packedAll)
      else:
        ctorCall = ast.newTree(nkCall, ast.newIdent(ctorName))
        ctorCall.add(ast.newIdent("__inst"))
        ctorCall.add(ast.newIdent(clsName))
        for i in 1 ..< ctorFormal.len:
          ctorCall.add(jsMkIdent(ctorFormal[i][0].ident))
      newBody.add(jsMkLet("__r", ctorCall))
      let objRet = ast.newTree(nkInfix, ast.newIdent("and"),
        ast.newTree(nkDynOp, ast.newIdent("!="),
          jsMkIdent("__r"), ast.newNil()),
        ast.newTree(nkInfix, ast.newIdent("or"),
          ast.newTree(nkDynOp, ast.newIdent("=="),
            ast.newTree(nkDynOp, ast.newIdent("typeof"), jsMkIdent("__r")),
            ast.newStringLit("object")),
          ast.newTree(nkDynOp, ast.newIdent("=="),
            ast.newTree(nkDynOp, ast.newIdent("typeof"), jsMkIdent("__r")),
            ast.newStringLit("function"))))
      newBody.add(ast.newTree(nkIf, objRet,
        ast.newTree(nkBlock, ast.newTree(nkReturn, jsMkIdent("__r")))))
      newBody.add(ast.newTree(nkReturn, jsMkIdent("__inst")))
      let newProc = ast.newTree(nkProc, ast.newIdent(newName),
        ast.newEmpty(), newFormal, newBody)
      gen.preRegisterProc(newProc, scriptLevel)
      gen.compileStmt(newProc, scriptLevel)

      # Runtime binding: the meta literal lands in a temp first so
      # computed members can install onto it (their key expressions
      # evaluate here, in declaration order; interleaving with
      # static field initializers above deviates from JS order).
      # Then the pre-declared name gets the real meta object (all
      # member procs exist by now, so the meta captures proc values
      # rather than `any` defaults), prototype links are installed
      # for inherited methods/statics, and static blocks run.
      let metaTmp = base & "_meta"
      gen.compileStmt(jsMkLet(metaTmp, meta), scriptLevel)
      for i in 4 ..< node.len:
        let m = node[i]
        if m.kind == nkClassMethod and m[0].kind == nkBracket:
          let mpn = jsMemberProcName(line, col, m[1].boolVal,
            jsMemberName(m, i)) & "_w"
          let holder = if m[1].boolVal: "statics" else: "methods"
          let s1 = gen.compileExpr(ast.newTree(nkInfix,
            ast.newIdent("="),
            ast.newTree(nkBracket,
              ast.newTree(nkDot, jsMkIdent(metaTmp),
                ast.newIdent(holder)), m[0][0]),
            ast.newIdent(mpn)))
          gen.freeSlot(s1)
          if m[1].boolVal:
            let s2 = gen.compileExpr(ast.newTree(nkInfix,
              ast.newIdent("="),
              ast.newTree(nkBracket, jsMkIdent(metaTmp), m[0][0]),
              ast.newIdent(mpn)))
            gen.freeSlot(s2)
        elif m.kind == nkClassAccessor and m[0].kind == nkBracket:
          let mpn = jsAccessorProcName(line, col, m[1].boolVal,
            jsMemberName(m, i), if m[3].boolVal: "g" else: "set") & "_w"
          let holder = if m[1].boolVal: "statics" else: "methods"
          let s1 = gen.compileExpr(ast.newTree(nkObjDefineAccessor,
            ast.newTree(nkDot, jsMkIdent(metaTmp), ast.newIdent(holder)),
            m[0][0],
            if m[3].boolVal: ast.newIdent(mpn) else: ast.newEmpty(),
            if m[3].boolVal: ast.newEmpty() else: ast.newIdent(mpn)))
          gen.freeSlot(s1)
          if m[1].boolVal:
            let s2 = gen.compileExpr(ast.newTree(nkObjDefineAccessor,
              jsMkIdent(metaTmp), m[0][0],
              if m[3].boolVal: ast.newIdent(mpn) else: ast.newEmpty(),
              if m[3].boolVal: ast.newEmpty() else: ast.newIdent(mpn)))
            gen.freeSlot(s2)
        elif m.kind == nkClassField and m[1].boolVal and
            m[0].kind == nkBracket:
          var initN = m[3]
          if initN.kind == nkEmpty: initN = ast.newNil()
          let s1 = gen.compileExpr(ast.newTree(nkInfix,
            ast.newIdent("="),
            ast.newTree(nkBracket, jsMkIdent(metaTmp), m[0][0]),
            initN))
          gen.freeSlot(s1)
      let assignSlot = gen.compileExpr(ast.newTree(nkInfix,
        ast.newIdent("="), ast.newIdent(clsName), jsMkIdent(metaTmp)))
      gen.freeSlot(assignSlot)
      let linkSlot = gen.compileExpr(
        jsMkCall("jsLinkClass", ast.newIdent(clsName)))
      gen.freeSlot(linkSlot)
      for blk in staticBlocks:
        var scoped = ast.newTree(nkBlock)
        scoped.add(ast.newTree(nkConst, ast.newTree(nkBlock,
          ast.newTree(nkIdentDefs, ast.newIdent("this"),
            ast.newEmpty(), ast.newIdent(clsName)))))
        for s in blk[0]:
          scoped.add(s)
        gen.compileStmt(scoped, scriptLevel)

    proc jsSuperBaseName(node: Node): string =
      ## Base ident of a `super` node, or a loud error when the parser
      ## placeholder was never bound (outside any class body).
      if node.len == 0 or node[0].kind != nkIdent:
        unsupported(node, "'super' is only valid inside a class in " &
          "the vancode engine (run without --vancode to use JavaScriptCore)")
        return ""
      node[0].ident

    proc emitSuperCall(gen: VanCodeCodeGen, node: Node, calleeName: string,
        firstArgIsThis: bool, argStart: int,
        ntIdent: string = ""): int =
      ## Shared call emission for super ctor/method: load `this`,
      ## pack [this, args...] (or plain args), call by proc name.
      ## Ctor calls pass ntIdent (`__newTarget`, forwarded from the
      ## current ctor activation) to fill the base ctor's hidden
      ## `__newTarget` slot.
      let argBase = gen.allocBlock(node.len + 1)
      var argc = 0
      if firstArgIsThis:
        let thisSlot = gen.compileExpr(ast.newIdent("this"))
        gen.emit(opMove, int32(argBase), int32(thisSlot), -1)
        gen.freeSlot(thisSlot)
        argc = 1
      if ntIdent.len > 0:
        let ntSlot = gen.compileExpr(ast.newIdent(ntIdent))
        gen.emit(opMove, int32(argBase + argc), int32(ntSlot), -1)
        gen.freeSlot(ntSlot)
        inc argc
      for i in argStart ..< node.len:
        let aSlot = gen.compileExpr(node[i])
        gen.emit(opMove, int32(argBase + argc), int32(aSlot), -1)
        gen.freeSlot(aSlot)
        inc argc
      let callee = gen.compileExpr(ast.newIdent(calleeName))
      result = gen.allocSlot()
      gen.emit(opCall, int32(result), int32(callee), int32(argBase),
        int64(argc), flags = instrFlagIsCall)
      gen.freeBlock(argBase, argc)
      gen.freeSlot(callee)

    proc spreadPackedArg(node: Node, idx: int): Node =
      ## Spread argument packing marker (`nkPatOp "argsSpread"`,
      ## parser-emitted): the single child at idx holds the
      ## pre-folded argument array. Nil for ordinary fixed-arity
      ## children.
      if idx < node.len and node[idx].kind == nkPatOp and
          node[idx].len >= 2 and node[idx][0].kind == nkIdent and
          node[idx][0].ident == "argsSpread":
        result = node[idx][1]

    proc genJsSuperCtor(gen: VanCodeCodeGen, node: Node) =
      ## `super(args...)`: direct base-constructor call with `this`.
      let baseName = jsSuperBaseName(node)
      let (line, col, ok) = jsClassOf(gen, baseName)
      if not ok:
        # Base ident does not name a declared class (mixin parameter,
        # namespace member): dynamic dispatch through the meta value
        # the ident evaluates to.
        var packed = ast.newTree(nkArray)
        for i in 1 ..< node.len:
          packed.add(node[i])
        let dynSlot = gen.jsHostCall("__jsSuperCtorCall",
          @[node[0], jsMkIdent("__newTarget"), jsMkIdent("this"),
            packed])
        gen.freeSlot(dynSlot)
        return
      let dst = gen.emitSuperCall(node,
        jsClassBase(line, col) & "_ctor", true, 1, "__newTarget")
      gen.freeSlot(dst)

    proc genJsSuperMethod(gen: VanCodeCodeGen, node: Node): int =
      ## `super.m(args...)`: direct base-instance-method call with `this`.
      let baseName = jsSuperBaseName(node)
      let (line, col, ok) = jsClassOf(gen, baseName)
      if not ok:
        # Unresolved base ident: dynamic dispatch (see genJsSuperCtor).
        var packed = ast.newTree(nkArray)
        for i in 2 ..< node.len:
          packed.add(node[i])
        result = gen.jsHostCall("__jsSuperCall",
          @[node[0], ast.newStringLit(node[1].ident), jsMkIdent("this"),
            packed])
        return
      result = gen.emitSuperCall(node,
        jsClassBase(line, col) & "_m_" & node[1].ident, true, 2)

    proc jsSuperKeyArg(node: Node): Node =
      ## Runtime key expression for a dynamic super node (child 1):
      ## plain names become string literals, brackets unwrap.
      if node[1].kind == nkBracket: node[1][0]
      else: ast.newStringLit(node[1].ident)

    proc jsSuperBaseArg(node: Node): Node =
      ## Base-meta expression for dynamic super dispatch: the filled
      ## class binding's `base` field (host procs take the base meta
      ## directly; unresolved plain idents pass their value instead).
      ast.newTree(nkDot, node[0], ast.newIdent("base"))

    proc genJsSuperGet(gen: VanCodeCodeGen, node: Node): int =
      ## `super.m` / `super[k]` read: host lookup on the base meta
      ## (accessor-aware, receiver-threaded).
      result = gen.jsHostCall("__jsSuperGet",
        @[jsSuperBaseArg(node), jsSuperKeyArg(node), jsMkIdent("this")])

    proc genJsSuperMethodDyn(gen: VanCodeCodeGen, node: Node): int =
      ## `super[k](args...)` / expression-base `super.m(args...)`:
      ## host lookup + call with packed arguments.
      var packed = spreadPackedArg(node, 2)
      if packed == nil:
        packed = ast.newTree(nkArray)
        for i in 2 ..< node.len:
          packed.add(node[i])
      result = gen.jsHostCall("__jsSuperCall",
        @[jsSuperBaseArg(node), jsSuperKeyArg(node), jsMkIdent("this"),
          packed])

    proc genJsSuperHomeGet(gen: VanCodeCodeGen, node: Node): int =
      ## Object-literal `super.m` / `super[k]` read: the home object
      ## itself (not its `.base`) goes to the host lookup, which
      ## starts at the home object's prototype.
      result = gen.jsHostCall("__jsSuperGet",
        @[node[0], jsSuperKeyArg(node), jsMkIdent("this")])

    proc genJsSuperHomeMethod(gen: VanCodeCodeGen, node: Node): int =
      ## Object-literal `super.m(args...)` / `super[k](args...)`:
      ## host lookup from the home prototype + call with receiver.
      var packed = spreadPackedArg(node, 2)
      if packed == nil:
        packed = ast.newTree(nkArray)
        for i in 2 ..< node.len:
          packed.add(node[i])
      result = gen.jsHostCall("__jsSuperCall",
        @[node[0], jsSuperKeyArg(node), jsMkIdent("this"), packed])

    proc genJsSuperCtorDyn(gen: VanCodeCodeGen, node: Node) =
      ## Derived `super(args...)` with an expression base (or the
      ## synthesized forwarding call): host call into the base
      ## meta's constructor proc. The synthesized default-constructor
      ## call carries a lone `arguments` child: forward the actual
      ## arguments past the hidden `__this` slot.
      var packed: Node
      let spCtor = spreadPackedArg(node, 1)
      if spCtor != nil:
        packed = spCtor
      elif node.len == 2 and node[1].kind == nkIdent and
          node[1].ident == "arguments":
        packed = ast.newTree(nkCall, ast.newIdent("__sysPackRest"),
          node[1], ast.newIntLit(2))
      else:
        packed = ast.newTree(nkArray)
        for i in 1 ..< node.len:
          packed.add(node[i])
      let slot = gen.jsHostCall("__jsSuperCtorCall",
        @[jsSuperBaseArg(node), jsMkIdent("__newTarget"),
          jsMkIdent("this"), packed])
      gen.freeSlot(slot)

    proc jsExprGuard*(gen: VanCodeCodeGen, node: Node):
        tuple[handled: bool, slot: int] =
      if node.kind == nkInfix and node.len >= 3 and
          node[0].kind == nkIdent and node[0].ident == "=" and
          node[1].kind == nkIdent and
          gen.jsIsConstTarget(node[1].ident):
        # Assignment to a `const` binding: the RHS evaluates first
        # (valueslot discarded), then the store throws. Compound and
        # logical assignments reach here too (parser desugars to `=`).
        let slot = gen.compileExpr(node[2])
        gen.freeSlot(slot)
        return (true, gen.jsThrowConstAssign(node[1].ln, node[1].col))
      if node.kind == nkWhile:
        # Statement loops in expression position (generator yield*
        # delegation desugar): compile as a statement, yield undefined.
        gen.compileStmt(node, false)
        let dst = gen.allocSlot()
        gen.emitLoadConst(dst, undefinedValue())
        return (true, dst)
      if node.kind == nkIdent and node.ident == "undefined":
        let dst = gen.allocSlot()
        gen.emitLoadConst(dst, undefinedValue())
        return (true, dst)
      if node.kind == nkIdent and node.ident == "arguments":
        let dst = gen.allocSlot()
        gen.emit(jsOpArguments, int32(dst), -1, -1)
        return (true, dst)
      if node.kind == nkIdent and node.ident == "new.target":
        # Ctor procs carry the derived-class meta in a hidden
        # `__newTarget` formal (identity through maker/super);
        # plain functions read the entry callee (`ckEntryCallee`,
        # populated only for `new` invocations, undefined otherwise).
        if gen.env.hasKey("__newTarget"):
          return (true, gen.compileExpr(ast.newIdent("__newTarget")))
        let dst = gen.allocSlot()
        gen.emit(opCustom, int32(dst), -1, -1, 0,
          gen.internName("new.target"))
        return (true, dst)
      if node.kind == nkIdent and node.ident == "this" and
          not gen.env.hasKey("this"):
        let dst = gen.allocSlot()
        gen.emit(opCustom, int32(dst), -1, -1, 0,
          gen.internName("this"))
        return (true, dst)
      if node.kind == nkJsNew and node.len >= 1:
        # Plain constructor functions: host `__jsNew` builds the
        # instance (prototype-shaped), calls with this=instance and
        # applies the return-override rule. User classes stay on the
        # deferred path (their callee ident is undeclared here and
        # the host proc rejects it loudly as not-a-constructor).
        let spNew = spreadPackedArg(node, 1)
        if spNew != nil and node.len == 2:
          return (true, gen.jsHostCall("__jsNewArgs",
            @[node[0], spNew]))
        var argNodes: seq[Node] = @[node[0]]
        for i in 1 ..< node.len:
          argNodes.add(node[i])
        return (true, gen.jsHostCall("__jsNew", argNodes))
      if node.kind == nkInfix and node.len >= 3 and
          node[0].kind == nkIdent and node[0].ident == "=" and
          node[1].kind in {nkJsSuperGet, nkJsSuperHomeGet}:
        # `super.m = v` / `super[k] = v`: host setter dispatch
        # (valueslot is the assigned value, like JS assignment).
        let target = node[1]
        let baseArg = if target.kind == nkJsSuperHomeGet: target[0]
          else: jsSuperBaseArg(target)
        return (true, gen.jsHostCall("__jsSuperSet",
          @[baseArg, jsSuperKeyArg(target), jsMkIdent("this"), node[2]]))
      if node.kind == nkJsSuperGet and node.len >= 2:
        return (true, gen.genJsSuperGet(node))
      if node.kind == nkJsSuperMethodDyn and node.len >= 2:
        return (true, gen.genJsSuperMethodDyn(node))
      if node.kind == nkJsSuperHomeGet and node.len >= 2:
        return (true, gen.genJsSuperHomeGet(node))
      if node.kind == nkJsSuperHomeMethod and node.len >= 2:
        return (true, gen.genJsSuperHomeMethod(node))
      if node.kind == nkJsSuperMethod and node.len >= 2:
        return (true, gen.genJsSuperMethod(node))
      if node.kind == nkAwait and node.len >= 1:
        let operandSlot = gen.compileExpr(node[0])
        let dst = gen.allocSlot()
        gen.emit(jsOpAwait, int32(dst), int32(operandSlot), -1)
        gen.freeSlot(operandSlot)
        return (true, dst)
      if node.kind == nkYield and node.len >= 1:
        let operandSlot = gen.compileExpr(node[0])
        let dst = gen.allocSlot()
        gen.emit(jsOpYield, int32(dst), int32(operandSlot), -1)
        gen.freeSlot(operandSlot)
        return (true, dst)
      if node.kind == nkPatOp and node.len >= 1 and
          node[0].kind == nkIdent:
        var argNodes: seq[Node] = @[]
        for i in 1 ..< node.len:
          argNodes.add(node[i])
        return (true, gen.jsHostCall(node[0].ident, argNodes))
      if node.kind in {nkJsCallInd, nkJsCallIndOwn, nkJsCallIndPriv}:
        return gen.jsCallGuard(node)
      (false, -1)

  extendCaseStmt "vancodeBinaryGuard":
    case true
    of true:
      let g = gen.jsBinaryGuard(op, left, right)
      if g.handled:
        handled = true
        result = g.slot

  extendCaseStmt "vancodeUnaryGuard":
    case true
    of true:
      let g = gen.jsUnaryGuard(op, operand)
      if g.handled:
        handled = true
        result = g.slot

  extendCaseStmt "vancodePostfixGuard":
    case true
    of true:
      let g = gen.jsPostfixGuard(node[0].ident, node[1])
      if g.handled:
        handled = true
        result = g.slot

  extendCaseStmt "vancodeCallGuard":
    case true
    of true:
      let g = gen.jsCallGuard(node)
      if g.handled:
        handled = true
        result = g.slot

  extendCaseStmt "vancodeExprGuard":
    case true
    of true:
      let g = gen.jsExprGuard(node)
      if g.handled:
        handled = true
        result = g.slot

  extendCaseStmt "vancodeStmtGuard":
    case true
    of true:
      if node.kind == nkYield:
        let slot = gen.compileExpr(node)
        gen.freeSlot(slot)
        handled = true
      if node.kind == nkClassDef:
        gen.genClassDef(node, scriptLevel)
        handled = true
      if node.kind == nkJsSuperCtor:
        gen.genJsSuperCtor(node)
        handled = true
      if node.kind == nkJsSuperCtorDyn:
        gen.genJsSuperCtorDyn(node)
        handled = true
      if node.kind == nkJsNew:
        # Bare `new F(...)` statement: evaluate via the expr guard,
        # discard the instance.
        let slot = gen.compileExpr(node)
        gen.freeSlot(slot)
        handled = true
