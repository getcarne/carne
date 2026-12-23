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
    nkClassDef
      # [nameIdent, baseIdent|empty, lineInt, colInt, member...]
    nkClassCtor
      # [formalParams, body]
    nkClassMethod
      # [nameIdent, staticBool, formalParams, body]
    nkClassField
      # [nameIdent, staticBool, privateBool, init|empty]
    nkJsNew
      # [calleeIdent, args...]
    nkJsSuperCtor
      # [baseIdent|empty, args...]
    nkJsSuperMethod
      # [baseIdent|empty, nameIdent, args...]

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
      jsOpThis* = OpcodeId(2014)
        ## Reads the current call's `this` value (plain functions;
        ## class-lowered `this` consts win via the env check).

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

    proc jsBinaryGuard*(gen: VanCodeCodeGen, op: string,
        left, right: Node): tuple[handled: bool, slot: int] =
      case op
      of "**": result = gen.jsEmitBinary(jsOpPow, left, right)
      of "===": result = gen.jsEmitBinary(opEq, left, right)
      of "!==": result = gen.jsEmitBinary(jsOpStrictNe, left, right)
      of "==": result = gen.jsEmitBinary(jsOpLooseEq, left, right)
      of "!=": result = gen.jsEmitBinary(jsOpLooseNe, left, right)
      else: result = (false, -1)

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
        of "!", "not": jsOpNot
        of "-": jsOpNeg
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
          "jsGetMethod", "jsInstanceof", "objKeys", "len",
          "processArgv", "processExit", "processEnv"]:
        var argNodes: seq[Node] = @[]
        for i in 1 ..< node.len:
          argNodes.add(node[i])
        return (true, gen.jsHostCall(node[0].ident, argNodes))
      (false, -1)

    proc jsExprGuard*(gen: VanCodeCodeGen, node: Node):
        tuple[handled: bool, slot: int] =
      if node.kind == nkIdent and node.ident == "undefined":
        let dst = gen.allocSlot()
        gen.emitLoadConst(dst, undefinedValue())
        return (true, dst)
      if node.kind == nkIdent and node.ident == "arguments":
        let dst = gen.allocSlot()
        gen.emit(jsOpArguments, int32(dst), -1, -1)
        return (true, dst)
      if node.kind == nkIdent and node.ident == "this" and
          not gen.env.hasKey("this"):
        let dst = gen.allocSlot()
        gen.emit(jsOpThis, int32(dst), -1, -1)
        return (true, dst)
      if node.kind == nkJsNew and node.len >= 1:
        # Plain constructor functions: host `__jsNew` builds the
        # instance (prototype-shaped), calls with this=instance and
        # applies the return-override rule. User classes stay on the
        # deferred path (their callee ident is undeclared here and
        # the host proc rejects it loudly as not-a-constructor).
        var argNodes: seq[Node] = @[node[0]]
        for i in 1 ..< node.len:
          argNodes.add(node[i])
        return (true, gen.jsHostCall("__jsNew", argNodes))
      if node.kind == nkAwait and node.len >= 1:
        let operandSlot = gen.compileExpr(node[0])
        let dst = gen.allocSlot()
        gen.emit(jsOpAwait, int32(dst), int32(operandSlot), -1)
        gen.freeSlot(operandSlot)
        return (true, dst)
      if node.kind == nkPatOp and node.len >= 1 and
          node[0].kind == nkIdent:
        var argNodes: seq[Node] = @[]
        for i in 1 ..< node.len:
          argNodes.add(node[i])
        return (true, gen.jsHostCall(node[0].ident, argNodes))
      if node.kind in {nkJsCallInd, nkJsCallIndOwn}:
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
      if node.kind == nkJsNew:
        # Bare `new F(...)` statement: evaluate via the expr guard,
        # discard the instance.
        let slot = gen.compileExpr(node)
        gen.freeSlot(slot)
        handled = true
