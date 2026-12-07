# Wires regression: macro-based VanCode additions from
# `src/carne/jsnative/wires.nim`.
#
# NOTE: `wires` must stay the first import (extension-before-import,
# like dfkup's transformers): `extendEnum NodeKind` has to run before
# `vancode/interpreter/ast` is analyzed.

import carne/jsnative/wires

import std/options
import unittest
import pkg/vancode/interpreter/[ast, codegen, chunk, sym, value, vm]
import carne/jsnative/parser
import carne/jsnative/host

test "wires: nkJsCallInd dispatches a proc value":
  # `let f = adder` binds the proc value; the trailing indirect call
  # must return 42 (proves the `codeGenExpr` wire emits working
  # `opcCallI`, which codegen never emits on its own).
  var program = parseJsToVanCode(
    "function adder(a, b) { return a + b; } let f = adder;", "t.js")
  program.nodes.add(ast.newTree(nkJsCallInd, ast.newIdent("f"),
    ast.newIntLit(40), ast.newIntLit(2)))
  var
    mainChunk = newChunk("t.js")
    script = newScript(mainChunk)
    module = newModule("wiretest", some("t.js"))
  installJsHost(script, module, @[])
  var gen = initCompiler(script, module, mainChunk, nil, nil)
  when compiles(gen.withStrictTypes(false)):
    discard gen.withStrictTypes(false)
  gen.allowExprResult = true
  gen.genScript(program, none(string))
  var vmInstance = newVirtualMachine(VMPreferences())
  let res = vmInstance.interpret(script, mainChunk)
  check res != nil
  check res.intVal == 42
