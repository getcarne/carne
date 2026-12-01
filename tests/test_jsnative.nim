import unittest
import carne/runtime

# Pure-Nim engine (VanCode pipeline) tests. Console output is not
# captured here (it goes to stdout), so assertions use completion values
# except for a smoke test that console.log itself does not raise.

test "native: hello + arithmetic":
  check runCodeEx("1 + 2", engine = ekNative).output == "3"
  check runCodeEx("let x = 1 + 2 * 3;", engine = ekNative).output == ""
  check runCodeEx("7 / 2;", engine = ekNative).output == "3.5"
  check runCodeEx("6 / 2;", engine = ekNative).output == "3"
  check runCodeEx("7 % 3;", engine = ekNative).output == "1"
  check runCodeEx("-7 % 3;", engine = ekNative).output == "-1"
  check runCodeEx("2 ** 10;", engine = ekNative).output == "1024"
  check runCodeEx("2 ** 3 ** 2;", engine = ekNative).output == "512"
  check runCodeEx("-2 ** 2;", engine = ekNative).output == "-4"
  check runCodeEx("2.5 ** 2;", engine = ekNative).output == "6.25"

test "native: vars and console.log completion":
  # console.log returns void -> completion ""
  check runCodeEx("""console.log("hi");""", engine = ekNative).output == ""
  check runCodeEx("""let x = 7; x;""", engine = ekNative).output == "7"
  check runCodeEx("""const a = 10; let b = 20; a + b;""",
    engine = ekNative).output == "30"
  check runCodeEx("let i = 0; i += 2; i;", engine = ekNative).output == "2"
  check runCodeEx("let i = 5; i++; i;", engine = ekNative).output == "6"
  check runCodeEx("let i = 5; ++i; i;", engine = ekNative).output == "6"
  check runCodeEx("let i = 5; i--; i;", engine = ekNative).output == "4"

test "native: string concat via +":
  check runCodeEx(""""hi " + "there";""", engine = ekNative).output == "hi there"
  check runCodeEx("""let s = "a"; s + "b";""", engine = ekNative).output == "ab"

test "native: functions return values":
  check runCodeEx("function add(a, b) { return a + b; } add(2, 3);",
    engine = ekNative).output == "5"
  check runCodeEx("function foo() { return 42; } foo();",
    engine = ekNative).output == "42"

test "native: if/while/for":
  check runCodeEx("let x = 0; if (x == 0) { 1; } else { 2; }",
    engine = ekNative).output == "1"
  check runCodeEx("let x = 0; while (x < 3) { x = x + 1; } x;",
    engine = ekNative).output == "3"
  check runCodeEx("let s = 0; for (var i = 0; i < 3; i = i + 1) { s = s + i; } s;",
    engine = ekNative).output == "3"

test "native: break/continue/do-while":
  check runCodeEx("let s = 0; for (let k = 0; k < 10; k++) { if (k == 3) { break; } s = s + k; } s;",
    engine = ekNative).output == "3"
  check runCodeEx("let s = 0; for (let k = 0; k < 5; k++) { if (k == 2) { continue; } s = s + k; } s;",
    engine = ekNative).output == "8"
  check runCodeEx("let i = 0; do { i = i + 1; } while (i < 3); i;",
    engine = ekNative).output == "3"
  check runCodeEx("let i = 0; do i = i + 1; while (i < 2); i;",
    engine = ekNative).output == "2"

test "native: equality (strict)":
  check runCodeEx("1 == 1;", engine = ekNative).output == "true"
  check runCodeEx("1 != 2;", engine = ekNative).output == "true"
  check runCodeEx("true == true;", engine = ekNative).output == "true"
  check runCodeEx("let x = null; x == null;", engine = ekNative).output == "true"
  check runCodeEx("null == null;", engine = ekNative).output == "true"
  check runCodeEx("let x = null; x == 1;", engine = ekNative).output == "false"
  check runCodeEx("1 == true;", engine = ekNative).output == "false"

test "native: ternary":
  check runCodeEx("""true ? "yes" : "no";""", engine = ekNative).output == "yes"
  check runCodeEx("""false ? "yes" : "no";""", engine = ekNative).output == "no"
  check runCodeEx("1 > 2 ? 10 : 20;", engine = ekNative).output == "20"

test "native: nullish coalescing":
  check runCodeEx("""let x = null; x ?? "dflt";""", engine = ekNative).output == "dflt"
  check runCodeEx("""let y = 5; y ?? "dflt";""", engine = ekNative).output == "5"
  check runCodeEx("""null ?? "a";""", engine = ekNative).output == "a"
  check runCodeEx("""0 ?? "a";""", engine = ekNative).output == "0"
  check runCodeEx("""(null ?? "a") ?? "b";""", engine = ekNative).output == "a"

test "native: optional chaining":
  check runCodeEx("let o = {a: 1, b: 2}; o?.a;", engine = ekNative).output == "1"
  check runCodeEx("let o = {a: 1}; o?.missing;", engine = ekNative).output == ""
  check runCodeEx("let o = {a: {b: 7}}; o?.a?.b;", engine = ekNative).output == "7"
  check runCodeEx("let n = null; n?.x;", engine = ekNative).output == ""
  check runCodeEx("let n = null; n?.[0];", engine = ekNative).output == ""
  check runCodeEx("let a = [10, 20]; a?.[1];", engine = ekNative).output == "20"
  check runCodeEx("let a = [10, 20]; a?.[5];", engine = ekNative).output == ""
  check runCodeEx("function f(v) { return v; } f(null)?.x;",
    engine = ekNative).output == ""
  check runCodeEx("function g() { return 7; } g?.();",
    engine = ekNative).output == "7"
  check runCodeEx("let f = null; f?.();", engine = ekNative).output == ""

test "native: template literals":
  check runCodeEx("`hello`;", engine = ekNative).output == "hello"
  check runCodeEx("let n = \"world\"; `hello ${n}!`;", engine = ekNative).output == "hello world!"
  check runCodeEx("`1 + 2 = ${1 + 2}`;", engine = ekNative).output == "1 + 2 = 3"
  check runCodeEx("`a${`b${\"c\"}d`}e`;", engine = ekNative).output == "abcde"
  check runCodeEx("`\\n`;", engine = ekNative).output == "\n"

test "native: arrows":
  check runCodeEx("const add = (a, b) => a + b; add(2, 3);",
    engine = ekNative).output == "5"
  check runCodeEx("let sq = x => x * x; sq(5);", engine = ekNative).output == "25"
  check runCodeEx("const c = () => 42; c();", engine = ekNative).output == "42"
  check runCodeEx("const c = () => { return 7; }; c();", engine = ekNative).output == "7"
  check runCodeEx("((a, b) => a * b)(6, 7);", engine = ekNative).output == "42"
  check runCodeEx("async function f(a) { return a * 2; } f(21);",
    engine = ekNative).output == "42"
  check runCodeEx("const f = async (a) => a + 1; f(1);",
    engine = ekNative).output == "2"
  check runCodeEx("let f = function(a) { return a * 3; }; f(7);",
    engine = ekNative).output == "21"

test "native: for-of":
  check runCodeEx("let s = 0; for (let v of [1, 2, 3]) { s = s + v; } s;",
    engine = ekNative).output == "6"
  check runCodeEx("let s = 0; for (v of [1, 2]) { s = s + v; } s;",
    engine = ekNative).output == "3"
  check runCodeEx("let s = \"\"; for (const w of [\"a\"]) { s = s + w; } s;",
    engine = ekNative).output == "a"
  check runCodeEx("let n = 0; for (let v of [1, 2, 3]) { if (v == 2) { continue; } n = n + v; } n;",
    engine = ekNative).output == "4"
  check runCodeEx("let n = 0; for (let v of [1, 2, 1]) { if (v == 2) { break; } n = n + v; } n;",
    engine = ekNative).output == "1"

test "native: objects and arrays":
  check runCodeEx("let o = {a: 1}; o.a;", engine = ekNative).output == "1"
  check runCodeEx("""let o = {"k": 2}; o.k;""", engine = ekNative).output == "2"
  check runCodeEx("let a = 1; let o = {a}; o.a;", engine = ekNative).output == "1"
  check runCodeEx("let o = {[\"k\"]: 3}; o.k;", engine = ekNative).output == "3"
  check runCodeEx("let a = [10, 20, 30]; a[1];", engine = ekNative).output == "20"
  check runCodeEx("let a = [1, , 3]; a[1];", engine = ekNative).output == ""
  check runCodeEx("typeof 5;", engine = ekNative).output == "number"
  check runCodeEx("""typeof "s";""", engine = ekNative).output == "string"
  check runCodeEx("typeof null;", engine = ekNative).output == "undefined"

test "native: unary and dynamic ops":
  check runCodeEx("!true;", engine = ekNative).output == "false"
  check runCodeEx("!false;", engine = ekNative).output == "true"
  check runCodeEx("!0;", engine = ekNative).output == "true"
  check runCodeEx("!1;", engine = ekNative).output == "false"
  check runCodeEx("""!"";""", engine = ekNative).output == "true"
  check runCodeEx("!null;", engine = ekNative).output == "true"
  check runCodeEx("!!\"x\";", engine = ekNative).output == "true"
  check runCodeEx("-5;", engine = ekNative).output == "-5"
  check runCodeEx("+\"5\";", engine = ekNative).output == "5"
  check runCodeEx("5 - 2;", engine = ekNative).output == "3"
  check runCodeEx("5 * 2;", engine = ekNative).output == "10"
  check runCodeEx("\"b\" > \"a\";", engine = ekNative).output == "true"
  check runCodeEx("\"a\" > \"b\";", engine = ekNative).output == "false"
  check runCodeEx("\"10\" > 9;", engine = ekNative).output == "true"

test "native: errors raise CarneError":
  expect CarneError:
    discard runCodeEx("let = ;", engine = ekNative)

test "native: numeric literals":
  check runCodeEx("0xFF;", engine = ekNative).output == "255"
  check runCodeEx("0b101;", engine = ekNative).output == "5"
  check runCodeEx("0o17;", engine = ekNative).output == "15"
  check runCodeEx("1_000;", engine = ekNative).output == "1000"
  check runCodeEx("1e3;", engine = ekNative).output == "1000"

test "native: bitwise ops (32-bit)":
  check runCodeEx("5 & 3;", engine = ekNative).output == "1"
  check runCodeEx("5 | 3;", engine = ekNative).output == "7"
  check runCodeEx("5 ^ 3;", engine = ekNative).output == "6"
  check runCodeEx("~5;", engine = ekNative).output == "-6"
  check runCodeEx("1 << 4;", engine = ekNative).output == "16"
  check runCodeEx("256 >> 4;", engine = ekNative).output == "16"
  check runCodeEx("-1 >>> 1;", engine = ekNative).output == "2147483647"
  check runCodeEx("0xFFFFFFFF | 0;", engine = ekNative).output == "-1"
  check runCodeEx("\"5\" & \"3\";", engine = ekNative).output == "1"
  check runCodeEx("let m = 12; m &= 10; m;", engine = ekNative).output == "8"
  check runCodeEx("let o = 5; o |= 3; o;", engine = ekNative).output == "7"
  check runCodeEx("let s = 1; s <<= 4; s;", engine = ekNative).output == "16"

test "native: comma sequences in parens":
  check runCodeEx("(1, 2, 3);", engine = ekNative).output == "3"
  check runCodeEx("(1 + 1, 2 + 2);", engine = ekNative).output == "4"
  check runCodeEx("let x = (1, 2); x;", engine = ekNative).output == "2"

test "native: unsupported constructs raise CarneError":
  for src in ["class A {}",
      "try { x(); } catch (e) {}",
      "switch (x) { case 1: y(); }",
      "throw 1;",
      "import x from \"m\";",
      "export const x = 1;",
      "new Foo();",
      "let t = this;",
      "for (k in o) {}",
      "let o = {...a};",
      "let o = {m() {}};",
      "foo(() => 1);",
      "foo`bar`;",
      "let r = x instanceof Foo;",
      "let v = void 0;",
      "delete o.k;",
      "let n = 5n;",
      "let o = {[...k]: 1};",
      "let o = {a, ...b};",
      "function f(cb) { return 1; } f(() => 2);",
      "let a = [1, ...b];"]:
    expect CarneError:
      discard runCodeEx(src, engine = ekNative)

test "native: runtime errors raise CarneError":
  # len() on a non-array (JS TypeError equivalent)
  expect CarneError:
    discard runCodeEx("let o = {a: 1}; len(o);", engine = ekNative)
  # len is a host binding, not user syntax: direct call works on arrays
  check runCodeEx("len([1, 2, 3]);", engine = ekNative).output == "3"
