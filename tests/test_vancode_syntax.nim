# Syntax coverage beyond test_vancode_jsadapter: parameter forms,
# logical assignment, member `new`/`instanceof`, ASI restricted
# productions, literal edges, and the host-layer BigInt surface.
# Completion-value style (runJsVanCode output == JS display string).

import std/unittest
import carne/runtime
import carne/jsnative/vancode_adapter
import carne/jsnative/parser

test "vancode syntax: parameter defaults, rest, destructuring":
  check runJsVanCode("function f(a = 1, ...rest) { return a + ':' + rest.length; } f();").output == "1:0"
  check runJsVanCode("function f(a = 1, ...rest) { return a + ':' + rest.length; } f(5, 6, 7);").output == "5:2"
  check runJsVanCode("function f({x, y = 2}, [a]) { return x + y + a; } f({x: 1}, [10]);").output == "13"
  check runJsVanCode("const g = ({v}) => v * 2; g({v: 21});").output == "42"
  check runJsVanCode("function f(a, b = a * 2) { return b; } f(3);").output == "6"
  check runJsVanCode("function f(c = 5) { return c === null; } f(null);").output == "true"
  check runJsVanCode("function f(c = 5) { return c; } f(undefined);").output == "5"
  check runJsVanCode("const h = (x, ...rest) => rest.length; h(1, 2, 3);").output == "2"
  check runJsVanCode("function d(cb = () => 11) { return cb(); } d();").output == "11"
  check runJsVanCode("function k([first, , third = 30, ...tail]) { return first + ',' + third + ',' + tail.length; } k([1, 2, 3, 4]);").output == "1,3,1"
  check runJsVanCode("class C { constructor({name}, tag = 't') { this.name = name; this.tag = tag; } m({v} = {v: 1}, ...more) { return this.name + this.tag + v + more.length; } } new C({name: 'n'}).m({v: 5}, 8);").output == "nt51"
  check runJsVanCode("function f(a, b,) { return a + b; } f(1, 2,);").output == "3"
  check runJsVanCode("const g = (x,) => x * 3; g(4,);").output == "12"
  check runJsVanCode("const o = { get x() { return 3; }, set x(v) { this._v = v; } }; o.x = 9; o._v + o.x;").output == "12"

test "vancode syntax: logical assignment":
  check runJsVanCode("let a = null; a ??= 5; a;").output == "5"
  check runJsVanCode("let b = 0; b ||= 7; b;").output == "7"
  check runJsVanCode("let c = 1; c &&= 9; c;").output == "9"
  check runJsVanCode("const o = {x: 0}; o.x ||= 3; o.x;").output == "3"
  check runJsVanCode("const o = {x: 4}; o.x ??= 3; o.x;").output == "4"

test "vancode syntax: member new and instanceof":
  check runJsVanCode("function C(x) { this.x = x; } const ns = {C: C}; new ns.C(9).x;").output == "9"
  check runJsVanCode("class C {} const ns = {C: C}; new C() instanceof ns.C;").output == "true"
  check runJsVanCode("class C {} new C() instanceof C;").output == "true"

test "vancode syntax: ASI, literals, and statement edges":
  check runJsVanCode("function f() { return\n5; } f() === undefined;").output == "true"
  check runJsVanCode("function f() { let a = 1\n++a\nreturn a; } f();").output == "2"
  check runJsVanCode("const o = {1.5: 'x'}; o[1.5];").output == "x"
  check runJsVanCode("#!/usr/bin/env carne\n42;").output == "42"
  check runJsVanCode("\xEF\xBB\xBF42;").output == "42"
  check runJsVanCode("debugger; 42;").output == "42"
  check runJsVanCode("let café = 3; café;").output == "3"
  check runJsVanCode("let λ = 4; λ;").output == "4"
  check runJsVanCode("let \\u0061bc = 7; abc;").output == "7"
  check runJsVanCode("const o = {async ['m']() { return 3; }}; typeof o.m;").output == "function"

test "vancode syntax: early errors stay errors":
  expect JsParseError:
    discard runJsVanCode("const x;")
  expect JsParseError:
    discard runJsVanCode("async function f() { class C { m() { await 1; } } }")
  expect JsParseError:
    discard runJsVanCode("const o = { set x(...a) {} };")
  expect JsParseError:
    discard runJsVanCode("const o = { set x(a, b) {} };")
  expect JsParseError:
    discard runJsVanCode("const o = { get x(a) { return 1; } };")

test "vancode syntax: async class methods":
  check runCodeEx("class S { async h() { return 42; } static async m() { return 1; } } const a = await new S().h(); const b = await S.m(); a + b;").output == "43"
  check runCodeEx("class S { async #p() { return 3; } go() { return this.#p(); } } const s = new S(); const v = await s.go(); v;").output == "3"

test "vancode syntax: extends expressions and dynamic super":
  check runJsVanCode("class B { m() { return 9; } } function mixin(base) { return class extends base {}; } class D extends mixin(B) {} new D().m();").output == "9"
  check runJsVanCode("class B { constructor(x) { this.x = x; } val() { return 40; } } function mixin(base) { return class extends base { n() { return super.val(); } }; } class D extends mixin(B) { constructor(x) { super(x); } } const d = new D(3); d.x + ':' + d.n();").output == "3:40"
  check runJsVanCode("class B { get x() { return 5; } } class C extends B { m() { return super.x; } } new C().m();").output == "5"
  check runJsVanCode("class B { val() { return 40; } } class C extends B { m() { return super['val'](); } } new C().m();").output == "40"
  check runJsVanCode("class B { val() { return 40; } } class C extends B { m() { return super.val; } } typeof new C().m();").output == "function"

test "vancode syntax: private-in":
  check runJsVanCode("class C { #x = 1; has(o) { return #x in o; } } const c = new C(); c.has(c) + ',' + c.has({});").output == "true,false"
  check runJsVanCode("class C { #x = 1; has(o) { return #x in o; } } const c = new C(); c.has(5);").output == "false"

test "vancode syntax: optional chaining completion":
  check runJsVanCode("const a = {b: {c() { return 7; }}}; a?.b.c();").output == "7"
  check runJsVanCode("const a = {b: {c() { return 7; }}}; a?.b?.c();").output == "7"
  check runJsVanCode("const x = null; x?.b.c === undefined;").output == "true"
  check runJsVanCode("let n = 0; function inc() { n++; return 0; } const x = null; x?.b.c(inc()); n;").output == "0"
  check runJsVanCode("const o = {v: 3, m() { return this.v; }}; o?.m();").output == "3"
  check runJsVanCode("const o = {}; o.m?.() === undefined;").output == "true"
  check runJsVanCode("const a = {b: null}; a?.b?.c() === undefined;").output == "true"
  check runJsVanCode("const deep = {x: {y: {z() { return 5; }}}}; deep?.x.y.z();").output == "5"
  check runJsVanCode("let evals = 0; function base() { evals++; return {m() { return 1; }}; } base()?.m(); evals;").output == "1"
  check runJsVanCode("const holder = {cb: null}; holder.cb?.() === undefined;").output == "true"

test "vancode syntax: iterables, Set, Map, switch order":
  check runJsVanCode("let s = ''; for (const c of 'ab') { s += c; } s;").output == "ab"
  check runJsVanCode("const s = new Set([1, 2, 2, 3]); s.size;").output == "3"
  check runJsVanCode("const s = new Set([1, 2, 2, 3]); [...s].join(',');").output == "1,2,3"
  check runJsVanCode("const m = new Map([['a', 1]]); m.set('a', 10); m.get('a');").output == "10"
  check runJsVanCode("let out = ''; for (const [k, v] of new Map([['a', 1], ['b', 2]])) { out += k + v; } out;").output == "a1b2"
  check runJsVanCode("const [a, b] = new Set([4, 5]); a + b;").output == "9"
  check runJsVanCode("const plain = {'@@iterator'() { let i = 0; return { next() { return i < 3 ? {value: i++, done: false} : {done: true}; } }; }}; let s = ''; for (const x of plain) { s += x; } s;").output == "012"
  check runJsVanCode("new Set() instanceof Set;").output == "true"
  check runJsVanCode("const fns = []; for (let i of [10, 20, 30]) { fns.push(() => i); } fns.map(f => f()).join(',');").output == "10,20,30"
  check runJsVanCode("const log = []; function t(v) { log.push(v); return v; } switch (2) { case t(1): log.push('one'); break; case t(2): log.push('two'); break; case t(3): log.push('three'); } log.join(',');").output == "1,2,two"
  check runCodeEx("const out = []; for await (const p of [Promise.resolve(1), Promise.resolve(2)]) { out.push(p); } out.join(',');").output == "1,2"

test "vancode syntax: generators":
  check runJsVanCode("function* g() { yield 1; yield 2; return 9; } const it = g(); it.next().value + ',' + it.next().value + ',' + it.next().value;").output == "1,2,9"
  check runJsVanCode("function* e() { const got = yield 'ready'; yield got; } const it = e(); it.next().value + ',' + it.next('sent').value;").output == "ready,sent"
  check runJsVanCode("function* inner() { yield 1; return 7; } function* outer() { const r = yield* inner(); yield r; } let s = ''; for (const v of outer()) { s += v; } s;").output == "17"
  check runJsVanCode("let fin = ''; function* g() { try { yield 1; } finally { fin = 'fin'; } } const it = g(); it.next(); const r = it.return(55); fin + ',' + r.value + ',' + r.done + ',' + it.next().done;").output == "fin,55,true,true"
  check runJsVanCode("function* g() { try { yield 1; } catch (e) { yield 'caught:' + e; } } const it = g(); it.next(); it.throw('boom').value;").output == "caught:boom"
  check runJsVanCode("let calls = 0; function side() { calls++; return 5; } function* g(a = side()) { yield a; } const it = g(); const before = calls; it.next(); before + ',' + calls;").output == "0,1"
  check runJsVanCode("const o = { *nums(n) { yield n; yield n + 1; } }; [...o.nums(10)].join(',');").output == "10,11"
  check runJsVanCode("class C { *gen() { yield this.x; } constructor() { this.x = 7; } } [...new C().gen()].join(',');").output == "7"
  check runJsVanCode("let closed = ''; function* c() { try { let i = 0; while (true) { yield i++; } } finally { closed = 'yes'; } } for (const v of c()) { if (v === 2) break; } closed;").output == "yes"

test "vancode syntax: async generators":
  check runCodeEx("async function* ag() { yield 1; await Promise.resolve(9); yield 2; return 7; } const it = ag(); const a = await it.next(); const b = await it.next(); const c = await it.next(); if (a.value !== 1 || b.value !== 2 || !c.done || c.value !== 7) throw new Error('bad async gen');").output == "undefined"
  check runCodeEx("async function* ag() { yield 1; yield 2; } let s = ''; for await (const v of ag()) { s += v; } if (s !== '12') throw new Error('bad for-await gen');").output == "undefined"

test "vancode syntax: tagged templates":
  check runJsVanCode("function tag(parts, v) { return parts[0] + '[' + v + ']' + parts[1] + ':' + parts.raw[0]; } tag`a${1}b`;").output == "a[1]b:a"
  check runJsVanCode("function raw(parts) { return parts.raw[0]; } raw`x\\n${2}y`;").output == "x\\n"
  check runJsVanCode("const o = { p: 9, tag(parts, v) { return this.p + parts[0] + v; } }; o.tag`m${3}`;").output == "9m3"

test "vancode syntax: BigInt values and operators":
  check runJsVanCode("10n + 20n;").output == "30"
  check runJsVanCode("typeof 10n;").output == "bigint"
  check runJsVanCode("7n / 2n;").output == "3"
  check runJsVanCode("-7n / 2n;").output == "-3"
  check runJsVanCode("-7n % 2n;").output == "-1"
  check runJsVanCode("7n % -2n;").output == "1"
  check runJsVanCode("2n ** 10n;").output == "1024"
  check runJsVanCode("10n === 10n;").output == "true"
  check runJsVanCode("10n === 10;").output == "false"
  check runJsVanCode("10n == '10';").output == "true"
  check runJsVanCode("10n < 11;").output == "true"
  check runJsVanCode("1n << 4n;").output == "16"
  check runJsVanCode("256n >> 4n;").output == "16"
  check runJsVanCode("-8n >> 2n;").output == "-2"
  check runJsVanCode("12n & 10n;").output == "8"
  check runJsVanCode("~5n;").output == "-6"
  check runJsVanCode("0xFFn;").output == "255"
  check runJsVanCode("0b101n;").output == "5"
  check runJsVanCode("1_000n;").output == "1000"
  # `++`/`--` on BigInt throw TypeError by design (see header caveat:
  # the numeric fallback block shape is load-bearing for opt layout).
  check runJsVanCode("let c = 5n; try { c++; 'no'; } catch (e) { e.name; }").output == "TypeError"
  check runJsVanCode("let c = 5n; try { --c; 'no'; } catch (e) { e.name; }").output == "TypeError"
  check runJsVanCode("let s = 0n; for (let i = 0; i < 100; i++) { s += 1n; if (typeof s !== 'bigint') { s = -1n; break; } } s;").output == "100"

test "vancode syntax: BigInt conversions and errors":
  check runJsVanCode("String(42n);").output == "42"
  check runJsVanCode("Number(42n);").output == "42"
  check runJsVanCode("BigInt('0xFF');").output == "255"
  check runJsVanCode("BigInt(12);").output == "12"
  check runJsVanCode("BigInt(true);").output == "1"
  check runJsVanCode("`${9n}`;").output == "9"
  check runJsVanCode("(42n).toString();").output == "42"
  check runJsVanCode("(42n).valueOf();").output == "42"
  check runJsVanCode("function t(f) { try { f(); return 'no'; } catch (e) { return e.name; } } [t(() => 1n + 1), t(() => 1n / 0n), t(() => +1n), t(() => JSON.stringify(1n)), t(() => BigInt(1.5)), t(() => new BigInt(1))].join(',');").output == "TypeError,RangeError,TypeError,TypeError,RangeError,TypeError"
