import std/unittest
import carne/runtime
import carne/jsnative/vancode_adapter

test "vancode js adapter: arithmetic and vars":
  check runJsVanCode("1 + 2 * 3;").output == "7"
  check runJsVanCode("let x = 7; x + 1;").output == "8"
  check runJsVanCode("let i = 0; i += 2; i;").output == "2"
  check runJsVanCode("7 / 2;").output == "3.5"
  check runJsVanCode("7 % 3;").output == "1"
  check runJsVanCode("2 ** 10;").output == "1024"

test "vancode js adapter: strings, typeof, equality":
  check runJsVanCode("\"hi \" + \"there\";").output == "hi there"
  check runJsVanCode("let s = \"a\"; s + \"b\";").output == "ab"
  check runJsVanCode("typeof 1;").output == "number"
  check runJsVanCode("typeof \"x\";").output == "string"
  check runJsVanCode("1 == true;").output == "true"
  check runJsVanCode("1 === true;").output == "false"
  check runJsVanCode("1 != true;").output == "false"
  check runJsVanCode("1 !== true;").output == "true"
  check runJsVanCode("1 == 1;").output == "true"
  check runJsVanCode("null == null;").output == "true"

test "vancode js adapter: functions and loops":
  check runJsVanCode("function add(a, b) { return a + b; } add(2, 3);").output == "5"
  check runJsVanCode("function foo() { return 42; } foo();").output == "42"
  check runJsVanCode("let s = 0; for (var i = 0; i < 3; i = i + 1) { s = s + i; } s;").output == "3"

test "vancode js adapter: if, arrays, objects":
  check runJsVanCode("let x = 0; if (x == 0) { 1; } else { 2; }").output == "1"
  check runJsVanCode("let a = [10, 20]; a[1];").output == "20"
  check runJsVanCode("let o = {x: 41}; o.x + 1;").output == "42"

test "vancode js adapter: differential vs native engine":
  let programs = [
    "1 + 2 * 3;",
    "let x = 7; x + 1;",
    "7 / 2;",
    "2 ** 10;",
    "\"hi \" + \"there\";",
    "typeof 1;",
    "typeof \"x\";",
    "1 == true;",
    "function add(a, b) { return a + b; } add(2, 3);",
    "let s = 0; for (var i = 0; i < 3; i = i + 1) { s = s + i; } s;",
    "let x = 0; if (x == 0) { 1; } else { 2; }",
    "let a = [10, 20]; a[1];",
    "let o = {x: 41}; o.x + 1;",
    "console.log(\"hi\"); 42;",
    "Math.round(2.5) + Math.floor(2.9);",
    "Math.max(1, 9, 3);",
    "String.fromCharCode(65, 66);",
    "let x = 0; try { throw 41; } catch (e) { x = e + 1; } x;",
    "let x = 0; try { x = 5; } catch (e) { x = 9; } finally { x = x + 1; } x;",
    "function f() { try { return 1; } finally { 2; } } f();",
    "let a = []; a.push(10); a.push(20); a.length + a[1];",
    "let s = \"Ab\"; s.charCodeAt(1);",
    "let s = \" hi \"; s.trim().toUpperCase();",
    "let a = [3, 1, 2]; a.sort(); a.join(\"-\");",
    "Object.keys({a: 1, b: 2}).length;",
    "let head = null; for (var i = 0; i < 3; i++) head = {v: i, next: head}; head.next.v;",
    "String.fromCharCode(8364).charCodeAt(0);",
    "String.fromCharCode(65.9, -1, 233).charCodeAt(2);",
    "String.fromCharCode(8364).length;",
  ]
  for code in programs:
    let expected = runCodeEx(code).output
    check runJsVanCode(code).output == expected
    check runCodeEx(code).output == expected

test "vancode js adapter: baseline JIT differential vs JSC":
  let programs = [
    "let s = 0; for (let i = 0; i < 1000; i++) s += i; s;",
    "function f(x) { return x * 2 + 1; } let s = 0; for (let i = 0; i < 1000; i++) s += f(i); s;",
    "function isEven(x) { return x - Math.floor(x / 2) * 2 === 0; } let s = 0; for (let i = 0; i < 1000; i++) if (isEven(i)) s += i; s;",
    "let a = [1, 2, 3, 4]; let s = 0; for (let i = 0; i < 1000; i++) { s += a[i % 4]; a[i % 4] = a[i % 4] + 1; } s;",
    "let o = {x: 1, y: 2}; let s = 0; for (let i = 0; i < 1000; i++) { s += o.x; o.x = o.x + 1; } s;",
    "function make() { let c = 0; function inc() { c = c + 1; return c; } return inc; } let f = make(); let s = 0; for (let i = 0; i < 1000; i++) s += f(); s;",
    "let a = [1, 2, 3]; let s = 0; for (let i = 0; i < 1000; i++) s += a.length; s;",
    "function f() { let a = []; for (let i = 0; i < 1000; i++) a.push(i); return a.length; } f();"
  ]
  for code in programs:
    let expected = runCodeEx(code).output
    check runJsVanCode(code).output == expected
    check runCodeEx(code).output == expected

test "vancode js adapter: closures capture locals by reference":
  # The native engine cannot yet run local closures, so these check the
  # vancode adapter against known JS semantics directly.
  check runJsVanCode("function make() { var c = 0; function inc() { c = c + 1; return c; } return inc; } let f = make(); f(); f();").output == "2"
  check runJsVanCode("function outer() { let x = 1; function get() { return x; } x = 2; return get(); } outer();").output == "2"
  check runJsVanCode("function adder(n) { function add(x) { return x + n; } return add; } let add5 = adder(5); add5(10);").output == "15"
  check runJsVanCode("function make() { var c = 0; function inc() { c = c + 1; return c; } return inc; } let f = make(); let g = make(); f(); f(); g();").output == "1"
  check runJsVanCode("function outer() { let x = 1; function mid() { function inner() { return x; } return inner; } x = 9; let h = mid(); return h(); } outer();").output == "9"
  check runJsVanCode("function make(n) { function inc() { n = n + 1; return n; } return inc; } let f = make(10); f(); f();").output == "12"

test "vancode js adapter: uncaught throw after finally":
  let res = runJsVanCode("let x = 0; try { throw 7; } finally { x = 3; } x;")
  check res.status != 0
  check res.output == ""

test "vancode js adapter: optimizing tier recursion and OSR":
  check runJsVanCode("function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(22);").output == "17711"
  check runJsVanCode("function tailRecSum(n, acc) { return n === 0 ? acc : tailRecSum(n - 1, acc + n); } tailRecSum(200000, 0);").output == "20000100000"
  check runJsVanCode("function nested(n) { let total = 0; for (let i = 0; i < n; i++) for (let j = 0; j < n; j++) for (let k = 0; k < n; k++) total++; return total; } nested(20);").output == "8000"
  check runJsVanCode("function collatzLen(n) { let x = n, len = 0; while (x > 1) { x = x - Math.floor(x / 2) * 2 === 0 ? x / 2 : x * 3 + 1; len++; } return len; } collatzLen(27);").output == "111"

test "vancode js adapter: calling a non-function throws a catchable TypeError":
  check runJsVanCode("var o = {}; try { o.missing(); 'no'; } catch (e) { e.name; }").output == "TypeError"
  check runJsVanCode("var f = 1; try { f(); 'no'; } catch (e) { e.name; }").output == "TypeError"
  check runJsVanCode("var o = null; try { o.m(); 'no'; } catch (e) { e.name; }").output == "TypeError"
  check runJsVanCode("var o = {}; var s = 0; for (let i = 0; i < 50000; i++) { try { o.missing(i); } catch (e) { s += 1; } } s;").output == "50000"
  check runJsVanCode("var o = { ok: function(x) { return x + 1; } }; var s = 0; for (let i = 0; i < 50000; i++) s += o.ok(i); s;").output == "1250025000"

test "vancode js adapter: modulo preserves negative zero":
  check runJsVanCode("1 / (-4 % 2);").output == "-Infinity"
  check runJsVanCode("1 / (4 % 2);").output == "Infinity"
  check runJsVanCode("var s = 0; for (let i = 1; i < 50000; i++) { s += 1 / ((0 - i * 2) % 2); } s;").output == "-Infinity"

# TEMP DIAGNOSTIC (diag/arm-archive): isolate the ARM SIGSEGV in
# the deopt test below by piece (add1 flip, concat numeric, string
# flip after numeric tier-up, combined without string flip).
test "diag deopt add1 flip only":
  check runJsVanCode("""
function add1(x){ return x + 1; }
function sub1(x){ return x - 1; }
function loop(n){ let s = 0; for(let i = 0; i < n; i++) s = s + add1(i); return s; }
let a = loop(2000); add1 = sub1; let b = loop(2000);
a + ":" + b;
""").output == "2001000:1997000"

test "diag deopt concat numeric only":
  check runJsVanCode("""
function concatN(x){ let s = 0; for(let i = 0; i < 5; i++) s = s + x; return s; }
let t = 0; for(let i = 0; i < 2000; i++) t += concatN(1);
t;
""").output == "10000"

test "diag deopt concat string after numeric":
  check runJsVanCode("""
function concatN(x){ let s = 0; for(let i = 0; i < 5; i++) s = s + x; return s; }
let t = 0; for(let i = 0; i < 2000; i++) t += concatN(1);
let u = concatN("a");
t + ":" + u;
""").output == "10000:0aaaaa"

test "diag deopt combined no string flip":
  check runJsVanCode("""
function add1(x){ return x + 1; }
function sub1(x){ return x - 1; }
function loop(n){ let s = 0; for(let i = 0; i < n; i++) s = s + add1(i); return s; }
let a = loop(2000); add1 = sub1; let b = loop(2000);
function concatN(x){ let s = 0; for(let i = 0; i < 5; i++) s = s + x; return s; }
let t = 0; for(let i = 0; i < 2000; i++) t += concatN(1);
a + ":" + b + ":" + t;
""").output == "2001000:1997000:10000"

test "vancode js adapter: optimizing tier deoptimizes at exact pc":
  let code = """
function add1(x){ return x + 1; }
function sub1(x){ return x - 1; }
function loop(n){ let s = 0; for(let i = 0; i < n; i++) s = s + add1(i); return s; }
let a = loop(2000); add1 = sub1; let b = loop(2000);
function concatN(x){ let s = 0; for(let i = 0; i < 5; i++) s = s + x; return s; }
let t = 0; for(let i = 0; i < 2000; i++) t += concatN(1);
let u = concatN("a");
a + ":" + b + ":" + t + ":" + u;
"""
  check runJsVanCode(code).output == "2001000:1997000:10000:0aaaaa"

test "vancode js adapter: optimizing tier exit backoff and recovery":
  let code = """
function build(n, x) {
  var s = "x:";
  for (var i = 0; i < n; i++) s += x;
  return s;
}
var r = "";
for (var k = 0; k < 100; k++) r = build(40, 1);
var t = "";
for (var k = 0; k < 100; k++) t = build(40, "a");
r.length + ":" + t.length + ":" + t[0] + t[2];
"""
  check runJsVanCode(code).output == "42:42:xa"

test "vancode js adapter: bitwise and modulo lowering":
  check runJsVanCode("(5 & 3) + (5 | 2) + (5 ^ 3) + (~5) + (1 << 4) + (-16 >> 2);").output == "20"
  check runJsVanCode("-1 >>> 0;").output == "4294967295"
  check runJsVanCode("-7 % 3;").output == "-1"
  check runJsVanCode("7 % 0;").output == "NaN"
  check runJsVanCode("\"7\" & 3;").output == "3"
  check runJsVanCode("true | 0;").output == "1"
  check runJsVanCode("function f(n) { let s = 0; for (let i = 0; i < n; i++) s = (s + (i % 5)) ^ 0; return s; } f(2000);").output == "4000"
  check runJsVanCode("function h(n) { let x = 2166136261; for (let i = 0; i < n; i++) { x = x ^ (i & 255); x = (x * 16777619) >>> 0; } return x; } h(5000);").output == "2206801624"

test "vancode js adapter: double array indices and loop fast entry":
  check runJsVanCode("let a = []; for (let i = 0; i < 100; i++) a.push(i); let s = 0; for (let i = 0; i < 100; i++) s += a[i]; s;").output == "4950"
  check runJsVanCode("let a = [1, 2, 3]; let i = 4 / 2; a[i] = 9; a[i];").output == "9"
  check runJsVanCode("function catalan(n) { if (n <= 1) return 1; var s = 0; for (var i = 0; i < n; i++) s += catalan(i) * catalan(n - 1 - i); return s; } catalan(10);").output == "16796"
  check runJsVanCode("let s = \"hello\"; let a = 0; for (let i = 0; i < 1000; i++) a += s[i % 5].charCodeAt(0); a;").output == "106400"

test "vancode js adapter: polymorphic call sites stay optimized":
  let code = """
function f(x) { return x + 1; }
function g(x) { return x - 1; }
function h(x) { return x * 2; }
function apply(fn, n) {
  let s = 0;
  for (let i = 0; i < n; i++) s += fn(i);
  return s;
}
let r = 0;
for (let k = 0; k < 2000; k++) {
  let fn = k % 3 === 0 ? f : (k % 3 === 1 ? g : h);
  r += apply(fn, 10);
}
r;
"""
  check runJsVanCode(code).output == "119970"
  let code2 = """
function add1(x) { return x + 1; }
function sub1(x) { return x - 1; }
function apply(fn, n) { let s = 0; for (let i = 0; i < n; i++) s += fn(i); return s; }
let a = 0;
for (let k = 0; k < 1200; k++) a += apply(add1, 10);
for (let k = 0; k < 1200; k++) a += apply(sub1, 10);
a;
"""
  check runJsVanCode(code2).output == "108000"

test "vancode js adapter: compiled handlers and cross-tier unwind":
  let code = """
function risky(x) { if (x > 0) throw x + 1; return 7; }
function mid(x) { return risky(x); }
function top(x) {
  try { return mid(x); }
  catch (e) { return e * 2; }
}
let s = 0;
for (let i = 0; i < 2000; i++) s += top(i % 3);
function nested(x) {
  try {
    try { if (x > 0) throw 5; return 1; }
    catch (e) { throw e + 1; }
  } catch (e2) { return e2 * 3; }
}
let t = 0;
for (let i = 0; i < 2000; i++) t += nested(i % 2);
function fin(x) {
  let a = 0;
  try { a = 1; if (x) throw 9; }
  catch (e) { a = e; }
  finally { a += 10; }
  return a;
}
let u = 0;
for (let i = 0; i < 2000; i++) u += fin(i % 2);
s + ":" + t + ":" + u;
"""
  check runJsVanCode(code).output == "11333:19000:30000"

test "vancode js adapter: rope string concatenation":
  check runJsVanCode("let s = \"\"; for (let i = 0; i < 1000; i++) s += \"ab\"; s.length + \":\" + s[999] + \":\" + s.charCodeAt(1999);").output == "2000:b:98"
  let code = """
function build(n) { let s = ""; for (let i = 0; i < n; i++) s += "ab"; return s; }
let s = build(500);
let t = s + "Z";
let before = s.length + ":" + t.length + ":" + t[1000] + ":" + s.charCodeAt(1);
let u = "é" + "€";
let eq = (s + "Z") === t;
let ne = (s + "Y") !== t;
let ch = u.charAt(1) + u[0];
before + ":" + u.length + ":" + u.charCodeAt(1) + ":" + ch + ":" + eq + ":" + ne;
"""
  check runJsVanCode(code).output == "1000:1001:Z:98:2:8364:€é:true:true"
  let rot = """
var lo = "abcdefghijklmnopqrstuvwxyz";
function rot13(s) {
  var out = "";
  for (var i = 0; i < s.length; i++) {
    var c = s.charCodeAt(i);
    if (c >= 97 && c <= 122) out += lo[(c - 97 + 13) % 26];
    else out += s[i];
  }
  return out;
}
let chunk = "";
for (let w = 0; w < 32; w++) chunk += "The quick brown fox jumps over the lazy dog 0123456789. ";
let acc = 0;
for (let r = 0; r < 20; r++) acc += rot13(chunk).length;
acc;
"""
  check runJsVanCode(rot).output == "35840"

test "vancode js adapter: optimizing tier string builder lowering":
  check runJsVanCode("""
function build(n) {
  var a = "s:";
  var b = "b:";
  for (var i = 0; i < n; i++) {
    if (i % 3 === 0) a += "A";
    else if (i % 3 === 1) a += "bb";
    else a += "ccc";
    if (i % 7 === 0) a += "|";
    b += "y";
  }
  return a.length + ":" + a.charCodeAt(0) + ":" + a[2] + ":" + b.length;
}
var r = "";
for (var k = 0; k < 100; k++) r = build(80);
r;
""").output == "173:115:A:82"
  check runJsVanCode("""
var snap = "";
function build(n) {
  var s = "a";
  for (var i = 0; i < n; i++) {
    if (i === 3) s += "α";
    else s += "z";
    if (i === 5) snap = s;
  }
  return s.length + ":" + s.charCodeAt(3) + ":" + s.charCodeAt(4) + ":" +
    snap.length + ":" + snap.charCodeAt(4);
}
var r = "";
for (var k = 0; k < 100; k++) r = build(60);
r;
""").output == "61:122:945:7:945"
  check runJsVanCode("""
function build(n) {
  var s = "abc";
  var t = 0;
  for (var i = 0; i < n; i++) {
    s += "xy";
    t += s.length;
  }
  return t + ":" + s.length + ":" + s[0] + s[80];
}
var r = "";
for (var k = 0; k < 100; k++) r = build(40);
r;
""").output == "1760:83:ay"
  check runJsVanCode("""
function build(n) {
  var s = "";
  for (var i = 0; i < n; i++) {
    if (i === n - 1) s += 12345;
    else s += "a";
  }
  return s;
}
var r = "";
for (var k = 0; k < 100; k++) r = build(50);
r.length + ":" + r[0] + ":" + r[48] + ":" + r[49] + ":" + r[53];
""").output == "54:a:a:1:5"
  check runJsVanCode("""
var base = "abcdefghijklmnopqrstuvwxyz0123456789";
var part = base + base + base + base;
function build(n) {
  var s = "p:";
  for (var i = 0; i < n; i++) {
    s += part;
    if (i === 5) s += "";
  }
  return s.length + ":" + s.charCodeAt(0) + ":" + s[100] + ":" + s[s.length - 1];
}
var r = "";
for (var k = 0; k < 100; k++) r = build(40);
r;
""").output == "5762:112:0:9"
  check runJsVanCode("""
function churn(n) {
  var a = [];
  for (var i = 0; i < n; i++) a[i] = "some string " + i;
  return a.length;
}
function build(n) {
  var s = "start:";
  var t = 0;
  for (var i = 0; i < n; i++) {
    s += "ab";
    t += churn(50);
  }
  return t + ":" + s.length + ":" + s[0] + s[s.length - 1];
}
var r = "";
for (var k = 0; k < 40; k++) r = build(50);
r;
""").output == "2500:106:sb"
  check runJsVanCode("""
function build(n) {
  var s = "";
  for (var i = 0; i < n; i++) {
    s += "a";
    if (i === 5) return s;
  }
  return s;
}
var r = "";
for (var k = 0; k < 100; k++) r = build(20);
r + ":" + build(3);
""").output == "aaaaaa:aaa"
  check runJsVanCode("""
function build(n) {
  var s = "z";
  for (var i = 0; i < n; i++) s = "a" + s;
  return s;
}
var r = "";
for (var k = 0; k < 100; k++) r = build(50);
r.length + ":" + r[0] + ":" + r[50];
""").output == "51:a:z"
  check runJsVanCode("""
function build(n) {
  var s = "hi";
  for (var i = 0; i < n; i++) s += "!";
  return s;
}
var r = "";
for (var k = 0; k < 20; k++) r = build(1000);
r.length + ":" + build(0) + ":" + build(3);
""").output == "1002:hi:hi!!!"
  check runJsVanCode("""
function build(n) {
  var s = "a";
  for (var i = 0; i < n; i++) {
    if (i === 2) s += "α";
    if (i === n - 1) s += 123;
    else s += "z";
  }
  return s;
}
var r = "";
for (var k = 0; k < 100; k++) r = build(30);
r.length + ":" + r.charCodeAt(2) + ":" + r.charCodeAt(3) + ":" +
  r.charCodeAt(r.length - 3);
""").output == "34:122:945:49"
  check runJsVanCode("""
var saved = "";
function keep(x) {
  var a = [];
  for (var j = 0; j < 20; j++) a[j] = "q" + j;
  saved = x;
  return a.length;
}
function build(n) {
  var s = "x";
  var t = 0;
  for (var i = 0; i < n; i++) {
    s += "a";
    if (i === 2) t += keep(s);
  }
  return t + ":" + s.length + ":" + saved.length + ":" + saved[0];
}
var r = "";
for (var k = 0; k < 100; k++) r = build(30);
r;
""").output == "20:31:4:x"

test "vancode js adapter: optimized string loops and GC roots":
  check runJsVanCode("function f(s) { let t = 0; for (let i = 0; i < 2000; i++) { t += s.charCodeAt(i % s.length); t += s[i % s.length].length; } return t; } f(\"abc\");").output == "197999"
  check runJsVanCode("function mix(a, b) { let t = \"\"; for (let i = 0; i < 2000; i++) t = t + a + b; return t.length + \":\" + t.charAt(0) + t.charAt(1) + t.charAt(2); } mix(\"x\", 1);").output == "4000:x1x"
  check runJsVanCode("function u() { let s = \"a\"; for (let i = 0; i < 2000; i++) s += \"€\"; return s.length + \":\" + s.charCodeAt(1) + \":\" + s[1]; } u();").output == "2001:8364:€"
  check runJsVanCode("function oob(s) { let t = 0; for (let i = 0; i < 2000; i++) t += s.charCodeAt(i % (s.length + 1)); return t; } oob(\"abc\");").output == "NaN"
  check runJsVanCode("function fc(s) { let t = s + \"!\"; return t.charCodeAt(0); } function loopc(s) { let a = 0; for (let i = 0; i < 2000; i++) a += fc(s); return a; } loopc(\"012345678901234567890123456789\");").output == "96000"
  check runJsVanCode("function mk(n) { let a = []; for (let i = 0; i < n; i++) a.push(\"item\" + i); return a.length; } function hold(s, n) { let t = s + \"!\"; let r = mk(n); return t + \":\" + r; } let acc = \"\"; for (let k = 0; k < 1000; k++) acc = hold(\"hello\", 20); acc;").output == "hello!:20"
  check runJsVanCode("function fgc(s) { let t = s + \"!\"; return t.charCodeAt(0); } function loopgc(s) { let a = 0; for (let i = 0; i < 20000; i++) a += fgc(s); return a; } loopgc(\"012345678901234567890123456789\");").output == "960000"

test "vancode js adapter: JSON and builtin static handlers":
  check runJsVanCode("""JSON.stringify({a: [1, 2.5, true, null]})""").output ==
    """{"a":[1,2.5,true,null]}"""
  check runJsVanCode("""JSON.parse('{"a":[1,2],"b":"hi"}').a[1]""").output == "2"
  check runJsVanCode("""JSON.stringify(JSON.parse('{"a":[1,2],"b":"hi"}'))""").output ==
    """{"a":[1,2],"b":"hi"}"""
  check runJsVanCode("""let o = {a: 1}; Object.assign(o, {b: 2}, {c: 3}); o.a + o.b + o.c;""").output == "6"
  check runJsVanCode("""Object.hasOwn({a: 1}, "a") + ":" + Object.hasOwn({a: 1}, "b")""").output ==
    "true:false"
  check runJsVanCode("""JSON.stringify(Object.fromEntries([["a", 1], ["b", 2]]))""").output ==
    """{"a":1,"b":2}"""
  check runJsVanCode("""Array.isArray([1]) + ":" + Array.isArray("x")""").output ==
    "true:false"
  check runJsVanCode("""Object.keys({a: 1, b: 2}).join(",") + ":" +
    Object.values({a: 1, b: 2}).join(",") + ":" +
    Object.entries({a: 1, b: 2})[1][0]""").output == "a,b:1,2:b"
  check runJsVanCode("""parseInt("42px") + ":" + parseFloat("2.5x") + ":" +
    Number("7") + ":" + Boolean(0) + ":" + isNaN("x") + ":" + isFinite(1)""").output ==
    "42:2.5:7:false:true:true"

test "vancode js adapter: method handlers for arrays, strings, objects":
  check runJsVanCode("""let s = "hello"; s.slice(1, 3) + ":" + s.indexOf("l") +
    ":" + s.lastIndexOf("l") + ":" + s.includes("ell") + ":" + s.at(-1)""").output ==
    "el:2:3:true:o"
  check runJsVanCode("""let a = [1, 2, 3, 2]; a.indexOf(2) + ":" +
    a.lastIndexOf(2) + ":" + a.includes(9) + ":" + a.at(-1) + ":" +
    a.slice(1, 3).join(",")""").output == "1:3:false:2:2,3"
  check runJsVanCode("""[1].concat([2, 3]).join(",") + ":" + "a".concat("b")""").output ==
    "1,2,3:ab"
  check runJsVanCode("""let s = 0; let o = {1: "a", 2: "b"};
    for (let k in o) s += k.length; s;""").output == "2"
  check runJsVanCode("""let o = {a: 1, b: 2}; o["b"] = 5; o["a"] + o["b"];""").output == "6"

test "vancode js adapter: pattern ops, spreads, and delete":
  check runJsVanCode("""let [h, ...t] = "abc"; h + ":" + t.length + ":" + t[1];""").output ==
    "a:2:c"
  check runJsVanCode("""let {a, ...r} = {a: 1, b: 2, c: 3}; a + ":" + r.b + ":" + r.c;""").output ==
    "1:2:3"
  check runJsVanCode("""let {...r} = [7, 8]; r["0"] + "," + r["1"];""").output == "7,8"
  check runJsVanCode("""let a = [..."ab"]; a.length + ":" + a[1];""").output == "2:b"
  check runJsVanCode("""let o = {...null, a: 1}; o.a;""").output == "1"
  check runJsVanCode("""let a = [0, ...[1, 2], 3, ..."xy", 4];
    a.length + ":" + a[0] + a[2] + a[4] + a[6];""").output == "7:02x4"
  check runJsVanCode("""let o = {a: 1, b: 2}; delete o.a;
    o.b + ":" + Object.hasOwn(o, "a");""").output == "2:false"
  check runJsVanCode("""let o = {a: 1, b: 2}; delete o.a; JSON.stringify(o);""").output ==
    """{"b":2}"""
  check runJsVanCode("""let a = [1, 2, 3]; delete a[1]; a.length + ":" + a[1];""").output ==
    "3:undefined"
  check runJsVanCode("""var s = ""; for (var c of "hi") s += c; s;""").output == "hi"
  check runJsVanCode("""let s = 0; for (let x of [1, 2, 3]) s += x; s;""").output == "6"
  check runJsVanCode("""[..."ab"].join(",");""").output == "a,b"
  check runJsVanCode("""let {p: {q}, r = 5} = {p: {q: 7}}; q + r;""").output == "12"
  check runJsVanCode("""let [a, , c] = [1, 2, 3]; a + c;""").output == "4"
  check runJsVanCode("""let s = ""; for (const [k, v] of [["a", 1], ["b", 2]]) {
    s = s + k + v; } s;""").output == "a1b2"
  check runJsVanCode("""[...null];""").status != 0
  check runJsVanCode("""let [x] = 5;""").status != 0
  check runJsVanCode("""let {a} = null;""").status != 0

test "vancode js adapter: arrow functions as values":
  check runJsVanCode("let g; g = x => x + 1; g(2);").output == "3"
  check runJsVanCode("let o = {f: x => x + 1}; o.f(2);").output == "3"
  check runJsVanCode("let o = {m(a) { return a + 1; }}; o.m(2);").output == "3"
  check runJsVanCode("function apply(f) { return f(3); } apply(x => x * 2);").output == "6"
  check runJsVanCode("function mk() { return x => x + 1; } let f = mk(); f(2);").output == "3"
  check runJsVanCode("let fs = [x => x + 1, x => x * 2]; fs[0](10) + fs[1](10);").output == "31"
  check runJsVanCode("let o = {cb: (a, b) => a + b}; o.cb(20, 22);").output == "42"
  check runJsVanCode("function outer() { let x = 1; let get = () => x; x = 9; return get(); } outer();").output == "9"
  check runJsVanCode("function mk() { let c = 0; return () => { c += 1; return c; }; } let f = mk(); f(); f(); f();").output == "3"
  check runJsVanCode("let f = (x => y => x + y)(3); f(4);").output == "7"
  check runJsVanCode("typeof (() => 1);").output == "function"

test "vancode js adapter: callback methods and sort comparator":
  check runJsVanCode("[1, 2, 3].map(x => x + 1).join(\",\");").output == "2,3,4"
  check runJsVanCode("[1, 2, 3, 4].filter(x => x % 2 === 0).join(\",\");").output == "2,4"
  check runJsVanCode("[\"a\", \"bb\"].find(x => x.length > 1);").output == "bb"
  check runJsVanCode("[\"a\", \"bb\"].findIndex(x => x.length > 1);").output == "1"
  check runJsVanCode("[1, 2].every(x => x > 0) + \":\" + [1, -1].some(x => x < 0);").output == "true:true"
  check runJsVanCode("[].every(x => false);").output == "true"
  check runJsVanCode("[1, 2, 3].reduce((a, b) => a + b, 10);").output == "16"
  check runJsVanCode("[1, 2, 3].reduce((a, b) => a + b);").output == "6"
  check runJsVanCode("[1, 2, 3].reduceRight((a, b) => a + b);").output == "6"
  check runJsVanCode("[[1], [2, 3]].flatMap(x => x).join(\",\");").output == "1,2,3"
  check runJsVanCode("let s = 0; [1, 2, 3].forEach(x => { s += x; }); s;").output == "6"
  check runJsVanCode("[3, 1, 2].sort((a, b) => a - b).join(\",\");").output == "1,2,3"
  check runJsVanCode("[3, 1, 2].sort((a, b) => b - a).join(\",\");").output == "3,2,1"
  check runJsVanCode("let a = [1, 2]; a.map((x, i) => x + i).join(\",\");").output == "1,3"
  check runJsVanCode("[].reduce((a, b) => a + b);").status != 0
  # method-call receivers from calls (colors-style chains)
  check runJsVanCode(
    "function triad() { return [10, 20]; } triad().map(x => x + 1).join(\"-\");").output == "11-21"

test "vancode js adapter: in operator, reserved keys, optional calls":
  check runJsVanCode("let o = {x: 1}; (\"x\" in o) + \":\" + (\"y\" in o);").output == "true:false"
  check runJsVanCode("(\"length\" in [1]) + \":\" + (\"0\" in [9]);").output == "true:true"
  check runJsVanCode("let o = {default: 41}; o.default + 1;").output == "42"
  check runJsVanCode("let o = {new: 1, class: 2}; o.new + o.class;").output == "3"
  # Bare-undefined completions read as "" (see modules completion).
  check runJsVanCode("let o = null; o?.f;").output == ""
  check runJsVanCode("let o = {f(a) { return a * 3; }}; o?.f(4);").output == "12"
  check runJsVanCode("let o = null; o?.f(4);").output == ""
  check runJsVanCode("let o = {a: {b: 5}}; o?.a?.b;").output == "5"
  check runJsVanCode("let e = TypeError(\"boom\"); e.message + \":\" + e.name;").output == "boom:TypeError"
  check runJsVanCode("let x = 0; try { throw new TypeError(\"boom\"); } catch (e) { x = e.message; } x;").output == "boom"

test "vancode js adapter: object getters and setters":
  # Caching accessor pair + derived getter (concarne request shape).
  check runJsVanCode("""
    var cached = null; var calls = 0;
    var o = {
      get x() { calls++; if (cached === null) cached = 41; return cached; },
      set x(v) { cached = v; },
      get dbl() { return this.x * 2; }
    };
    var r = o.x + "," + o.x + "," + calls + "," + o.dbl;
    o.x = 10;
    r + ":" + o.x + ":" + o.dbl;
  """).output == "41,41,2,82:10:20"
  # Hot loop across tiers: every read/write invokes the accessor.
  check runJsVanCode("""
    var store = 0;
    var o = { get x() { return store; }, set x(v) { store = v; } };
    var s = 0;
    for (var i = 0; i < 20000; i++) { o.x = i; s += o.x; }
    s;
  """).output == "199990000"
  # Setter-only reads undefined; getter reads the stored value.
  check runJsVanCode("""
    var o = { set x(v) { this._v = v; }, get y() { return this._v; } };
    o.x = 7; o.y + ":" + o.x;
  """).output == "7:undefined"
  # Bracket access invokes accessors too.
  check runJsVanCode("""
    var o = { get x() { return 5; }, set x(v) { this._s = v; } };
    o["x"] = 9; o["x"] + ":" + o._s;
  """).output == "5:9"
  # Computed-key accessor.
  check runJsVanCode("""
    var k = "zz";
    var o = { get [k]() { return 11; } };
    o.zz;
  """).output == "11"
  # Prototype getter receives the instance as `this`.
  check runJsVanCode("""
    var base = { get who() { return this.name; } };
    var o = Object.create(base);
    o.name = "bob";
    o.who;
  """).output == "bob"
  # Delete clears the accessor; reassignment is plain enumerable data.
  check runJsVanCode("""
    var o = { get x() { return 1; } };
    delete o.x;
    o.x = 5;
    o.x + ":" + Object.keys(o).join(",");
  """).output == "5:x"
  # Getter/setter arity is validated at parse time.
  var threw = false
  try:
    discard runJsVanCode("var o = { get x(a) { return a; } };")
  except CatchableError:
    threw = true
  check threw
  threw = false
  try:
    discard runJsVanCode("var o = { set x() { } };")
  except CatchableError:
    threw = true
  check threw

test "vancode js adapter: defineProperty and descriptors":
  check runJsVanCode("""
    var o = {a: 1};
    Object.defineProperty(o, "b", {value: 2, enumerable: false});
    Object.defineProperty(o, "c", {get: function () { return 3; }});
    Object.keys(o).join(",") + ":" + o.b + ":" + o.c;
  """).output == "a:2:3"
  check runJsVanCode("""
    var o = {};
    Object.defineProperty(o, "x", {get: function () { return 5; }, enumerable: true});
    var d = Object.getOwnPropertyDescriptor(o, "x");
    d.get() + ":" + d.enumerable + ":" + d.set + ":" +
      (Object.getOwnPropertyDescriptor(o, "nope") === undefined);
  """).output == "5:true:undefined:true"
  check runJsVanCode("""
    var o = {}; var msg = "";
    try {
      Object.defineProperty(o, "x", {get: function () { return 1; }, value: 2});
    } catch (e) { msg = e.name; }
    msg;
  """).output == "TypeError"
  # Data property flipped to an accessor after the loop is hot:
  # reads must invoke the getter, not a stale inline-cache slot.
  check runJsVanCode("""
    var o = {x: 1};
    var s = 0;
    for (var i = 0; i < 20000; i++) s += o.x;
    Object.defineProperty(o, "x", {get: function () { return 100; }});
    s + ":" + o.x + ":" + o.x;
  """).output == "20000:100:100"
  # Object.assign reads through source getters.
  check runJsVanCode("""
    var src = { get x() { return 7; } };
    var dst = {};
    Object.assign(dst, src);
    dst.x;
  """).output == "7"
  # Object.create(null) and descriptor form.
  check runJsVanCode("""
    var o = Object.create(null); o.a = 1;
    o.a + ":" + Object.keys(o).join(",");
  """).output == "1:a"
  check runJsVanCode("""
    var d = Object.create(null, {
      x: {value: 5, enumerable: true},
      y: {get: function () { return 9; }}
    });
    d.x + ":" + d.y + ":" + Object.keys(d).join(",");
  """).output == "5:9:x"

test "vancode js adapter: Date subset":
  check runJsVanCode("""
    var d = new Date(0);
    d.toUTCString() + "|" + d.getTime() + "|" + (d instanceof Date) +
      "|" + (d.valueOf() === 0);
  """).output == "Thu, 01 Jan 1970 00:00:00 GMT|0|true|true"
  check runJsVanCode("new Date(86400000).toUTCString();").output ==
    "Fri, 02 Jan 1970 00:00:00 GMT"
  check runJsVanCode("new Date(1700000000000).toUTCString();").output ==
    "Tue, 14 Nov 2023 22:13:20 GMT"
  check runJsVanCode("(Date.now() > 0) + \":\" + typeof Date + \":\" + typeof Date();").output ==
    "true:function:string"
  check runJsVanCode("new Date(\"nope\").toUTCString() + \":\" + new Date(\"nope\").getTime();").output ==
    "Invalid Date:NaN"

test "vancode js adapter: URI globals, function length, arguments extras":
  check runJsVanCode("""
    encodeURIComponent("x y&z=") + "|" + decodeURIComponent("x%20y%26z%3D") +
      "|" + encodeURI("a/b?c=d e");
  """).output == "x%20y%26z%3D|x y&z=|a/b?c=d%20e"
  check runJsVanCode("""
    var m = "";
    try { decodeURIComponent("%zz"); } catch (e) { m = e.name; }
    m;
  """).output == "URIError"
  check runJsVanCode("""
    function f(a, b) {}
    f.length + ":" + (function (a) { return arguments[1]; })(1, 2) +
      ":" + f["length"];
  """).output == "2:2:2"
  # Nested function referencing itself by name as a value.
  check runJsVanCode("""
    function outer() {
      var n = 0;
      function step() { n++; if (n < 3) step(); return n; }
      return step();
    }
    outer();
  """).output == "3"

test "vancode js adapter: real-name conversion globals":
  # parseInt family are ordinary module globals now (host cells in
  # variable bindings): direct calls, typeof, and value positions
  # all resolve without parser rewrites.
  check runJsVanCode("""
    parseInt("42") + ":" + parseInt("ff", 16) + ":" + parseFloat("1.5x") +
      ":" + isNaN("x") + ":" + isFinite(3);
  """).output == "42:255:1.5:true:true"
  check runJsVanCode("typeof parseInt + \":\" + typeof encodeURIComponent;").output ==
    "function:function"
  check runJsVanCode("""
    var enc = encodeURIComponent;
    enc("a b") + ":" + enc.name + ":" + enc.length;
  """).output == "a%20b:encodeURIComponent:1"
  check runJsVanCode("""
    function shadowTest() {
      let parseInt = function (s) { return 99; };
      return parseInt("12");
    }
    shadowTest();
  """).output == "99"
  check runJsVanCode("""
    function parseInt(x) { return 99; }
    parseInt("12");
  """).output == "99"

test "vancode js adapter: defineProperty on functions and attributes":
  check runJsVanCode("""
    function f() { return 1; }
    Object.defineProperty(f, "x", {
      get: function () { return 42; },
      set: function (v) { this._sx = v; }
    });
    f.x = 7;
    f.x + ":" + f._sx + ":" + f["x"];
  """).output == "42:7:42"
  check runJsVanCode("""
    var o = {x: 1};
    Object.defineProperty(o, "x", {writable: false});
    o.x = 9;
    o.x;
  """).output == "1"
  check runJsVanCode("""
    var o = {};
    Object.defineProperty(o, "x",
      {value: 1, writable: false, configurable: false, enumerable: true});
    var msg = "";
    try { Object.defineProperty(o, "x", {value: 2}); }
    catch (e) { msg = e.name; }
    msg + ":" + (delete o.x) + ":" + o.x;
  """).output == "TypeError:false:1"
  check runJsVanCode("""
    var o = {a: 1};
    Object.freeze(o);
    o.a = 9; o.b = 2;
    o.a + ":" + o.b + ":" + Object.isFrozen(o) + ":" +
      Object.isExtensible(o) + ":" + Object.isSealed(o);
  """).output == "1:undefined:true:false:true"
  check runJsVanCode("""
    var o = {a: 1};
    Object.seal(o);
    o.a = 5; o.b = 2;
    o.a + ":" + o.b + ":" + Object.isSealed(o) + ":" + Object.isFrozen(o);
  """).output == "5:undefined:true:false"
  check runJsVanCode("""
    var o = {};
    Object.preventExtensions(o);
    var msg = "";
    try { Object.defineProperty(o, "z", {value: 1}); }
    catch (e) { msg = e.name; }
    msg + ":" + Object.isExtensible(o);
  """).output == "TypeError:false"

test "vancode js adapter: Date parsing and getters":
  check runJsVanCode("new Date(\"1970-01-02\").getTime();").output == "86400000"
  check runJsVanCode("new Date(\"1970-01-01T00:00:00.500Z\").getTime();").output == "500"
  check runJsVanCode("new Date(\"1970-01-01T01:00:00+01:00\").getTime();").output == "0"
  check runJsVanCode("new Date(\"2024-02-29\").toUTCString();").output ==
    "Thu, 29 Feb 2024 00:00:00 GMT"
  check runJsVanCode("new Date(\"2023-02-29\").toUTCString();").output ==
    "Invalid Date"
  check runJsVanCode("new Date(\"Thu, 01 Jan 1970 00:00:00 GMT\").getTime();").output == "0"
  check runJsVanCode("Date.parse(\"2024-01-15T12:30:45.250Z\");").output ==
    "1705321845250"
  check runJsVanCode("new Date(Date.UTC(2024, 0, 15, 12, 30, 45, 250)).toISOString();").output ==
    "2024-01-15T12:30:45.250Z"
  check runJsVanCode("new Date(Date.UTC(99, 0, 1)).getUTCFullYear();").output == "1999"
  check runJsVanCode("""
    var d = new Date(1700000000000);
    [d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate(), d.getUTCDay(),
     d.getUTCHours(), d.getUTCMinutes(), d.getUTCSeconds(),
     d.getUTCMilliseconds()].join(",");
  """).output == "2023,10,14,2,22,13,20,0"
  check runJsVanCode("new Date(0).toISOString();").output ==
    "1970-01-01T00:00:00.000Z"
  check runJsVanCode("""
    var msg = "";
    try { new Date("x").toISOString(); } catch (e) { msg = e.name; }
    msg + ":" + new Date("x").getTime();
  """).output == "RangeError:NaN"
  check runJsVanCode("""
    var s = new Date(1700000000123).toISOString();
    new Date(s).getTime();
  """).output == "1700000000123"

test "vancode js adapter: enumeration getter throws propagate":
  check runJsVanCode("""
    var src = { a: 1, get bad() { throw new RangeError("boom"); }, c: 3 };
    var out = "";
    try { Object.values(src); } catch (e) { out = e.name + ":" + e.message; }
    out;
  """).output == "RangeError:boom"
  check runJsVanCode("""
    var src = { a: 1, get bad() { throw new RangeError("boom"); }, c: 3 };
    var dst = {};
    var out = "";
    try { Object.assign(dst, src); } catch (e) { out = e.name; }
    out + ":" + dst.a + ":" + dst.c;
  """).output == "RangeError:1:undefined"
  check runJsVanCode("""
    var src = { a: 1, get bad() { throw new RangeError("boom"); }, c: 3 };
    Object.keys(src).join(",");
  """).output == "a,bad,c"

test "vancode js adapter: classes":
  check runJsVanCode("""
    class Animal {
      constructor(name) { this.name = name; }
      speak() { return this.name + " makes a sound"; }
      static create(n) { return new Animal(n); }
    }
    var a = new Animal("rex");
    a.speak() + "|" + a.name + "|" + (a instanceof Animal) + "|" +
      Animal.create("tom").name;
  """).output == "rex makes a sound|rex|true|tom"
  check runJsVanCode("""
    class Animal {
      constructor(name) { this.name = name; }
      speak() { return this.name + " makes a sound"; }
    }
    class Dog extends Animal {
      constructor(name, breed) {
        super(name);
        this.breed = breed;
      }
      speak() { return this.name + " barks"; }
      parentSpeak() { return super.speak(); }
    }
    var d = new Dog("fido", "lab");
    d.speak() + "|" + d.parentSpeak() + "|" + d.breed + "|" +
      (d instanceof Dog) + ":" + (d instanceof Animal);
  """).output == "fido barks|fido makes a sound|lab|true:true"
  check runJsVanCode("""
    class Counter {
      #count = 0;
      #secret = 42;
      inc() { this.#count++; return this.#count; }
      get count() { return this.#count; }
      reveal(other) { return this.#secret === other.#secret; }
    }
    var c1 = new Counter();
    var c2 = new Counter();
    c1.inc() + "," + c1.inc() + "," + c1.count + ":" + c1.reveal(c2);
  """).output == "1,2,2:true"
  check runJsVanCode("""
    class Counter {
      #count = 0;
      inc() { this.#count++; return this.#count; }
    }
    var c1 = new Counter();
    var incM = c1.inc;
    var msg = "";
    try { incM.call({}); } catch (e) { msg = e.name; }
    msg;
  """).output == "TypeError"
  check runJsVanCode("""
    class Acc {
      _v = 1;
      get val() { return this._v; }
      set val(v) { this._v = v * 2; }
      static get kind() { return "acc"; }
      static set kind(v) { this._k = v; }
    }
    var acc = new Acc();
    acc.val = 21;
    Acc.kind = "z";
    acc.val + ":" + Acc._k + ":" + Acc.kind;
  """).output == "42:z:acc"
  check runJsVanCode("""
    class Base {
      constructor() { this.fromBase = "base"; }
    }
    class Child extends Base {
    }
    var c = new Child();
    c.fromBase + ":" + (c instanceof Base);
  """).output == "base:true"

test "vancode js adapter: timers as real-name globals":
  check runJsVanCode("typeof setTimeout + \":\" + typeof clearInterval;").output ==
    "function:function"
  check runJsVanCode("""
    var st = setTimeout;
    st(function () {}, 100000);
    "ok";
  """).output == "ok"
  check runJsVanCode("""
    function shadowTest() {
      let setTimeout = function (fn, ms) { return "shadow"; };
      return setTimeout(1, 2);
    }
    shadowTest();
  """).output == "shadow"

test "vancode js adapter: private accessors":
  check runJsVanCode("""
    class Box {
      #v = 1;
      get #secret() { return this.#v; }
      set #secret(x) { this.#v = x * 10; }
      read() { return this.#secret; }
      write(x) { this.#secret = x; }
    }
    var b = new Box();
    var r = b.read();
    b.write(4);
    r + ":" + b.read();
  """).output == "1:40"
  check runJsVanCode("""
    class Box {
      static #n = 5;
      static bump() { this.#n++; return this.#n; }
    }
    Box.bump() + ":" + Box.bump();
  """).output == "6:7"
  check runJsVanCode("""
    class Ro {
      get #only() { return 3; }
      read() { return this.#only; }
      write() { this.#only = 1; }
    }
    var ro = new Ro();
    var msg = "";
    try { ro.write(); } catch (e) { msg = e.name; }
    ro.read() + ":" + msg;
  """).output == "3:TypeError"
  check runJsVanCode("""
    class Wo {
      set #only(v) { this._v = v; }
      read() { return this.#only; }
      write(v) { this.#only = v; return this._v; }
    }
    var wo = new Wo();
    wo.write(8) + ":" + wo.read();
  """).output == "8:undefined"

test "vancode js adapter: computed members, class expressions, static blocks":
  check runJsVanCode("""
    var key = "dynMethod";
    class C {
      [key]() { return "computed!"; }
      ["stat"]() { return "static-computed"; }
      static ["make"]() { return "made"; }
    }
    var c = new C();
    c.dynMethod() + "|" + c["stat"]() + "|" + C.make();
  """).output == "computed!|static-computed|made"
  check runJsVanCode("""
    var Base = class {
      hello() { return "from-anon"; }
    };
    var Named = class Inner {
      hi() { return "inner"; }
    };
    new Base().hello() + "|" + new Named().hi() + "|" +
      (new Base() instanceof Base);
  """).output == "from-anon|inner|true"
  check runJsVanCode("""
    var log = [];
    class S {
      static a = (log.push("field-a"), 1);
      static { log.push("block1"); this.b = 2; }
      static { log.push("block2:" + this.a + ":" + this.b); }
    }
    log.join(",") + "|" + S.a + ":" + S.b;
  """).output == "field-a,block1,block2:1:2|1:2"
  check runJsVanCode("""
    class WithComputedField {
      ["dyn" + "Field"] = 42;
      getDyn() { return this.dynField; }
    }
    new WithComputedField().getDyn();
  """).output == "42"
  check runJsVanCode("""
    var k = "zz";
    class Acc {
      _v = 3;
      get [k]() { return this._v; }
    }
    new Acc().zz;
  """).output == "3"

test "vancode js adapter: array defineProperty accessors and descriptors":
  check runJsVanCode("""
    var a = [10, 20, 30];
    Object.defineProperty(a, "1", {
      get: function() { return 99; },
      set: function(v) { this._acc1 = v; },
      configurable: true });
    a[1] + "|" + a["1"] + "|" + a[0] + "|" + a[2];
  """).output == "99|99|10|30"
  check runJsVanCode("""
    var a = [10, 20, 30];
    Object.defineProperty(a, "1", {
      get: function() { return 99; },
      set: function(v) { this._acc1 = v; },
      configurable: true });
    a[1] = 7;
    a["1"] = 8;
    a._acc1;
  """).output == "8"
  check runJsVanCode("""
    var a = [10, 20, 30];
    Object.defineProperty(a, "foo", {
      get: function() { return "exp"; },
      set: function(v) { this._foo = v; },
      configurable: true });
    var ok = a.foo + "|" + a["foo"];
    a.foo = "w";
    a["foo"] = "w2";
    ok + "|" + a._foo + "|" + Object.hasOwn(a, "foo");
  """).output == "exp|exp|w2|true"
  check runJsVanCode("""
    var a = [10, 20, 30];
    var dl = Object.getOwnPropertyDescriptor(a, "length");
    var d0 = Object.getOwnPropertyDescriptor(a, "0");
    var dm = Object.getOwnPropertyDescriptor(a, "9");
    dl.value + "," + dl.writable + "," + dl.enumerable + "," +
      dl.configurable + "|" + d0.value + "," + d0.enumerable + "|" +
      (dm === undefined);
  """).output == "3,true,false,false|10,true|true"
  check runJsVanCode("""
    var a = [1, 2, 3];
    Object.defineProperty(a, "length", { value: 2 });
    a.length + "," + a[2];
  """).output == "2,undefined"
  check runJsVanCode("""
    var a = [1];
    var out = "";
    try {
      Object.defineProperty(a, "length", { get: function() { return 1; } });
      out = "no-throw";
    } catch (e) { out = e.name; }
    try {
      Object.defineProperty(a, "length", { value: -1 });
      out += "|no-throw";
    } catch (e) { out += "|" + e.name; }
    out;
  """).output == "TypeError|RangeError"
  check runJsVanCode("""
    var c = [1, 2, 3];
    Object.defineProperty(c, "5", { value: 55 });
    c.length + "," + c[5];
  """).output == "6,55"
  check runJsVanCode("""
    var tgt = [0, 0];
    Object.defineProperty(tgt, "0", {
      set: function(v) { this._hit = v; }, configurable: true });
    Object.assign(tgt, [42, 43]);
    tgt._hit + "," + tgt[1];
  """).output == "42,43"
  check runJsVanCode("""
    var b = [1];
    Object.defineProperty(b, "foo", {
      get: function() { return "exp"; }, configurable: true });
    var r = delete b.foo;
    r + "|" + (b.foo === undefined) + "|" + Object.hasOwn(b, "foo");
  """).output == "true|true|false"
  check runJsVanCode("""
    var a = [1, 2];
    Object.defineProperty(a, "0", {
      get: function() { throw new RangeError("boom"); } });
    var out = "";
    try { a[0]; out = "no-throw"; }
    catch (e) { out = e.name + ":" + e.message; }
    out;
  """).output == "RangeError:boom"

# TEMP DIAGNOSTIC (diag/arm-archive): isolate the ARM wrong-value
# failure in the neg/not/typeof hot-loop test by ingredient.
test "diag neg only in hot loop":
  check runJsVanCode("""
    var s = 0;
    for (var i = 0; i < 20000; i++) { var x = -i; s += -x; }
    s;
  """).output == "199990000"

test "diag not only in hot loop":
  check runJsVanCode("""
    var c = 0;
    for (var i = 0; i < 20000; i++) { var x = -i; if (!x) c += 1000; }
    c;
  """).output == "1000"

test "diag typeof only in hot loop":
  check runJsVanCode("""
    var s = 0;
    for (var i = 0; i < 20000; i++) {
      var x = -i; if (typeof x === "number") s += -x;
    }
    s;
  """).output == "199990000"

test "diag not-compare only in hot loop":
  check runJsVanCode("""
    var s = 0;
    for (var i = 0; i < 20000; i++) {
      var x = -i; if (!(x > 0)) s += -x;
    }
    s;
  """).output == "199990000"

test "diag typeof and not-compare in hot loop":
  check runJsVanCode("""
    var s = 0;
    for (var i = 0; i < 20000; i++) {
      var x = -i;
      if (typeof x === "number" && !(x > 0)) s += -x;
    }
    s;
  """).output == "199990000"

# TEMP DIAGNOSTIC (diag/arm-archive): isolate ARM Object.is(0,-0)
# wrong-value failure by chain ingredient.
test "diag negzero literal sign in hot loop":
  check runJsVanCode("""
    var c = 0;
    for (var i = 0; i < 20000; i++) { var z = -0; if (1 / z < 0) c++; }
    c;
  """).output == "20000"

test "diag object-is negzero pairs in hot loop":
  check runJsVanCode("""
    var a = 0, b = 0;
    for (var i = 0; i < 20000; i++) {
      if (Object.is(0, -0)) a++;
      if (Object.is(-0, -0)) b += 2;
    }
    a * 100000 + b;
  """).output == "40000"

test "diag object-is var negzero in hot loop":
  check runJsVanCode("""
    var c = 0;
    for (var i = 0; i < 20000; i++) {
      var z = -0;
      if (Object.is(z, z)) c += 2;
      if (Object.is(0, z)) c += 100000;
    }
    c;
  """).output == "40000"

test "diag object-is negzero cold":
  check runJsVanCode("""
    (Object.is(0, -0) ? "t" : "f") + "|" + (Object.is(-0, -0) ? "t" : "f") +
    "|" + (Object.is(0, 0) ? "t" : "f") + "|" + (1 / -0);
  """).output == "f|t|t|-Infinity"

test "vancode js adapter: core neg/not/typeof ops in hot loops":
  check runJsVanCode("""
    var s = 0;
    for (var i = 0; i < 20000; i++) {
      var x = -i;
      if (typeof x === "number" && !(x > 0)) s += -x;
      if (!x) s += 1000;
    }
    s;
  """).output == "199991000"
  check runJsVanCode("""
    typeof 1 + "|" + typeof "a" + "|" + typeof true + "|" +
    typeof null + "|" + typeof undefined + "|" + typeof {} + "|" +
    typeof [];
  """).output == "number|string|boolean|object|undefined|object|object"
  check runJsVanCode("""
    (-"5") + "|" + (-true) + "|" + (-null) + "|" + (-undefined) + "|" +
    (!0) + "|" + (!1) + "|" + (!null) + "|" + (!undefined);
  """).output == "-5|-1|0|NaN|true|false|true|true"
  check runJsVanCode("""var nz = 0; for (var i = 0; i < 20000; i++) { if (Object.is(0, -0)) nz++; if (Object.is(-0, -0)) nz += 2; } nz;""").output == "40000"
