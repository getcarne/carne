# Carne native JS: macro-based VanCode additions (wires).
#
# Mirrors dfkup `src/lang/transformers.nim` and tim's transformers:
# Carne extends VanCode at compile time through Voodoo macros.
# Everything here is JS machinery VanCode does not implement on its
# own. VanCode owns the mechanism (`opcCallI`, `ttyClass`,
# handler stacks); Carne owns the JS semantics built on top.
#
# Import order is load-bearing: `extendEnum` must run before
# `vancode/interpreter/ast` is analyzed, so every module that pulls
# VanCode must import this module FIRST (like dfkup.nim imports
# `./lang/transformers` before `pkg/vancode/...`). This module itself
# imports no VanCode for exactly that reason.
#
# The split: the parser emits the *entire* declaration as AST
# (`nkClassDef` with constructor/method/field members, `nkJsNew`,
# `nkJsSuper*`); codegen lowers every one of them to bytecode. No
# parser-side class tables.
#
# Wires:
# - `nkJsCallInd` [callee, args...] -> `opcCallI` (indirect calls; the
#   VM implements the opcode but codegen never emits it).
# - `nkClassDef` [name, base|empty, line, col, member...] -> method/
#   ctor/new procs, the runtime class object (plain object: name/cid/
#   base/ctor/methods/statics), `const this` bindings, and a `ttyClass`
#   type. The brand (line, col) is the class-name source position, so
#   member proc names are unique without parser state.
# - `nkJsNew` [callee, args...] -> direct call to the lowered
#   `__cls<L>_<C>_new` proc (allocation + ctor + field initializers).
# - `nkJsSuperCtor` [base|empty, args...] / `nkJsSuperMethod`
#   [base|empty, name, args...] -> direct base-class calls, `this`
#   prepended. Empty bases (outside any class) are loud errors here.

import pkg/voodoo/extensibles

when defined(features.vancode.registerVm):
  const
    CodegenModule* = "vancode/interpreter/register/codegen.nim"
else:
  const
    CodegenModule* = "vancode/interpreter/stack/codegen.nim"

block extendVancodeForJs:
  extendEnum NodeKind:
    nkJsCallInd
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

  extendCaseStmt "codeGenExpr":
    case node.kind
    of nkJsCallInd:
      # `callee(args...)` where the callee evaluates to a proc value
      # (method looked up at runtime, first-class functions).
      # Stack protocol matches the VM's `opcCallI`: the proc value sits
      # below its args (`procBase = len - argc - 1`), and the call drops
      # the proc slot. Register protocol matches `opcRCallI`: callee
      # and args evaluate into registers, args compact into a
      # contiguous block, the call writes the result register. The
      # static type is unknowable (dynamic dispatch), so `any`, like
      # the gradual indirect-call fallback in `genCall`.
      if node.len == 0:
        node.error("indirect call needs a callee")
      when defined(features.vancode.registerVm):
        discard gen.genExpr(node[0])
        let calReg = gen.exprReg
        let calTemp = gen.exprKind == erkTemp
        gen.clearExpr()
        var callRegs: seq[int]
        var callTemps: seq[bool]
        for i in 1 ..< node.len:
          discard gen.genExpr(node[i])
          callRegs.add(gen.exprReg)
          callTemps.add(gen.exprKind == erkTemp)
          gen.clearExpr()
        let argBase = gen.allocBlockTop(callRegs.len)
        for i in 0 ..< callRegs.len:
          gen.emitMove(argBase + i, callRegs[i])
          if callTemps[i]:
            gen.freeTemp(callRegs[i])
        let dst = gen.allocTemp()
        gen.chunk.emit(opcRCallI)
        gen.chunk.emit(dst.uint16)
        gen.chunk.emit(calReg.uint16)
        gen.chunk.emit(argBase.uint16)
        gen.chunk.emit(callRegs.len.uint8)
        for i in 0 ..< callRegs.len:
          gen.freeTemp(argBase + i)
        if calTemp:
          gen.freeTemp(calReg)
        gen.setExpr(dst, erkTemp)
      else:
        discard gen.genExpr(node[0])
        for i in 1 ..< node.len:
          discard gen.genExpr(node[i])
        gen.chunk.emit(opcCallI)
        gen.chunk.emit((node.len - 1).uint8)
      result = gen.module.sym"any"
    of nkJsNew:
      result = gen.genJsNew(node)
    of nkJsSuperCtor:
      result = gen.genJsSuperCtor(node)
    of nkJsSuperMethod:
      result = gen.genJsSuperMethod(node)

  extendCaseStmt "codeGenStmt":
    case node.kind
    of nkClassDef:
      discard gen.genClassDef(node)

  # Admit the core dynamic opcodes to the pure-Nim method compiler
  # (their arms live in VanCode, bridge-backed for GetDyn/SetDyn).
  # Other backends keep bailing on procs that contain them.
  when not defined(features.vancode.registerVm):
    extendCaseStmt "jitAllow":
      case oc
      of opcDynOp, opcPatOp, opcGetDyn, opcSetDyn:
        result = true

  # Map Carne's legacy JS host spellings onto VanCode's generic
  # intrinsic bridges (the core keeps only operator spellings).
  # `jsAdd` uses jitFloatAdd (float-first lane semantics, as the
  # old core list had it); Math_* are the classlib impl names.
  extendCaseStmt "jitIntrinsicName":
    case name
    of "jsAdd", "jsadd": result = (cast[pointer](jitFloatAdd), skFloat)
    of "jsSub", "jssub": result = (cast[pointer](jitArithSub), skFloat)
    of "jsMul", "jsmul": result = (cast[pointer](jitArithMul), skFloat)
    of "jsDiv", "jsdiv": result = (cast[pointer](jitArithDiv), skFloat)
    of "jsMod", "jsmod": result = (cast[pointer](jitArithMod), skFloat)
    of "jsLt", "jslt": result = (cast[pointer](jitCmpLt), skBool)
    of "jsLe", "jsle": result = (cast[pointer](jitCmpLe), skBool)
    of "jsGt", "jsgt": result = (cast[pointer](jitCmpGt), skBool)
    of "jsGe", "jsge": result = (cast[pointer](jitCmpGe), skBool)
    of "jsEq", "jseq": result = (cast[pointer](jitCmpEq), skBool)
    of "jsNe", "jsne": result = (cast[pointer](jitCmpNe), skBool)
    of "jsNeg", "jsneg": result = (cast[pointer](jitNegNum), skFloat)
    of "Math_floor": result = (cast[pointer](jitMathFloor), skFloat)
    of "Math_ceil": result = (cast[pointer](jitMathCeil), skFloat)
    of "Math_trunc": result = (cast[pointer](jitMathTrunc), skFloat)
    of "Math_abs": result = (cast[pointer](jitMathAbs), skFloat)
    of "Math_sqrt": result = (cast[pointer](jitMathSqrt), skFloat)
    of "strCharCodeAt", "strcharcodeat": result = (cast[pointer](jitStrCharCodeAt), skUnknown) # skUnknown: NaN bits OOB / tagged nil (core table)

  # `genTypeDef` only knows `nkObject`; class types are registered by
  # `genClassDef` itself (it also emits the runtime object), so this
  # anchor only needs the statement hook above.

  injectCodeHandler "CodeGenForwardDecl":
    proc genClassDef*(node: Node): Sym {.codegen.}
    proc genJsNew*(node: Node): Sym {.codegen.}
    proc genJsSuperCtor*(node: Node): Sym {.codegen.}
    proc genJsSuperMethod*(node: Node): Sym {.codegen.}

  extendModule CodegenModule:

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

    proc jsMemberProcName(line, col: int64, isStatic: bool,
        name: string): string =
      "__cls" & $line & "_" & $col &
        (if isStatic: "_s_" else: "_m_") & name

    proc jsClassBase(line, col: int64): string =
      ## Shared `__cls<L>_<C>` prefix for one class declaration.
      "__cls" & $line & "_" & $col

    proc jsCid(line, col: int64): int64 =
      ## Runtime brand id packed from the class-name source position
      ## (unique per declaration, no parser state).
      line * 1_000_000 + col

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
          body.error("`super()` is only valid in a constructor in the " &
            "native engine (run without --native to use JavaScriptCore)")
        if baseName.len == 0:
          body.error("'super' is only valid in a derived class in the " &
            "native engine (run without --native to use JavaScriptCore)")
        body[0] = ast.newIdent(baseName)
        sawSuper = true
      of nkJsSuperMethod:
        if body.len < 2 or body[0].kind != nkEmpty or
            body[1].kind != nkIdent:
          return # already bound or malformed (leave for codegen)
        if inStatic:
          body.error("`super.` in static members is not supported in " &
            "the native engine (run without --native to use " &
            "JavaScriptCore)")
        if baseName.len == 0:
          body.error("'super' is only valid in a derived class in the " &
            "native engine (run without --native to use JavaScriptCore)")
        body[0] = ast.newIdent(baseName)
      of nkCall:
        if body.len == 4 and body[0].kind == nkIdent and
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

    proc jsClassMemberProc(params: Node, body: Node,
        procName: string): Sym {.codegen.} =
      ## Lower one class member to a proc: hidden `__this` first
      ## parameter, then the member's own params, and a `const this`
      ## binding at the top of the body (the special const declared in
      ## class scope; arrows inherit it, nested functions do not see
      ## it because the parser rebinds them).
      var formal = ast.newTree(nkFormalParams, ast.newIdent("any"))
      formal.add(ast.newTree(nkIdentDefs, ast.newIdent("__this"),
        ast.newIdent("any"), ast.newEmpty()))
      for i in 1 ..< params.len:
        formal.add(params[i])
      var blk = ast.newTree(nkBlock)
      blk.add(ast.newTree(nkConst, ast.newTree(nkBlock,
        ast.newTree(nkIdentDefs, ast.newIdent("this"), ast.newEmpty(),
          ast.newIdent("__this")))))
      for s in body:
        blk.add(s)
      let procNode = ast.newTree(nkProc, ast.newIdent(procName),
        ast.newEmpty(), formal, blk)
      result = gen.genProc(procNode)

    proc genClassDef*(node: Node): Sym {.codegen.} =
      ## Lower `class Name [extends Base] { ... }` to bytecode:
      ##   __cls<cid>_ctor        constructor (fields + body, `this`)
      ##   __cls<cid>_m_<name>    instance methods
      ##   __cls<cid>_s_<name>    static methods
      ##   __cls<cid>_new         allocation + ctor + return handling
      ##   let Name = { ... }     the runtime class object
      ## and register Name as a `ttyClass` type whose impl is `node`
      ## (so `new`/`super`/statics resolve at codegen time).
      let nameNode = node[0]
      let baseNode = node[1]
      let line = node[2].intVal
      let col = node[3].intVal
      let clsName = nameNode.ident
      let baseName = if baseNode.kind == nkIdent: baseNode.ident else: ""
      let cid = jsCid(line, col)
      let base = jsClassBase(line, col)
      var ctorMember: Node = nil
      var instanceFields: seq[Node] = @[]
      var staticFields: seq[Node] = @[]
      var instanceMethods: seq[Node] = @[]
      var staticMethods: seq[Node] = @[]
      for i in 4 ..< node.len:
        case node[i].kind
        of nkClassCtor: ctorMember = node[i]
        of nkClassField:
          if node[i][1].boolVal: staticFields.add(node[i])
          else: instanceFields.add(node[i])
        of nkClassMethod:
          if node[i][1].boolVal: staticMethods.add(node[i])
          else: instanceMethods.add(node[i])
        else: discard

      # Register the class type first: member bodies compiled below
      # resolve `new`/`super` through it while they lower.
      let ty = newType(ttyClass, name = nameNode, impl = node,
        src = some(gen.chunk.file))
      gen.addSym(ty)

      # Pre-declare the class binding (`nil` for now): member bodies
      # reference it (`new SameClass()`, statics) and compile before
      # the meta object exists. Assigned the real meta below (gradual
      # mode allows the single rebinding; user rebinding stays a
      # documented deviation).
      gen.genStmt(jsMkLet(clsName, ast.newNil()))

      let ctorName = base & "_ctor"
      let newName = base & "_new"

      # Bind `super`/private placeholders in member bodies (positions
      # validated per member kind; nested classes skipped).
      var sawSuper = false
      var dummy = false
      if ctorMember != nil:
        for s in ctorMember[1]:
          jsBindRefs(s, clsName, baseName, true, false, sawSuper)
        if baseName.len > 0 and not sawSuper:
          node.error("derived class constructor must call `super()` " &
            "in the native engine (run without --native to use " &
            "JavaScriptCore)")
      for m in instanceMethods:
        for s in m[3]:
          jsBindRefs(s, clsName, baseName, false, false, dummy)
      for m in staticMethods:
        for s in m[3]:
          jsBindRefs(s, clsName, baseName, false, true, dummy)
      for f in instanceFields:
        if f[3].kind != nkEmpty:
          jsBindRefs(f[3], clsName, baseName, false, false, dummy)
      for f in staticFields:
        if f[3].kind != nkEmpty:
          jsBindRefs(f[3], clsName, baseName, false, true, dummy)

      # Instance field initializers: `this.x = init` (private fields go
      # through the brand-checked setter with the raw name; the host
      # mangles it with the runtime `cid`). Field init expressions may
      # use `this`; they run inside the constructor proc below.
      var initStmts: seq[Node] = @[]
      for f in instanceFields:
        let fname = f[0].ident
        let isPriv = f[2].boolVal
        var initN = f[3]
        if initN.kind == nkEmpty: initN = ast.newNil()
        if isPriv:
          initStmts.add(jsMkCall("jsPrivSet", jsMkIdent("this"),
            ast.newIdent(clsName), ast.newStringLit(fname), initN))
        else:
          # Public field init through the core store (`this` is the
          # fresh instance; `SetDyn` by name keeps expando shapes
          # working, like any other `o.k = v`).
          initStmts.add(ast.newTree(nkInfix, ast.newIdent("="),
            ast.newTree(nkDot, jsMkIdent("this"), ast.newIdent(fname)),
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
      if baseName.len == 0:
        for s in initStmts: ctorBody.add(s)
        for s in ctorInner: ctorBody.add(s)
      else:
        var superIdx = -1
        for i, s in ctorInner:
          if s.kind == nkJsSuperCtor:
            superIdx = i
            break
        if superIdx < 0:
          # No explicit constructor: call the base constructor with no
          # arguments (the parser only allows this for default ctors,
          # and requires explicit `super()` otherwise).
          ctorBody.add(ast.newTree(nkJsSuperCtor, ast.newIdent(baseName)))
        else:
          for i in 0 .. superIdx:
            ctorBody.add(ctorInner[i])
        for s in initStmts: ctorBody.add(s)
        if superIdx >= 0:
          for i in superIdx + 1 ..< ctorInner.len:
            ctorBody.add(ctorInner[i])

      discard gen.jsClassMemberProc(ctorFormal, ctorBody, ctorName)

      for m in instanceMethods:
        discard gen.jsClassMemberProc(m[2], m[3],
          jsMemberProcName(line, col, false, m[0].ident))
      for m in staticMethods:
        discard gen.jsClassMemberProc(m[2], m[3],
          jsMemberProcName(line, col, true, m[0].ident))

      # The runtime class object: a plain object, so every dynamic path
      # (`jsGetMethod`, `instanceof`, statics reads) works on it with
      # no special value kinds.
      var methodsObj = ast.newTree(nkObjectStorage)
      for m in instanceMethods:
        methodsObj.add(ast.newTree(nkColon, ast.newIdent(m[0].ident),
          ast.newIdent(jsMemberProcName(line, col, false, m[0].ident))))
      var staticsObj = ast.newTree(nkObjectStorage)
      for m in staticMethods:
        staticsObj.add(ast.newTree(nkColon, ast.newIdent(m[0].ident),
          ast.newIdent(jsMemberProcName(line, col, true, m[0].ident))))

      let meta = ast.newTree(nkObjectStorage)
      meta.add(ast.newTree(nkColon, ast.newIdent("name"),
        ast.newStringLit(clsName)))
      meta.add(ast.newTree(nkColon, ast.newIdent("cid"),
        ast.newIntLit(cid)))
      meta.add(ast.newTree(nkColon, ast.newIdent("base"),
        if baseNode.kind == nkIdent: ast.newIdent(baseName) else: ast.newNil()))
      meta.add(ast.newTree(nkColon, ast.newIdent("ctor"),
        ast.newIdent(ctorName)))
      meta.add(ast.newTree(nkColon, ast.newIdent("__new"),
        ast.newIdent(newName)))
      meta.add(ast.newTree(nkColon, ast.newIdent("methods"), methodsObj))
      meta.add(ast.newTree(nkColon, ast.newIdent("statics"), staticsObj))
      for f in staticFields:
        let fname = f[0].ident
        var initN = f[3]
        if initN.kind == nkEmpty: initN = ast.newNil()
        meta.add(ast.newTree(nkColon, ast.newIdent(fname), initN))

      # `new` target, compiled before the meta object so the runtime
      # class object captures the maker proc value (not the `any`
      # default of an undeclared name). Allocates, runs fields+ctor,
      # honors constructor object returns (JS [[Construct]]), else
      # yields the instance.
      var newFormal = ast.newTree(nkFormalParams, ast.newIdent("any"))
      for i in 1 ..< ctorFormal.len:
        newFormal.add(ctorFormal[i])
      var newBody = ast.newTree(nkBlock)
      newBody.add(jsMkLet("__inst",
        jsMkCall("jsAllocClass", ast.newIdent(clsName))))
      var ctorCall = ast.newTree(nkCall, ast.newIdent(ctorName))
      ctorCall.add(ast.newIdent("__inst"))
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
      discard gen.genProc(ast.newTree(nkProc, ast.newIdent(newName),
        ast.newEmpty(), newFormal, newBody))

      # Runtime binding: the pre-declared name gets the real meta
      # object (all member procs exist by now, so the meta captures
      # proc values rather than `any` defaults).
      gen.genStmt(ast.newTree(nkInfix, ast.newIdent("="),
        ast.newIdent(clsName), meta))
      result = ty

    proc jsClassOf(gen: CodeGen, nameIdent: Node): Sym =
      ## Resolve a class name to its registered `ttyClass` symbol.
      if nameIdent == nil or nameIdent.kind != nkIdent: return nil
      let ty = gen.typeLookup(gen.normName(nameIdent.ident))
      if ty != nil and ty.kind == skType and ty.tyKind == ttyClass and
          ty.impl != nil and ty.impl.kind == nkClassDef:
        return ty
      nil

    proc genJsNew*(node: Node): Sym {.codegen.} =
      let callee = node[0]
      if callee.kind != nkIdent:
        node.error("only `new F()` on plain names is supported in the " &
          "native engine (run without --native to use JavaScriptCore)")
      let ty = jsClassOf(gen, callee)
      if ty != nil:
        # Uniform runtime construction through the meta object (no
        # static maker reference, so member bodies and mutually
        # recursive classes resolve at runtime). Missing arguments are
        # padded with nil (like `undefined`); the arity comes from the
        # constructor declaration in the class impl.
        var arity = 0
        for i in 4 ..< ty.impl.len:
          if ty.impl[i].kind == nkClassCtor:
            arity = max(0, ty.impl[i][0].len - 1)
        var wire = ast.newTree(nkJsCallInd,
          ast.newTree(nkCall, ast.newIdent("jsGetMethod"),
            ast.newIdent(callee.ident), ast.newStringLit("__new")))
        for i in 1 ..< node.len:
          wire.add(node[i])
        for i in node.len - 1 ..< arity:
          wire.add(ast.newNil())
        return gen.genExpr(wire)
      # Not a user class: keep the factory-call semantics the parser had
      # (`new F(...)` was a plain call). Array/Object stay loud errors.
      if callee.ident in ["Array", "Object"]:
        node.error("`" & callee.ident & "` constructors are not supported " &
          "in the native engine (use array/object literals; run without " &
          "--native to use JavaScriptCore)")
      var call = ast.newTree(nkCall, ast.newIdent(callee.ident))
      for i in 1 ..< node.len: call.add(node[i])
      result = gen.call(call)

    proc jsSuperBase(node: Node): string =
      ## Base ident of a `super` node, or a loud error when the parser
      ## placeholder was never bound (outside any class body).
      if node.len == 0 or node[0].kind != nkIdent:
        node.error("'super' is only valid inside a class in the native " &
          "engine (run without --native to use JavaScriptCore)")
        return ""
      node[0].ident

    proc genJsSuperCtor*(node: Node): Sym {.codegen.} =
      ## `super(args...)`: direct base-constructor call with `this`.
      let baseName = jsSuperBase(node)
      let ty = jsClassOf(gen, ast.newIdent(baseName))
      if ty == nil:
        node.error("`super()` needs a user class base in the native engine " &
          "(run without --native to use JavaScriptCore)")
      let base = jsClassBase(ty.impl[2].intVal, ty.impl[3].intVal)
      let ctorSym = gen.funcLookup(base & "_ctor")
      if ctorSym == nil:
        node.error("base class constructor not found: " & baseName)
      var argTypes: seq[Sym] = @[]
      when defined(features.vancode.registerVm):
        # Register callProc reads already-evaluated argument
        # registers from pendingArgs (the stack backend reads its
        # operand stack); capture each genExpr result register
        # and clear it before evaluating the next argument,
        # mirroring nkJsCallInd.
        var callRegs: seq[int]
        var callTemps: seq[bool]
        argTypes.add(gen.genExpr(ast.newIdent("this")))
        callRegs.add(gen.exprReg)
        callTemps.add(gen.exprKind == erkTemp)
        gen.clearExpr()
        for i in 1 ..< node.len:
          argTypes.add(gen.genExpr(node[i]))
          callRegs.add(gen.exprReg)
          callTemps.add(gen.exprKind == erkTemp)
          gen.clearExpr()
        gen.pendingArgs = callRegs
        gen.pendingArgTemps = callTemps
      else:
        argTypes.add(gen.genExpr(ast.newIdent("this")))
        for i in 1 ..< node.len:
          argTypes.add(gen.genExpr(node[i]))
      result = gen.callProc(ctorSym, argTypes, node)

    proc genJsSuperMethod*(node: Node): Sym {.codegen.} =
      ## `super.m(args...)`: direct base-instance-method call with `this`.
      let baseName = jsSuperBase(node)
      let ty = jsClassOf(gen, ast.newIdent(baseName))
      if ty == nil:
        node.error("`super.` needs a user class base in the native engine " &
          "(run without --native to use JavaScriptCore)")
      let base = jsClassBase(ty.impl[2].intVal, ty.impl[3].intVal)
      let mSym = gen.funcLookup(base & "_m_" & node[1].ident)
      if mSym == nil:
        node.error("base class method not found: " & node[1].ident)
      var argTypes: seq[Sym] = @[]
      when defined(features.vancode.registerVm):
        var callRegs: seq[int]
        var callTemps: seq[bool]
        argTypes.add(gen.genExpr(ast.newIdent("this")))
        callRegs.add(gen.exprReg)
        callTemps.add(gen.exprKind == erkTemp)
        gen.clearExpr()
        for i in 2 ..< node.len:
          argTypes.add(gen.genExpr(node[i]))
          callRegs.add(gen.exprReg)
          callTemps.add(gen.exprKind == erkTemp)
          gen.clearExpr()
        gen.pendingArgs = callRegs
        gen.pendingArgTemps = callTemps
      else:
        argTypes.add(gen.genExpr(ast.newIdent("this")))
        for i in 2 ..< node.len:
          argTypes.add(gen.genExpr(node[i]))
      result = gen.callProc(mSym, argTypes, node)
