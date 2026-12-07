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
# Current wires:
# - `nkJsCallInd`: indirect call `callee(args...)` where the callee
#   evaluates to a proc value (method looked up at runtime, first-class
#   functions). Emits the VM's `opcCallI`, which the VM implements but
#   codegen never emits (gradual mode degrades such calls to `any`).

import pkg/voodoo/extensibles

const
  CodegenModule* = "vancode/interpreter/codegen.nim"

block extendVancodeForJs:
  extendEnum NodeKind:
    # Indirect call: children are [callee, args...]. The callee must
    # evaluate to a proc value (`tyProc`); args are positional.
    nkJsCallInd

  extendCaseStmt "codeGenExpr":
    case node.kind
    of nkJsCallInd:
      # Stack protocol matches the VM's `opcCallI`: the proc value sits
      # below its args (`procBase = len - argc - 1`), and the call drops
      # the proc slot. The static type is unknowable (dynamic dispatch),
      # so `any`, like the gradual indirect-call fallback in `genCall`.
      if node.len == 0:
        node.error("indirect call needs a callee")
      discard gen.genExpr(node[0])
      for i in 1 ..< node.len:
        discard gen.genExpr(node[i])
      gen.chunk.emit(opcCallI)
      gen.chunk.emit((node.len - 1).uint8)
      result = gen.module.sym"any"
