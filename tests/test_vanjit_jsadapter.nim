import std/unittest
import carne/runtime
import carne/jsnative/vanjit_adapter

test "vanjit js adapter: arithmetic and vars":
  check runJsVanjit("1 + 2 * 3;").output == "7"
  check runJsVanjit("let x = 7; x + 1;").output == "8"
  check runJsVanjit("let i = 0; i += 2; i;").output == "2"
  check runJsVanjit("7 / 2;").output == "3.5"
  check runJsVanjit("7 % 3;").output == "1"
  check runJsVanjit("2 ** 10;").output == "1024"

test "vanjit js adapter: strings, typeof, equality":
  check runJsVanjit("\"hi \" + \"there\";").output == "hi there"
  check runJsVanjit("let s = \"a\"; s + \"b\";").output == "ab"
  check runJsVanjit("typeof 1;").output == "number"
  check runJsVanjit("typeof \"x\";").output == "string"
  check runJsVanjit("1 == true;").output == "true"
  check runJsVanjit("1 === true;").output == "false"
  check runJsVanjit("1 != true;").output == "false"
  check runJsVanjit("1 !== true;").output == "true"
  check runJsVanjit("1 == 1;").output == "true"
  check runJsVanjit("null == null;").output == "true"

test "vanjit js adapter: functions and loops":
  check runJsVanjit("function add(a, b) { return a + b; } add(2, 3);").output == "5"
  check runJsVanjit("function foo() { return 42; } foo();").output == "42"
  check runJsVanjit("let s = 0; for (var i = 0; i < 3; i = i + 1) { s = s + i; } s;").output == "3"

test "vanjit js adapter: if, arrays, objects":
  check runJsVanjit("let x = 0; if (x == 0) { 1; } else { 2; }").output == "1"
  check runJsVanjit("let a = [10, 20]; a[1];").output == "20"
  check runJsVanjit("let o = {x: 41}; o.x + 1;").output == "42"

test "vanjit js adapter: differential vs native engine":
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
    check runJsVanjit(code).output == expected
    check runCodeEx(code, engine = ekVanjit).output == expected

test "vanjit js adapter: baseline JIT differential vs JSC":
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
    check runJsVanjit(code).output == expected
    check runCodeEx(code, engine = ekVanjit).output == expected

test "vanjit js adapter: closures capture locals by reference":
  # The native engine cannot yet run local closures, so these check the
  # vanjit adapter against known JS semantics directly.
  check runJsVanjit("function make() { var c = 0; function inc() { c = c + 1; return c; } return inc; } let f = make(); f(); f();").output == "2"
  check runJsVanjit("function outer() { let x = 1; function get() { return x; } x = 2; return get(); } outer();").output == "2"
  check runJsVanjit("function adder(n) { function add(x) { return x + n; } return add; } let add5 = adder(5); add5(10);").output == "15"
  check runJsVanjit("function make() { var c = 0; function inc() { c = c + 1; return c; } return inc; } let f = make(); let g = make(); f(); f(); g();").output == "1"
  check runJsVanjit("function outer() { let x = 1; function mid() { function inner() { return x; } return inner; } x = 9; let h = mid(); return h(); } outer();").output == "9"
  check runJsVanjit("function make(n) { function inc() { n = n + 1; return n; } return inc; } let f = make(10); f(); f();").output == "12"

test "vanjit js adapter: uncaught throw after finally":
  let res = runJsVanjit("let x = 0; try { throw 7; } finally { x = 3; } x;")
  check res.status != 0
  check res.output == ""

test "vanjit js adapter: optimizing tier recursion and OSR":
  check runJsVanjit("function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(22);").output == "17711"
  check runJsVanjit("function tailRecSum(n, acc) { return n === 0 ? acc : tailRecSum(n - 1, acc + n); } tailRecSum(200000, 0);").output == "20000100000"
  check runJsVanjit("function nested(n) { let total = 0; for (let i = 0; i < n; i++) for (let j = 0; j < n; j++) for (let k = 0; k < n; k++) total++; return total; } nested(20);").output == "8000"
  check runJsVanjit("function collatzLen(n) { let x = n, len = 0; while (x > 1) { x = x - Math.floor(x / 2) * 2 === 0 ? x / 2 : x * 3 + 1; len++; } return len; } collatzLen(27);").output == "111"

test "vanjit js adapter: optimizing tier deoptimizes at exact pc":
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
  check runJsVanjit(code).output == "2001000:1997000:10000:0aaaaa"

test "vanjit js adapter: optimizing tier exit backoff and recovery":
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
  check runJsVanjit(code).output == "42:42:xa"

test "vanjit js adapter: bitwise and modulo lowering":
  check runJsVanjit("(5 & 3) + (5 | 2) + (5 ^ 3) + (~5) + (1 << 4) + (-16 >> 2);").output == "20"
  check runJsVanjit("-1 >>> 0;").output == "4294967295"
  check runJsVanjit("-7 % 3;").output == "-1"
  check runJsVanjit("7 % 0;").output == "NaN"
  check runJsVanjit("\"7\" & 3;").output == "3"
  check runJsVanjit("true | 0;").output == "1"
  check runJsVanjit("function f(n) { let s = 0; for (let i = 0; i < n; i++) s = (s + (i % 5)) ^ 0; return s; } f(2000);").output == "4000"
  check runJsVanjit("function h(n) { let x = 2166136261; for (let i = 0; i < n; i++) { x = x ^ (i & 255); x = (x * 16777619) >>> 0; } return x; } h(5000);").output == "2206801624"

test "vanjit js adapter: double array indices and loop fast entry":
  check runJsVanjit("let a = []; for (let i = 0; i < 100; i++) a.push(i); let s = 0; for (let i = 0; i < 100; i++) s += a[i]; s;").output == "4950"
  check runJsVanjit("let a = [1, 2, 3]; let i = 4 / 2; a[i] = 9; a[i];").output == "9"
  check runJsVanjit("function catalan(n) { if (n <= 1) return 1; var s = 0; for (var i = 0; i < n; i++) s += catalan(i) * catalan(n - 1 - i); return s; } catalan(10);").output == "16796"
  check runJsVanjit("let s = \"hello\"; let a = 0; for (let i = 0; i < 1000; i++) a += s[i % 5].charCodeAt(0); a;").output == "106400"

test "vanjit js adapter: polymorphic call sites stay optimized":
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
  check runJsVanjit(code).output == "119970"
  let code2 = """
function add1(x) { return x + 1; }
function sub1(x) { return x - 1; }
function apply(fn, n) { let s = 0; for (let i = 0; i < n; i++) s += fn(i); return s; }
let a = 0;
for (let k = 0; k < 1200; k++) a += apply(add1, 10);
for (let k = 0; k < 1200; k++) a += apply(sub1, 10);
a;
"""
  check runJsVanjit(code2).output == "108000"

test "vanjit js adapter: compiled handlers and cross-tier unwind":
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
  check runJsVanjit(code).output == "11333:19000:30000"

test "vanjit js adapter: rope string concatenation":
  check runJsVanjit("let s = \"\"; for (let i = 0; i < 1000; i++) s += \"ab\"; s.length + \":\" + s[999] + \":\" + s.charCodeAt(1999);").output == "2000:b:98"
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
  check runJsVanjit(code).output == "1000:1001:Z:98:2:8364:€é:true:true"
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
  check runJsVanjit(rot).output == "35840"

test "vanjit js adapter: optimizing tier string builder lowering":
  check runJsVanjit("""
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
  check runJsVanjit("""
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
  check runJsVanjit("""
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
  check runJsVanjit("""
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
  check runJsVanjit("""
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
  check runJsVanjit("""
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
  check runJsVanjit("""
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
  check runJsVanjit("""
function build(n) {
  var s = "z";
  for (var i = 0; i < n; i++) s = "a" + s;
  return s;
}
var r = "";
for (var k = 0; k < 100; k++) r = build(50);
r.length + ":" + r[0] + ":" + r[50];
""").output == "51:a:z"
  check runJsVanjit("""
function build(n) {
  var s = "hi";
  for (var i = 0; i < n; i++) s += "!";
  return s;
}
var r = "";
for (var k = 0; k < 20; k++) r = build(1000);
r.length + ":" + build(0) + ":" + build(3);
""").output == "1002:hi:hi!!!"
  check runJsVanjit("""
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
  check runJsVanjit("""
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

test "vanjit js adapter: optimized string loops and GC roots":
  check runJsVanjit("function f(s) { let t = 0; for (let i = 0; i < 2000; i++) { t += s.charCodeAt(i % s.length); t += s[i % s.length].length; } return t; } f(\"abc\");").output == "197999"
  check runJsVanjit("function mix(a, b) { let t = \"\"; for (let i = 0; i < 2000; i++) t = t + a + b; return t.length + \":\" + t.charAt(0) + t.charAt(1) + t.charAt(2); } mix(\"x\", 1);").output == "4000:x1x"
  check runJsVanjit("function u() { let s = \"a\"; for (let i = 0; i < 2000; i++) s += \"€\"; return s.length + \":\" + s.charCodeAt(1) + \":\" + s[1]; } u();").output == "2001:8364:€"
  check runJsVanjit("function oob(s) { let t = 0; for (let i = 0; i < 2000; i++) t += s.charCodeAt(i % (s.length + 1)); return t; } oob(\"abc\");").output == "NaN"
  check runJsVanjit("function fc(s) { let t = s + \"!\"; return t.charCodeAt(0); } function loopc(s) { let a = 0; for (let i = 0; i < 2000; i++) a += fc(s); return a; } loopc(\"012345678901234567890123456789\");").output == "96000"
  check runJsVanjit("function mk(n) { let a = []; for (let i = 0; i < n; i++) a.push(\"item\" + i); return a.length; } function hold(s, n) { let t = s + \"!\"; let r = mk(n); return t + \":\" + r; } let acc = \"\"; for (let k = 0; k < 1000; k++) acc = hold(\"hello\", 20); acc;").output == "hello!:20"
  check runJsVanjit("function fgc(s) { let t = s + \"!\"; return t.charCodeAt(0); } function loopgc(s) { let a = 0; for (let i = 0; i < 20000; i++) a += fgc(s); return a; } loopgc(\"012345678901234567890123456789\");").output == "960000"

test "vanjit js adapter: JSON and builtin static handlers":
  check runJsVanjit("""JSON.stringify({a: [1, 2.5, true, null]})""").output ==
    """{"a":[1,2.5,true,null]}"""
  check runJsVanjit("""JSON.parse('{"a":[1,2],"b":"hi"}').a[1]""").output == "2"
  check runJsVanjit("""JSON.stringify(JSON.parse('{"a":[1,2],"b":"hi"}'))""").output ==
    """{"a":[1,2],"b":"hi"}"""
  check runJsVanjit("""let o = {a: 1}; Object.assign(o, {b: 2}, {c: 3}); o.a + o.b + o.c;""").output == "6"
  check runJsVanjit("""Object.hasOwn({a: 1}, "a") + ":" + Object.hasOwn({a: 1}, "b")""").output ==
    "true:false"
  check runJsVanjit("""JSON.stringify(Object.fromEntries([["a", 1], ["b", 2]]))""").output ==
    """{"a":1,"b":2}"""
  check runJsVanjit("""Array.isArray([1]) + ":" + Array.isArray("x")""").output ==
    "true:false"
  check runJsVanjit("""Object.keys({a: 1, b: 2}).join(",") + ":" +
    Object.values({a: 1, b: 2}).join(",") + ":" +
    Object.entries({a: 1, b: 2})[1][0]""").output == "a,b:1,2:b"
  check runJsVanjit("""parseInt("42px") + ":" + parseFloat("2.5x") + ":" +
    Number("7") + ":" + Boolean(0) + ":" + isNaN("x") + ":" + isFinite(1)""").output ==
    "42:2.5:7:false:true:true"

test "vanjit js adapter: method handlers for arrays, strings, objects":
  check runJsVanjit("""let s = "hello"; s.slice(1, 3) + ":" + s.indexOf("l") +
    ":" + s.lastIndexOf("l") + ":" + s.includes("ell") + ":" + s.at(-1)""").output ==
    "el:2:3:true:o"
  check runJsVanjit("""let a = [1, 2, 3, 2]; a.indexOf(2) + ":" +
    a.lastIndexOf(2) + ":" + a.includes(9) + ":" + a.at(-1) + ":" +
    a.slice(1, 3).join(",")""").output == "1:3:false:2:2,3"
  check runJsVanjit("""[1].concat([2, 3]).join(",") + ":" + "a".concat("b")""").output ==
    "1,2,3:ab"
  check runJsVanjit("""let s = 0; let o = {1: "a", 2: "b"};
    for (let k in o) s += k.length; s;""").output == "2"
  check runJsVanjit("""let o = {a: 1, b: 2}; o["b"] = 5; o["a"] + o["b"];""").output == "6"

test "vanjit js adapter: pattern ops, spreads, and delete":
  check runJsVanjit("""let [h, ...t] = "abc"; h + ":" + t.length + ":" + t[1];""").output ==
    "a:2:c"
  check runJsVanjit("""let {a, ...r} = {a: 1, b: 2, c: 3}; a + ":" + r.b + ":" + r.c;""").output ==
    "1:2:3"
  check runJsVanjit("""let {...r} = [7, 8]; r["0"] + "," + r["1"];""").output == "7,8"
  check runJsVanjit("""let a = [..."ab"]; a.length + ":" + a[1];""").output == "2:b"
  check runJsVanjit("""let o = {...null, a: 1}; o.a;""").output == "1"
  check runJsVanjit("""let a = [0, ...[1, 2], 3, ..."xy", 4];
    a.length + ":" + a[0] + a[2] + a[4] + a[6];""").output == "7:02x4"
  check runJsVanjit("""let o = {a: 1, b: 2}; delete o.a;
    o.b + ":" + Object.hasOwn(o, "a");""").output == "2:false"
  check runJsVanjit("""let o = {a: 1, b: 2}; delete o.a; JSON.stringify(o);""").output ==
    """{"b":2}"""
  check runJsVanjit("""let a = [1, 2, 3]; delete a[1]; a.length + ":" + a[1];""").output ==
    "3:undefined"
  check runJsVanjit("""var s = ""; for (var c of "hi") s += c; s;""").output == "hi"
  check runJsVanjit("""let s = 0; for (let x of [1, 2, 3]) s += x; s;""").output == "6"
  check runJsVanjit("""[..."ab"].join(",");""").output == "a,b"
  check runJsVanjit("""let {p: {q}, r = 5} = {p: {q: 7}}; q + r;""").output == "12"
  check runJsVanjit("""let [a, , c] = [1, 2, 3]; a + c;""").output == "4"
  check runJsVanjit("""let s = ""; for (const [k, v] of [["a", 1], ["b", 2]]) {
    s = s + k + v; } s;""").output == "a1b2"
  check runJsVanjit("""[...null];""").status != 0
  check runJsVanjit("""let [x] = 5;""").status != 0
  check runJsVanjit("""let {a} = null;""").status != 0

test "vanjit js adapter: arrow functions as values":
  check runJsVanjit("let g; g = x => x + 1; g(2);").output == "3"
  check runJsVanjit("let o = {f: x => x + 1}; o.f(2);").output == "3"
  check runJsVanjit("let o = {m(a) { return a + 1; }}; o.m(2);").output == "3"
  check runJsVanjit("function apply(f) { return f(3); } apply(x => x * 2);").output == "6"
  check runJsVanjit("function mk() { return x => x + 1; } let f = mk(); f(2);").output == "3"
  check runJsVanjit("let fs = [x => x + 1, x => x * 2]; fs[0](10) + fs[1](10);").output == "31"
  check runJsVanjit("let o = {cb: (a, b) => a + b}; o.cb(20, 22);").output == "42"
  check runJsVanjit("function outer() { let x = 1; let get = () => x; x = 9; return get(); } outer();").output == "9"
  check runJsVanjit("function mk() { let c = 0; return () => { c += 1; return c; }; } let f = mk(); f(); f(); f();").output == "3"
  check runJsVanjit("let f = (x => y => x + y)(3); f(4);").output == "7"
  check runJsVanjit("typeof (() => 1);").output == "function"

test "vanjit js adapter: callback methods and sort comparator":
  check runJsVanjit("[1, 2, 3].map(x => x + 1).join(\",\");").output == "2,3,4"
  check runJsVanjit("[1, 2, 3, 4].filter(x => x % 2 === 0).join(\",\");").output == "2,4"
  check runJsVanjit("[\"a\", \"bb\"].find(x => x.length > 1);").output == "bb"
  check runJsVanjit("[\"a\", \"bb\"].findIndex(x => x.length > 1);").output == "1"
  check runJsVanjit("[1, 2].every(x => x > 0) + \":\" + [1, -1].some(x => x < 0);").output == "true:true"
  check runJsVanjit("[].every(x => false);").output == "true"
  check runJsVanjit("[1, 2, 3].reduce((a, b) => a + b, 10);").output == "16"
  check runJsVanjit("[1, 2, 3].reduce((a, b) => a + b);").output == "6"
  check runJsVanjit("[1, 2, 3].reduceRight((a, b) => a + b);").output == "6"
  check runJsVanjit("[[1], [2, 3]].flatMap(x => x).join(\",\");").output == "1,2,3"
  check runJsVanjit("let s = 0; [1, 2, 3].forEach(x => { s += x; }); s;").output == "6"
  check runJsVanjit("[3, 1, 2].sort((a, b) => a - b).join(\",\");").output == "1,2,3"
  check runJsVanjit("[3, 1, 2].sort((a, b) => b - a).join(\",\");").output == "3,2,1"
  check runJsVanjit("let a = [1, 2]; a.map((x, i) => x + i).join(\",\");").output == "1,3"
  check runJsVanjit("[].reduce((a, b) => a + b);").status != 0
  # method-call receivers from calls (colors-style chains)
  check runJsVanjit(
    "function triad() { return [10, 20]; } triad().map(x => x + 1).join(\"-\");").output == "11-21"

test "vanjit js adapter: in operator, reserved keys, optional calls":
  check runJsVanjit("let o = {x: 1}; (\"x\" in o) + \":\" + (\"y\" in o);").output == "true:false"
  check runJsVanjit("(\"length\" in [1]) + \":\" + (\"0\" in [9]);").output == "true:true"
  check runJsVanjit("let o = {default: 41}; o.default + 1;").output == "42"
  check runJsVanjit("let o = {new: 1, class: 2}; o.new + o.class;").output == "3"
  check runJsVanjit("let o = null; o?.f;").output == "undefined"
  check runJsVanjit("let o = {f(a) { return a * 3; }}; o?.f(4);").output == "12"
  check runJsVanjit("let o = null; o?.f(4);").output == "undefined"
  check runJsVanjit("let o = {a: {b: 5}}; o?.a?.b;").output == "5"
  check runJsVanjit("let e = TypeError(\"boom\"); e.message + \":\" + e.name;").output == "boom:TypeError"
  check runJsVanjit("let x = 0; try { throw new TypeError(\"boom\"); } catch (e) { x = e.message; } x;").output == "boom"
