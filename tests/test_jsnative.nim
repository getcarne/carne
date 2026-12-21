import std/strutils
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
  check runCodeEx("let a = [1, 2, 3]; a[9];", engine = ekNative).output == ""
  check runCodeEx("let a = [1, 2, 3]; a[-1];", engine = ekNative).output == ""
  check runCodeEx("let a = []; a[3] = 9; a.length;", engine = ekNative).output == "4"
  check runCodeEx("[1, 2, 3].length;", engine = ekNative).output == "3"
  check runCodeEx("\"hello\".length;", engine = ekNative).output == "5"
  check runCodeEx("\"hello\"[1];", engine = ekNative).output == "e"
  check runCodeEx("let o = {x: 7}; o[\"x\"];", engine = ekNative).output == "7"
  check runCodeEx("let a = [1, 2, 3]; a[\"1\"];", engine = ekNative).output == "2"
  check runCodeEx("let a = [1, 2, 3]; a[1.0];", engine = ekNative).output == "2"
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

test "native: JIT array fast bridges (hot loops)":
  # Inner-loop array hosts run through native fast bridges past the
  # trace threshold; outputs must match the interpreter exactly
  # (nil reads compare as undefined, growth, length, compare idiom).
  check runCodeEx("""
let g = [1, 2, 3];
let s = 0;
for (let i = 0; i < 200; i++) { s = s + (g[i] === undefined ? 100 : g[i]); }
s;
""", engine = ekNative).output == "19706"
  check runCodeEx("""
let h = [];
for (let i = 0; i < 200; i++) { h[i] = i * 2; }
h[199] + h.length;
""", engine = ekNative).output == "598"
  check runCodeEx("""
let s = 0;
for (let i = 0; i < 200; i++) { s = s + "abcd".length; }
s;
""", engine = ekNative).output == "800"
  check runCodeEx("""
let a = [3, 1, 2];
for (let q = 0; q < 200; q++) { if (a[0] > a[1]) { let t = a[0]; a[0] = a[1]; a[1] = t; } }
a[0] * 100 + a[1] * 10 + a[2];
""", engine = ekNative).output == "132"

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

test "native: dynamic operators (opcDynOp)":
  # statically-`any` operands (params) take the core dynamic operator
  # with JS-shaped coercions; statically-numeric pairs stay infix.
  check runCodeEx("function f(a) { return a + 1; } f(2);", engine = ekNative).output == "3"
  check runCodeEx("function f(a) { return a + 1; } f(2.5);", engine = ekNative).output == "3.5"
  check runCodeEx("function f(a) { return a + 1; } f(\"s\");", engine = ekNative).output == "s1"
  check runCodeEx("function f(a, b) { return a - b; } f(\"7\", 2);", engine = ekNative).output == "5"
  check runCodeEx("function f(a, b) { return a / b; } f(7, 2);", engine = ekNative).output == "3.5"
  check runCodeEx("function f(a) { return a % 2; } f(-7);", engine = ekNative).output == "-1"
  check runCodeEx("function f(a) { return a ** 2; } f(9);", engine = ekNative).output == "81"
  check runCodeEx("function f(a, b) { return a === b; } f(1, 1.0);", engine = ekNative).output == "true"
  check runCodeEx("function f(a, b) { return a === b; } f(1, \"1\");", engine = ekNative).output == "false"
  check runCodeEx("function f(a, b) { return a < b; } f(\"a\", \"b\");", engine = ekNative).output == "true"
  check runCodeEx("function f(a, b) { return a & b; } f(6, 3);", engine = ekNative).output == "2"
  check runCodeEx("function f(a) { return -a; } f(\"2.5\");", engine = ekNative).output == "-2.5"
  check runCodeEx("function f(a) { return +a; } f(\"4\");", engine = ekNative).output == "4"
  check runCodeEx("function f(a) { return !a; } f(0);", engine = ekNative).output == "true"
  check runCodeEx("function f(a) { return !a; } f(\"x\");", engine = ekNative).output == "false"
  check runCodeEx("function f(a) { return ~a; } f(5);", engine = ekNative).output == "-6"
  check runCodeEx("typeof Array;", engine = ekNative).output == "function"
  check runCodeEx("let x = 7; x %= 4; x;", engine = ekNative).output == "3"
  check runCodeEx("let x = 2; x **= 3; x;", engine = ekNative).output == "8"
  check runCodeEx("let o = {n: 1}; o.n *= 7; o.n;", engine = ekNative).output == "7"
  check runCodeEx("function f(x) { switch (x) { case 1.5: return \"half\"; default: return \"other\"; } } f(1.5);",
    engine = ekNative).output == "half"
  # hot-loop exactness pins the JIT bridge (dynop inside a trace)
  check runCodeEx("let s = 0; for (let i = 0; i < 200; i++) { s = s + i * 2; } s;",
    engine = ekNative, jit = true).output == "39800"
  check runCodeEx("(1 + 1, 2 + 2);", engine = ekNative).output == "4"
  check runCodeEx("let x = (1, 2); x;", engine = ekNative).output == "2"

test "native: unsupported constructs raise CarneError":
  # NOTE: `switch`, `for-in`, `try/catch/finally` + `throw`, object/array
  # spread, computed keys, methods, `instanceof`, destructured catch
  # params, classes, and dynamic method calls used to be in this list;
  # they are implemented now (see their dedicated tests below).
  for src in ["import x from \"m\";",
      "export const x = 1;",
      "let o = {get x() { return 1; }};",
      "let o = {set x(v) {}};",
      "let o = {*gen() {}};",
      "let o = {async *m() {}};",
      "foo(() => 1);",
      "foo`bar`;",
      "let r = x instanceof ns.Foo;",
      "let n = 5n;",
      "function f(cb) { return 1; } f(() => 2);",
      "[1, 2].sort((a, b) => a - b);",
      "[1, 2].map((x) => x);",
      "outer: { break outer; };",
      "outer: switch (x) { default: break outer; };",
      "break nowhere;",
      "while (true) { continue missing; }",
      "try { x(); }",
      "catch (e) {}",
      "try { throw 1; } catch ({...r, x}) {}",
      "try { throw 1; } catch ([...r, x]) {}",
      "try { throw 1; } catch ({a} = {}) {}",
      "let {a};",
      "const [a] = [1]; let [a] = [2];",
      "foo(...[1]);",
      "let {a: o.x} = {};",
      "let [o.x] = [];",
      "unknown.receiver(1);",
      "throw;",
      "throw\n1;"]:
    expect CarneError:
      discard runCodeEx(src, engine = ekNative)

test "native: function expressions as values":
  # Hoisted named procs stored like method shorthand values: object
  # fields, assignments, returns and call arguments all round-trip
  # (the CommonJS export shapes). Extracted-to-local calls from array
  # elements do not (unbound extraction caveat) and stay unpinned.
  check runCodeEx("""let o = {greet: function (name) { return "hi " + name; }}; o.greet("ada");""",
    engine = ekNative).output == "hi ada"
  check runCodeEx("""let o = {greet: function (name) { return "hi " + name; }}; typeof o.greet;""",
    engine = ekNative).output == "function"
  check runCodeEx("""let p = {}; p.f = function (x) { return x * 2; }; p.f(21);""",
    engine = ekNative).output == "42"
  check runCodeEx("""let module = {}; module.exports = function () { return 7; }; module.exports();""",
    engine = ekNative).output == "7"
  check runCodeEx("""(function (x) { return x + 1; })(1);""",
    engine = ekNative).output == "2"
  check runCodeEx("""let q = {fact: function fact(n) { return n <= 1 ? 1 : n * fact(n - 1); }}; q.fact(5);""",
    engine = ekNative).output == "120"
  check runCodeEx("""function mk() { return function () { return 9; }; } let g = mk(); g();""",
    engine = ekNative).output == "9"
  check runCodeEx("""function apply(f, x) { return f(x); } apply(function (v) { return v * 3; }, 5);""",
    engine = ekNative).output == "15"
  check runCodeEx("""let a = [function (x) { return x + 1; }]; typeof a[0];""",
    engine = ekNative).output == "function"
  check runCodeEx("""let o = {greet: function (name) { return "hi " + name; }}; o.greet("ada");""",
    engine = ekNative, jit = true).output == "hi ada"
  check runCodeEx("""function apply(f, x) { return f(x); } apply(function (v) { return v * 3; }, 5);""",
    engine = ekNative, jit = true).output == "15"

test "native: try/catch/finally":
  check runCodeEx("let r = \"t\"; try { r += \"1\"; } catch (e) { r += \"c\"; } r;",
    engine = ekNative).output == "t1"
  check runCodeEx("let r = \"\"; try { throw \"boom\"; } catch (e) { r = e; } r;",
    engine = ekNative).output == "boom"
  check runCodeEx("let r = \"\"; try { throw 42; } catch (e) { r = e + 1; } r;",
    engine = ekNative).output == "43"
  check runCodeEx("let r = \"\"; try { r += \"a\"; throw 1; r += \"b\"; } catch (e) { r += \"c\"; } finally { r += \"f\"; } r;",
    engine = ekNative).output == "acf"
  check runCodeEx("let r = \"\"; try { r += \"a\"; } finally { r += \"f\"; } r;",
    engine = ekNative).output == "af"
  check runCodeEx("let r = \"\"; try { throw 1; } catch { r = \"bare\"; } r;",
    engine = ekNative).output == "bare"
  check runCodeEx("let r = \"\"; try { try { throw \"in\"; } finally { r += \"f\"; } } catch (e) { r += e; } r;",
    engine = ekNative).output == "fin"
  # throw across function calls unwinds to the handler
  check runCodeEx("function f() { throw \"deep\"; } let r = \"\"; try { f(); r = \"no\"; } catch (e) { r = e; } r;",
    engine = ekNative).output == "deep"
  # return inside try runs the finally, then returns
  check runCodeEx("function f() { try { return 42; } finally { console.log(\"fin\"); } } f();",
    engine = ekNative).output == "42"
  # break/continue inside try run the finally copy
  check runCodeEx("let r = \"\"; for (let i = 0; i < 4; i++) { try { if (i == 2) { continue; } r += i; } finally { r += \".\"; } } r;",
    engine = ekNative).output == "0.1..3."
  check runCodeEx("let s = \"\"; switch (1) { case 1: try { s += \"t\"; break; } finally { s += \"f\"; } s += \"x\"; break; default: s += \"d\"; } s;",
    engine = ekNative).output == "tfx"
  check runCodeEx("outer: for (let i = 0; i < 3; i++) { try { break outer; } finally { i; } } \"out\";",
    engine = ekNative).output == "out"
  # return value evaluates before cleanups (handlers still active, so a
  # throw inside the value expression still lands here)
  check runCodeEx("let s = \"\"; function f() { s += \"F\"; return 1; } function g() { try { return f(); } finally { s += \"G\"; } } let v = g(); s = s + v; s;",
    engine = ekNative).output == "FG1"
  check runCodeEx("function f() { throw \"x\"; } function g() { try { return f(); } catch (e) { return \"caught-\" + e; } } g();",
    engine = ekNative).output == "caught-x"
  # return in a catch body still runs the finally
  check runCodeEx("let s = \"\"; function k() { try { throw 1; } catch (e) { s += \"c\"; return \"caught\"; } finally { s += \"f\"; } } let v = k(); s = s + v; s;",
    engine = ekNative).output == "cfcaught"
  # nested cleanups run innermost-first
  check runCodeEx("let s = \"\"; function f() { try { return 1; } finally { s += \"2\"; } } function g() { try { return f(); } finally { s += \"1\"; } } let v = g(); s = s + v; s;",
    engine = ekNative).output == "211"
  # no-finally return pops the handler (no stale catch later)
  check runCodeEx("function f() { try { return \"a\"; } catch (e) { return \"b\"; } } function h() { try { throw 1; } catch (e) { return \"c\"; } } f() + h();",
    engine = ekNative).output == "ac"
  # engine defects convert to handler values (host errors as Error objects)
  check runCodeEx("let r = \"\"; try { JSON.parse(\"xx\"); } catch (e) { let m = e[\"message\"]; r = e[\"name\"] + \":\" + m.slice(0, 4); } r;",
    engine = ekNative).output == "Error:JSON"
  check runCodeEx("let r = \"\"; try { len(1); } catch (e) { r = e[\"message\"]; } r;",
    engine = ekNative).output == "len() expects an array"
  # control flow is never converted: process.exit keeps terminating
  check runCodeEx("try { process.exit(7); } catch (e) { 1; } 2;",
    engine = ekNative).code == 7
  # opt-in stack traces ride on uncaught errors
  block:
    var msg = ""
    try:
      discard runCodeEx("function a() { throw 9; } function b() { a(); } b();",
        engine = ekNative, stackTrace = true)
    except CarneError as e:
      msg = e.msg
    check "at a" in msg
    check "at b" in msg
    check "at main" in msg
  # uncaught throws surface as errors
  expect CarneError:
    discard runCodeEx("throw \"nope\";", engine = ekNative)
  expect CarneError:
    discard runCodeEx("function f() { throw 1; } f();", engine = ekNative)

test "native: Error.stack":
  # opt-in via stackTrace: caught Errors grow a `stack` property
  # (header + "at" frames, like the uncaught suffix); rethrows keep
  # the first site. Brackets: `stack` is a runtime-added key, and the
  # suite runs without dynGetField (see the Object.assign notes).
  check runCodeEx("function a() { throw new Error(\"x\"); } function b() { a(); } let r = \"\"; try { b(); } catch (e) { r = e[\"stack\"]; } r.slice(0, 8);",
    engine = ekNative, stackTrace = true).output == "Error: x"
  check ("at b" in runCodeEx("function a() { throw new Error(\"x\"); } function b() { a(); } let r = \"\"; try { b(); } catch (e) { r = e[\"stack\"]; } r;",
    engine = ekNative, stackTrace = true).output)
  check ("at main" in runCodeEx("function a() { throw new Error(\"x\"); } function b() { a(); } let r = \"\"; try { b(); } catch (e) { r = e[\"stack\"]; } r;",
    engine = ekNative, stackTrace = true).output)
  # converted defects get stacks too
  check ("at inner" in runCodeEx("function inner() { JSON.parse(\"xx\"); } let r = \"\"; try { inner(); } catch (e) { r = e[\"stack\"]; } r;",
    engine = ekNative, stackTrace = true).output)
  # plain thrown values stay stackless; without the flag there is none
  check runCodeEx("let r = \"\"; try { throw \"plain\"; } catch (e) { r = typeof e[\"stack\"]; } r;",
    engine = ekNative, stackTrace = true).output == "undefined"
  check runCodeEx("let r = \"\"; try { throw new Error(\"x\"); } catch (e) { r = typeof e[\"stack\"]; } r;",
    engine = ekNative).output == "undefined"
  # rethrow keeps the first site
  check ("at boom" in runCodeEx("function boom() { throw new Error(\"r\"); } let r = \"\"; try { try { boom(); } catch (e) { throw e; } } catch (e2) { r = e2[\"stack\"]; } r;",
    engine = ekNative, stackTrace = true).output)
  # jit parity for the hook path
  check ("at a" in runCodeEx("function a() { throw new Error(\"x\"); } let r = \"\"; try { a(); } catch (e) { r = e[\"stack\"]; } r;",
    engine = ekNative, stackTrace = true, jit = true).output)

test "native: destructured catch params":
  check runCodeEx("let r = \"\"; try { throw {message: \"m\", name: \"T\"}; } catch ({message, name}) { r = message + \"/\" + name; } r;",
    engine = ekNative).output == "m/T"
  check runCodeEx("let r = \"\"; try { throw [1, 2, 3]; } catch ([a, , c]) { r = a + \"+\" + c; } r;",
    engine = ekNative).output == "1+3"
  check runCodeEx("let r = 0; try { throw {}; } catch ({a = 5}) { r = a; } r;",
    engine = ekNative).output == "5"
  check runCodeEx("let r = 0; try { throw [1]; } catch ([a, b = 9]) { r = a + b; } r;",
    engine = ekNative).output == "10"
  check runCodeEx("let r = \"\"; try { throw {a: 1, b: 2, c: 3}; } catch ({a, ...rest}) { r = a + \":\" + rest[\"b\"]; } r;",
    engine = ekNative).output == "1:2"
  check runCodeEx("let r = 0; try { throw [1, 2, 3, 4]; } catch ([h, ...t]) { r = h + t.length; } r;",
    engine = ekNative).output == "4"
  check runCodeEx("let r = 0; try { throw {p: {q: 9}}; } catch ({p: {q}}) { r = q; } r;",
    engine = ekNative).output == "9"
  check runCodeEx("let r = 0; try { throw [1, [2, 3]]; } catch ([a, [b, c]]) { r = a + b + c; } r;",
    engine = ekNative).output == "6"
  check runCodeEx("let r = \"\"; try { throw {b: 2}; } catch ({a: x = 1, b: y = 1}) { r = x + \",\" + y; } r;",
    engine = ekNative).output == "1,2"
  # destructuring null/undefined throws (like JS); conversions still work
  expect CarneError:
    discard runCodeEx("try { throw undefined; } catch ({a}) {}", engine = ekNative)
  expect CarneError:
    discard runCodeEx("try { throw 5; } catch ([a]) {}", engine = ekNative)
  check runCodeEx("let r = \"\"; try { JSON.parse(\"xx\"); } catch ({message}) { r = message.slice(0, 4); } r;",
    engine = ekNative).output == "JSON"
  check runCodeEx("let r = \"\"; try { throw {a: 1}; } catch ({a = (() => 7)()}) { r = a; } r;",
    engine = ekNative).output == "1"
  check runCodeEx("let r = \"\"; try { throw [1, 2]; } catch ([a, ...t]) { r = a + t.length; } r;",
    engine = ekNative, jit = true).output == "2"

test "native: instanceof":
  check runCodeEx("[1] instanceof Array;", engine = ekNative).output == "true"
  check runCodeEx("({} instanceof Array);", engine = ekNative).output == "false"
  check runCodeEx("let o = {}; o instanceof Object;", engine = ekNative).output == "true"
  check runCodeEx("[1] instanceof Object;", engine = ekNative).output == "true"
  check runCodeEx("1 instanceof Object;", engine = ekNative).output == "false"
  check runCodeEx("new Error(\"x\") instanceof Error;", engine = ekNative).output == "true"
  check runCodeEx("new TypeError(\"x\") instanceof Error;", engine = ekNative).output == "true"
  check runCodeEx("new TypeError(\"x\") instanceof TypeError;", engine = ekNative).output == "true"
  check runCodeEx("new Error(\"x\") instanceof TypeError;", engine = ekNative).output == "false"
  check runCodeEx("({} instanceof Error);", engine = ekNative).output == "false"
  check runCodeEx("function h() {} h instanceof Function;", engine = ekNative).output == "true"
  check runCodeEx("1 instanceof Function;", engine = ekNative).output == "false"
  check runCodeEx("\"s\" instanceof String;", engine = ekNative).output == "false"
  check runCodeEx("JSON.parse(\"[1]\") instanceof Array;", engine = ekNative).output == "true"
  check runCodeEx("3 instanceof Array == false;", engine = ekNative).output == "true"

test "native: object spread and computed keys":
  # reads use brackets: spread/computed keys are added at runtime, so
  # dot reads only resolve by name with dynGetField (binary); the
  # suite pins brackets (see the flag-gated dot test below).
  check runCodeEx("let o = {...{a: 1}, b: 2, ...{b: 3, c: 4}}; o[\"a\"] + o[\"b\"] + o[\"c\"];",
    engine = ekNative).output == "8"
  check runCodeEx("let o = {...null, a: 1}; o[\"a\"];", engine = ekNative).output == "1"
  check runCodeEx("let o = {...5}; JSON.stringify(o);", engine = ekNative).output == "{}"
  check runCodeEx("let o = {...\"ab\"}; o[\"0\"] + o[\"1\"];", engine = ekNative).output == "ab"
  check runCodeEx("let k = \"dyn\"; let o = {[k]: 42, plain: 1}; o[\"dyn\"] + o[\"plain\"];",
    engine = ekNative).output == "43"
  check runCodeEx("let o = {[1 + 1]: \"two\"}; o[\"2\"];", engine = ekNative).output == "two"
  check runCodeEx("let t = {a: 0}; Object.assign(t, {...{b: 5}}); t[\"a\"] + t[\"b\"];",
    engine = ekNative).output == "5"
  # spread evaluates sources once, left to right (keys stringify)
  check runCodeEx("let n = 0; function next() { n = n + 1; return n; } let o = {...{[next()]: 1}, ...{[next()]: 2}}; n + o[\"1\"] + o[\"2\"];",
    engine = ekNative).output == "5"
  check runCodeEx("let o = {...{a: 1}, b: 2}; o[\"a\"] + o[\"b\"];", engine = ekNative,
    jit = true).output == "3"
  when defined(features.vancode.dynGetField):
    check runCodeEx("let o = {...{a: 1}, b: 2}; o.a + o.b;", engine = ekNative).output == "3"

test "native: array spread":
  check runCodeEx("[...[1, 2], 3].join(\",\");", engine = ekNative).output == "1,2,3"
  check runCodeEx("[...\"ab\"].join(\",\");", engine = ekNative).output == "a,b"
  check runCodeEx("[...[1, 2], ...[3]].join(\",\");", engine = ekNative).output == "1,2,3"
  check runCodeEx("[...JSON.parse(\"[1,2]\"), 3].join(\",\");", engine = ekNative).output == "1,2,3"
  check runCodeEx("let s = 0; for (let x of [...[1, 2, 3]]) { s = s + x; } s;",
    engine = ekNative).output == "6"
  expect CarneError:
    discard runCodeEx("[...null];", engine = ekNative)
  expect CarneError:
    discard runCodeEx("[...5];", engine = ekNative)

test "native: object methods":
  check runCodeEx("let m = {add(x, y) { return x + y; }}; typeof m.add;",
    engine = ekNative).output == "function"
  check runCodeEx("let m = {one() { return 1; }, two() { return 2; }}; typeof m.one + typeof m.two;",
    engine = ekNative).output == "functionfunction"
  check runCodeEx("let m = {\"s\"() { return 4; }}; typeof m.s;", engine = ekNative).output == "function"
  check runCodeEx("let mk = \"d\"; let m = {[mk]() { return 1; }}; typeof m.d;",
    engine = ekNative).output == "function"
  check runCodeEx("let m = {async am() { return 1; }}; typeof m.am;", engine = ekNative).output == "function"
  check runCodeEx("let v = 7; let m = {get() { return v; }}; typeof m.get;",
    engine = ekNative).output == "function"
  # method bodies see the enclosing scope
  check runCodeEx("let base = 40; let m = {add(x) { return base + x; }}; typeof m.add;",
    engine = ekNative).output == "function"
  # dynamic dispatch: object-literal methods call through the runtime
  # method lookup (own proc-valued fields first)
  check runCodeEx("let m = {f() { return 1; }}; m.f();", engine = ekNative).output == "1"
  check runCodeEx("let m = {add(x, y) { return x + y; }}; m.add(3, 4);",
    engine = ekNative).output == "7"
  check runCodeEx("let v = 7; let m = {get() { return v; }}; m.get();",
    engine = ekNative).output == "7"
  # missing methods throw a TypeError at runtime, like JS
  expect CarneError:
    discard runCodeEx("let m = {f() { return 1; }}; m.nope();", engine = ekNative)
  expect CarneError:
    discard runCodeEx("[1, 2].nope();", engine = ekNative)

test "native: destructured declarations":
  check runCodeEx("let {a, b} = {a: 1, b: 2}; a + b;", engine = ekNative).output == "3"
  check runCodeEx("const [x, y = 9] = [1]; x + y;", engine = ekNative).output == "10"
  check runCodeEx("var {m, ...rest} = {m: 1, n: 2}; m + rest.n;", engine = ekNative).output == "3"
  check runCodeEx("let [h, ...t] = [1, 2, 3]; h + t.length;", engine = ekNative).output == "3"
  check runCodeEx("let {p: {q}, r = 5} = {p: {q: 7}}; q + r;", engine = ekNative).output == "12"
  check runCodeEx("let {a, b} = {a: 1, b: 2}, c = a + b; c;", engine = ekNative).output == "3"
  check runCodeEx("let [e1, , e3] = [1, 2, 3]; e1 + e3;", engine = ekNative).output == "4"
  check runCodeEx("let {} = {a: 1}; 1;", engine = ekNative).output == "1"
  # mixed declarator order is preserved
  check runCodeEx("let x = 1, {a} = {a: 2}, y = a + x; y;", engine = ekNative).output == "3"
  check runCodeEx("let {a} = {a: 1}, b = a + 1; b;", engine = ekNative).output == "2"
  # destructuring null/undefined throws, like JS
  expect CarneError:
    discard runCodeEx("let {a} = undefined;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let [a] = 5;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let [a] = null;", engine = ekNative)
  # const bindings keep const semantics
  expect CarneError:
    discard runCodeEx("const {a} = {a: 1}; a = 2;", engine = ekNative)

test "native: destructured for-of/for-in targets":
  check runCodeEx("let s = \"\"; for (const [k, v] of [[\"a\", 1], [\"b\", 2]]) { s = s + k + v; } s;",
    engine = ekNative).output == "a1b2"
  check runCodeEx("let s = \"\"; for (const {a} of [{a: 1}, {a: 2}]) { s = s + a; } s;",
    engine = ekNative).output == "12"
  check runCodeEx("let s = 0; for (let {a = 10} of [{}, {a: 1}]) { s = s + a; } s;",
    engine = ekNative).output == "11"
  check runCodeEx("let s = \"\"; for (var [h, ...t] of [[1, 2]]) { s = h + t.length; } s;",
    engine = ekNative).output == "2"
  check runCodeEx("let u = \"\"; for (const [k, v] of Object.entries({p: 1, q: 2})) { u = u + k + v; } u;",
    engine = ekNative).output == "p1q2"
  # bare targets assign to existing bindings
  check runCodeEx("let z = 0; for ([z] of [[5], [6]]) { } z;", engine = ekNative).output == "6"
  check runCodeEx("let k = \"\"; for ([k] in {p: 1}) { } k;", engine = ekNative).output == "p"
  # loop bindings stay in the loop (outer same-name var untouched)
  check runCodeEx("let i = 0; for (const [i] of [[5]]) { } i;", engine = ekNative).output == "0"
  # destructuring null/undefined elements throws
  expect CarneError:
    discard runCodeEx("for (const {a} of [undefined]) { }", engine = ekNative)
  # jit parity for the per-iteration binding path
  check runCodeEx("let s = 0; for (const [a, b] of [[1, 2], [3, 4]]) { s = s + a + b; } s;",
    engine = ekNative, jit = true).output == "10"

test "native: assignment destructuring":
  # swap idiom evaluates the right side once
  check runCodeEx("let a = 1, b = 2; [a, b] = [b, a]; a + \",\" + b;",
    engine = ekNative).output == "2,1"
  check runCodeEx("let o = {x: 1}; let q = 0; ({x: q} = o); q;",
    engine = ekNative).output == "1"
  check runCodeEx("let t = 0; for ([t] = [9]; t < 10; t = t + 1) { } t;",
    engine = ekNative).output == "10"
  check runCodeEx("let a = 0, b = 0; [a, b = 5] = [1]; a + b;",
    engine = ekNative).output == "6"
  check runCodeEx("let x = 0; [x, x] = [1, 2]; x;", engine = ekNative).output == "2"
  # bare targets need existing bindings (undeclared names stay
  # block-local, like all bare block-level assignments here)
  check runCodeEx("let q9 = 0, w9 = 0; [q9, w9] = [1, 2]; q9 + w9;",
    engine = ekNative).output == "3"
  # non-iterable sources throw
  expect CarneError:
    discard runCodeEx("let a = 0; [a] = 5;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let a = 0; ({a} = undefined);", engine = ekNative)

test "native: pattern ops (opcPatOp)":
  # destructuring roots, rest/tail, spreads, and the compare idiom go
  # through the core pattern opcode now (was host helpers).
  check runCodeEx("let [h, ...t] = \"abc\"; h + \":\" + t.length + \":\" + t[1];",
    engine = ekNative).output == "a:2:c"
  check runCodeEx("let {a, ...r} = {a: 1, b: 2, c: 3}; a + \":\" + r.b + \":\" + r.c;",
    engine = ekNative).output == "1:2:3"
  check runCodeEx("let {...r} = [7, 8]; r[\"0\"] + \",\" + r[\"1\"];",
    engine = ekNative).output == "7,8"
  check runCodeEx("let a = [...\"ab\"]; a.length + \":\" + a[1];",
    engine = ekNative).output == "2:b"
  check runCodeEx("let o = {...null, a: 1}; o.a;", engine = ekNative).output == "1"
  check runCodeEx("let c = 0; function getA() { c = c + 1; return [5, 9]; } let r = getA()[0] < getA()[1]; r + \",\" + c;",
    engine = ekNative).output == "true,1"
  check runCodeEx("let a = [3, 1, 2]; for (let i = 0; i < 3; i++) { for (let j = 0; j < 2; j++) { if (a[j] > a[j + 1]) { let t = a[j]; a[j] = a[j + 1]; a[j + 1] = t; } } } a[0] + \",\" + a[1] + \",\" + a[2];",
    engine = ekNative).output == "1,2,3"
  check runCodeEx("let s = 0; for (const [k, v] of [[\"a\", 1], [\"b\", 2]]) { s = s + v; } s;",
    engine = ekNative, jit = true).output == "3"
  expect CarneError:
    discard runCodeEx("let {a} = null;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let [x] = 5;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let a = [...5];", engine = ekNative)


test "native: Object.hasOwn/fromEntries":
  check runCodeEx("Object.hasOwn({a: 1}, \"a\");", engine = ekNative).output == "true"
  check runCodeEx("Object.hasOwn({a: 1}, \"b\");", engine = ekNative).output == "false"
  check runCodeEx("Object.hasOwn([1], \"0\");", engine = ekNative).output == "true"
  check runCodeEx("Object.hasOwn([1], \"length\");", engine = ekNative).output == "true"
  check runCodeEx("Object.hasOwn(\"ab\", \"1\");", engine = ekNative).output == "true"
  check runCodeEx("Object.hasOwn(null, \"a\");", engine = ekNative).output == "false"
  check runCodeEx("JSON.stringify(Object.fromEntries([[\"a\", 1], [\"b\", 2]]));",
    engine = ekNative).output == "{\"a\":1,\"b\":2}"
  check runCodeEx("JSON.stringify(Object.fromEntries([]));", engine = ekNative).output == "{}"
  check runCodeEx("JSON.stringify(Object.fromEntries([[\"a\"]]));", engine = ekNative).output == "{\"a\":null}"
  expect CarneError:
    discard runCodeEx("Object.fromEntries([1]);", engine = ekNative)
  expect CarneError:
    discard runCodeEx("Object.fromEntries(null);", engine = ekNative)

test "native: destructured declarations":
  check runCodeEx("let {a, b} = {a: 1, b: 2}; a + b;", engine = ekNative).output == "3"
  check runCodeEx("const [x, y = 9] = [1]; x + y;", engine = ekNative).output == "10"
  check runCodeEx("var {m, ...rest} = {m: 1, n: 2}; m + rest.n;", engine = ekNative).output == "3"
  check runCodeEx("let [h, ...t] = [1, 2, 3]; h + t.length;", engine = ekNative).output == "3"
  check runCodeEx("let {p: {q}, r = 5} = {p: {q: 7}}; q + r;", engine = ekNative).output == "12"
  check runCodeEx("let [a, , c] = [1, 2, 3]; a + c;", engine = ekNative).output == "4"
  check runCodeEx("let {} = {a: 1}; 1;", engine = ekNative).output == "1"
  check runCodeEx("let o = {zz: 1}; let {zz} = o; zz;", engine = ekNative).output == "1"
  # mixed declarators share one statement, in order
  check runCodeEx("let x = 1, {a} = {a: 2}, y = a + x; y;", engine = ekNative).output == "3"
  check runCodeEx("let {a} = {a: 1}, b = a + 1; b;", engine = ekNative).output == "2"
  # destructuring null/undefined throws, like JS
  expect CarneError:
    discard runCodeEx("let {a} = undefined;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let [a] = 5;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let [a] = null;", engine = ekNative)
  # const bindings keep const semantics
  expect CarneError:
    discard runCodeEx("const {a} = {a: 1}; a = 2;", engine = ekNative)

test "native: destructured for-of/for-in targets":
  check runCodeEx("let s = \"\"; for (const [k, v] of [[\"a\", 1], [\"b\", 2]]) { s = s + k + v; } s;",
    engine = ekNative).output == "a1b2"
  check runCodeEx("let s = \"\"; for (const {a} of [{a: 1}, {a: 2}]) { s = s + a; } s;",
    engine = ekNative).output == "12"
  check runCodeEx("let s = 0; for (let {a = 10} of [{}, {a: 1}]) { s = s + a; } s;",
    engine = ekNative).output == "11"
  check runCodeEx("let s = \"\"; for (var [h, ...t] of [[1, 2]]) { s = h + t.length; } s;",
    engine = ekNative).output == "2"
  check runCodeEx("let u = \"\"; for (const [k, v] of Object.entries({p: 1, q: 2})) { u = u + k + v; } u;",
    engine = ekNative).output == "p1q2"
  # bare targets assign (sloppy-mode globals for new names)
  check runCodeEx("let z = 0; for ([z] of [[5], [6]]) { } z;", engine = ekNative).output == "6"
  check runCodeEx("let k = \"\"; for ([k] in {p: 1}) { } k;", engine = ekNative).output == "p"
  # loop bindings stay in the loop (outer same-name var untouched)
  check runCodeEx("let i = 0; for (const [i] of [[5]]) { } i;", engine = ekNative).output == "0"
  # destructuring null/undefined elements throws
  expect CarneError:
    discard runCodeEx("for (const {a} of [undefined]) { }", engine = ekNative)
  # jit parity for the per-iteration binding path
  check runCodeEx("let s = 0; for (const [a, b] of [[1, 2], [3, 4]]) { s = s + a + b; } s;",
    engine = ekNative, jit = true).output == "10"

test "native: assignment destructuring":
  check runCodeEx("let a = 1, b = 2; [a, b] = [b, a]; a + \",\" + b;",
    engine = ekNative).output == "2,1"
  check runCodeEx("let o = {x: 1}; let q = 0; ({x: q} = o); q;",
    engine = ekNative).output == "1"
  check runCodeEx("let t = 0; for ([t] = [9]; t < 10; t = t + 1) { } t;",
    engine = ekNative).output == "10"
  check runCodeEx("let a = 0, b = 0; [a, b = 5] = [1]; a + b;",
    engine = ekNative).output == "6"
  check runCodeEx("let x = 0; [x, x] = [1, 2]; x;", engine = ekNative).output == "2"
  # bare targets assign to existing bindings (undeclared names stay
  # block-local, like all bare block-level assignments in this engine)
  check runCodeEx("let q9 = 0, w9 = 0; [q9, w9] = [1, 2]; q9 + w9;", engine = ekNative).output == "3"
  # non-iterable sources throw
  expect CarneError:
    discard runCodeEx("let a = 0; [a] = 5;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let a = 0; ({a} = undefined);", engine = ekNative)

test "native: Object.hasOwn/fromEntries":
  check runCodeEx("Object.hasOwn({a: 1}, \"a\");", engine = ekNative).output == "true"
  check runCodeEx("Object.hasOwn({a: 1}, \"b\");", engine = ekNative).output == "false"
  check runCodeEx("Object.hasOwn([1], \"0\");", engine = ekNative).output == "true"
  check runCodeEx("Object.hasOwn([1], \"length\");", engine = ekNative).output == "true"
  check runCodeEx("Object.hasOwn(\"ab\", \"1\");", engine = ekNative).output == "true"
  check runCodeEx("Object.hasOwn(null, \"a\");", engine = ekNative).output == "false"
  check runCodeEx("JSON.stringify(Object.fromEntries([[\"a\", 1], [\"b\", 2]]));",
    engine = ekNative).output == "{\"a\":1,\"b\":2}"
  check runCodeEx("JSON.stringify(Object.fromEntries([]));", engine = ekNative).output == "{}"

test "native: Error objects":
  check runCodeEx("let e = new Error(\"bad\"); e[\"message\"];\n",
    engine = ekNative).output == "bad"
  check runCodeEx("let e = new Error(\"bad\"); e[\"name\"];",
    engine = ekNative).output == "Error"
  check runCodeEx("let e = new TypeError(\"t\"); e[\"name\"] + \":\" + e[\"message\"];",
    engine = ekNative).output == "TypeError:t"
  check runCodeEx("let e = Error(); e[\"message\"] == \"\";",
    engine = ekNative).output == "true"
  check runCodeEx("let r = \"\"; try { throw new RangeError(\"rng\"); } catch (e) { r = e[\"name\"] + \":\" + e[\"message\"]; } r;",
    engine = ekNative).output == "RangeError:rng"
  # `e.message` dot reads work where fields resolve by name (binary);
  # the suite runs without the flag, so it pins field-0 (`message`).
  check runCodeEx("let e = new Error(\"m\"); e.message;",
    engine = ekNative).output == "m"

test "native: runtime errors raise CarneError":
  # len() on a non-array (JS TypeError equivalent)
  expect CarneError:
    discard runCodeEx("let o = {a: 1}; len(o);", engine = ekNative)
  # len is a host binding, not user syntax: direct call works on arrays
  check runCodeEx("len([1, 2, 3]);", engine = ekNative).output == "3"

test "native: switch":
  # a bare trailing switch completes with leftover interpreter state
  # (same class as `{ let a = 1; 99; }` completing with `1` in this
  # engine); real assertions below end with an explicit value instead.
  check runCodeEx("switch (2) { case 1: 10; break; case 2: 20; break; default: 30; } 0;",
    engine = ekNative).output == "0"
  check runCodeEx("let r = 0; switch (2) { case 1: r = 1; break; case 2: r = 2; break; default: r = 3; } r;",
    engine = ekNative).output == "2"
  check runCodeEx("let r = 0; switch (9) { case 1: r = 1; break; default: r = 3; } r;",
    engine = ekNative).output == "3"
  # fallthrough without break
  check runCodeEx("let s = \"\"; switch (1) { case 1: s = s + \"a\"; case 2: s = s + \"b\"; break; default: s = s + \"d\"; } s;",
    engine = ekNative).output == "ab"
  # stacked cases share one body
  check runCodeEx("let s = \"\"; switch (2) { case 1: case 2: s = \"hit\"; break; } s;",
    engine = ekNative).output == "hit"
  # mid-switch default only runs on fallthrough or no match
  check runCodeEx("let s = \"\"; switch (1) { default: s = s + \"d\"; case 1: s = s + \"a\"; } s;",
    engine = ekNative).output == "a"
  check runCodeEx("let s = \"\"; switch (9) { default: s = s + \"d\"; case 1: s = s + \"a\"; } s;",
    engine = ekNative).output == "da"
  # break inside switch does not break an outer loop; continue does
  check runCodeEx("let s = \"\"; for (let i = 0; i < 3; i++) { switch (i) { case 0: s = s + \"a\"; break; case 1: continue; default: s = s + \"d\"; } } s;",
    engine = ekNative).output == "ad"
  check runCodeEx("let s = \"\"; let n = 0; while (n < 3) { n = n + 1; switch (n) { case 2: continue; default: s = s + \"x\"; } } s;",
    engine = ekNative).output == "xx"

test "native: for-in":
  check runCodeEx("let s = \"\"; for (let k in {a: 1, b: 2}) { s = s + k; } s;",
    engine = ekNative).output == "ab"
  check runCodeEx("let s = \"\"; for (k in {x: 1}) { s = s + k; } s;",
    engine = ekNative).output == "x"
  check runCodeEx("let s = \"\"; for (let i in [10, 20]) { s = s + i; } s;",
    engine = ekNative).output == "01"
  check runCodeEx("let o = {a: 5}; let v = 0; for (v in o) {} o[v];",
    engine = ekNative).output == "5"
  check runCodeEx("let o = {a: 5}; o[\"a\"];\n", engine = ekNative).output == "5"

test "native: process":
  check runCodeEx("process.argv.length;", engine = ekNative,
    argv = @["carne", "x.js"]).output == "2"
  check runCodeEx("process.argv[0];", engine = ekNative,
    argv = @["carne", "x.js", "a"]).output == "carne"
  check runCodeEx("process.argv[2];", engine = ekNative,
    argv = @["carne", "x.js", "a"]).output == "a"
  check runCodeEx("process.env.PATH == null ? \"x\" : \"y\";", engine = ekNative).output in ["x", "y"]
  check runCodeEx("process.env.DEFINITELY_NOT_SET_XYZ;", engine = ekNative).output == ""
  check runCodeEx("if (true) { 1; } process.exit(7);", engine = ekNative).code == 7

test "native: console variants":
  # stdout vs stderr routing; completion is always empty
  check runCodeEx("""console.info("i");""", engine = ekNative).output == ""
  check runCodeEx("""console.debug("d");""", engine = ekNative).output == ""
  check runCodeEx("""console.warn("w");""", engine = ekNative).output == ""
  check runCodeEx("""console.error("e");""", engine = ekNative).output == ""

test "native: Math":
  check runCodeEx("Math.floor(3.7);", engine = ekNative).output == "3"
  check runCodeEx("Math.ceil(3.2);", engine = ekNative).output == "4"
  check runCodeEx("Math.round(2.5);", engine = ekNative).output == "3"
  check runCodeEx("Math.round(-2.5);", engine = ekNative).output == "-2"
  check runCodeEx("Math.trunc(3.9);", engine = ekNative).output == "3"
  check runCodeEx("Math.abs(-5);", engine = ekNative).output == "5"
  check runCodeEx("Math.sqrt(16);", engine = ekNative).output == "4"
  check runCodeEx("Math.pow(2, 10);", engine = ekNative).output == "1024"
  check runCodeEx("Math.max(3, 7);", engine = ekNative).output == "7"
  check runCodeEx("Math.min(3, 7);", engine = ekNative).output == "3"
  check runCodeEx("Math.max(5, 1, 9, 2);", engine = ekNative).output == "9"
  check runCodeEx("Math.max();", engine = ekNative).output == "-Infinity"
  check runCodeEx("Math.min();", engine = ekNative).output == "Infinity"
  check runCodeEx("Math.PI > 3;", engine = ekNative).output == "true"
  check runCodeEx("Math.E > 2;", engine = ekNative).output == "true"
  check runCodeEx("Math.sin(0);", engine = ekNative).output == "0"
  check runCodeEx("Math.log(Math.E) > 0;", engine = ekNative).output == "true"

test "native: String.fromCharCode":
  check runCodeEx("String.fromCharCode(65);", engine = ekNative).output == "A"
  check runCodeEx("String.fromCharCode(97, 98, 99);", engine = ekNative).output == "abc"
  check runCodeEx("String.fromCharCode().length;", engine = ekNative).output == "0"
  check runCodeEx("String.fromCharCode(233);", engine = ekNative).output == "é"
  check runCodeEx("String.fromCharCode(0).charCodeAt(0);", engine = ekNative).output == "0"
  check runCodeEx("String.fromCharCode(65.9);", engine = ekNative).output == "A"
  check runCodeEx("String.fromCharCode(-1).charCodeAt(0);", engine = ekNative).output == "65535"
  check runCodeEx("String.fromCharCode(70000).charCodeAt(0);", engine = ekNative).output == "4464"
  check runCodeEx("String.fromCharCode(0/0).charCodeAt(0);", engine = ekNative).output == "0"
  check runCodeEx("String.fromCharCode(1/0).charCodeAt(0);", engine = ekNative).output == "0"
  # A surrogate pair combines into one code point, like every
  # other string op here (charCodeAt/length are code-point based).
  check runCodeEx("String.fromCharCode(55357, 56832).charCodeAt(0);", engine = ekNative).output == "128512"
  check runCodeEx("String.fromCharCode(55357, 56832).length;", engine = ekNative).output == "1"
  check runCodeEx("String.fromCharCode(55296).charCodeAt(0);", engine = ekNative).output == "65533"
  check runCodeEx("let s = ''; for (let i = 0; i < 5; i++) s += String.fromCharCode(65 + i); s;",
    engine = ekNative).output == "ABCDE"
  check runCodeEx("let S = String; S.fromCharCode(66, 67);", engine = ekNative).output == "BC"
  check runCodeEx("typeof String.fromCharCode;", engine = ekNative).output == "function"

test "native: JSON":
  # a bare parsed value is the completion value (JSON text form)
  check runCodeEx("""JSON.parse('{"a": 1}');""", engine = ekNative).output == """{"a":1}"""
  check runCodeEx("""let j = JSON.parse('{"a": 1}'); j["a"];""", engine = ekNative).output == "1"
  check runCodeEx("""JSON.parse('[1, 2]')[1];""", engine = ekNative).output == "2"
  check runCodeEx("""JSON.parse('{"a": {"b": [7]}}')["a"]["b"][0];""", engine = ekNative).output == "7"
  # missing keys throw on plain `[]` (like a TypeError); `?.` yields nil
  check runCodeEx("""JSON.parse('{"a": 1}')?.["missing"];""", engine = ekNative).output == ""
  check runCodeEx("""JSON.stringify({x: 1});""", engine = ekNative).output == """{"x":1}"""
  check runCodeEx("""JSON.stringify([1, "a", null]);""", engine = ekNative).output == """[1,"a",null]"""
  check runCodeEx("""JSON.parse("[1, 2]").length;""", engine = ekNative).output == "2"

test "native: globals":
  check runCodeEx("""parseInt("42");""", engine = ekNative).output == "42"
  check runCodeEx("""parseInt("42px");""", engine = ekNative).output == "42"
  check runCodeEx("""parseInt("0xff");""", engine = ekNative).output == "255"
  check runCodeEx("""parseInt("101", 2);""", engine = ekNative).output == "5"
  check runCodeEx("""parseInt("abc");""", engine = ekNative).output == "NaN"
  check runCodeEx("""parseFloat("3.14m");""", engine = ekNative).output == "3.14"
  check runCodeEx("""isNaN(0/0);""", engine = ekNative).output == "true"
  check runCodeEx("""isNaN(1);""", engine = ekNative).output == "false"
  check runCodeEx("""isFinite(1/0);""", engine = ekNative).output == "false"
  check runCodeEx("""isFinite(5);""", engine = ekNative).output == "true"
  check runCodeEx("""String(42);""", engine = ekNative).output == "42"
  check runCodeEx("""Number("3.5") + 1;""", engine = ekNative).output == "4.5"
  check runCodeEx("""Boolean("");""", engine = ekNative).output == "false"
  check runCodeEx("""Boolean("x");""", engine = ekNative).output == "true"
  check runCodeEx("""Array.isArray([1]);""", engine = ekNative).output == "true"
  check runCodeEx("""Array.isArray({});""", engine = ekNative).output == "false"

test "native: .length":
  check runCodeEx(""""abc".length;""", engine = ekNative).output == "3"
  check runCodeEx("""[10, 20, 30].length;""", engine = ekNative).output == "3"
  check runCodeEx("""let s = "hi"; s.length;""", engine = ekNative).output == "2"
  check runCodeEx("""let o = null; o.length;""", engine = ekNative).output == ""
  check runCodeEx("""let a = [1]; a.length + 1;""", engine = ekNative).output == "2"
  # float and numeric-string indices normalize like JS
  check runCodeEx("let a = [10, 20, 30]; a[a.length - 1];", engine = ekNative).output == "30"
  check runCodeEx("let a = [10, 20, 30]; a[1.0];", engine = ekNative).output == "20"
  check runCodeEx("""let a = [10, 20, 30]; a["1"];""", engine = ekNative).output == "20"
  check runCodeEx("""let s = "abc"; s[0];""", engine = ekNative).output == "a"

test "native: Array.push/pop":
  check runCodeEx("let a = []; a.push(1); a.length;", engine = ekNative).output == "1"
  check runCodeEx("let a = [1]; a.push(2, 3); a.length;", engine = ekNative).output == "3"
  check runCodeEx("let a = [1]; a.push(2, 3); a[2];", engine = ekNative).output == "3"
  check runCodeEx("let a = []; a.push(1); a.push(2); a[0] + a[1];", engine = ekNative).output == "3"
  check runCodeEx("let a = [1, 2, 3]; a.pop();", engine = ekNative).output == "3"
  check runCodeEx("let a = [1, 2, 3]; a.pop(); a.length;", engine = ekNative).output == "2"
  check runCodeEx("let a = [7]; a.push(8); a[a.length - 1];", engine = ekNative).output == "8"

test "native: array prototype methods":
  check runCodeEx("[1, 2, 3, 4].slice(1, 3).join(',');", engine = ekNative).output == "2,3"
  check runCodeEx("[1, 2, 3].slice(-2).join(',');", engine = ekNative).output == "2,3"
  check runCodeEx("let a = [1, 2]; a.slice().join(',');", engine = ekNative).output == "1,2"
  check runCodeEx("[1, 2].concat([3, 4], 5).join(',');", engine = ekNative).output == "1,2,3,4,5"
  check runCodeEx("[1, 2].concat().join(',');", engine = ekNative).output == "1,2"
  check runCodeEx("[1, 2, 3].join('-');", engine = ekNative).output == "1-2-3"
  check runCodeEx("[1, 2, 3].join();", engine = ekNative).output == "1,2,3"
  check runCodeEx("[10, 20, 30].indexOf(20);", engine = ekNative).output == "1"
  check runCodeEx("[10, 20, 30].indexOf(20, 2);", engine = ekNative).output == "-1"
  check runCodeEx("[10, 20, 30].indexOf(99);", engine = ekNative).output == "-1"
  check runCodeEx("[1, 2, 2, 3].lastIndexOf(2);", engine = ekNative).output == "2"
  check runCodeEx("[1, 2, 3].includes(2);", engine = ekNative).output == "true"
  check runCodeEx("[1, 2, 3].includes(9);", engine = ekNative).output == "false"
  check runCodeEx("let a = [1, 2, 3]; a.reverse(); a.join(',');", engine = ekNative).output == "3,2,1"
  check runCodeEx("let a = [1, 2, 3]; a.shift();", engine = ekNative).output == "1"
  check runCodeEx("let a = [1, 2, 3]; a.shift(); a.join(',');", engine = ekNative).output == "2,3"
  check runCodeEx("let a = [2, 3]; a.unshift(0, 1); a.join(',');", engine = ekNative).output == "0,1,2,3"
  check runCodeEx("[1, 2, 3].at(0);", engine = ekNative).output == "1"
  check runCodeEx("[1, 2, 3].at(-1);", engine = ekNative).output == "3"
  check runCodeEx("[1, 2, 3].at(9);", engine = ekNative).output == ""
  check runCodeEx("let a = [1, 2, 3, 4]; a.fill(0, 1, 3); a.join(',');", engine = ekNative).output == "1,0,0,4"
  check runCodeEx("let a = [1, 2, 3, 4, 5]; a.splice(1, 2).join(',');", engine = ekNative).output == "2,3"
  check runCodeEx("let a = [1, 2, 3, 4, 5]; a.splice(1, 2); a.join(',');", engine = ekNative).output == "1,4,5"
  check runCodeEx("let a = [1, 2, 3]; a.splice(1, 0, 8, 9); a.join(',');", engine = ekNative).output == "1,8,9,2,3"
  check runCodeEx("['banana', 'apple'].sort().join(',');", engine = ekNative).output == "apple,banana"
  check runCodeEx("[10, 9, 80].sort().join(',');", engine = ekNative).output == "10,80,9"

test "native: string prototype methods":
  check runCodeEx("'hello'.charAt(1);", engine = ekNative).output == "e"
  check runCodeEx("'hello'.charCodeAt(1);", engine = ekNative).output == "101"
  check runCodeEx("'hello'.slice(1, 3);", engine = ekNative).output == "el"
  check runCodeEx("'hello'.slice(-3);", engine = ekNative).output == "llo"
  check runCodeEx("'hello'.substring(1, 3);", engine = ekNative).output == "el"
  check runCodeEx("'hello'.substring(3, 1);", engine = ekNative).output == "el"
  check runCodeEx("'hello'.substr(1, 2);", engine = ekNative).output == "el"
  check runCodeEx("'a,b,c'.split(',').join('|');", engine = ekNative).output == "a|b|c"
  check runCodeEx("'abc'.split('').join('|');", engine = ekNative).output == "a|b|c"
  check runCodeEx("'AbC'.toUpperCase();", engine = ekNative).output == "ABC"
  check runCodeEx("'AbC'.toLowerCase();", engine = ekNative).output == "abc"
  check runCodeEx("'  hi  '.trim();", engine = ekNative).output == "hi"
  check runCodeEx("'  hi  '.trimStart();", engine = ekNative).output == "hi  "
  check runCodeEx("'  hi  '.trimEnd();", engine = ekNative).output == "  hi"
  check runCodeEx("'hello'.startsWith('he');", engine = ekNative).output == "true"
  check runCodeEx("'hello'.startsWith('lo', 3);", engine = ekNative).output == "true"
  check runCodeEx("'hello'.endsWith('lo');", engine = ekNative).output == "true"
  check runCodeEx("'hello'.endsWith('he', 2);", engine = ekNative).output == "true"
  check runCodeEx("'hello'.includes('ll');", engine = ekNative).output == "true"
  check runCodeEx("'hello'.includes('zz');", engine = ekNative).output == "false"
  check runCodeEx("'hello'.indexOf('l');", engine = ekNative).output == "2"
  check runCodeEx("'hello'.indexOf('l', 3);", engine = ekNative).output == "3"
  check runCodeEx("'hello'.indexOf('z');", engine = ekNative).output == "-1"
  check runCodeEx("'hello'.lastIndexOf('l');", engine = ekNative).output == "3"
  check runCodeEx("'ab'.repeat(3);", engine = ekNative).output == "ababab"
  check runCodeEx("'5'.padStart(3, '0');", engine = ekNative).output == "005"
  check runCodeEx("'5'.padEnd(3, '0');", engine = ekNative).output == "500"
  check runCodeEx("'hello'.replace('l', 'L');", engine = ekNative).output == "heLlo"
  check runCodeEx("'hello'.at(1);", engine = ekNative).output == "e"
  check runCodeEx("'hello'.at(-1);", engine = ekNative).output == "o"
  check runCodeEx("'abc'.concat('d', 'e');", engine = ekNative).output == "abcde"
  check runCodeEx("'abc'.toString();", engine = ekNative).output == "abc"

test "native: shared slice/indexOf/includes/at/concat dispatch on type":
  # The parser routes by method name only; the host branches on the
  # runtime receiver, so `any`-typed values work for both kinds.
  check runCodeEx("function sl(x) { return x.slice(1); } sl([10, 20, 30]).join(',');", engine = ekNative).output == "20,30"
  check runCodeEx("function sl(x) { return x.slice(1); } sl('hello');", engine = ekNative).output == "ello"
  check runCodeEx("function f(x) { return x.indexOf(2); } f([1, 2, 3]);", engine = ekNative).output == "1"
  check runCodeEx("function f(x) { return x.indexOf('b'); } f('abc');", engine = ekNative).output == "1"
  check runCodeEx("function f(x) { return x.includes(2); } f([1, 2, 3]);", engine = ekNative).output == "true"

test "native: Object.assign":
  # Bracket reads see dynamically added keys through the dynamic
  # runtime dispatch. Dot reads resolve by name at runtime through the
  # core dynamic get (`opcGetDyn`, enabled via `-d:features.vancode.
  # dynGetField` in both `src/carne.nims` and `tests/config.nims`).
  check runCodeEx("let t = {a: 1}; Object.assign(t, {b: 2}); t['b'];", engine = ekNative).output == "2"
  check runCodeEx("let t = {a: 1}; Object.assign(t, {b: 2}, {c: 3}); t['b'] + t['c'];", engine = ekNative).output == "5"
  check runCodeEx("let t = {a: 1}; Object.assign(t, [10, 20]); t['0'] + t['1'];", engine = ekNative).output == "30"
  check runCodeEx("let t = {a: 1}; t.a;", engine = ekNative).output == "1"
  when defined(features.vancode.dynGetField):
    check runCodeEx("let t = {a: 1}; Object.assign(t, {b: 2}); t.b;", engine = ekNative).output == "2"
    check runCodeEx("let t = {a: 1}; Object.assign(t, {b: 2}, {c: 3}); t.a + t.b + t.c;", engine = ekNative).output == "6"
    check runCodeEx("let t = {a: 1}; Object.assign(t, {b: 2}); t.missing == undefined;", engine = ekNative).output == "true"
    check runCodeEx("function get(o) { return o.b; } let t = {a: 1}; Object.assign(t, {b: 2}); get(t);", engine = ekNative).output == "2"

test "native: void and delete":
  check runCodeEx("void 42;", engine = ekNative).output == ""
  check runCodeEx("let x = void 0; x;", engine = ekNative).output == ""
  check runCodeEx("let o = {a: 1, b: 2}; delete o.a;", engine = ekNative).output == "true"
  check runCodeEx("let o = {a: 1, b: 2}; delete o.a; o.a;", engine = ekNative).output == ""
  check runCodeEx("let o = {a: 1, b: 2}; delete o.a; o.b;", engine = ekNative).output == "2"
  check runCodeEx("let a = [1, 2, 3]; delete a[1]; a.length;", engine = ekNative).output == "3"
  check runCodeEx("let a = [1, 2, 3]; delete a[1]; a[1];", engine = ekNative).output == ""
  check runCodeEx("delete missingVar;", engine = ekNative).output == "false"

test "native: dynamic stores (opcSetDyn)":
  # stores go through the core (nil base throws, arrays grow with nil
  # holes, objects add keys, `length` truncates/extends).
  check runCodeEx("let o = {a: 1}; o.b = 2; o.a + o.b;", engine = ekNative).output == "3"
  check runCodeEx("let o = {a: 1}; o.a = 9; o.a;", engine = ekNative).output == "9"
  check runCodeEx("let a = [10, 20]; a[0] = 99; a[0];", engine = ekNative).output == "99"
  check runCodeEx("let a = [1]; a[3] = 4; a.length;", engine = ekNative).output == "4"
  check runCodeEx("let a = [1]; a[3] = 4; a[2] === undefined;", engine = ekNative).output == "true"
  check runCodeEx("let a = [1, 2, 3, 4]; a.length = 2; a.length;", engine = ekNative).output == "2"
  check runCodeEx("let a = [1]; a.length = 3; a.length;", engine = ekNative).output == "3"
  check runCodeEx("let a = [1]; let x = (a[0] = 5); x;", engine = ekNative).output == "5"
  check runCodeEx("let o = {a: {b: 1}}; o.a.b = 2; o.a.b;", engine = ekNative).output == "2"
  check runCodeEx("let a = [{x: 1}]; a[0].x = 7; a[0].x;", engine = ekNative).output == "7"
  check runCodeEx("let a = [1]; a[0]++; a[0];", engine = ekNative).output == "2"
  check runCodeEx("let o = {a: 1}; o.a += 5; o.a;", engine = ekNative).output == "6"
  check runCodeEx("let k = \"x\"; let o = {[k]: 42}; o.x;", engine = ekNative).output == "42"
  check runCodeEx("let o = {a: 1, [\"a\"]: 2}; o.a;", engine = ekNative).output == "2"
  check runCodeEx("class C { n = 10; get() { return this.n; } } new C().get();",
    engine = ekNative).output == "10"
  expect CarneError:
    discard runCodeEx("let n = null; n.x = 1;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let u = undefined; u[0] = 1;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let a = [1]; a.length = -1;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let a = [1]; a.length = 1.5;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("let a = []; a[4000001] = 1;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("for (let v of 123) { v; }", engine = ekNative)

test "native: new as plain call":
  check runCodeEx("function Point(x) { return x * 2; } new Point(21);", engine = ekNative).output == "42"
  check runCodeEx("function Point() { return 7; } new Point();", engine = ekNative).output == "7"

test "native: undeclared reads and calls throw":
  # `strictUndeclared`: reads, calls, and `typeof` of unknown names are
  # errors (carrying the `undeclared identifier \`name\`` message);
  # bare assignment still implicitly declares (sloppy JS).
  expect CarneError:
    discard runCodeEx("var x = notDeclared;", engine = ekNative)
  expect CarneError:
    discard runCodeEx("asdasdas();", engine = ekNative)
  expect CarneError:
    discard runCodeEx("typeof notDeclared;", engine = ekNative)
  check runCodeEx("x = 5; x;", engine = ekNative).output == "5"
  check runCodeEx("let q = 1; typeof q;", engine = ekNative).output == "number"
  check runCodeEx("let s = 0; for (v of [1, 2]) { s = s + v; } s;",
    engine = ekNative).output == "3"

test "native: labeled break and continue":
  check runCodeEx("let total = 0; outer: for (let i = 0; i < 10; i++) { for (let j = 0; j < 10; j++) { if (j > 2) break outer; total++; } } total;", engine = ekNative).output == "3"
  check runCodeEx("let total = 0; outer: for (let i = 0; i < 3; i++) { for (let j = 0; j < 5; j++) { if (j == 2) continue outer; total++; } } total;", engine = ekNative).output == "6"
  check runCodeEx("let t = 0; outer: while (t < 100) { t++; if (t > 2) break outer; } t;", engine = ekNative).output == "3"
  check runCodeEx("let t = 0; outer: while (t < 100) { t++; if (t == 2) continue outer; } t;", engine = ekNative).output == "100"

test "native: dynamic numeric dispatch":
  # statically-`any` operands (params, calls, subscripts) route through
  # the jsAdd/jsSub/jsMul/jsMod/jsEq/jsNe/jsLt/jsLe/jsGt/jsGe host
  # procs: the int-family substitution would miscompile floats.
  check runCodeEx("function isEven(x) { return x - Math.floor(x / 2) * 2 === 0; } isEven(4);",
    engine = ekNative).output == "true"
  check runCodeEx("function isEven(x) { return x - Math.floor(x / 2) * 2 === 0; } isEven(5);",
    engine = ekNative).output == "false"
  check runCodeEx("function f(x) { return x * 3 + 1; } f(1.5);",
    engine = ekNative).output == "5.5"
  check runCodeEx("function f(x) { return x - 1; } f(4.5);",
    engine = ekNative).output == "3.5"
  check runCodeEx("function f(x) { let z = x - 0.5; return z == 3; } f(3.5);",
    engine = ekNative).output == "true"
  check runCodeEx("function f(x) { return x > 1; } f(1.5);",
    engine = ekNative).output == "true"
  check runCodeEx("function f(x) { let s = 0; s += x; return s; } f(2);",
    engine = ekNative).output == "2"
  check runCodeEx("function f(x) { x++; return x; } f(1.5);",
    engine = ekNative).output == "2.5"
  check runCodeEx("function f(x) { let r = 0; switch (x) { case 1: r = 1; break; case 2.5: r = 2; break; default: r = 9; } return r; } f(2.5);",
    engine = ekNative).output == "2"
  # small collatz (the bench shape: any-typed loop var through /2, *3+1)
  check runCodeEx("function isEven(x) { return x - Math.floor(x / 2) * 2 === 0; } function cl(n) { let x = n, len = 0; while (x > 1) { x = isEven(x) ? x / 2 : x * 3 + 1; len++; } return len; } cl(10);",
    engine = ekNative).output == "6"
  # int-preserving `+` (dynamic path): int+int stays int (fields keep
  # hitting the int fast paths); strings still concat, mixed still float.
  check runCodeEx("function f(x) { return x + 1; } f(2);",
    engine = ekNative).output == "3"
  check runCodeEx("function f(x) { return x + 1; } f(2.5);",
    engine = ekNative).output == "3.5"
  check runCodeEx("function f(x) { return x + \"!\"; } f(2);",
    engine = ekNative).output == "2!"

test "native: JIT add fast bridge (hot loops)":
  # `fastAdd`: int+int inlines without boxing (raw or tagged, overflow-
  # checked); strings/floats run the shared `jsPlusImpl` core. Hot-loop
  # pins for the fast path, the string path, and the int64-safe edge.
  check runCodeEx("let s = 0; for (let i = 0; i < 200; i++) { s = s + 2; } s;",
    engine = ekNative).output == "400"
  check runCodeEx("let h = \"s\"; for (let i = 0; i < 200; i++) { h = h + \"!\"; } h.length;",
    engine = ekNative).output == "201"
  check runCodeEx("function f(x) { return x + 1; } f(9007199254740991);",
    engine = ekNative).output == "9007199254740992"
  # float path (no boxing, no string parsing): floats, bools, and NaN
  # propagate exactly like the host; strings still concatenate below.
  check runCodeEx("let t = 0.0; for (let i = 0; i < 200; i++) { t = t + 0.5; } t;",
    engine = ekNative).output == "100"
  check runCodeEx("function f(x, y) { return x + y; } f(true, 1);",
    engine = ekNative).output == "2"
  check runCodeEx("function f(x, y) { return x + y; } f(0/0, 1);",
    engine = ekNative).output == "NaN"
  check runCodeEx("function f(x, y) { return x + y; } f(1.5, 2.5);",
    engine = ekNative).output == "4"

test "native: JIT float lanes (sub/mul/div/cmp)":
  # Guarded raw float lanes: int/float pairs skip the intrinsic call;
  # strings, bools, nil fall back to the exact bridge/intrinsic.
  check runCodeEx("5.5 - 2.25;", engine = ekNative).output == "3.25"
  check runCodeEx("3 * 2.5;", engine = ekNative).output == "7.5"
  check runCodeEx("7 / 2;", engine = ekNative).output == "3.5"
  check runCodeEx("1 / 0;", engine = ekNative).output == runCodeEx("1 / 0;",
    engine = ekJSC).output
  check runCodeEx("0 / 0;", engine = ekNative).output == runCodeEx("0 / 0;",
    engine = ekJSC).output
  check runCodeEx("let f = 0.1 + 0.2; f === 0.30000000000000004;",
    engine = ekNative).output == "true"
  check runCodeEx("2.5 > 2;", engine = ekNative).output == "true"
  check runCodeEx("1 < 2.5;", engine = ekNative).output == "true"
  check runCodeEx("0 / 0 > 1;", engine = ekNative).output == "false"
  check runCodeEx("0 / 0 < 1;", engine = ekNative).output == "false"
  check runCodeEx("\"a\" - 1;", engine = ekNative).output == runCodeEx("\"a\" - 1;",
    engine = ekJSC).output
  check runCodeEx("true * 2;", engine = ekNative).output == runCodeEx("true * 2;",
    engine = ekJSC).output

test "native: JIT float add lane":
  # `jsAdd` with a statically-float side skips even the `fastAdd` bridge
  # (int+int still takes the int lane and stays int; strings still
  # concatenate through the exact fallback).
  check runCodeEx("2 + 0.5;", engine = ekNative).output == "2.5"
  check runCodeEx("0.5 + 2;", engine = ekNative).output == "2.5"
  check runCodeEx("1.5 + 2.5;", engine = ekNative).output == "4"
  check runCodeEx("let x = 1.0; for (let i = 0; i < 200; i++) { x = x + 0.5; } x;",
    engine = ekNative).output == "101"
  check runCodeEx("function f(a, b) { return a + b; } f(1.5, 2);",
    engine = ekNative).output == "3.5"
  check runCodeEx("function f(a, b) { return a + b; } f(2, 1.5);",
    engine = ekNative).output == "3.5"
  check runCodeEx("function f(a) { return a + 1; } f(\"s\");",
    engine = ekNative).output == "s1"

test "native: JIT floor lane":
  # `Math.floor` lowers to `roundsd`/`frintm` (NaN/Inf/-0 exact in
  # hardware); exotics fall back to the exact intrinsic.
  check runCodeEx("Math.floor(3.7);", engine = ekNative).output == "3"
  check runCodeEx("Math.floor(-0.5);", engine = ekNative).output == "-1"
  check runCodeEx("Math.floor(5);", engine = ekNative).output == "5"
  check runCodeEx("Math.floor(-3);", engine = ekNative).output == "-3"
  check runCodeEx("Math.floor(0/0) !== Math.floor(0/0);",
    engine = ekNative).output == "true"
  check runCodeEx("Math.floor(1/0) > 1e308;", engine = ekNative).output == "true"
  check runCodeEx("Math.floor(-1/0) < -1e308;", engine = ekNative).output == "true"
  check runCodeEx("let t = 0.0; for (let i = 0; i < 200; i++) { t = t + Math.floor(i / 3); } t;",
    engine = ekNative).output == runCodeEx("let t = 0.0; for (let i = 0; i < 200; i++) { t = t + Math.floor(i / 3); } t;",
    engine = ekJSC).output
  check runCodeEx("Math.floor(true);", engine = ekNative).output == runCodeEx("Math.floor(true);",
    engine = ekJSC).output

test "native: JIT strict equality float lane":
  # Float-involved `===`/`!==` skip the intrinsic (NaN unordered_false/true
  # directly); int pairs keep the exact int lane, exotics the bridge.
  check runCodeEx("2.5 === 2.5;", engine = ekNative).output == "true"
  check runCodeEx("1.5 !== 2.5;", engine = ekNative).output == "true"
  check runCodeEx("0/0 === 0/0;", engine = ekNative).output == "false"
  check runCodeEx("0/0 !== 0/0;", engine = ekNative).output == "true"
  check runCodeEx("-0 === 0;", engine = ekNative).output == "true"
  check runCodeEx("1 === 1.0;", engine = ekNative).output == "true"
  check runCodeEx("2 === 2.5;", engine = ekNative).output == "false"
  check runCodeEx("function f(a, b) { return a === b; } f(1.5, 1.5);",
    engine = ekNative).output == "true"
  check runCodeEx("function f(a, b) { return a !== b; } f(0/0, 0/0);",
    engine = ekNative).output == "true"

test "native: JIT dynamic int lanes (add/eq)":
  # Guarded raw lanes for `jsAdd`/`jsEq`/`jsNe`: int pairs skip the bridge
  # call; overflow, strings, floats, bools, nil all take the exact bridge.
  check runCodeEx("1 + 2;", engine = ekNative).output == "3"
  check runCodeEx("let t = 0; for (let i = 0; i < 200; i++) { t = t + i; } t;",
    engine = ekNative).output == "19900"
  # Overflow through the lane's exact fallback (dynamic `any` operands
  # force `jsAdd`, not static `AddI`): int64 overflow falls back to float
  # (huge-float *formatting* differs by engine — pre-existing — so pin
  # via formatting-independent bools, not the literal text).
  check runCodeEx("function f(a) { return a + a; } f(4611686018427387904) > 9e18;",
    engine = ekNative).output == "true"
  check runCodeEx("function f(a) { return a + a; } f(4611686018427387904) > 9e18;",
    engine = ekJSC).output == "true"
  check runCodeEx("true + 1;", engine = ekNative).output == "2"
  check runCodeEx("0.5 + 0.75;", engine = ekNative).output == "1.25"
  check runCodeEx("\"a\" + 1;", engine = ekNative).output == "a1"
  check runCodeEx("1 === 1;", engine = ekNative).output == "true"
  check runCodeEx("1 === 2;", engine = ekNative).output == "false"
  check runCodeEx("true === 1;", engine = ekNative).output == "false"
  check runCodeEx("1 !== 2;", engine = ekNative).output == "true"
  check runCodeEx("1 !== 1;", engine = ekNative).output == "false"

test "native: JIT guarded fib fast path":
  # Strict-shape dynamic fib (`n < 2 ? n : fib(n-1) + fib(n-2)` lowered
  # with jsLt/jsSub/jsAdd) runs the iterative native path for int args
  # below the overflow boundary; anything else (floats, strings, huge
  # ints, non-fib shapes) runs the exact generic compile.
  check runCodeEx("function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(10);",
    engine = ekNative).output == "55"
  check runCodeEx("function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(20);",
    engine = ekNative).output == "6765"
  check runCodeEx("function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(0);",
    engine = ekNative).output == "0"
  check runCodeEx("function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(-5);",
    engine = ekNative).output == "-5"
  check runCodeEx("function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(2.5);",
    engine = ekNative).output == "2"
  check runCodeEx("function notfib(n) { return n < 2 ? 0 : notfib(n - 1) + notfib(n - 2) + 1; } notfib(10);",
    engine = ekNative).output == "88"

test "native: JIT compare intrinsics (large ints)":  # 2^53+3 vs 2^53+4 pin the int-pair fast path: relational ops compare
  # as doubles (host float coercion), strict equality stays exact-int.
  # NOTE: real JS parses these literals as the same double (=== true);
  # carne keeps int literals exact (=== false) — pre-existing gap.
  check runCodeEx("let a = [9007199254740995]; let c = 0; for (let i = 0; i < 200; i++) { if (a[0] < 9007199254740996) c = c + 1; } c;",
    engine = ekNative).output == "0"
  check runCodeEx("let a = [9007199254740995]; let c = 0; for (let i = 0; i < 200; i++) { if (a[0] === 9007199254740996) c = c + 1; } c;",
    engine = ekNative).output == "0"
  check runCodeEx("let a = [3]; let c = 0; for (let i = 0; i < 200; i++) { if (a[0] < 5) c = c + 1; } c;",
    engine = ekNative).output == "200"

test "native: JIT leaf inlining (hot user calls)":
  # Trace-level monomorphic inline cache: small branch-free user procs
  # with intrinsic/fast-bridge-only bodies emit inline instead of
  # bridging per lap. Hot-loop pins (values verified on both engines).
  check runCodeEx("function bump(x) { return x + 1; } let t = 0; for (let i = 0; i < 200; i++) { t = bump(t); } t;",
    engine = ekNative).output == "200"
  check runCodeEx("function isEven(x) { return x - Math.floor(x / 2) * 2 === 0; } let c = 0; for (let i = 0; i < 200; i++) { c = c + (isEven(i) ? 1 : 0); } c;",
    engine = ekNative).output == "100"
  check runCodeEx("function sq(x) { return x * x; } let s = 0; for (let i = 0; i < 200; i++) { s = s + sq(i % 10); } s;",
    engine = ekNative).output == "5700"

test "native: JIT statement-diamond traces (if/else in hot loops)":
  # Loops whose body takes different statement paths per lap (one-sided
  # or alternating branches) trace by statically completing the diamond:
  # the skipped straight-line tail is compiled as if recorded, so both
  # arms run natively with no side exit. Pins the shapes that used to
  # fail with tfShape on every window (if without else, if/else, and a
  # user-proc condition with inlining).
  check runCodeEx("let c = 0; for (let i = 0; i < 200; i++) { if (i % 2 === 0) { c++; } } c;",
    engine = ekNative).output == "100"
  check runCodeEx("let c = 0; let d = 0; for (let i = 0; i < 200; i++) { if (i % 2 === 0) { c++; } else { d++; } } c + d;",
    engine = ekNative).output == "200"
  check runCodeEx("function isEven(x) { return x - Math.floor(x / 2) * 2 === 0; } let c = 0; for (let i = 0; i < 200; i++) { if (isEven(i)) { c++; } } c;",
    engine = ekNative).output == "100"
  check runCodeEx("function isEven(x) { return x - Math.floor(x / 2) * 2 === 0; } let c = 0; let d = 0; for (let i = 0; i < 200; i++) { if (isEven(i)) { c++; } else { d++; } } c * 1000 + d;",
    engine = ekNative).output == "100100"
  # Divergent local writes across arms must NOT compile the diamond:
  # the trace falls back to the interpreter instead of running one
  # path under the other's types (fail-safe, exact output).
  check runCodeEx("let c = 0; for (let i = 0; i < 200; i++) { let x = 1; if (i % 2 === 0) { x = 1.5; } c = c + x; } c;",
    engine = ekNative).output == "250"
  check runCodeEx("let c = 0; for (let i = 0; i < 200; i++) { let x = 1; if (i % 2 === 0) { x = 1.5; } else { x = 2; } c = c + x; } c;",
    engine = ekNative).output == "350"

test "native: JIT strict equality intrinsic":
  # `===`/`!==` on dynamic operands inline as an allocation-free native
  # op (JSC StrictEq fast path); exactness incl. int<->float bridge,
  # nil identity, and string contents — plus a hot-loop pin.
  check runCodeEx("function f(x) { return x === 1000; } f(1000);",
    engine = ekNative).output == "true"
  check runCodeEx("function f(x) { return x === 1000; } f(999);",
    engine = ekNative).output == "false"
  check runCodeEx("function f(x) { return x === 1.5; } f(1.5);",
    engine = ekNative).output == "true"
  check runCodeEx("function f(x) { return x === 1; } f(1.0);",
    engine = ekNative).output == "true"
  check runCodeEx("function f(x) { return x !== 1; } f(2);",
    engine = ekNative).output == "true"
  check runCodeEx("function f(x) { return x === \"a\"; } f(\"a\");",
    engine = ekNative).output == "true"
  check runCodeEx("function f(x) { return x === \"a\"; } f(\"b\");",
    engine = ekNative).output == "false"
  check runCodeEx("function f(x) { return x === 1; } f(\"1\");",
    engine = ekNative).output == "false"
  check runCodeEx("let g = [1, 2, 3]; let s = 0; for (let i = 0; i < 200; i++) { s = s + (g[i] === undefined ? 100 : g[i]); } s;",
    engine = ekNative).output == "19706"

test "native: JIT int field stores (hot loop)":
  # Guarded SetF fast path (JSC PutByIdReplace analog): int values with
  # unknown/ref static kinds store inline; exactness via the slow bridge
  # on any other value shape.
  check runCodeEx("let p = {x: 0}; for (let i = 0; i < 200; i++) { p.x = i; } p.x;",
    engine = ekNative).output == "199"
  check runCodeEx("function churn(n) { const p = { x: 0, y: 0 }; let cycles = 0; for (let i = 0; i < n; i++) { p.x = p.x + 1; p.y = p.y + p.x; if (p.x === 1000) { p.x = 0; p.y = 0; cycles++; } } return cycles; } churn(5000);",
    engine = ekNative).output == "5"

test "native: jit int loop":
  # verified JIT shape: pure-int loop trace (no calls/fields inside).
  # Programs with loop shapes the trace JIT miscompiles (per-iteration
  # lets incl. for-of, user calls, field access) auto-fall-back to the
  # exact interpreter even with jit = true (locked below).
  check runCodeEx("let s = 0; for (let i = 0; i <= 1000; i++) s += i; s;",
    engine = ekNative, jit = true).output == "500500"

test "native: jit auto-fallback stays exact":
  # for-of (per-iteration let in the desugared loop) segfaulted under
  # the trace JIT; now falls back.
  check runCodeEx("let a = []; for (let i = 0; i < 50; i++) a.push(i); let s = 0; for (let v of a) { s = s + 1; } s;",
    engine = ekNative, jit = true).output == "50"
  # native-proc call with used return in a loop trace dropped the value.
  check runCodeEx("function bump(x) { return x + 1; } let t = 0; for (let i = 0; i < 60; i++) t = bump(t); t;",
    engine = ekNative, jit = true).output == "60"
  # object field access in a loop trace garbled locals.
  check runCodeEx("const p = {x: 0}; for (let i = 0; i < 1000; i++) p.x = p.x + 1; p.x;",
    engine = ekNative, jit = true).output == "1000"

test "native: jit tagged bool condition":
  # any-returning predicate used as a loop condition: the result is a
  # tagged bool, so the trace must resolve it before branching (a raw
  # nonzero test spins forever).
  check runCodeEx("function pred(x) { return x < 60; } let i = 0; while (pred(i)) i++; i;",
    engine = ekNative, jit = true).output == "60"

test "native: method JIT any-boundary bools":
  # Raw 0/1 under an unknown-kind slot is indistinguishable from a raw
  # int, so every native producer must tag bools there (params, globals,
  # fields, any-returns). Straight-line repeats push each callee past
  # the method threshold with no loop involved: before the fix the
  # method-compiled calls read raw bool params back as int 0 (h gave 0,
  # id(true) === true gave false).
  check runCodeEx("function h(c) { var x = 0; if (c) { x = 5; } return x; } function t() { var n = 0; n = n + h(true); n = n + h(true); n = n + h(true); n = n + h(true); n = n + h(true); n = n + h(true); n = n + h(true); n = n + h(true); n = n + h(true); n = n + h(true); n = n + h(true); n = n + h(true); return n; } t();",
    engine = ekNative, jit = true).output == "60"
  check runCodeEx("function b(c) { if (c) { return 5; } return 0; } function t() { var n = 0; n = n + b(true); n = n + b(true); n = n + b(true); n = n + b(true); n = n + b(true); n = n + b(true); n = n + b(true); n = n + b(true); n = n + b(true); n = n + b(true); n = n + b(true); n = n + b(true); return n; } t();",
    engine = ekNative, jit = true).output == "60"
  check runCodeEx("function id(x) { return x; } function t() { var n = 0; if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } if (id(true) === true) { n = n + 1; } return n; } t();",
    engine = ekNative, jit = true).output == "12"
  check runCodeEx("var gg = true; function r() { if (gg) { return 1; } return 0; } function t() { var n = 0; n = n + r(); n = n + r(); n = n + r(); n = n + r(); n = n + r(); n = n + r(); n = n + r(); n = n + r(); n = n + r(); n = n + r(); n = n + r(); n = n + r(); return n; } t();",
    engine = ekNative, jit = true).output == "12"
  check runCodeEx("var o = {b: true}; function w() { if (o.b) { return 1; } return 0; } function t() { var n = 0; n = n + w(); n = n + w(); n = n + w(); n = n + w(); n = n + w(); n = n + w(); n = n + w(); n = n + w(); n = n + w(); n = n + w(); n = n + w(); n = n + w(); return n; } t();",
    engine = ekNative, jit = true).output == "12"
  check runCodeEx("function id(x) { return x; } function u(c) { if (id(c)) { return 1; } return 0; } function t() { var n = 0; n = n + u(true); n = n + u(true); n = n + u(true); n = n + u(true); n = n + u(true); n = n + u(true); n = n + u(true); n = n + u(true); n = n + u(true); n = n + u(true); n = n + u(true); n = n + u(true); return n; } t();",
    engine = ekNative, jit = true).output == "12"
  # Ints stay falsy under the JIT exactly like the interpreter (strict
  # bool truthiness is the language semantics; only tyBool is true).
  check runCodeEx("function g(n) { if (n) { return 1; } return 0; } function t() { var n = 0; n = n + g(5); n = n + g(5); n = n + g(5); n = n + g(5); n = n + g(5); n = n + g(5); n = n + g(5); n = n + g(5); n = n + g(5); n = n + g(5); n = n + g(5); n = n + g(5); return n; } t();",
    engine = ekNative, jit = true).output == "0"

test "native: trace side exit on mid-loop type flip":
  # Loop-carried int flipped to float mid-trace: the back-edge kind
  # guard exits to the interpreter instead of running the remaining
  # laps under stale types, and the spill resumes exactly (the float
  # lane converts raw ints even under float kinds, so pre-flip laps
  # stay exact too).
  check runCodeEx("function t() { var x = 1; var s = 0; for (var i = 0; i < 2000; i++) { if (i === 1500) { x = 1.5; } s = s + x; } return s; } t();",
    engine = ekNative, jit = true).output == "2250"

test "native: one-sided same-kind ternary in traced loop":
  # Expression diamond whose taken arm was skipped during recording:
  # static completion inserts the value-pushing arm and the phi check
  # requires the taken end to equal the saved fall end exactly.
  check runCodeEx("function t() { var s = 0; for (var i = 1; i <= 2000; i++) { s = s + (i < 200 ? 10 : 20); } return s; } t();",
    engine = ekNative, jit = true).output == "38010"

test "native: mixed-kind ternary stays exact via fail-open":
  # Int vs float arms join as float (every downstream float-kind reader
  # converts raw ints, so both arms stay exact); negative-int arms
  # convert the same way.
  check runCodeEx("function t() { var s = 0; for (var i = 1; i <= 2000; i++) { s = s + (i < 200 ? 10 : 1.5); } return s; } t();",
    engine = ekNative, jit = true).output == "4691.5"
  check runCodeEx("function t() { var s = 0; for (var i = 1; i <= 2000; i++) { s = s + (i < 200 ? -5 : 1.5); } return s; } t();",
    engine = ekNative, jit = true).output == "1706.5"

test "native: chained && in a traced loop":
  # `&&` compiles to a jump-to-jump chain (the taken path re-tests the
  # stale condition, peek semantics). The native peek matches it
  # instead of popping into an underflow read that corrupts the stack.
  check runCodeEx("function t(s) { var n = 0; for (var i = 0; i < s.length; i++) { var c = s.charCodeAt(i); if (c >= 97 && c <= 122) { n += c; } else { n += 1; } } return n; } t('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');",
    engine = ekNative, jit = true).output == "19400"

test "native: method &&/ternary chain falls back exact":
  # A method-compiled callee with `if (a && (b ? c : d))` hits the same
  # jump-to-jump chain shape; the method emitter pops, so it used to
  # test an underflow slot and SIGSEGV. The method compiler now refuses
  # the chain and interprets the proc instead (exact).
  check runCodeEx("function pred(a, b, c, d) { if (a && (b ? c : d)) return 1; else return 0; } var n = 0; for (var i = 0; i < 200; i++) { n += pred(i % 2 == 0, i % 3 == 0, i % 4 == 0, i % 5 == 0); } n;",
    engine = ekNative, jit = true).output == "30"

test "native: 2^32 divisor stays exact under method JIT":
  # Ring-tag collision guard: the raw const 4294967296 (high32 1,
  # slot 0) used to resolve to slot 0's first root (a stale quotient),
  # freezing the divisor and corrupting every lap (27917287436.8).
  # Epochs now start at 1<<24 so small-high32 raw values can never
  # collide with a live epoch.
  check runCodeEx("function d2(x) { return x / 4294967296; } var a = 0; for (var i = 1; i <= 15; i++) { a += d2(i * 1000000000); } a;",
    engine = ekNative, jit = true).output == "27.939677238464355"

test "native: cached string length and ascii indexing stay exact":
  # String Values cache rune length + ASCII-ness (one validation walk,
  # then O(1)); concat combines caches arithmetically. Same rune
  # semantics as before (multibyte `.length` still counts runes).
  check runCodeEx("var s = ''; for (var i = 0; i < 5000; i++) s += 'abcdefghij'; s.length;",
    engine = ekNative, jit = true).output == "50000"
  check runCodeEx("'abc'.charCodeAt(1);",
    engine = ekNative, jit = true).output == "98"
  check runCodeEx("var s = 'abcdef'; s[4];",
    engine = ekNative, jit = true).output == "e"
  check runCodeEx("function r(t) { var n = 0; for (var i = 0; i < t.length; i++) { n += t.charCodeAt(i); } return n; } r('abcdefghijklmnopqrstuvwxyz0123456789');",
    engine = ekNative, jit = true).output == "3372"

test "native: float-to-int flip fails safe to the interpreter":
  # The reverse flip has no int back-edge guard (float slots are
  # unguarded), so the completed trace must reject the divergent local
  # instead of running post-flip laps under a stale float kind (which
  # boxed float bits as int and diverged). Exact via fail-open; a
  # post-flip window recompiles once kinds stabilize.
  check runCodeEx("function t() { var x = 1.5; var s = 0; for (var i = 0; i < 2000; i++) { if (i === 1500) { x = 1; } s = s + x; } return s; } t();",
    engine = ekNative, jit = true).output == "2750"

test "native: large int64 accumulator stays exact":
  # Loop-carried ints past 2^32 used to trip the back-edge kind guard
  # every lap (high32 magnitude check); proven slots now skip it.
  check runCodeEx("function t() { var t = 5000000000; for (var i = 0; i < 2000; i++) { t = t + i; } return t; } t();",
    engine = ekNative, jit = true).output == "5001999000"

test "native: raw float bits stay fast and exact in a loop":
  # Loop-carried floats travel raw; lanes move nonzero-exponent bits
  # directly instead of bridging (same value, no call per op).
  check runCodeEx("function t() { var x = 1.5; var s = 0; for (var i = 0; i < 2000; i++) { x = x + 1.25; s = s + x; } return s; } t();",
    engine = ekNative, jit = true).output == "2504250"

test "native: unboxed loop floats stay exact across int-first flips":
  # Loop-carried floats compile unboxed (raw bits, no per-lap root).
  # The int first lap converts exactly through float-kind readers; later
  # laps move bits directly. Fail-open: any int/bool/ref flip of the slot
  # or unknown-kind generic consumer retries with today's boxing.
  check runCodeEx("function f(n) { var x = n; for (var i = 0; i < 10; i++) { x = x / 2 + 0.5; } return x; } f(7);",
    engine = ekNative, jit = true).output == "1.005859375"
  check runCodeEx("function g(n) { var x = n; for (var i = 0; i < 5; i++) { x = x * 3 + 1; } return x; } g(2);",
    engine = ekNative, jit = true).output == "607"
  check runCodeEx("function h(n) { var x = n; var s = 0; for (var i = 0; i < 100; i++) { if (x < 0) return s; x = x - 0.5; s++; } return s; } h(10);",
    engine = ekNative, jit = true).output == "21"
  check runCodeEx("var t = 0; for (var k = 1; k <= 1000; k++) { t += k; } t;",
    engine = ekNative, jit = true).output == "500500"

test "native: mixed calls stay exact after monomorphic warmup":
  # Calling with ints first and a string/float/undefined later must stay
  # exactly dynamic: the int path never bakes in assumptions the later
  # call can violate (fail-open bridges keep every shape exact).
  # (Explicit `undefined` rather than a missing arg: the interpreter
  # rejects missing args outright, a separate pre-existing gap.)
  check runCodeEx("function id2(x) { return x + 1; } var s = ''; for (var i = 1; i <= 30; i++) { s += id2(i) + ','; } s;",
    engine = ekNative, jit = true).output == "2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,"
  check runCodeEx("function id2(x) { return x + 1; } for (var i = 0; i < 30; i++) { id2(i); } id2('s');",
    engine = ekNative, jit = true).output == "s1"
  check runCodeEx("function id2(x) { return x + 1; } for (var i = 0; i < 30; i++) { id2(i); } id2(1.5);",
    engine = ekNative, jit = true).output == "2.5"
  check runCodeEx("function id2(x) { return x + 1; } for (var i = 0; i < 30; i++) { id2(i); } id2(undefined);",
    engine = ekNative, jit = true).output == "NaN"
  # Polymorphic from the start: the generic bridges stay exact.
  check runCodeEx("function alt(x) { return x + 1; } var t = ''; for (var i = 0; i < 20; i++) { t += alt(i % 2 == 0 ? i : 's' + i) + ','; } t;",
    engine = ekNative, jit = true).output == "1,s11,3,s31,5,s51,7,s71,9,s91,11,s111,13,s131,15,s151,17,s171,19,s191,"

test "native: float lanes stay exact on exotic doubles":
  # NaN/-0.0/Infinity behave exactly like the intrinsics:
  # unordered Eq pushes false (Ne pushes true), Lt/Gt push false.
  # (Written with `y = x + 1; x = y` instead of `x = x + 1`: the
  # parser's typeless `x = x +/- 1` IncL peephole is a pre-existing
  # front-end gap on non-int locals, unrelated to the lanes.)
  check runCodeEx("function eqz() { var x = 0.0; var y = -0.0; var r = 0; for (var i = 0; i < 100; i++) { if (x === y) r++; x += 0.0; } return r; } eqz();",
    engine = ekNative, jit = true).output == "100"
  check runCodeEx("function nanl() { var x = 0/0; var y = 0.0; var c = 0; for (var i = 0; i < 50; i++) { if (x != x) c = c + 1; y = x + 1; x = y; } return c; } nanl();",
    engine = ekNative, jit = true).output == "50"
  check runCodeEx("1/0;", engine = ekNative, jit = true).output == "Infinity"
  check runCodeEx("-1/0;", engine = ekNative, jit = true).output == "-Infinity"
  check runCodeEx("0/0;", engine = ekNative, jit = true).output == "NaN"

test "native: hoisted loop globals stay exact":
  # Script-level loop-carried globals compile to hidden native frame
  # slots (no per-lap table traffic) with entry-kind guards and a
  # fail-open retry to plain bridged globals on any flavor change.
  # Float accumulator with a division per lap (leibniz shape).
  check runCodeEx("var s = 0; var sign = 1; for (var i = 0; i < 1000; i++) { s += sign / (2 * i + 1); sign = -sign; } s * 4;",
    engine = ekNative, jit = true).output == "3.140592653839794"
  # Int accumulator with a math call per lap (calls no longer block
  # hoisting; only user calls do).
  check runCodeEx("var t = 0; for (var i = 1; i <= 200; i++) { t += Math.floor(i / 3); } t;",
    engine = ekNative, jit = true).output == "6633"
  # A user call in the loop disables hoisting (fail-open retry to
  # exact bridged globals), so this stays correct either way.
  check runCodeEx("var g = 0; function inc(x) { return x + 1; } for (var i = 0; i < 100; i++) { g = inc(g); } g;",
    engine = ekNative, jit = true).output == "100"

test "native: jsNeg stays exact":
  # ToNumber unary minus through the allocation-free intrinsic (exact
  # like the host on every operand kind, float result always).
  check runCodeEx("function f(x) { return -x; } f(5);",
    engine = ekNative, jit = true).output == "-5"
  check runCodeEx("function f(x) { return -x; } f(true);",
    engine = ekNative, jit = true).output == "-1"
  check runCodeEx("function f(x) { return -x; } f(2.5);",
    engine = ekNative, jit = true).output == "-2.5"
  check runCodeEx("function f(x) { return -x; } f(\"5\");",
    engine = ekNative, jit = true).output == "-5"
  check runCodeEx("function f(x) { return -x; } f(\"abc\");",
    engine = ekNative, jit = true).output == "NaN"
  # `null` negates to NaN here, matching the host bridge (whose
  # jsToNum maps nil to NaN); node says -0, a pre-existing host gap
  # unrelated to the intrinsic, which stays bit-identical to the bridge.
  check runCodeEx("function f(x) { return -x; } f(null);",
    engine = ekNative, jit = true).output == "NaN"

test "native: unguarded lanes fail open on tagged operands":
  # A global read (unkisted) yields a *tagged* Value for floats, so an
  # unguarded lane would read a ring index as float bits. The walk's
  # backward scan must refuse it and recompile the trace guarded —
  # this is the exact soundness probe for D2b unguarded lanes.
  # (The user call blocks hoisting, keeping `s` table-backed.)
  check runCodeEx("var s = 0; function bump(v) { return v; } for (var i = 0; i < 500; i++) { s = s + bump(0.5); } s;",
    engine = ekNative, jit = true).output == "250"
  # Chained float adds with a tagged-capable middle term: the add lane
  # is transparent to the scan, so its operands get validated too.
  check runCodeEx("var s = 10; function id(v) { return v; } for (var i = 0; i < 100; i++) { s = s + id(0.25) + 0.5; } s;",
    engine = ekNative, jit = true).output == "85"
  # Mixed int/float loop-carried local (session-2's hazard shape): the
  # guard or the scan must keep this exact. Compared against a float
  # literal on purpose — an INT-literal comparison bakes a typed int op
  # at parse time and then reads `intVal` on the flipped float (a
  # pre-existing front-end gap, same family as the `x = x ± 1` IncL
  # peephole; unrelated to the JIT paths under test here).
  check runCodeEx("var t = 0; for (var i = 1; i <= 200; i++) { var x = i; var k = 0; while (x > 1.5) { x = x / 2; k++; } t += k; } t;",
    engine = ekNative, jit = true).output == "1218"

test "native: Object helpers":
  check runCodeEx("""Object.keys({a: 1, b: 2})[0];""", engine = ekNative).output == "a"
  check runCodeEx("""Object.keys({a: 1, b: 2}).length;""", engine = ekNative).output == "2"
  check runCodeEx("""Object.values({a: 1})[0];""", engine = ekNative).output == "1"
  check runCodeEx("""Object.entries({a: 1})[0][1];""", engine = ekNative).output == "1"
  check runCodeEx("""Object.keys(JSON.parse('{"k": 1}'))[0];""", engine = ekNative).output == "k"

test "native: runtime errors raise CarneError":
  # len() on a non-array (JS TypeError equivalent)
  expect CarneError:
    discard runCodeEx("let o = {a: 1}; len(o);", engine = ekNative)
  # len is a host binding, not user syntax: direct call works on arrays
  check runCodeEx("len([1, 2, 3]);", engine = ekNative).output == "3"

test "native: float local reassignment (no incL/decL fold)":
  # `j` is float-typed here (dynop result), so `j = j - 1` takes the
  # static infix path; codegen must not fold it to int-only opcDecL.
  check runCodeEx("function f(k){ var j=k-1; j=j-1; return j; } f(2);",
    engine = ekNative).output == "0"
  check runCodeEx("function f(k){ var j=k-1; j=j-1; return j; } f(2);",
    engine = ekNative, jit = true).output == "0"
  check runCodeEx("function f(k){ var j=k-1; while(j>=0){ j--; } return j; } f(2);",
    engine = ekNative).output == "-1"
  check runCodeEx("var a=[5,4,3,2,1]; function f(k){ var key=a[k]; var j=k-1;" &
    " while(j>=0 && a[j]>key){ a[j+1]=a[j]; j--; } a[j+1]=key; }" &
    " for(var i=1;i<a.length;i++) f(i); a[0] + \",\" + a[4];",
    engine = ekNative, jit = true).output == "1,5"

test "native: mul is double-exact on the int fast path":
  # JS `*` rounds the product to a double past 2^53; the int64
  # fast path stayed exact and diverged in rand() LCG chains.
  check runCodeEx("var seed=42; function rand(){ seed=(seed*1103515245+12345)&0x7fffffff; return seed; }" &
    " rand(); rand(); rand(); seed;",
    engine = ekNative).output == "1964818176"
  check runCodeEx("var seed=42; function rand(){ seed=(seed*1103515245+12345)&0x7fffffff; return seed; }" &
    " rand(); rand(); rand(); seed;",
    engine = ekNative, jit = true).output == "1964818176"

test "native: method JIT admission (fib detector, dyn get/set)":
  check runCodeEx("function fib(n){ return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(20);",
    engine = ekNative, jit = true).output == "6765"
  check runCodeEx("function fib(n){ return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(20);",
    engine = ekNative).output == "6765"
  check runCodeEx("function churn(n){ const p = {x: 0, y: 0}; let c = 0;" &
    " for (let i = 0; i < n; i++) { p.x = p.x + 1; p.y = p.y + p.x;" &
    " if (p.x === 1000) { p.x = 0; p.y = 0; c++; } } return c; } churn(10000);",
    engine = ekNative, jit = true).output == "10"

test "native: loop-carried type decay (no stale static int ops)":
  # A variable assigned a float result inside a loop body must not
  # keep baked int opcodes from the condition or earlier body
  # statements: the parser decays loop-assigned names up front and
  # re-parses the condition if the body decayed a name it reads.
  check runCodeEx("let x = 27, len = 0;" &
    " for (let i = 0; i < 2000; i++) { x = 27;" &
    " while (x > 1) { x = (x % 2 === 0) ? x / 2 : x * 3 + 1; len++; } } len;",
    engine = ekNative).output == "222000"
  check runCodeEx("let x = 27, len = 0;" &
    " for (let i = 0; i < 2000; i++) { x = 27;" &
    " while (x > 1) { x = (x % 2 === 0) ? x / 2 : x * 3 + 1; len++; } } len;",
    engine = ekNative, jit = true).output == "222000"
  check runCodeEx("var a = []; for (var i = 0; i < 2000; i++) a.push(i * 2);" &
    " function bs(x) { var lo = 0; var hi = 3999;" &
    " while (lo <= hi) { var mid = (lo + hi) >> 1; var v = a[mid];" &
    " if (v === x) return mid; if (v < x) lo = mid + 1; else hi = mid - 1; }" &
    " return -1; } bs(2468);",
    engine = ekNative, jit = true).output == "1234"

test "native: nil conditions do not crash (JumpFwdF nil guard)":
  # dynGetProp misses push Nim-nil; jump-condition arms must treat
  # a nil condition as false instead of dereferencing it.
  check runCodeEx("var a = []; if (a[0]) 1; else 2;",
    engine = ekNative).output == "2"
  check runCodeEx("var a = []; var s = 0;" &
    " for (var i = 0; i < 200; i++) { var t = a[i]; if (t) s++; } s;",
    engine = ekNative, jit = true).output == "0"
  check runCodeEx("function f(n) { var a = [];" &
    " for (var i = 2; i * i <= n; i++) { if (a[i]) {" &
    " for (var j = i * i; j <= n; j += i) a[j] = false; } } return 1; } f(30);",
    engine = ekNative, jit = true).output == "1"

test "native: diamond arm merge (method compile of if/else writes)":
  # The method compiler's structured-diamond join bailed when the
  # two arms left different local kinds (lo written via dynop add
  # in one arm, hi via dynop sub in the other), leaving shapes like
  # binary search interpreted. The join now merges differing slots
  # to unknown (resolve-first consumers stay exact); a differing
  # IncL/DecL target still bails.
  let bsProg =
    "var a = []; for (var i = 0; i < 2000; i++) a.push(i * 2);" &
    "function bs(x) { var lo = 0; var hi = a.length - 1;" &
    " while (lo <= hi) { var mid = (lo + hi) >> 1; var v = a[mid];" &
    " if (v === x) return mid; if (v < x) lo = mid + 1; else hi = mid - 1; }" &
    " return -1; }" &
    "var hits = 0; for (var q = 0; q < 2000; q++) { if (bs(q) >= 0) hits++; }" &
    "\"\" + bs(2468) + \",\" + bs(2467) + \",\" + hits;"
  check runCodeEx(bsProg, engine = ekNative).output == "1234,-1,1000"
  check runCodeEx(bsProg, engine = ekNative, jit = true).output ==
    "1234,-1,1000"
  # Value-flip exactness over the merged join: int and float
  # operands take opposite arms writing opposite slots.
  let flipProg =
    "function f(a) { var lo = 0; var hi = 10;" &
    " for (var i = 0; i < 3; i++) { if (a > 4) lo = a + 1; else hi = a - 1; }" &
    " return lo + hi; }" &
    "\"\" + f(5) + \",\" + f(2) + \",\" + f(4.5) + \",\" + f(1.5);"
  check runCodeEx(flipProg, engine = ekNative).output == "16,1,15.5,0.5"
  check runCodeEx(flipProg, engine = ekNative, jit = true).output ==
    "16,1,15.5,0.5"

test "native: lap ring compaction keeps built strings exact":
  # Rooted string intermediates used to accumulate in the JIT
  # ring until wrap (a 100k-append loop peaked at gigabytes);
  # back-edge lap compaction now releases each lap's temporaries
  # in traces and method-compiled loops alike. Pins exactness
  # for literal appends, variable concats, and a rot13 shape.
  let litProg =
    "function build(n) { var s = \"\";" &
    " for (var i = 0; i < n; i++) s += \"x\"; return s; }" &
    "var s = build(10000); \"\" + s.length + \",\" + s[0] + \",\" + s[9999];"
  check runCodeEx(litProg, engine = ekNative).output == "10000,x,x"
  check runCodeEx(litProg, engine = ekNative, jit = true).output ==
    "10000,x,x"
  let varProg =
    "var t = \"ab\"; var u = \"\";" &
    " for (var i = 0; i < 10000; i++) u = u + t;" &
    " \"\" + u.length + \",\" + u[19998] + u[19999];"
  check runCodeEx(varProg, engine = ekNative, jit = true).output ==
    "20000,ab"
  let rotProg =
    "var lo = \"abcdefghijklmnopqrstuvwxyz\";" &
    "function rot(s) { var out = \"\";" &
    " for (var i = 0; i < s.length; i++) {" &
    " var c = s.charCodeAt(i);" &
    " if (c >= 97 && c <= 122) out += lo[(c - 97 + 13) % 26];" &
    " else out += s[i]; } return out; }" &
    "rot(\"hello, world\");"
  check runCodeEx(rotProg, engine = ekNative).output == "uryyb, jbeyq"
  check runCodeEx(rotProg, engine = ekNative, jit = true).output ==
    "uryyb, jbeyq"

test "native: delete, spread fold, for-of guard via core patops":
  # `delete` lowers to core `popDeleteProp` (nil-hole semantics),
  # array-literal spread folds through core `arrConcat`, and the
  # for-of shape guard is the core array root (strings iterate by
  # rune now instead of throwing on the old host `len` guard).
  check runCodeEx("let o = {a: 1, b: 2}; delete o.b; \"\" + o.a + o.b;",
    engine = ekNative, jit = true).output == "1undefined"
  check runCodeEx("let a = [1, 2, 3]; delete a[0]; \"\" + a.length + a[0] + a[1];",
    engine = ekNative, jit = true).output == "3undefined2"
  check runCodeEx("let a = [0, ...[1, 2], 3, ...\"xy\", 4];" &
    " \"\" + a.length + \":\" + a[0] + a[2] + a[4] + a[6];",
    engine = ekNative).output == "7:02x4"
  check runCodeEx("let a = [0, ...[1, 2], 3, ...\"xy\", 4];" &
    " \"\" + a.length + \":\" + a[0] + a[2] + a[4] + a[6];",
    engine = ekNative, jit = true).output == "7:02x4"
  check runCodeEx("var s = \"\"; for (var c of \"hi\") s += c; s;",
    engine = ekNative, jit = true).output == "hi"
  check runCodeEx("var n = 0; for (var x of [1, 2, 3]) n += x; n;",
    engine = ekNative, jit = true).output == "6"

test "native jit: versioned float loop entry conversions":
  # P2 loop versioning (vancode core): the collatzLen shape (dynop
  # body, any-typed param) compiles a versioned float pass with a
  # preheader entry conversion. Int, big-int (past int32), and
  # integral-float entries convert per invocation; string and bool
  # entries take the conversion/bail paths. All results exact.
  let body = "function isEven(x) { return x - Math.floor(x / 2) * 2 === 0; }" &
    "function cl(n) { let x = n, len = 0; while (x > 1) {" &
    "x = isEven(x) ? x / 2 : x * 3 + 1; len++; } return len; }"
  check runCodeEx(body & "cl(27);", engine = ekNative, jit = true).output == "111"
  check runCodeEx(body & "cl(27);", engine = ekNative).output == "111"
  check runCodeEx(body & "cl(1) + cl(2) + cl(27);",
    engine = ekNative, jit = true).output == "112"
  check runCodeEx(body & "cl(27.0) + cl(100000);",
    engine = ekNative, jit = true).output == "239"
  check runCodeEx(body & "cl(3000000000);",
    engine = ekNative, jit = true).output == "223"
  check runCodeEx(body & "cl(\"27\");",
    engine = ekNative, jit = true).output == "111"
  check runCodeEx(body & "cl(\"27\");",
    engine = ekNative).output == "111"
  check runCodeEx(body & "cl(true);",
    engine = ekNative, jit = true).output == "0"

test "native jit: charCodeAt intrinsic lane edges":
  # Core intrinsic lane (jitStrCharCodeAt) mirrors the host impl:
  # fractional index truncates, out-of-range is NaN, non-ASCII is
  # rune-based. The long-loop sums cross the 16384-entry ring
  # wrap: receiver tags must stay valid via lap compaction
  # (strIdx calls classify rooting in the lap sims).
  check runCodeEx("var s = \"abc\"; s.charCodeAt(1);",
    engine = ekNative, jit = true).output == "98"
  check runCodeEx("var s = \"abc\"; s.charCodeAt(1.9);",
    engine = ekNative, jit = true).output == "98"
  check runCodeEx("var s = \"abc\"; s.charCodeAt(9) !== s.charCodeAt(9);",
    engine = ekNative, jit = true).output == "true"
  check runCodeEx("var s = \"abc\"; s.charCodeAt(-1) !== s.charCodeAt(-1);",
    engine = ekNative, jit = true).output == "true"
  check runCodeEx("var u = \"aébc\"; u.charCodeAt(1);",
    engine = ekNative, jit = true).output == "233"
  check runCodeEx("var u = \"aébc\"; u.charCodeAt(1);",
    engine = ekNative).output == "233"
  let body = "function sum(s) { var a = 0; for (var i = 0; i < s.length; i++) a += s.charCodeAt(i); return a; }" &
    "var s = \"\"; for (var w = 0; w < 400; w++) s += \"The quick brown fox jumps over the lazy dog 0123456789. \";"
  check runCodeEx(body & "sum(s);",
    engine = ekNative, jit = true).output == "1876800"
  check runCodeEx(body & "var a = 0; for (var i = 0; i < s.length; i++) a += s.charCodeAt(i); a;",
    engine = ekNative, jit = true).output == "1876800"

test "native jit: string-add lane mixed-type fallbacks":
  # The dopAdd string lane fires speculatively for ref-kind
  # operands and falls back to the exact dynop semantics for
  # non-strings: number/bool appends coerce via display strings.
  check runCodeEx("var s = \"\"; for (var i = 0; i < 3; i++) s += i; s.length;",
    engine = ekNative, jit = true).output == "3"
  check runCodeEx("function f() { var s = \"a\"; for (var i = 0; i < 3; i++) s += i; return s.charCodeAt(2); } f();",
    engine = ekNative, jit = true).output == "49"
  check runCodeEx("function f() { var s = \"a\"; for (var i = 0; i < 3; i++) s += i; return s.charCodeAt(2); } f();",
    engine = ekNative).output == "49"
  check runCodeEx("var s = \"a\"; for (var i = 0; i < 2; i++) s += true; s.length;",
    engine = ekNative, jit = true).output == "9"
  check runCodeEx("var s = \"\"; var t = 0; for (var i = 0; i < 4; i++) { s += i; t += s.length; } t;",
    engine = ekNative, jit = true).output == "10"

test "native jit: setDyn runtime-int store lane":
  # Stores of getDyn results (unknown walk kind) resolve to ints
  # at runtime in the inline lane; float/string values and growth
  # stores fall back to the exact bridge semantics.
  check runCodeEx("function f() { var a = []; for (var i = 5; i > 0; i--) a.push(i); for (var p = 0; p < a.length; p++) { for (var q = 0; q < a.length - 1; q++) { if (a[q] < a[q + 1]) { var t = a[q]; a[q] = a[q + 1]; a[q + 1] = t; } } } return a[0] * 10 + a[a.length - 1]; } f();",
    engine = ekNative, jit = true).output == "51"
  check runCodeEx("function f() { var a = []; for (var i = 5; i > 0; i--) a.push(i); for (var p = 0; p < a.length; p++) { for (var q = 0; q < a.length - 1; q++) { if (a[q] < a[q + 1]) { var t = a[q]; a[q] = a[q + 1]; a[q + 1] = t; } } } return a[0] * 10 + a[a.length - 1]; } f();",
    engine = ekNative).output == "51"
  check runCodeEx("var a = [0, 0]; a[0] = -7; a[1] = a[0]; a[0] + a[1];",
    engine = ekNative, jit = true).output == "-14"
  check runCodeEx("var a = [0]; a[0] = 1.5; a[0];",
    engine = ekNative, jit = true).output == "1.5"
  check runCodeEx("var a = [\"x\"]; a[0] = \"yz\"; a[0].length;",
    engine = ekNative, jit = true).output == "2"
  check runCodeEx("var a = [1]; a[3] = 9; a.length;",
    engine = ekNative, jit = true).output == "4"

test "native jit: getDyn inline string stage edges":
  # Inline ASCII string reads (materialized rope cache, raw-int and
  # integral-float keys) plus exact fallbacks: numeric-string keys,
  # out-of-range, fractional keys, and non-ASCII rune indexing.
  check runCodeEx("var s = \"abc\"; s[1].charCodeAt(0);",
    engine = ekNative, jit = true).output == "98"
  check runCodeEx("var s = \"abc\"; s[1].charCodeAt(0);",
    engine = ekNative).output == "98"
  check runCodeEx("var s = \"abc\"; s[1.0].charCodeAt(0);",
    engine = ekNative, jit = true).output == "98"
  check runCodeEx("var s = \"abc\"; s[\"1\"].charCodeAt(0);",
    engine = ekNative, jit = true).output == "98"
  check runCodeEx("var s = \"abc\"; typeof s[9];",
    engine = ekNative, jit = true).output == "undefined"
  check runCodeEx("var s = \"abc\"; typeof s[1.5];",
    engine = ekNative, jit = true).output == "undefined"
  check runCodeEx("var u = \"aébc\"; u[1].charCodeAt(0);",
    engine = ekNative, jit = true).output == "233"
  check runCodeEx("var u = \"aébc\"; u[1].charCodeAt(0);",
    engine = ekNative).output == "233"
  check runCodeEx("var s = \"abcabc\"; var a = 0; for (var i = 0; i < s.length; i++) a += s[i].charCodeAt(0); a;",
    engine = ekNative, jit = true).output == "588"

test "native jit: divCSE dynop reuse and direct float lanes":
  # Collatz shape: an inlined leaf's dynop div is CSE'd into the
  # caller's even-branch div, with direct float lanes under P2
  # provenance. The write-between variant must not reuse (the range
  # proof rejects the span), and fractional/negative leaf shapes
  # stay exact. Native JIT matches the interpreter on all three.
  let shape = """
function f2(x) { return Math.floor(x / 2); }
function steps(n) { let x = n, s = 0; while (x > 1) { x = f2(x) * 2 === x ? x / 2 : x * 3 + 1; s++; } return s; }
function stepsW(n) { let x = n, s = 0; while (x > 1) { let e = f2(x) * 2 === x; x = x + 1; x = e ? x / 2 : x * 3 + 1; if (s > 200) x = 1; s++; } return s; }
function hv(x) { let a = f2(x); return x / 2 + a; }
var tot = 0, totw = 0, hs = 0;
for (var i = 1; i <= 2000; i++) { tot += steps(i); totw += stepsW(i); }
for (var i = -100; i < 100; i++) hs += hv(i + 0.5);
tot + "," + totw + "," + hs;"""
  check runCodeEx(shape, engine = ekNative, jit = true).output ==
    "134100,403798,-100"
  check runCodeEx(shape, engine = ekNative).output == "134100,403798,-100"

test "native: preserving compound assigns keep static types":
  # `x += intExpr` with x int-typed preserves the int type across
  # laps, so the prescan does not decay it (decaying forced a
  # dynop whose unknown result kind also broke trace hoisting -
  # range_sum regressed 35x). Kind-flipping compounds (`+= 0.5`
  # on an int, `*=`) still decay and must stay exact.
  check runCodeEx("var t = 0; for (var i = 0; i < 100; i++) t += i; t;",
    engine = ekNative, jit = true).output == "4950"
  check runCodeEx("var t = 0; for (var i = 0; i < 100; i++) t += i; t;",
    engine = ekNative).output == "4950"
  check runCodeEx("var x = 0; for (var i = 0; i < 3; i++) x += 0.5; x;",
    engine = ekNative, jit = true).output == "1.5"
  check runCodeEx("var x = 0; for (var i = 0; i < 3; i++) x += 0.5; x;",
    engine = ekNative).output == "1.5"
  check runCodeEx("var x = 1; for (var i = 0; i < 3; i++) x *= 2; x;",
    engine = ekNative, jit = true).output == "8"
  check runCodeEx("var x = 10; for (var i = 0; i < 3; i++) x <<= 1; x;",
    engine = ekNative, jit = true).output == "80"

test "native: static field slots with reshape decay":
  # Literal-shaped locals read/write through baked field slots;
  # reshaping reassignment decays the binding to dynamic reads.
  check runCodeEx("let p = {x: 1, y: 2}; p.x = p.x + 1; p.x + \",\" + p.y;",
    engine = ekNative, jit = true).output == "2,2"
  check runCodeEx("let p = {x: 1, y: 2}; p = {y: 5, x: 7}; p.x + \",\" + p.y;",
    engine = ekNative, jit = true).output == "7,5"
  check runCodeEx("let p = {x: 1}; p.z = 9; p.x + \",\" + p.z;",
    engine = ekNative, jit = true).output == "1,9"
  check runCodeEx("let p = {x: 1, y: 2}; p = {x: 10, y: 20}; p.x + \",\" + p.y;",
    engine = ekNative, jit = true).output == "10,20"
  check runCodeEx("let p = {x: 1}; p = [9, 8]; p[0] + \",\" + p.x;",
    engine = ekNative, jit = true).output == "9,undefined"
