# Native engine `require` (libsystem foreign function) tests:
# relative + nested + dynamic specs, cache/cycle semantics, the JS
# std store, the pkg hook, error shapes, and the native Nim std
# subset (nanoid/uuid/env/path). All runs use ekNative; completion
# values carry the assertions (console output is not captured).

import std/[os, strutils]
import unittest

import carne/runtime
import carne/jsnative/loader

proc freshDir(name: string): string =
  result = getTempDir() / ("carne_native_req_" & name)
  if dirExists(result):
    removeDir(result)
  createDir(result)

proc native(code, baseDir: string; jit = false): string =
  runCodeEx(code, baseDir = baseDir, engine = ekNative, jit = jit).output

proc nativeErr(code, baseDir: string): string =
  try:
    discard runCodeEx(code, baseDir = baseDir, engine = ekNative)
    ""
  except CarneError as e:
    e.msg

test "native require: relative, nested, dynamic spec, cache":
  let dir = freshDir("basic")
  createDir(dir / "sub")
  writeFile(dir / "sub" / "helper.js",
    "function greet(name) { return \"hi \" + name; }\n" &
    "module.exports = { greet: greet };\n")
  writeFile(dir / "mod.js",
    "const helper = require(\"./sub/helper.js\");\n" &
    "function hello(name) { return helper.greet(name); }\n" &
    "module.exports = { hello: hello, counter: 0 };\n")
  check native("const m = require(\"./mod.js\"); m.hello(\"ada\");",
    dir) == "hi ada"
  # dynamic spec expressions evaluate before the host proc runs
  check native("const s = \"./mod\"; require(s + \".js\").hello(\"ada\");",
    dir) == "hi ada"
  check native("require(`./mod.js`).counter;", dir) == "0"
  # extensionless + index.js resolution (mirrors pkg/loader)
  check native("require(\"./sub/helper\").greet(\"bo\");", dir) == "hi bo"
  createDir(dir / "pkgmain")
  writeFile(dir / "pkgmain" / "index.js",
    "module.exports = { v: 3 };\n")
  check native("require(\"./pkgmain\").v;", dir) == "3"
  # cache: second require returns the same exports object
  check native("""const m = require("./mod.js"); m.counter = 41;
    const n = require("./mod.js"); n.counter;""", dir) == "41"
  # JIT smoke over the same path
  check native("const m = require(\"./mod.js\"); m.hello(\"ada\");",
    dir, jit = true) == "hi ada"

test "native require: circular imports see partial exports":
  let dir = freshDir("cycle")
  writeFile(dir / "a.js",
    "const b = require(\"./b.js\");\n" &
    "module.exports = { name: \"a\", bname: b.name };\n")
  writeFile(dir / "b.js",
    "const a = require(\"./a.js\");\n" &
    "module.exports = { name: \"b\" };\n")
  check native("const a = require(\"./a.js\"); a.bname;", dir) == "b"
  check native("const a = require(\"./a.js\"); a.name;", dir) == "a"

test "native require: error shapes":
  let dir = freshDir("errors")
  writeFile(dir / "x.addon", "")
  check "require: unknown module \"nope\"" in
    nativeErr("require(\"nope\");", dir)
  check "expected `string`" in nativeErr("require(1);", dir)
  check "require: cannot find \"./nope.js\"" in
    nativeErr("require(\"./nope.js\");", dir)
  check "native addons are not supported" in
    nativeErr("require(\"./x\");", dir)
  # async std modules have no native builder yet (phase boundary)
  check "require: unknown module \"std/http\"" in
    nativeErr("require(\"std/http\");", dir)

test "native require: JS std store + not-installed hint":
  let home = freshDir("home")
  createDir(home / "std" / "js")
  writeFile(home / "std" / "js" / "fixture2.js",
    "module.exports = { w: 1 };\n")
  writeFile(home / "std" / "js" / "fixture.js",
    "const o = require(\"./fixture2.js\");\n" &
    "module.exports = { v: 41 + o.w };\n")
  let oldHome = getEnv("CARNE_HOME")
  putEnv("CARNE_HOME", home)
  defer:
    if oldHome.len > 0:
      putEnv("CARNE_HOME", oldHome)
    else:
      delEnv("CARNE_HOME")
  check native("require(\"std/fixture\").v;", "") == "42"
  check "is not installed" in nativeErr("require(\"std/colors\");", "")
  check "carne std init" in nativeErr("require(\"std/colors\");", "")

test "native require: pkg hook":
  let dir = freshDir("pkg")
  writeFile(dir / "pk.js", "module.exports = { v: 9 };\n")
  let target = dir / "pk.js"
  nativePkgHook = proc(name, ver, rest: string): string {.closure.} =
    if name == "fake": target else: ""
  defer:
    nativePkgHook = nil
  check native("require(\"pkg/fake\").v;", dir) == "9"
  check "unknown package" in
    nativeErr("require(\"pkg/missing\");", dir)

test "native std/nanoid":
  check native("require(\"std/nanoid\").nanoid(10).length;", "") == "10"
  check native("require(\"std/nanoid\").nanoid().length;", "") == "21"
  check native(
    "require(\"std/nanoid\").customAlphabet(\"abc\", 8).length;",
    "") == "8"
  check native(
    "require(\"std/nanoid\").nanoidNonSecure(5).length;", "") == "5"
  check native("require(\"std/nanoid\").urlAlphabet.length;", "") == "64"
  check "size must be 1..1024" in
    nativeErr("require(\"std/nanoid\").nanoid(0);", "")

test "native std/uuid":
  check native("require(\"std/uuid\").v4().length;", "") == "36"
  check native("require(\"std/uuid\").isValid(require(\"std/uuid\").v4());",
    "") == "true"
  check native("""const u = require("std/uuid");
    u.v3(u.NAMESPACE_DNS, "example.com") === u.v3(u.NAMESPACE_DNS, "example.com");""",
    "") == "true"
  check native("""const u = require("std/uuid");
    u.version(u.v5(u.NAMESPACE_URL, "https://x.io"));""", "") == "5"
  check native(
    "require(\"std/uuid\").parse(\"F47AC10B-58CC-4372-A567-0E02B2C3D479\");",
    "") == "f47ac10b-58cc-4372-a567-0e02b2c3d479"
  check native("require(\"std/uuid\").isNil(require(\"std/uuid\").NIL);",
    "") == "true"
  check native("require(\"std/uuid\").v2(1, 7).length;", "") == "36"

test "native std/env":
  putEnv("CARNE_NATIVE_TEST_X", "yes")
  defer:
    delEnv("CARNE_NATIVE_TEST_X")
  check native("require(\"std/env\").getEnv(\"CARNE_NATIVE_TEST_X\");",
    "") == "yes"
  check native("require(\"std/env\").hasEnv(\"CARNE_NATIVE_TEST_X\");",
    "") == "true"
  check native("require(\"std/env\").getEnv(\"CARNE_NATIVE_TEST_NOPE\");",
    "") == ""
  check native("""const e = require("std/env");
    e.putEnv("CARNE_NATIVE_TEST_Y", "2");
    const v = e.getEnv("CARNE_NATIVE_TEST_Y");
    e.delEnv("CARNE_NATIVE_TEST_Y");
    v + "/" + e.hasEnv("CARNE_NATIVE_TEST_Y");""", "") == "2/false"
  check native("require(\"std/env\").parse(\"A=1\\nB=$A-2\").B;", "") == "1-2"
  check native("require(\"std/env\").stringify({A: \"x y\"});", "") ==
    "A=\"x y\"\n"
  check native("require(\"std/env\").cwd().length > 0;", "") == "true"
  check runCodeEx("require(\"std/env\").args().length;",
    argv = @["carne", "x.js", "a"], engine = ekNative).output == "3"

test "native std/path":
  check native("require(\"std/path\").normalize(\"a/./b/../c\");", "") ==
    "a/c"
  check native("require(\"std/path\").join([\"x\", \"y.txt\"]);", "") ==
    "x/y.txt"
  # Field reads on JSON-backed objects stay JSON-typed (quoted
  # display), so assert on lengths/numbers/bools, not raw strings.
  check native("""const p = require("std/path");
    const o = p.parse("/a/b/c.txt");
    o.segments.length;""", "") == "3"
  check native("""const p = require("std/path");
    const o = p.parse("/a/b/c.txt");
    o.absolute;""", "") == "true"
  check native(
    "require(\"std/path\").format(require(\"std/path\").parse(\"/a/b\"));",
    "") == "/a/b"
  check native("""const p = require("std/path");
    const o = p.parse("https://user@host:8080/p?q=1");
    o.port;""", "") == "8080"
  check native("""const p = require("std/path");
    const o = p.parse("https://user@host:8080/p?q=1");
    o.query.length;""", "") == "1"
  check native("""const p = require("std/path");
    p.format({kind: "local", absolute: true, segments: ["a", "b"]});""",
    "") == "/a/b"
