import unittest
import carne/runtime

# Native JS classes (VanCode `ttyClass` + Carne lowering in
# `src/carne/jsnative/wires.nim`; the parser only emits declaration
# AST). Output assertions use `console.log`-free completions; object
# results go through `JSON.stringify` (the engine's display for plain
# objects differs from JSC's `[object Object]`).

test "native: basic class":
  check runCodeEx("class U { constructor(n) { this.name = n; } greet() { return \"hi \" + this.name; } } let u = new U(\"ann\"); u.greet();",
    engine = ekNative).output == "hi ann"
  check runCodeEx("class U { constructor(n) { this.n = n; } } let u = new U(1); u instanceof U;",
    engine = ekNative).output == "true"
  check runCodeEx("class U {} let u = new U(); u instanceof U;",
    engine = ekNative).output == "true"
  check runCodeEx("class U { constructor(n) { this.n = n; } } let u = new U(1); u instanceof Object;",
    engine = ekNative).output == "true"
  check runCodeEx("class U {} ({} instanceof U) ? \"BAD\" : \"ok\";",
    engine = ekNative).output == "ok"
  # missing methods throw a catchable TypeError-shaped error
  expect CarneError:
    discard runCodeEx("class U { m() { return 1; } } new U().nope();",
      engine = ekNative)

test "native: fields and statics":
  check runCodeEx("class C { n = 10; get() { return this.n; } } new C().get();",
    engine = ekNative).output == "10"
  check runCodeEx("class C { n = 10; inc() { this.n = this.n + 1; } get() { return this.n; } } let c = new C(); c.inc(); c.get();",
    engine = ekNative).output == "11"
  check runCodeEx("class C { x; } (new C().x === undefined) ? \"u\" : \"BAD\";",
    engine = ekNative).output == "u"
  check runCodeEx("class C { static f() { return 3; } } C.f();",
    engine = ekNative).output == "3"
  check runCodeEx("class C { static count = 41; } C.count;",
    engine = ekNative).output == "41"
  check runCodeEx("class C { static f() { return new C(); } v() { return 8; } } C.f().v();",
    engine = ekNative).output == "8"

test "native: extends and super":
  check runCodeEx("class P { constructor(x, y) { this.x = x; this.y = y; } sum() { return this.x + this.y; } } class C extends P { constructor(x, y, c) { super(x, y); this.c = c; } sum() { return super.sum() + \":\" + this.c; } } new C(1, 2, \"red\").sum();",
    engine = ekNative).output == "3:red"
  check runCodeEx("class P { constructor(x) { this.x = x; } } class C extends P { constructor(x) { super(x); } } let c = new C(5); (c instanceof C) + \",\" + (c instanceof P);",
    engine = ekNative).output == "true,true"
  check runCodeEx("class P { constructor(x) { this.x = x; } } class C extends P { constructor(x) { super(x); } } new C(5).x;",
    engine = ekNative).output == "5"
  # field init order: base fields before derived fields
  check runCodeEx("let log = []; class P { a = (log.push(\"pa\"), 1); } class Q extends P { b = (log.push(\"qb\"), 2); constructor() { super(); } } new Q(); log.join(\">\");",
    engine = ekNative).output == "pa>qb"
  # statics inherit through the chain
  check runCodeEx("class S { static f() { return 3; } } class T extends S {} T.f();",
    engine = ekNative).output == "3"
  # constructor object returns win, like JS
  check runCodeEx("class C { constructor() { return {w: 9}; } } new C().w;",
    engine = ekNative).output == "9"
  # derived constructors must call super()
  expect CarneError:
    discard runCodeEx("class P {} class C extends P { constructor() {} }",
      engine = ekNative)
  # super() outside a constructor is rejected
  expect CarneError:
    discard runCodeEx("class P {} class C extends P { m() { return super(); } }",
      engine = ekNative)

test "native: private fields":
  check runCodeEx("class C { #s = 7; get() { return this.#s; } } new C().get();",
    engine = ekNative).output == "7"
  check runCodeEx("class C { #s = 7; inc() { this.#s = this.#s + 1; } get() { return this.#s; } } let c = new C(); c.inc(); c.get();",
    engine = ekNative).output == "8"
  # same-class instances may read each other's privates
  check runCodeEx("class B { #v = 1; get(o) { return o.#v; } } new B().get(new B());",
    engine = ekNative).output == "1"
  # foreign receivers fail the brand check
  expect CarneError:
    discard runCodeEx("class B { #v = 1; get(o) { return o.#v; } } new B().get({});",
      engine = ekNative)

test "native: class errors stay loud":
  # super outside any class
  expect CarneError:
    discard runCodeEx("super();", engine = ekNative)
  expect CarneError:
    discard runCodeEx("super.m();", engine = ekNative)
  # undefined base class
  expect CarneError:
    discard runCodeEx("class C extends Nope {}", engine = ekNative)
  # private methods deferred
  expect CarneError:
    discard runCodeEx("class C { #m() {} }", engine = ekNative)
  # accessors deferred
  expect CarneError:
    discard runCodeEx("class C { get x() { return 1; } }", engine = ekNative)
  # static blocks deferred
  expect CarneError:
    discard runCodeEx("class C { static {} }", engine = ekNative)

test "native: classes under jit":
  # method dispatch through the wire stays exact in hot loops
  check runCodeEx("class A { constructor() { this.t = 0; } add(x) { this.t = this.t + x; } } let a = new A(); for (let i = 0; i < 20000; i = i + 1) { a.add(1); } a.t;",
    engine = ekNative, jit = true).output == "20000"
