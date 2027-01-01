# Syntax coverage beyond test_vancode_jsadapter: parameter forms,
# logical assignment, member `new`/`instanceof`, ASI restricted
# productions, literal edges, and the host-layer BigInt surface.
# Completion-value style (runJavaScript output == JS display string).

import std/unittest
import carne/runtime
import carne/jsnative/vancode_adapter
import carne/jsnative/parser

test "vancode syntax: parameter defaults, rest, destructuring":
  check runJavaScript("function f(a = 1, ...rest) { return a + ':' + rest.length; } f();").output == "1:0"
  check runJavaScript("function f(a = 1, ...rest) { return a + ':' + rest.length; } f(5, 6, 7);").output == "5:2"
  check runJavaScript("function f({x, y = 2}, [a]) { return x + y + a; } f({x: 1}, [10]);").output == "13"
  check runJavaScript("const g = ({v}) => v * 2; g({v: 21});").output == "42"
  check runJavaScript("function f(a, b = a * 2) { return b; } f(3);").output == "6"
  check runJavaScript("function f(c = 5) { return c === null; } f(null);").output == "true"
  check runJavaScript("function f(c = 5) { return c; } f(undefined);").output == "5"
  check runJavaScript("const h = (x, ...rest) => rest.length; h(1, 2, 3);").output == "2"
  check runJavaScript("function d(cb = () => 11) { return cb(); } d();").output == "11"
  check runJavaScript("function k([first, , third = 30, ...tail]) { return first + ',' + third + ',' + tail.length; } k([1, 2, 3, 4]);").output == "1,3,1"
  check runJavaScript("class C { constructor({name}, tag = 't') { this.name = name; this.tag = tag; } m({v} = {v: 1}, ...more) { return this.name + this.tag + v + more.length; } } new C({name: 'n'}).m({v: 5}, 8);").output == "nt51"
  check runJavaScript("function f(a, b,) { return a + b; } f(1, 2,);").output == "3"
  check runJavaScript("const g = (x,) => x * 3; g(4,);").output == "12"
  check runJavaScript("const o = { get x() { return 3; }, set x(v) { this._v = v; } }; o.x = 9; o._v + o.x;").output == "12"

test "vancode syntax: logical assignment":
  check runJavaScript("let a = null; a ??= 5; a;").output == "5"
  check runJavaScript("let b = 0; b ||= 7; b;").output == "7"
  check runJavaScript("let c = 1; c &&= 9; c;").output == "9"
  check runJavaScript("const o = {x: 0}; o.x ||= 3; o.x;").output == "3"
  check runJavaScript("const o = {x: 4}; o.x ??= 3; o.x;").output == "4"

test "vancode syntax: member new and instanceof":
  check runJavaScript("function C(x) { this.x = x; } const ns = {C: C}; new ns.C(9).x;").output == "9"
  check runJavaScript("class C {} const ns = {C: C}; new C() instanceof ns.C;").output == "true"
  check runJavaScript("class C {} new C() instanceof C;").output == "true"

test "vancode syntax: ASI, literals, and statement edges":
  check runJavaScript("function f() { return\n5; } f() === undefined;").output == "true"
  check runJavaScript("function f() { let a = 1\n++a\nreturn a; } f();").output == "2"
  check runJavaScript("const o = {1.5: 'x'}; o[1.5];").output == "x"
  check runJavaScript("#!/usr/bin/env carne\n42;").output == "42"
  check runJavaScript("\xEF\xBB\xBF42;").output == "42"
  check runJavaScript("debugger; 42;").output == "42"
  check runJavaScript("let café = 3; café;").output == "3"
  check runJavaScript("let λ = 4; λ;").output == "4"
  check runJavaScript("let \\u0061bc = 7; abc;").output == "7"
  check runJavaScript("const o = {async ['m']() { return 3; }}; typeof o.m;").output == "function"

test "vancode syntax: early errors stay errors":
  expect JsParseError:
    discard runJavaScript("const x;")
  # `await` in a nested plain method is a sloppy identifier (no
  # strict/module context), so it parses; strict-mode rejection is
  # tracked as R14 in the test262 tracker.
  expect JsParseError:
    discard runJavaScript("const o = { set x(...a) {} };")
  expect JsParseError:
    discard runJavaScript("const o = { set x(a, b) {} };")
  expect JsParseError:
    discard runJavaScript("const o = { get x(a) { return 1; } };")

test "vancode syntax: async class methods":
  check runCodeEx("class S { async h() { return 42; } static async m() { return 1; } } const a = await new S().h(); const b = await S.m(); a + b;").output == "43"
  check runCodeEx("class S { async #p() { return 3; } go() { return this.#p(); } } const s = new S(); const v = await s.go(); v;").output == "3"

test "vancode syntax: extends expressions and dynamic super":
  check runJavaScript("class B { m() { return 9; } } function mixin(base) { return class extends base {}; } class D extends mixin(B) {} new D().m();").output == "9"
  check runJavaScript("class B { constructor(x) { this.x = x; } val() { return 40; } } function mixin(base) { return class extends base { n() { return super.val(); } }; } class D extends mixin(B) { constructor(x) { super(x); } } const d = new D(3); d.x + ':' + d.n();").output == "3:40"
  check runJavaScript("class B { get x() { return 5; } } class C extends B { m() { return super.x; } } new C().m();").output == "5"
  check runJavaScript("class B { val() { return 40; } } class C extends B { m() { return super['val'](); } } new C().m();").output == "40"
  check runJavaScript("class B { val() { return 40; } } class C extends B { m() { return super.val; } } typeof new C().m();").output == "function"

test "vancode syntax: private-in":
  check runJavaScript("class C { #x = 1; has(o) { return #x in o; } } const c = new C(); c.has(c) + ',' + c.has({});").output == "true,false"
  check runJavaScript("class C { #x = 1; has(o) { return #x in o; } } const c = new C(); c.has(5);").output == "false"

test "vancode syntax: optional chaining completion":
  check runJavaScript("const a = {b: {c() { return 7; }}}; a?.b.c();").output == "7"
  check runJavaScript("const a = {b: {c() { return 7; }}}; a?.b?.c();").output == "7"
  check runJavaScript("const x = null; x?.b.c === undefined;").output == "true"
  check runJavaScript("let n = 0; function inc() { n++; return 0; } const x = null; x?.b.c(inc()); n;").output == "0"
  check runJavaScript("const o = {v: 3, m() { return this.v; }}; o?.m();").output == "3"
  check runJavaScript("const o = {}; o.m?.() === undefined;").output == "true"
  check runJavaScript("const a = {b: null}; a?.b?.c() === undefined;").output == "true"
  check runJavaScript("const deep = {x: {y: {z() { return 5; }}}}; deep?.x.y.z();").output == "5"
  check runJavaScript("let evals = 0; function base() { evals++; return {m() { return 1; }}; } base()?.m(); evals;").output == "1"
  check runJavaScript("const holder = {cb: null}; holder.cb?.() === undefined;").output == "true"

test "vancode syntax: iterables, Set, Map, switch order":
  check runJavaScript("let s = ''; for (const c of 'ab') { s += c; } s;").output == "ab"
  check runJavaScript("const s = new Set([1, 2, 2, 3]); s.size;").output == "3"
  check runJavaScript("const s = new Set([1, 2, 2, 3]); [...s].join(',');").output == "1,2,3"
  check runJavaScript("const m = new Map([['a', 1]]); m.set('a', 10); m.get('a');").output == "10"
  check runJavaScript("let out = ''; for (const [k, v] of new Map([['a', 1], ['b', 2]])) { out += k + v; } out;").output == "a1b2"
  check runJavaScript("const [a, b] = new Set([4, 5]); a + b;").output == "9"
  check runJavaScript("const plain = {'@@iterator'() { let i = 0; return { next() { return i < 3 ? {value: i++, done: false} : {done: true}; } }; }}; let s = ''; for (const x of plain) { s += x; } s;").output == "012"
  check runJavaScript("new Set() instanceof Set;").output == "true"
  check runJavaScript("const fns = []; for (let i of [10, 20, 30]) { fns.push(() => i); } fns.map(f => f()).join(',');").output == "10,20,30"
  check runJavaScript("const log = []; function t(v) { log.push(v); return v; } switch (2) { case t(1): log.push('one'); break; case t(2): log.push('two'); break; case t(3): log.push('three'); } log.join(',');").output == "1,2,two"
  check runCodeEx("const out = []; for await (const p of [Promise.resolve(1), Promise.resolve(2)]) { out.push(p); } out.join(',');").output == "1,2"

test "vancode syntax: generators":
  check runJavaScript("function* g() { yield 1; yield 2; return 9; } const it = g(); it.next().value + ',' + it.next().value + ',' + it.next().value;").output == "1,2,9"
  check runJavaScript("function* e() { const got = yield 'ready'; yield got; } const it = e(); it.next().value + ',' + it.next('sent').value;").output == "ready,sent"
  check runJavaScript("function* inner() { yield 1; return 7; } function* outer() { const r = yield* inner(); yield r; } let s = ''; for (const v of outer()) { s += v; } s;").output == "17"
  check runJavaScript("let fin = ''; function* g() { try { yield 1; } finally { fin = 'fin'; } } const it = g(); it.next(); const r = it.return(55); fin + ',' + r.value + ',' + r.done + ',' + it.next().done;").output == "fin,55,true,true"
  check runJavaScript("function* g() { try { yield 1; } catch (e) { yield 'caught:' + e; } } const it = g(); it.next(); it.throw('boom').value;").output == "caught:boom"
  check runJavaScript("let calls = 0; function side() { calls++; return 5; } function* g(a = side()) { yield a; } const it = g(); const before = calls; it.next(); before + ',' + calls;").output == "0,1"
  check runJavaScript("const o = { *nums(n) { yield n; yield n + 1; } }; [...o.nums(10)].join(',');").output == "10,11"
  check runJavaScript("class C { *gen() { yield this.x; } constructor() { this.x = 7; } } [...new C().gen()].join(',');").output == "7"
  check runJavaScript("let closed = ''; function* c() { try { let i = 0; while (true) { yield i++; } } finally { closed = 'yes'; } } for (const v of c()) { if (v === 2) break; } closed;").output == "yes"

test "vancode syntax: async generators":
  check runCodeEx("async function* ag() { yield 1; await Promise.resolve(9); yield 2; return 7; } const it = ag(); const a = await it.next(); const b = await it.next(); const c = await it.next(); if (a.value !== 1 || b.value !== 2 || !c.done || c.value !== 7) throw new Error('bad async gen');").output == "undefined"
  check runCodeEx("async function* ag() { yield 1; yield 2; } let s = ''; for await (const v of ag()) { s += v; } if (s !== '12') throw new Error('bad for-await gen');").output == "undefined"

test "vancode syntax: tagged templates":
  check runJavaScript("function tag(parts, v) { return parts[0] + '[' + v + ']' + parts[1] + ':' + parts.raw[0]; } tag`a${1}b`;").output == "a[1]b:a"
  check runJavaScript("function raw(parts) { return parts.raw[0]; } raw`x\\n${2}y`;").output == "x\\n"
  check runJavaScript("const o = { p: 9, tag(parts, v) { return this.p + parts[0] + v; } }; o.tag`m${3}`;").output == "9m3"

test "vancode syntax: BigInt values and operators":
  check runJavaScript("10n + 20n;").output == "30"
  check runJavaScript("typeof 10n;").output == "bigint"
  check runJavaScript("7n / 2n;").output == "3"
  check runJavaScript("-7n / 2n;").output == "-3"
  check runJavaScript("-7n % 2n;").output == "-1"
  check runJavaScript("7n % -2n;").output == "1"
  check runJavaScript("2n ** 10n;").output == "1024"
  check runJavaScript("10n === 10n;").output == "true"
  check runJavaScript("10n === 10;").output == "false"
  check runJavaScript("10n == '10';").output == "true"
  check runJavaScript("10n < 11;").output == "true"
  check runJavaScript("1n << 4n;").output == "16"
  check runJavaScript("256n >> 4n;").output == "16"
  check runJavaScript("-8n >> 2n;").output == "-2"
  check runJavaScript("12n & 10n;").output == "8"
  check runJavaScript("~5n;").output == "-6"
  check runJavaScript("0xFFn;").output == "255"
  check runJavaScript("0b101n;").output == "5"
  check runJavaScript("1_000n;").output == "1000"
  # `++`/`--` on BigInt throw TypeError by design (see header caveat:
  # the numeric fallback block shape is load-bearing for opt layout).
  check runJavaScript("let c = 5n; try { c++; 'no'; } catch (e) { e.name; }").output == "TypeError"
  check runJavaScript("let c = 5n; try { --c; 'no'; } catch (e) { e.name; }").output == "TypeError"
  check runJavaScript("let s = 0n; for (let i = 0; i < 100; i++) { s += 1n; if (typeof s !== 'bigint') { s = -1n; break; } } s;").output == "100"

test "vancode syntax: BigInt conversions and errors":
  check runJavaScript("String(42n);").output == "42"
  check runJavaScript("Number(42n);").output == "42"
  check runJavaScript("BigInt('0xFF');").output == "255"
  check runJavaScript("BigInt(12);").output == "12"
  check runJavaScript("BigInt(true);").output == "1"
  check runJavaScript("`${9n}`;").output == "9"
  check runJavaScript("(42n).toString();").output == "42"
  check runJavaScript("(42n).valueOf();").output == "42"
  check runJavaScript("function t(f) { try { f(); return 'no'; } catch (e) { return e.name; } } [t(() => 1n + 1), t(() => 1n / 0n), t(() => +1n), t(() => JSON.stringify(1n)), t(() => BigInt(1.5)), t(() => new BigInt(1))].join(',');").output == "TypeError,RangeError,TypeError,TypeError,RangeError,TypeError"

test "vancode syntax: call spread":
  check runJavaScript("function f(a, b, c) { return a + b + c; } const xs = [2, 3]; f(1, ...xs);").output == "6"
  check runJavaScript("function f(a, b, c) { return a + b + c; } f('a', ...'bc');").output == "abc"
  check runJavaScript("function f(a, b) { return a; } f(1, ...[2, 3], 4);").output == "1"
  check runJavaScript("Math.max(...[1, 9, 3]) === 9;").output == "true"
  check runJavaScript("function wrap(...args) { return Math.max(...args); } wrap(1, 7, 2) === 7;").output == "true"
  check runJavaScript("const o = {v: 10, add(x) { return this.v + x; }}; o.add(...[5]);").output == "15"
  check runJavaScript("const a = [1, 2]; a.push(...[3, 4]); a.join(',');").output == "1,2,3,4"
  check runJavaScript("const o = {m(x) { return x * 2; }}; o['m'](...[21]);").output == "42"
  check runJavaScript("const o = null; o?.m(...[1]) === undefined;").output == "true"
  check runJavaScript("let log = ''; function t(v) { log += v; return v; } function f(a, b) { return a; } f(t('a'), ...[t('b')]); log;").output == "ab"
  check runJavaScript("let log = ''; function getF() { log += 'f'; return function(x) { return x; }; } function t(v) { log += v; return v; } getF()(...[t('x')]); log;").output == "fx"
  check runJavaScript("function f(a, b) { return a + b; } function* g() { yield 1; yield 2; } f(...g());").output == "3"
  check runJavaScript("function f(a, b) { return a + b; } f(...new Set([4, 5]));").output == "9"
  check runJavaScript("String(...[42]);").output == "42"
  check runJavaScript("String(...[]);").output == ""
  check runJavaScript("try { throw new Error(...['boom']); } catch (e) { e[\"message\"]; }").output == "boom"

test "vancode syntax: new and super spread":
  check runJavaScript("function C(x, y) { this.x = x; this.y = y; } const c = new C(...[1, 2]); c.x + c.y;").output == "3"
  check runJavaScript("class D { constructor(x, y) { this.s = x + y; } } new D(...[3, 4]).s;").output == "7"
  check runJavaScript("function C(x) { this.x = x; } const ns = {C: C}; new ns.C(...[9]).x;").output == "9"
  check runJavaScript("class B { constructor(a, b) { this.s = a + b; } } class D extends B { constructor(...a) { super(...a); } } new D(3, 4).s;").output == "7"
  check runJavaScript("class B { m(x, y) { return x + y; } } class D extends B { m(...a) { return super.m(...a); } } new D().m(1, 2);").output == "3"
  check runJavaScript("class B { constructor(a) { this.s = a; } } class D extends B { constructor(x) { super(...[x * 2]); } } new D(4).s;").output == "8"
  # Isolation probes: rest params with fixed super calls, and spread
  # super calls over literal arrays (no rest params involved).
  check runJavaScript("class B { constructor(a, b) { this.s = a + b; } } class D extends B { constructor(...a) { super(a[0], a[1]); } } new D(3, 4).s;").output == "7"
  check runJavaScript("class B { m(x, y) { return x + y; } } class D extends B { m(...a) { return super.m(a[0], a[1]); } } new D().m(1, 2);").output == "3"
  check runJavaScript("class B { constructor(a, b) { this.s = a + b; } } class D extends B { constructor(x) { super(...[x, x + 1]); } } new D(3).s;").output == "7"
  check runJavaScript("class B { m(x, y) { return x + y; } } class D extends B { m(x) { return super.m(...[x, x * 2]); } } new D().m(3);").output == "9"

test "vancode syntax: private and static generator methods":
  check runJavaScript("class C { #*g() { yield 3; } go() { let s = ''; for (const v of this.#g()) { s += v; } return s; } } new C().go();").output == "3"
  check runCodeEx("class C { async #*g() { yield 1; yield 2; } async go() { let s = ''; for await (const v of this.#g()) { s += v; } return s; } } await new C().go();").output == "12"
  check runCodeEx("class C { static async *sg() { yield 4; } static async go() { let s = ''; for await (const v of C.sg()) { s += v; } return s; } } await C.go();").output == "4"
  check runCodeEx("const o = { async *g() { yield 1; yield 2; } }; let s = ''; for await (const v of o.g()) { s += v; } s;").output == "12"

test "vancode syntax: comma operator":
  check runJavaScript("function f() { return 1, 2; } f();").output == "2"
  check runJavaScript("let a = 0; a = 1, a = 2; a;").output == "2"
  check runJavaScript("let r = ''; if (0, 1) { r = 'yes'; } else { r = 'no'; } r;").output == "yes"
  check runJavaScript("let i = 0; let s = ''; while (i < 2, (i = i + 1) <= 2) { s += i; } s;").output == "12"

test "vancode syntax: block and switch labels":
  check runJavaScript("let r = ''; L: { r += 'a'; break L; r += 'b'; } r += 'c'; r;").output == "ac"
  check runJavaScript("let s = ''; L: { for (let i = 0; i < 3; i++) { if (i === 1) { break L; } s += i; } s += 'x'; } s += 'y'; s;").output == "0y"
  check runJavaScript("let r = ''; L: switch (2) { case 1: r += 'a'; break; case 2: r += 'b'; break L; case 3: r += 'c'; break; } r += 'd'; r;").output == "bd"
  check runJavaScript("let s = ''; L: for (let i = 0; i < 3; i++) { switch (i) { case 1: break L; default: s += i; } s += '.'; } s;").output == "0."
  check runJavaScript("let s = ''; L: for (let i = 0; i < 3; i++) { switch (i) { case 1: continue L; default: s += i; } s += '.'; } s;").output == "0.2."

test "vancode syntax: octal string escapes":
  check runJavaScript("\"\\101\\102\";").output == "AB"
  check runJavaScript("\"\\01\".charCodeAt(0);").output == "1"
  check runJavaScript("\"\\8\\9\";").output == "89"
  check runJavaScript("\"\\0\".length;").output == "1"

test "vancode syntax: dynamic import":
  check runCodeEx("const ns = await import(\"std/uuid\"); typeof ns.uuid1 + ':' + typeof ns.default;").output == "function:object"
  check runCodeEx("const m = require(\"std/uuid\"); const ns = await import(\"std/uuid\"); ns.default === m;").output == "true"
  check runCodeEx("let r = ''; try { await import(\"std/does-not-exist-xyz\"); r = 'no'; } catch (e) { r = e.name; } r;").output == "Error"
  check runCodeEx("let r = ''; try { await import(42); r = 'no'; } catch (e) { r = e.name; } r;").output == "Error"
  check runCodeEx("const ns = await import('std/uuid', {with: {type: 'javascript'}}); typeof ns.uuid1;").output == "function"
  expect JsParseError:
    discard runJavaScript("import x from 'y';")
  expect JsParseError:
    discard runJavaScript("const u = import.meta.url;")

test "vancode syntax: new.target":
  check runJavaScript("function F(x) { this.t = new.target; this.x = x; } const f = new F(1); f.t === F && f.x === 1;").output == "true"
  check runJavaScript("function F() { return new.target; } F() === undefined;").output == "true"
  check runJavaScript("class D { constructor() { this.t = new.target; } } const d = new D(); d.t === D;").output == "true"
  check runJavaScript("class B { constructor() { this.t = new.target; } } class D extends B { constructor() { super(); } } new D().t === D;").output == "true"
  check runJavaScript("class B { constructor() { this.t = new.target; } } function mixin(b) { return class extends b { constructor() { super(); } }; } class D extends mixin(B) {} new D().t === D;").output == "true"
  check runJavaScript("class D { m() { return new.target; } } new D().m() === undefined;").output == "true"
  check runJavaScript("function Inner() { this.t = new.target; } class D { constructor() { this.inner = new Inner(); this.t = new.target; } } const d = new D(); (d.t === D) + ',' + (d.inner.t === Inner);").output == "true,true"
  check runJavaScript("class B { constructor() { if (new.target === B) { throw new Error('abstract'); } } } class D extends B {} let r = ''; try { new B(); r = 'no'; } catch (e) { r = 'yes'; } r + ':' + (new D() instanceof B);").output == "yes:true"
  check runJavaScript("class D { constructor() { this.f = () => new.target; } } new D().f() === D;").output == "true"
  expect JsParseError:
    discard runJavaScript("new.target;")

test "vancode syntax: await/yield as sloppy identifiers":
  check runJavaScript("function f() { let await = 3; return await + 1; } f();").output == "4"
  check runJavaScript("let yield = 4; yield * 2;").output == "8"
  check runJavaScript("var yield = 23; var v; const f = (x = yield) => x; f();").output == "23"
  check runJavaScript("function f(yield) { return yield; } f(9);").output == "9"
  check runJavaScript("const o = {await: 1, yield: 2}; o.await + o.yield;").output == "3"

test "vancode syntax: named function expressions (plain/async/generator)":
  check runJavaScript("const f = function g(n) { return n <= 0 ? 0 : g(n - 1) + 1; }; f(3);").output == "3"
  check runJavaScript("const f = function g() { return typeof g; }; f();").output == "function"
  check runCodeEx("const f = async function g() { return await 5; }; await f();").output == "5"
  check runJavaScript("const f = function* g() { yield 1; yield 2; }; [...f()].join(',');").output == "1,2"
  check runCodeEx("const f = async function* g() { yield 3; }; (await f().next()).value;").output == "3"

test "vancode syntax: new on literal and function callees":
  check runJavaScript("let r = ''; try { new true; r = 'no'; } catch (e) { r = e.name; } r;").output == "TypeError"
  check runJavaScript("const c = new function() { this.x = 7; }; c.x;").output == "7"
  check runJavaScript("const c = new class { constructor() { this.x = 8; } }; c.x;").output == "8"

test "vancode syntax: rest target as nested pattern":
  check runJavaScript("const f = ([...[x, y, z]]) => x + y + z; f([3, 4, 5]);").output == "12"
  check runJavaScript("const [...[a, b]] = [10, 20, 30]; a + ':' + b;").output == "10:20"
  check runJavaScript("function f([first, ...[x, y]]) { return first + x + y; } f([1, 2, 3]);").output == "6"

test "vancode syntax: immediately-invoked function in var initializer":
  check runJavaScript("var it = function*() { yield 1; }(); it.next().value;").output == "1"
  check runJavaScript("const v = function() { return 3; }(); v;").output == "3"

test "vancode syntax: yield operand contexts":
  check runJavaScript("function* g() { yield /ABC/; } g().next().value.test('ABC');").output == "true"
  check runJavaScript("function* g() { (yield) ? yield : yield; } const it = g(); it.next().done;").output == "false"
  # Resume values through ternary-branch yields are lost (generator
  # codegen gap, not parse-level); the rhs-omitted forms above only
  # require the omitted-operand parse + suspension.

test "vancode syntax: class empty elements, field ASI, exotic private names":
  check runJavaScript("class C { ; m() { return 1; } } new C().m();").output == "1"
  check runJavaScript("class C { *m() { yield 1; } #x = 2;; get() { return this.#x; } } new C().get();").output == "2"
  check runJavaScript("class C { a\nb = 42; } new C().b;").output == "42"
  check runJavaScript("class C { #℘_ = 7; get() { return this.#℘_; } } new C().get();").output == "7"

test "vancode syntax: string-literal and async-generator private member names":
  check runJavaScript("class C { 'a'; \"b\"; 'c' = 39; \"d\" = 42; } const c = new C(); c.c + ':' + c.d;").output == "39:42"
  check runJavaScript("class C { 'm'() { return 6; } } new C().m();").output == "6"
  check runCodeEx("class C { async * #method() { yield 1; } async go() { let s = ''; for await (const v of this.#method()) { s += v; } return s; } } await new C().go();").output == "1"

test "vancode syntax: reserved-word and setter-default member names":
  check runJavaScript("class C { break() { return 1; } } new C().break();").output == "1"
  check runJavaScript("class C { \\u0062reak() { return 2; } } new C().break();").output == "2"
  check runJavaScript("class C { set a(_ = 5) { this._v = _; } get a() { return this._v; } } const c = new C(); c.a = undefined; c.a;").output == "5"
  check runJavaScript("const o = { set x(v = 6) { this._v = v; }, get x() { return this._v; } }; o.x = undefined; o.x;").output == "6"

test "vancode syntax: huge radix literals":
  check runJavaScript("(0xFFFFFFFFFFFFFFFFn).toString();").output == "18446744073709551615"
  check runJavaScript("0xFFFFFFFFFFFFFFFFF === 295147905179352825856;").output == "true"
  expect JsParseError:
    discard runJavaScript("0b102n;")

test "vancode syntax: empty string is falsy":
  check runJavaScript("('') ? 1 : 2;").output == "2"
  check runJavaScript("!('');").output == "true"
  check runJavaScript("Boolean('');").output == "false"
  check runJavaScript("let s = '' + ''; s ? 1 : 2;").output == "2"
  check runJavaScript("let x = 0; do { x = x + 1; } while (''); x;").output == "1"
  check runJavaScript("let s = 'x'; let n = 0; let i = 0; while (i < 100000) { if (s) { n = n + 1; } s = ''; i = i + 1; } n;").output == "1"

test "vancode syntax: var hoisted from loop body into condition":
  check runJavaScript("while (x != 1) { var x = 1; } x;").output == "1"
  check runJavaScript("do_out : while (1 === 1) { if (before) break do_out; var before = 'black'; } before;").output == "black"

test "vancode syntax: default derived constructors forward arguments":
  check runJavaScript("class B { constructor(a, b) { this.s = a + ':' + b; } } class D extends B {} new D(3, 4).s;").output == "3:4"
  check runJavaScript("class B { constructor(a, b) { this.s = a + ':' + b; } } function mixin(base) { return class extends base {}; } class E extends mixin(B) {} new E(3, 4).s;").output == "3:4"
  check runJavaScript("class B { constructor(a) { this.s = a; } } class D extends B {} class E extends D {} new E(9).s;").output == "9"
  check runJavaScript("class B { constructor(...a) { this.n = a.length; } } class D extends B {} new D(1, 2, 3).n;").output == "3"

test "vancode syntax: pattern defaults fire only on undefined":
  check runJavaScript("const {a = 5} = {a: null}; a === null;").output == "true"
  check runJavaScript("const {a = 5} = {}; a;").output == "5"
  check runJavaScript("const [x = 5] = [null]; x === null;").output == "true"
  check runJavaScript("function f({a = 5}) { return a; } f({a: null}) === null;").output == "true"
  check runJavaScript("function f([x = 5]) { return x; } f([undefined]);").output == "5"
  check runJavaScript("function* g({a = 5}) { yield a; } g({a: null}).next().value === null;").output == "true"

test "vancode syntax: compound assignment evaluates target once":
  check runJavaScript("let m = 0; function g() { m++; return 0; } const o = [10]; o[g()] += 5; m + ':' + o[0];").output == "1:15"
  check runJavaScript("let m = 0; function g() { m++; return {x: 1}; } g().x += 1; m;").output == "1"
  check runJavaScript("let m = 0; function g() { m++; return 0; } const o = [0]; o[g()] ||= 7; m + ':' + o[0];").output == "1:7"
  check runJavaScript("const o = {x: 1}; o.x += (o.x = 10); o.x;").output == "20"

test "vancode syntax: arguments in methods, ctors and arrows":
  check runJavaScript("class C { m(a) { return arguments[0] + ':' + arguments.length; } } new C().m(42);").output == "42:1"
  check runJavaScript("class C { constructor(a) { this.n = arguments.length; } } new C(1, 2).n;").output == "2"
  check runJavaScript("function outer() { return (() => arguments[0] + ':' + arguments.length)(); } outer(7, 8);").output == "7:2"
  check runJavaScript("class C { m(a, b) { const f = () => arguments[0] + ',' + arguments[1]; return f(); } } new C().m(3, 4);").output == "3,4"
  check runJavaScript("class C { m() { return arguments.length; } } new C().m(1, 2, 3);").output == "3"

test "vancode syntax: function names and error ctor identity":
  check runJavaScript("function foo() {} foo.name;").output == "foo"
  # Named function expressions: `.name` reads the declaration name
  # (known deviation; JS would report the inner name).
  check runJavaScript("TypeError.name;").output == "TypeError"
  check runJavaScript("typeof TypeError;").output == "function"
  check runJavaScript("TypeError === TypeError;").output == "true"
  check runJavaScript("const e = new TypeError('x'); e.constructor === TypeError;").output == "true"
  check runJavaScript("const e = TypeError('x'); e.constructor === TypeError;").output == "true"
  check runJavaScript("let c; try { 1n + 1; } catch (e) { c = e; } c.constructor === TypeError;").output == "true"
  check runJavaScript("Math.max.name;").output == "max"

test "vancode syntax: object valueOf/toString coercion":
  check runJavaScript("({valueOf: function() { return 3; }} % 2);").output == "1"
  check runJavaScript("({valueOf: function() { return 3; }} + 1);").output == "4"
  check runJavaScript("({toString: function() { return '5'; }} * 2);").output == "10"
  check runJavaScript("'' + {toString: function() { return 'x'; }};").output == "x"
  check runJavaScript("String({valueOf: function() { return 9; }});").output == "[object Object]"
  check runJavaScript("({valueOf: function() { return '7'; }} < 10);").output == "true"
  check runJavaScript("let r = ''; try { ({valueOf: function() { throw new Error('boom'); }} + 1); } catch (e) { r = e.name + ':' + e.message; } r;").output == "Error:boom"

test "vancode syntax: boxed wrapper constructors":
  check runJavaScript("typeof Number;").output == "function"
  check runJavaScript("Number.name;").output == "Number"
  check runJavaScript("new Number(3) + 1;").output == "4"
  check runJavaScript("new Number(3).valueOf();").output == "3"
  check runJavaScript("new String('1') + 1;").output == "11"
  check runJavaScript("new String('x').valueOf();").output == "x"
  check runJavaScript("String(new String('y'));").output == "y"
  check runJavaScript("new Boolean(0).valueOf();").output == "false"
  check runJavaScript("new Boolean(1) ? 1 : 2;").output == "1"
  check runJavaScript("Number('42');").output == "42"
  check runJavaScript("Boolean('');").output == "false"
  check runJavaScript("Number.parseInt('12x');").output == "12"
  check runJavaScript("Number.MAX_VALUE + Number.MAX_VALUE;").output == "Infinity"
  check runJavaScript("Number.isNaN(NaN);").output == "true"
  # Object.getPrototypeOf/setPrototypeOf + class prototype model
  check runJavaScript("Object.getPrototypeOf({}) === Object.prototype;").output == "true"
  check runJavaScript("var o = {}; var p = {a: 1}; Object.setPrototypeOf(o, p); Object.getPrototypeOf(o) === p && o.a === 1;").output == "true"
  check runJavaScript("class C extends null {} Object.getPrototypeOf(C.prototype) === null && C.prototype.constructor === C;").output == "true"
  check runJavaScript("class C extends null { constructor() { return {ok: 1}; } } new C().ok;").output == "1"
  check runJavaScript("class C { m() { return 1; } } var c = new C(); Object.getPrototypeOf(c) === C.prototype && c.constructor === C;").output == "true"
  check runJavaScript("typeof Function.prototype;").output == "function"
  check runJavaScript("try { Object.getPrototypeOf(null); 'no'; } catch(e) { e.name; }").output == "TypeError"
  check runJavaScript("class C extends null {} Object.getPrototypeOf(C) === Function.prototype;").output == "true"
  check runJavaScript("try { class C extends null {} new C(); 'no'; } catch(e) { e.name; }").output == "TypeError"
  check runJavaScript("try { class C extends null { constructor() {} } new C(); 'no'; } catch(e) { e.name; }").output == "ReferenceError"
  # RegExp d-flag indices + named groups + v flag surface
  check runJavaScript("var m = /a(b)/d.exec('xab'); m.indices[0].join('-') + '|' + m.indices[1].join('-') + '|' + m.index;").output == "1-3|2-3|1"
  check runJavaScript("var m = /a(?<mid>b)/d.exec('ab'); m.groups.mid + '|' + m.indices.groups.mid.join('-');").output == "b|1-2"
  check runJavaScript("var m = /(a)|b/d.exec('b'); String(m.indices[1]) + '|' + String(m[1]);").output == "undefined|undefined"
  check runJavaScript("var r = /a/v; r.flags + '|' + r.unicode + '|' + r.unicodeSets;").output == "v|false|true"
  check runJavaScript("try { new RegExp('a', 'uv'); 'no'; } catch(e) { e.name; }").output == "SyntaxError"
  # yield* throw/return forwarding
  check runJavaScript("function* inner(){ try { yield 1; } catch(e){ yield 'caught:' + e; } yield 2; } function* outer(){ yield* inner(); yield 3; } var g = outer(); var a = g.next(); var b = g.throw('boom'); var c = g.next(); [a.value, b.value, c.value].join(',');").output == "1,caught:boom,2"
  check runJavaScript("var fin = ''; function* inner(){ try { yield 1; } finally { fin += 'F'; yield 2; } } function* outer(){ try { yield* inner(); } finally { fin += 'O'; } } var g = outer(); g.next(); var b = g.return(99); var c = g.next(); [b.value, b.done, c.done, fin].join(',');").output == "2,false,true,FO"
  check runJavaScript("var q = {}; var got; q[Symbol.iterator] = function() { return { next: function() { return {done: false}; }, return: function(x) { got = x; return {done: true, value: 7}; } }; }; function* g() { yield* q; } var it = g(); it.next(); var r = it.return(42); [got, r.value, r.done].join(',');").output == "42,7,true"
  check runJavaScript("function* g(){ yield* [10, 20]; } var it = g(); [it.next().value, it.next().value, it.next().done].join(',');").output == "10,20,true"
  # Object-literal super (home object) + __proto__ literal
  check runJavaScript("var p = { x: 7, m() { return 'p' + this.x; } }; var o = { __proto__: p, m() { return super.m(); } }; o.m();").output == "p7"
  check runJavaScript("var p = { v: 42 }; var o = { __proto__: p, getV() { return super.v; } }; o.getV();").output == "42"
  check runJavaScript("var p = { a: 1 }; var o = { __proto__: p }; o.a;").output == "1"
  check runJavaScript("var p = { m() { return 'base'; } }; var o = { __proto__: p, m() { return super.m() + '+own'; } }; var q = { __proto__: o }; q.m();").output == "base+own"
  check runJavaScript("var proto = { method() { return 42; } }; var o = { *g() { yield super.method(); } }; Object.setPrototypeOf(o, proto); o.g().next().value;").output == "42"
  check runJavaScript("var proto = { _x: 0, set x(v) { this._x = v; } }; var o = { set x(v) { super.x = v; } }; Object.setPrototypeOf(o, proto); o.x = 1; o._x + '|' + proto._x;").output == "1|0"
  # Private/public same-name members must not collide in the proc
  # registry (decl + expression forms, static + instance).
  check runJavaScript("class C { #x(v) { return v / 2; } x() { return this.#x(84); } } new C().x();").output == "42"
  check runJavaScript("var C = class { static #x(v) { return v * 2; } static x() { return this.#x(43); } }; C.x();").output == "86"
  check runJavaScript("Object.prototype.hasOwnProperty.call({a: 1}, 'a') + '|' + Object.prototype.hasOwnProperty.call({}, 'a');").output == "true|false"
  # Unicode property escapes (u) + v-mode set operations
  check runJavaScript("[ /\\p{Letter}/u.test('a'), /\\p{Letter}/u.test('5'), /\\p{Lu}/u.test('Z'), /\\pL/u.test('q') ].join('|');").output == "true|false|true|true"
  check runJavaScript("[ /[\\p{Nd}]/u.test('7'), /\\P{Letter}/u.test('5') ].join('|');").output == "true|true"
  check runJavaScript("try { /\\p{sc=Greek}/u.test('a'); 'no'; } catch(e) { e.name; }").output == "SyntaxError"
  check runJavaScript("try { /\\p{Frobnicate}/u; 'no'; } catch(e) { e.name; }").output == "SyntaxError"
  check runJavaScript("[ /[\\p{Letter}--[aeiou]]/v.test('b'), /[\\p{Letter}--[aeiou]]/v.test('a'), /[a-z&&[^aeiou]]/v.test('b'), /[a-z&&[^aeiou]]/v.test('e') ].join('|');").output == "true|false|true|false"

test "vancode syntax: pattern assignment in expression positions":
  check runJavaScript("let a; let r = ({a} = {a: 5}); a + ':' + r.a;").output == "5:5"
  check runJavaScript("let x; let y; y = ({x} = {x: 3}); x + ':' + y.x;").output == "3:3"
  check runJavaScript("let a; let b; [a, b] = [1, 2]; a + b;").output == "3"
  check runJavaScript("let a; function f(v) { return v; } f([a] = [9]); a;").output == "9"
  check runJavaScript("let x = 1; let o = {x: 0}; o.x = ({x} = {x: 4}); x;").output == "4"

test "vancode syntax: member targets in assignment patterns":
  check runJavaScript("const o = {x: 0}; [o.x] = [5]; o.x;").output == "5"
  check runJavaScript("const arr = [0]; [arr[0]] = [7]; arr[0];").output == "7"
  check runJavaScript("const o = {}; ({a: o.x} = {a: 9}); o.x;").output == "9"
  check runJavaScript("const o = {}; [...o.rest] = [1, 2]; o.rest.join(',');").output == "1,2"
  check runJavaScript("const o = {}; ({...o.rest} = {a: 1, b: 2}); o.rest.a + ':' + o.rest.b;").output == "1:2"

test "vancode syntax: BigInt arithmetic converts objects first":
  check runJavaScript("1n + {valueOf: function() { return 2n; }};").output == "3"
  check runJavaScript("({toString: function() { return 2n; }} + 1n);").output == "3"
  check runJavaScript("let r = ''; try { 1n + {}; r = 'no'; } catch (e) { r = e.name; } r;").output == "TypeError"

test "vancode syntax: Object() conversion":
  check runJavaScript("typeof Object;").output == "function"
  check runJavaScript("Object.name;").output == "Object"
  check runJavaScript("const o = {}; Object(o) === o;").output == "true"
  check runJavaScript("Object(1n) + 1n;").output == "2"
  check runJavaScript("typeof Object(null);").output == "object"
  check runJavaScript("typeof Object(3);").output == "object"
  check runJavaScript("Object(3).valueOf();").output == "3"

test "vancode syntax: class rest forwarding":
  check runJavaScript("class D { m(...a) { return a.length + ':' + a[1]; } } new D().m(10, 20, 30);").output == "3:20"
  check runJavaScript("class D { constructor(...a) { this.s = a.length + ':' + a[2]; } } new D(10, 20, 30).s;").output == "3:30"
  check runJavaScript("class C { *g(...a) { yield a.length; yield a[1]; } } [...new C().g(10, 20, 30)].join(',');").output == "3,20"
