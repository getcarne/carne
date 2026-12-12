import std/[strutils, tables]
import unittest
import carne/runtime
import carne/jsnative/classlib
import carne/jsnative/parser
import carne/jsnative/libsystem
import carne/jsnative/host
import pkg/vancode/interpreter/[chunk, sym]

# The class table is the single source of truth for the builtin
# surface: every row must resolve (parse + codegen) and every impl
# must be JIT-trace-safe. Behavioral parity lives in test_jsnative;
# this suite guards the table/parser/host contract instead.

suite "classlib table":

  test "every impl is JIT-pure":
    for impl in hostImplNames():
      check isPureHostCall(impl)

  test "every static resolves":
    for c in JsBuiltinClasses:
      for s in c.statics:
        if s.kind == skConst:
          continue # consts are float literals, checked below
        let src = c.name & "." & s.jsName
        # `typeof` proves the host proc is registered (undeclared
        # names degrade to undefined instead of raising here).
        check runCodeEx("typeof " & src & ";", engine = ekNative).output ==
          "function"

  test "static consts evaluate":
    check runCodeEx("Math.PI;", engine = ekNative).output ==
      "3.141592653589793"
    check runCodeEx("Math.E;", engine = ekNative).output ==
      "2.718281828459045"

  test "every prototype method resolves":
    for c in JsBuiltinClasses:
      for m in c.members:
        let recv =
          if c.name == "String": "\"s\""
          else: "[1]"
        # try/catch proves parse+codegen succeed regardless of the
        # runtime outcome (wrong-receiver calls throw catchably).
        let src = "try { (" & recv & ")." & m.jsName & "(); \"ok\"; } " &
          "catch (e) { \"caught\"; }"
        let res = runCodeEx(src, engine = ekNative).output
        check res in ["ok", "caught"]

  test "callback methods stay loud":
    for m in JsCallbackMethods:
      expect CarneError:
        discard runCodeEx("[1]." & m & "((x) => x);", engine = ekNative)

  test "sort with comparator stays loud":
    expect CarneError:
      discard runCodeEx("[1, 2].sort((a, b) => a - b);", engine = ekNative)

  test "unknown statics stay loud":
    expect CarneError:
      discard runCodeEx("Object.nope;", engine = ekNative)
    expect CarneError:
      discard runCodeEx("Math.nope;", engine = ekNative)
    expect CarneError:
      discard runCodeEx("Array.nope;", engine = ekNative)

  test "instanceof builtins resolve":
    check runCodeEx("[1] instanceof Array;", engine = ekNative).output ==
      "true"
    check runCodeEx("new TypeError(\"x\") instanceof Error;",
      engine = ekNative).output == "true"

suite "class registry + libsystem":

  test "registry validates":
    validateRegistry()

  test "builtin cids are reserved and unique":
    var seen: seq[int64] = @[]
    for nm in allBuiltinCtorNames():
      let cid = builtinCid(nm)
      check cid > 0
      # User brands are line * 1M + col, so builtins stay below the split.
      check cid < 1_000_000
      check cid notin seen
      seen.add(cid)
    check builtinCid("Nope") == 0

  test "builtin bases resolve":
    check builtinBase("Array") == "Object"
    check builtinBase("TypeError") == "Error"
    check builtinBase("Math") == ""
    for nm in allBuiltinCtorNames():
      let base = builtinBase(nm)
      check base == "" or builtinCid(base) != 0

  test "ctor kinds cover the builtins":
    check builtinCtorKind("Error") == ckCallable
    check builtinCtorKind("TypeError") == ckCallable
    check builtinCtorKind("String") == ckCallable
    check builtinCtorKind("Array") == ckLoud
    check builtinCtorKind("Object") == ckLoud
    check builtinCtorKind("Math") == ckNone
    check builtinCtorKind("JSON") == ckNone
    check builtinCtorKind("Nope") == ckNone

  test "loadLibrary registers every table impl":
    var sc = newScript(newChunk("reg.js"))
    let m = loadLibrary(sc, "reg.js", @[])
    for impl in hostImplNames():
      check m.functions.hasKey(lowerName(impl))

  test "builtinImpl resolves every table impl":
    for impl in hostImplNames():
      check builtinImpl(impl) != nil
