import std/[options, os, strutils, unittest]

import carne/bridge
import carne/runtime
import carne/pkg/pkgman
import carne/pkg/resolve

proc freshDir(name: string): string =
  result = getTempDir() / ("carne_vancode_mod_" & name)
  if dirExists(result):
    removeDir(result)
  createDir(result)

proc runWithBase(code, baseDir: string): tuple[output: string, code: int] =
  runCodeEx(code, baseDir = baseDir)

test "vancode modules: direct require calls, globalThis, and lazy loop flag":
  let res = runWithBase("""
require('std/path').join(['a', 'b']) + ':' + (typeof globalThis) + ':' +
  (() => { globalThis.__m = 42; return globalThis.__m; })();
""", "")
  check res.code == 0
  check res.output == "a/b:object:42"
  check loopCreatedLastRun == false
  discard runCodeEx("setTimeout(() => {}, 1)")
  check loopCreatedLastRun == true
  discard runCodeEx("1 + 1")
  check loopCreatedLastRun == false
  check runCodeEx("typeof globalThis.__m").output ==
    "undefined"
  var uuidRejected = false
  try:
    discard runCodeEx("require('std/uuid').uuid4(42)")
  except CatchableError as e:
    uuidRejected = e.msg.contains("expected 0 argument(s)")
  check uuidRejected
  let sqlRes = runWithBase("""
try { require('std/sql').sqlite.format('select 1', {upperCase: 'x'}); 'none'; }
catch (e) { e.constructor.name + '|' + e.message; }
""", "")
  check sqlRes.output.startsWith(
    "TypeError|sqlite.format: options.upperCase must be a boolean")
  check runCodeEx("const value = await Promise.resolve(7); " &
    "if (value !== 7) throw new Error('bad value')").output == "undefined"
  check runCodeEx("const value = `value:${await Promise.resolve(7)}`; " &
    "if (value !== 'value:7') throw new Error('bad template')").output == "undefined"

test "vancode modules: relative require, exports, cache, cycles":
  let dir = freshDir("rel")
  defer: removeDir(dir)
  writeFile(dir / "util.js", "module.exports = { msg: \"hi\", n: 3 };\n")
  let res = runWithBase("""
const u = require("./util");
const v = require("./util");
u === v ? u.msg + u.n : "bad";
""", dir)
  check res.code == 0
  check res.output == "hi3"

  writeFile(dir / "a.js",
    "exports.a = 1;\n" &
    "const b = require(\"./b\");\n" &
    "exports.fromB = b.b;\n")
  writeFile(dir / "b.js",
    "const a = require(\"./a\");\n" &
    "exports.b = 2;\n" &
    "exports.seenA = a.a;\n")
  let cyc = runWithBase("""
const a = require("./a");
a.a + ":" + a.fromB + ":" + require("./b").seenA;
""", dir)
  check cyc.code == 0
  check cyc.output == "1:2:1"

  let miss = runWithBase("""
let msg = "";
try { require("./nope"); } catch (e) { msg = e.message; }
msg;
""", dir)
  check miss.code == 0
  check miss.output.contains("cannot find")

test "vancode modules: js std store fixture and native std module":
  let home = freshDir("home")
  defer: removeDir(home)
  let jsDir = home / "std" / "js"
  createDir(jsDir)
  writeFile(jsDir / "foo.js", "module.exports = { v: 41 };\n")
  putEnv("CARNE_HOME", home)
  let res = runWithBase("""
const f = require("std/foo");
const a = require("std/archive");
(f.v + 1) + ":" + typeof a.compress;
""", home)
  check res.code == 0
  check res.output == "42:function"

test "vancode modules: exports replacement, dynamic require, and require in functions":
  let dir = freshDir("exports")
  defer: removeDir(dir)
  writeFile(dir / "fn.js", "module.exports = function (x) { return x + 1; };\n")
  writeFile(dir / "data.js", "module.exports = { n: 41 };\n")
  let res = runWithBase("""
const f = require("./fn");
function load() {
  const name = "./da" + "ta";
  return require(name);
}
f(load().n);
""", dir)
  check res.code == 0
  check res.output == "42"

  writeFile(dir / "esm.js", "export const x = 1;\n")
  let esm = runWithBase("""
let msg = "";
try { require("./esm"); } catch (e) { msg = e.message; }
msg;
""", dir)
  check esm.code == 0
  check esm.output.contains("ESM")

  writeFile(dir / "bad.js", "throw \"boom\";\n")
  let bad = runWithBase("""
let msg = "";
try { require("./bad"); } catch (e) { msg = e; }
msg;
""", dir)
  check bad.code == 0
  check bad.output == "boom"

  writeFile(dir / "broken.js", "let = ;\n")
  let broken = runWithBase("""
let msg = "";
try { require("./broken"); } catch (e) { msg = e.message; }
msg;
""", dir)
  check broken.code == 0
  check broken.output.contains("failed to load")

test "vancode modules: hot module functions use JIT and require calls work in loops":
  let dir = freshDir("jit")
  defer: removeDir(dir)
  writeFile(dir / "util.js",
    "module.exports = function (x) { return x + 1; };\n")
  let res = runWithBase("""
const f = require("./util");
let s = 0;
for (let i = 0; i < 3000; i++) {
  s += f(i);
  s += require("./util") ? 2 : 0;
}
s;
""", dir)
  check res.code == 0
  check res.output == "4507500"

test "vancode modules: package require, relative chain, subpath, compat":
  let home = freshDir("pkghome")
  defer: removeDir(home)
  let repo = home / "repo-greet"
  createDir(repo / "src")
  writeFile(repo / "package.json",
    """{"name": "greet", "version": "0.1.0", "main": "src/index.js"}""")
  writeFile(repo / "src" / "index.js",
    "const u = require(\"./util\");\n" &
    "module.exports = { who: \"greet+\" + u.suffix };\n")
  writeFile(repo / "src" / "util.js", "module.exports = { suffix: \"u1\" };\n")
  writeFile(repo / "extra.js", "module.exports = { extra: 9 };\n")
  discard execShellCmd("git -C " & quoteShell(repo) & " init -q")
  discard execShellCmd("git -C " & quoteShell(repo) & " add -A")
  discard execShellCmd("git -C " & quoteShell(repo) &
    " commit -qm init")
  let cfg = newCarnePkgConfig(rootPath = home)
  check cfg.pkgInstall("greet", url = repo)
  setPkgLoaderConfig(cfg)
  let res = runCodeEx("""
const a = require("pkg/greet");
const b = require("pkg/greet");
const e = require("pkg/greet/extra");
a.who + ":" + (a === b) + ":" + e.extra;
""")
  check res.code == 0
  check res.output == "greet+u1:true:9"
  let compat = runCodeEx("require(\"greet\").who;",
    compat = true)
  check compat.code == 0
  check compat.output == "greet+u1"
  let noCompat = runCodeEx("""
let msg = "";
try { require("greet"); } catch (e) { msg = e.message; }
msg;
""")
  check noCompat.code == 0
  check noCompat.output.contains("unknown module")

test "vancode modules: native std/path loads without JSC":
  let res = runWithBase("""
const path = require("std/path");
const p = path.parse("/a/b/c.txt");
const u = path.parse("https://user@host:8080/p?q=1#frag");
const out = p.kind + ":" + p.absolute + ":" + p.segments.join("/") + ":" +
  p.ext + ":" + path.format(p) + ":" + path.join(["a", "b", "..", "c"]) +
  ":" + path.normalize("a/./b/../c") + ":" + u.host + ":" + u.port + ":" +
  u.query[0].key + "=" + u.query[0].value;
let msg = "";
try { path.parse(42); } catch (e) { msg = e.message; }
out + ":" + msg;
""", "")
  check res.code == 0
  check res.output.contains("local:true:a/b/c.txt:txt:")
  check res.output.contains(
    ":a/c:a/c:host:8080:q=1:type mismatch parameter: `text`. Got `number`, " &
    "expected `string`")

test "vancode modules: native std/mimetype loads without JSC":
  let res = runWithBase("""
const m = require("std/mimetype");
const info = m.info("text/html");
const out = m.lookup("html") + ":" + m.lookup(".PNG") + ":" +
  info.source + ":" + info.compressible + ":" + info.extensions[0] + ":" +
  m.isExtension(".zip") + ":" + m.has("text/html") + ":" +
  m.charset("application/json") + ":" + (m.lookup("nope") === null);
let msg = "";
try { m.lookup(42); } catch (e) { msg = e.message; }
out + ":" + msg;
""", "")
  check res.code == 0
  check res.output.contains("text/html:image/png:iana:true:html:true:true:UTF-8:true")
  check res.output.contains(
    "type mismatch parameter: `ext`. Got `number`, expected `string`")

test "vancode modules: native std/uuid and std/nanoid load without JSC":
  let res = runWithBase("""
const u = require("std/uuid");
const v = u.v4();
const id = require("std/nanoid");
const a = id.nanoid();
const b = id.nanoid(10);
const c = id.customAlphabet("abc123", 8);
const d = id.nanoidNonSecure(12);
let msg = "";
try { u.parse("bad"); } catch (e) { msg = e.message; }
u.parse("F47AC10B58CC4372A5670E02B2C3D479") + ":" +
  u.v5(u.NAMESPACE_DNS, "example.com") + ":" + u.version(v) + ":" +
  u.variant(v) + ":" + u.isNil(u.NIL) + ":" + u.isValid("nope") + ":" +
  v.length + ":" + id.urlAlphabet.length + ":" + id.defaultSize + ":" +
  a.length + ":" + b.length + ":" + c.length + ":" + d.length + ":" +
  (c.charAt(0) !== "") + ":" + msg;
""", "")
  check res.code == 0
  check res.output.contains(
    "f47ac10b-58cc-4372-a567-0e02b2c3d479:cfbff0d1-9375-5685-968c-48ce8b15ae17:4:rfc4122:true:false:36:64:21:21:10:8:12:true")
  check res.output.contains("parse: Invalid UUID string: bad")

test "vancode modules: native std/toml loads without JSC":
  let res = runWithBase("""
const t = require("std/toml");
const doc = t.parse('title = "hi"\n[owner]\nname = "ada"\nlist = [1, 2, 3]\n');
let msg = "";
try { t.stringify({bad: null}); } catch (e) { msg = e.message; }
doc.title + ":" + doc.owner.name + ":" + doc.owner.list[2] + ":" +
  t.stringify({title: "hi", owner: {name: "ada", n: 2}}) + ":" + msg;
""", "")
  check res.code == 0
  check res.output.contains("hi:ada:3:title = \"hi\"\n[owner]\nname = \"ada\"\nn = 2\n:")
  check res.output.contains("null has no TOML representation")

test "vancode modules: native std/yaml loads without JSC":
  let res = runWithBase("""
const y = require("std/yaml");
const doc = y.parse("a: 1\nb:\n  - x\n  - y\n");
const out = y.stringify({a: 1, b: "x"});
doc.a + ":" + doc.b[1] + ":" + (out.charAt(0) === "a") + ":" +
  y.stringify(null);
""", "")
  check res.code == 0
  check res.output.contains("1:y:true:")

test "vancode modules: native std/csv loads without JSC":
  let res = runWithBase("""
const csv = require("std/csv");
const rows = csv.parse("a,b\n1,2\n");
const objs = csv.parse("name,age\nada,36\n", {headers: true});
const semi = csv.parse("a;b\n1;2", {delimiter: ";"});
const out = csv.stringify(rows) + "|" + csv.stringify(objs) + "|" +
  objs[0].name + ":" + objs[0].age + ":" + semi[1][1];
out;
""", "")
  check res.code == 0
  check res.output == "a,b\n1,2|name,age\nada,36|ada:36:2"

test "vancode modules: native std/plist loads without JSC":
  let res = runWithBase("""
const p = require("std/plist");
const v = p.parse('<plist version="1.0"><dict><key>a</key><integer>1</integer><key>b</key><string>x</string></dict></plist>');
const out = p.stringify({a: 1, b: "x"});
v.a + ":" + v.b + ":" + (out.charAt(0) === "<") + ":" + (out.length > 10);
""", "")
  check res.code == 0
  check res.output == "1:x:true:true"

test "vancode modules: native std/xml and std/svg load without JSC":
  let res = runWithBase("""
const x = require("std/xml");
const n = x.parse('<p a="1">hi <b>x</b></p>');
const xs = x.stringify(n);
const s = require("std/svg");
const sn = s.parse('<svg viewBox="0 0 10 10"><circle cx="5" cy="5" r="4"/></svg>');
const ss = s.stringify(sn);
n.tag + ":" + n.attrs.a + ":" + n.children[0] + ":" + n.children[1].tag +
  ":" + (xs.charAt(0) === "<") + "|" + sn.kind + ":" + sn.tag + ":" +
  sn.attrs.viewBox + ":" + sn.children[0].tag + ":" + (ss.charAt(0) === "<");
""", "")
  check res.code == 0
  check res.output == "p:1:hi :b:true|element:svg:0 0 10 10:circle:true"

test "vancode modules: native std/html loads without JSC":
  let res = runWithBase("""
const h = require("std/html");
const doc = h.parse("<p>hi <b>ada</b></p>");
doc[0].tag + ":" + h.innerText(doc) + ":" + h.isInline("b") + ":" +
  h.isBlock("p") + ":" + h.stringify(doc);
""", "")
  check res.code == 0
  check res.output == "p:hi ada:true:true:<p>hi <b>ada</b></p>"

test "vancode modules: native std/sql loads without JSC":
  let res = runWithBase("""
const sql = require("std/sql");
const ast = sql.sqlite.parse("SELECT a FROM t");
const fmt = sql.sqlite.format("select a from t");
const v = sql.postgres.validate("SELECT $1");
const bad = sql.sqlite.validate("SELECT");
ast.kind + ":" + fmt + ":" + v.valid + ":" + bad.valid + ":" +
  sql.sqlite.stringify(ast);
""", "")
  check res.code == 0
  check res.output == "StmtList:select a from t;:true:false:select a from t;"

test "vancode modules: native std/env loads without JSC":
  let res = runCodeEx("""
const env = require("std/env");
const parsed = env.parse('A=1\nB="x $A"\n# c\nexport C=plain');
const raw = env.parse("A='no $expand'");
const strOut = env.stringify({A: "1", B: "x y"});
const strOk = strOut.startsWith("A=1\n") &&
  strOut.indexOf('B="x y"') >= 0;
const out = env.args().join(",") + "|" + parsed.A + ":" + parsed.B + ":" +
  parsed.C + "|" + raw.A + "|" + strOk + "|" +
  env.getEnv("CARNE_VANCODE_MISSING") + "|" + (env.cwd().length > 0);
env.putEnv("CARNE_VANCODE_ENV", "v42");
const put = env.getEnv("CARNE_VANCODE_ENV") + ":" +
  env.hasEnv("CARNE_VANCODE_ENV");
env.delEnv("CARNE_VANCODE_ENV");
const gone = env.hasEnv("CARNE_VANCODE_ENV");
out + "|" + put + "|" + gone;
""", argv = @["carne", "a.js", "x"])
  check res.code == 0
  check res.output.contains(
    "carne,a.js,x|1:x 1:plain|no $expand|true|undefined|true|v42:true|false")

  let p = getTempDir() / "carne_vancode_dotenv_test"
  defer: removeFile(p)
  writeFile(p, "CARNE_VANCODE_DOTENV=ok123\n")
  let loaded = runCodeEx("""
const env = require("std/env");
env.load('""" & p & """');
env.getEnv("CARNE_VANCODE_DOTENV");
""")
  check loaded.code == 0
  check loaded.output == "ok123"
  delEnv("CARNE_VANCODE_DOTENV")

  let exit3 = runCodeEx("require('std/env').exit(3)")
  check exit3.code == 3
  check exit3.output == ""
  let exit0 = runCodeEx("require('std/env').exit()")
  check exit0.code == 0

test "vancode modules: native std/os loads without JSC":
  let d = freshDir("os")
  defer:
    if dirExists(d):
      removeDir(d)
  let p = d / "rw.txt"
  let src = d / "cp_src.txt"
  let dst = d / "cp_dst.txt"
  let moved = d / "cp_moved.txt"
  let link = d / "alias.txt"
  writeFile(d / "a.txt", "a")
  createDir(d / "sub")
  writeFile(src, "payload")
  let res = runCodeEx("""
const os = require("std/os");
os.writeFile('""" & p & """', "abc");
os.appendFile('""" & p & """', "123");
const entries = os.readDir('""" & d & """');
let sawFile = false, sawDir = false;
for (let i = 0; i < entries.length; i++) {
  if (entries[i].name === "a.txt" && entries[i].kind === "file") sawFile = true;
  if (entries[i].name === "sub" && entries[i].kind === "dir") sawDir = true;
}
os.mkdir('""" & d / "deep" / "x" & """', true);
os.copy('""" & src & """', '""" & dst & """');
os.move('""" & dst & """', '""" & moved & """');
os.symlink('""" & src & """', '""" & link & """');
let mode = 420;
os.chmod('""" & p & """', mode);
const st = os.stat('""" & p & """');
const bytes = os.readFileBytes('""" & p & """');
const exec1 = os.exec("echo hi");
const plat = os.platform();
const arch = os.arch();
const out = os.readFile('""" & p & """') + "|" + os.exists('""" & p & """') +
  ":" + os.isFile('""" & p & """') + ":" + os.isDir('""" & d & """') +
  "|" + entries.length + ":" + sawFile + ":" + sawDir +
  "|" + os.readFile('""" & moved & """') +
  "|" + os.isSymlink('""" & link & """') + ":" + os.readLink('""" & link & """') +
  "|" + os.stat('""" & p & """').size + ":" + st.kind + ":" + st.mode +
  ":" + (st.mtimeMs > 0) + "|" + bytes.length + ":" + bytes[0] + ":" + bytes[5] +
  "|" + (os.tmpdir().length > 0) + ":" + (os.homedir().length > 0) +
  ":" + (os.configDir().length > 0) + ":" + (os.cacheDir().length > 0) +
  "|" + (os.pid() > 0) + ":" + (os.cpuCount() >= 1) +
  ":" + (plat === "macos" || plat === "linux") +
  ":" + (arch === "arm64" || arch === "x86_64") +
  "|" + exec1.code + ":" + exec1.output.trim();
os.remove('""" & p & """');
os.removeDir('""" & d / "deep" & """', true);
out + "|" + os.exists('""" & p & """') + ":" + os.isDir('""" & d / "deep" & """');
""")
  check res.code == 0
  check res.output.contains("abc123|true:true:true|4:true:true|payload|true:")
  check res.output.contains(src)
  check res.output.contains("|6:file:420:true|6:97:51|true:true:true:true|")
  check res.output.contains("|true:true:true:true|0:hi|false:false")

  let errs = runCodeEx("""
const os = require("std/os");
let msg = "";
try { os.readFile("/no/such/carne_vancode_file"); } catch (e) { msg = e.message; }
let msg2 = "";
try { os.chmod('/no/such/carne_vancode_file', 420); } catch (e) { msg2 = e.message; }
let msg3 = "";
try { os.chmod('""" & p & """', 512); } catch (e) { msg3 = e.message; }
msg + "|" + msg2 + "|" + msg3;
""")
  check errs.code == 0
  check errs.output.contains("readFile:")
  check errs.output.contains("chmod:")

test "vancode modules: process globals and exit":
  delEnv("CARNE_VANCODE_PROC")
  let res = runCodeEx("""
process.argv.join(",") + "|" + process.env.CARNE_VANCODE_PROC;
""", argv = @["carne", "x.js", "a"])
  check res.code == 0
  check res.output.contains("carne,x.js,a|undefined")

  let exitRes = runCodeEx("""
console.log("before");
process.exit(4);
console.log("after");
""")
  check exitRes.code == 4
  check exitRes.output == ""

test "vancode modules: native std/crypto loads without JSC":
  let res = runWithBase("""
const c = require("std/crypto");
const k = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
const env = c.aead.seal("secret message", k);
const kp = c.sign.keypairFromSeed(k);
const sig = c.sign.sign(kp.secretKey, "hello");
const st = c.password.hash("s3cret");
const x = c.x25519.keypair(k);
const aesFixed = c.aes.seal("hello", "000102030405060708090a0b0c0d0e0f",
  "000102030405060708090a0b", "");
const ecSig = c.ecdsa.sign("00".repeat(31) + "01", "hello", "P-256");
const rsaKp = c.rsa.keypair(1024);
const rsaSig = c.rsa.sign(rsaKp.privateKey, "hello", "SHA-256");
let tamperMsg = "";
try {
  const t = {nonce: env.nonce, mac: env.mac, cipher: "ff" + env.cipher.slice(2)};
  c.aead.open(t, k);
} catch (e) { tamperMsg = e.message.indexOf("aead.open:") >= 0 ? "threw" : "other"; }
let shortMsg = "";
try { c.aead.seal("x", "short"); } catch (e) { shortMsg = "threw"; }
c.hash.sha256hex("abc") + "|" +
  c.hash.blake2bhex("abc", 16).length + "|" +
  c.aead.open(env, k) + "|" + tamperMsg + "|" + shortMsg + "|" +
  kp.publicKey + "|" +
  c.sign.verify(kp.publicKey, "hello", sig) + "," +
  c.sign.verify(kp.publicKey, "bye", sig) + "|" +
  c.password.verify("s3cret", st) + "," + c.password.verify("wrong", st) + "|" +
  x.public + "|" + aesFixed.tag + "," + aesFixed.cipher + "|" +
  c.aes.open(aesFixed, "000102030405060708090a0b0c0d0e0f") + "|" +
  ecSig + "|" +
  c.rsa.verify(rsaKp.publicKey, "hello", rsaSig, "SHA-256") + "," +
  c.rsa.decrypt(rsaKp.privateKey,
    c.rsa.encrypt(rsaKp.publicKey, "hello", "SHA-256"), "SHA-256") + "|" +
  Object.keys(c).sort().join(",");
""", "")
  check res.code == 0
  check res.output ==
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad|" &
    "32|secret message|threw|threw|" &
    "f65333fa6303b6a23defd7de2af8aa461cb047ccbf12d4edd29ef3b1eba6706b|" &
    "true,false|true,false|" &
    "8f40c5adb68f25624ae5b214ea767a6ec94d829d3d7b5e1ad1ba6f3e2138285f|" &
    "892a5290e6a1cc5c447671d2fdb399f0,fb09cba209|hello|" &
    "fe485cf09056db3fec44540ce06a9abf8ac1498d5cae2fa5c36519afaff98487" &
    "448fcd767dfeee08940317d1e01d4296b9bd323629771d118ea10674dbb47755|" &
    "true,hello|" &
    "aead,aes,ecdsa,hash,password,rsa,sign,x25519"

test "vancode modules: native std/terminal loads without JSC":
  const esc = "\u001b"
  let oldOverride = colorTtyOverride
  defer: colorTtyOverride = oldOverride
  colorTtyOverride = some(true)
  let colored = runWithBase("""
const t = require("std/terminal");
t.green("ok") + "|" + t.colorEnabled() + "|" +
  t.stripAnsi(t.red("x")) + "|" + t.stripAnsi("plain");
""", "")
  check colored.code == 0
  check colored.output == esc & "[32mok" & esc & "[0m|true|x|plain"
  colorTtyOverride = some(false)
  let plain = runWithBase("""
const t = require("std/terminal");
t.green("ok") + "|" + t.colorEnabled() + "|" +
  (t.columns() > 0) + "," + (t.rows() > 0) + "," +
  (t.isTTY() === true || t.isTTY() === false);
""", "")
  check plain.code == 0
  check plain.output == "ok|false|true,true,true"
  colorTtyOverride = oldOverride
  let argvRes = runCodeEx(
    "JSON.stringify(require('std/terminal').parseArgs())",
    argv = @["carne", "s.js", "--port", "3000", "pos"])
  check argvRes.output == "{\"port\":\"3000\",\"_\":[\"pos\"]}"
  let parsed = runWithBase("""
const t = require("std/terminal");
const p = t.parseArgs(['--port','3000','-v','--no-cache','--','--notflag'],
  {boolean: ['v','cache'], string: ['port']});
const q = t.parseArgs(['-n5'], {string: ['n']});
const r = t.parseArgs(['run','x.js'],
  {alias: {p: 'port'}, default: {port: '8080'}, positional: ['cmd']});
JSON.stringify([p.port, p.v, p.cache, p._, q.n, r.cmd, r.port, r.p, r._,
  typeof t.parseArgs(['--n','42']).n]);
""", "")
  check parsed.code == 0
  check parsed.output ==
    "[\"3000\",true,false,[\"--notflag\"],\"5\",\"run\",\"8080\",\"8080\"," &
    "[\"run\",\"x.js\"],\"string\"]"
  let bad = runWithBase("""
let msgs = "";
for (const bad of [
  () => require("std/terminal").parseArgs('nope'),
  () => require("std/terminal").parseArgs([], 'nope'),
  () => require("std/terminal").parseArgs([], {boolean: 'v'}),
  () => require("std/terminal").parseArgs([42]),
  () => require("std/terminal").parseArgs([], {default: {n: [1]}})]) {
  try { bad(); msgs += "NO-THROW;"; }
  catch (e) { msgs += "threw:" + e.name + ";"; }
}
msgs;
""", "")
  check bad.code == 0
  check bad.output ==
    "threw:TypeError;threw:TypeError;threw:Error;threw:TypeError;" &
    "threw:Error;"

test "vancode modules: native bridge registerFn surface":
  # Destructured native calls take plain JS arguments (no receiver
  # shift), arity is checked, and type errors carry the JSDoc block.
  let res = runWithBase("""
const {customAlphabet} = require("std/nanoid");
const env = require("std/env");
let msg = "";
try { env.parse(42); } catch (e) { msg = e.message; }
let msg2 = "";
try { env.getEnv(42); } catch (e) { msg2 = e.message; }
customAlphabet("abc123", 8).length + ":" +
  (msg.indexOf("expected `string`") >= 0 ? "typed" : "untyped") + ":" +
  (msg.indexOf("@param {string} text") >= 0 ? "jsdoc" : "nodoc") + ":" +
  (msg2.indexOf("expected `string`") >= 0 ? "typed2" : "untyped2");
""", "")
  check res.code == 0
  check res.output.contains("8:typed:jsdoc:typed2")

test "vancode modules: native std data modules load without JSC":
  let res = runWithBase("""
const diff = require("std/diff");
const md = require("std/markdown");
const gt = require("std/gettext");
const feed = require("std/feed");
const css = require("std/css");
const qr = require("std/qr");
const vcard = require("std/vcard");
const ical = require("std/ical");
const po = 'msgid ""\nmsgstr "nplurals=2; plural=(n != 1);"\n\n' +
  'msgid "hello"\nmsgstr "hola"\n\n' +
  'msgid "one"\nmsgid_plural "many"\nmsgstr[0] "uno"\nmsgstr[1] "muchos"';
const id = gt.openCatalog(po);
const enc = qr.encode("hello");
const rss = feed.parseRss('<?xml version="1.0"?><rss version="2.0">' +
  "<channel><title>T</title><item><title>I1</title></item></channel></rss>");
const card = vcard.parse("BEGIN:VCARD\r\nVERSION:4.0\r\nFN:Ada\r\nEND:VCARD")[0];
const cal = ical.parse("BEGIN:VCALENDAR\r\nVERSION:2.0\r\n" +
  "BEGIN:VEVENT\r\nUID:1\r\nSUMMARY:Meet\r\n" +
  "DTSTART:20260101T100000Z\r\nEND:VEVENT\r\nEND:VCALENDAR");
(diff.unified("a\nb\n", "a\nc\n").indexOf("@") >= 0) + "|" +
  diff.diff("a", "b").identical + "|" +
  md.toHtml("# hi", {enableAnchors: false}) + "|" +
  md.toc("# a\n## b")[1].anchor + "|" + md.title("# hello") + "|" +
  gt.translate(po, "hello") + "|" +
  gt.translateCatalog(id, "hello") + "|" +
  gt.ntranslateCatalog(id, "one", "many", 5) + "|" +
  gt.hasCatalog(id, "hello") + "|" +
  rss.title + "," + rss.items[0].title + "|" +
  css.parse("a { color: red; }").rules[0].declarations[0].property + "|" +
  css.validate("a { bogus: 1; }")[0].property + "|" +
  css.stringify(css.parse("a { color: red; }")) + "|" +
  qr.wifi("cafe", {password: "secret"}) + "|" +
  qr.decode(enc.modules).text + "|" +
  card.fn + "|" + (vcard.stringify(card).indexOf("BEGIN:VCARD") >= 0) + "|" +
  cal.events[0].summary + "|" +
  (ical.stringify(cal).indexOf("SUMMARY:Meet") >= 0);
""", "")
  check res.code == 0
  check res.output ==
    "true|false|<h1>hi</h1>|b|hello|hola|hola|muchos|true|T,I1|color|" &
    "bogus|a {\n  color: red;\n}\n|WIFI:T:WPA;S:cafe;P:secret;;|hello|Ada|" &
    "true|Meet|true"

test "vancode modules: native std/benchmark calls JS callbacks":
  let res = runWithBase("""
const b = require("std/benchmark");
const r = b.measure(() => JSON.stringify({a: 1}), {iterations: 100});
const c = b.compare({
  stringify: () => JSON.stringify({a: 1}),
  manual: () => '{"a":1}'
}, {iterations: 100});
let msg = "";
try {
  b.measure(() => { throw new Error("boom"); }, {iterations: 2});
} catch (e) { msg = e.message; }
let msg2 = "";
try { b.measure(42); } catch (e) { msg2 = e.name; }
r.iterations + "|" + (r.opsPerSec > 0) + "|" +
  (r.minMs <= r.medianMs && r.medianMs <= r.maxMs) + "|" +
  c.ranking.join(",") + "|" + (c.speedup[c.fastest] >= 1) + "|" +
  (b.now() > 1700000000000) + "|" + (b.cpu() >= 0) + "|" +
  (b.memory().rssPeak > 0) + "|" + msg + "|" + msg2;
""", "")
  check res.code == 0
  check res.output ==
    "100|true|true|manual,stringify|true|true|true|true|boom|TypeError"

test "vancode modules: timers drain through powpow":
  let dir = freshDir("timers")
  defer: removeDir(dir)
  let marker = dir / "order.txt"
  let res = runWithBase("""
const os = require("std/os");
const f = "$MARKER";
os.writeFile(f, "");
setTimeout(() => os.appendFile(f, "late\n"), 40);
setTimeout((a, b) => os.appendFile(f, a + b + "\n"), 10, "x", "y");
let n = 0;
const id = setInterval(() => {
  n++;
  os.appendFile(f, "tick" + n + "\n");
  if (n == 2) clearInterval(id);
}, 15);
const never = setTimeout(() => os.appendFile(f, "never\n"), 5);
clearTimeout(never);
clearTimeout(99999);
typeof setTimeout(() => {}, 1);
""".replace("$MARKER", marker.replace('\\', '/')), "")
  check res.code == 0
  check readFile(marker) == "xy\ntick1\ntick2\nlate\n"
  # A throwing timer records the first uncaught error but later
  # timers still fire before the run fails.
  let marker2 = dir / "throw.txt"
  var threw = ""
  try:
    discard runWithBase("""
const os = require("std/os");
const f = "$MARKER";
os.writeFile(f, "");
setTimeout(() => { throw new Error("boom"); }, 5);
setTimeout(() => os.appendFile(f, "after\n"), 15);
setTimeout(() => { throw new Error("second"); }, 20);
""".replace("$MARKER", marker2.replace('\\', '/')), "")
  except CatchableError as e:
    threw = e.msg
  check threw.contains("boom")
  check readFile(marker2) == "after\n"

test "vancode modules: native std/udp sockets roundtrip":
  let dir = freshDir("udp")
  defer: removeDir(dir)
  let marker = dir / "udp.txt"
  let res = runWithBase("""
const os = require("std/os");
const udp = require("std/udp");
const f = "$MARKER";
os.writeFile(f, "");
const s = udp.bind(18431, (msg, rinfo) => {
  os.appendFile(f, "server:" + msg.data + "@" + rinfo.address + "\n");
  s.sendTo("pong:" + msg.data, rinfo);
});
const c = udp.connect("127.0.0.1", 18431, (msg) => {
  os.appendFile(f, "client:" + msg.data + "\n");
  c.close();
  s.close();
});
c.send("ping");
""".replace("$MARKER", marker.replace('\\', '/')), "")
  check res.code == 0
  check readFile(marker) == "server:ping@127.0.0.1\nclient:pong:ping\n"

test "vancode modules: native std/tcp echo roundtrip (async connect)":
  let dir = freshDir("tcp")
  defer: removeDir(dir)
  let marker = dir / "tcp.txt"
  let res = runWithBase("""
const os = require("std/os");
const tcp = require("std/tcp");
const f = "$MARKER";
os.writeFile(f, "");
const srv = tcp.serve(18441, {
  onOpen: (c) => os.appendFile(f, "open\n"),
  onData: (c, chunk) => { os.appendFile(f, "srv:" + chunk + "\n"); c.write("echo:" + chunk); }
});
const c = await tcp.connect("127.0.0.1", 18441, {
  onData: (chunk) => {
    os.appendFile(f, "got:" + chunk + "\n");
    c.close();
    tcp.close(18441);
    os.appendFile(f, "closed\n");
  }
});
setTimeout(() => c.write("hello"), 20);
srv.host + ":" + srv.port;
""".replace("$MARKER", marker.replace('\\', '/')), "")
  check res.code == 0
  check res.output == "127.0.0.1:18441"
  check readFile(marker) == "open\nsrv:hello\ngot:echo:hello\nclosed\n"
  var refused = ""
  try:
    discard runWithBase("""
await require("std/tcp").connect("127.0.0.1", 59997);
""", "")
  except CatchableError as e:
    refused = e.msg
  check refused.contains("connect:")

test "vancode modules: native std/http serve and async client":
  let res = runWithBase("""
const http = require("std/http");
const srv = http.serve(18451, req => {
  if (req.path === "/hello") {
    const name = (req.query.split("=").pop() || "stranger");
    return {body: "hi " + name};
  }
  if (req.path === "/echo")
    return {status: 201, body: req.method + ":" + req.body};
  return {status: 404, body: "nope"};
});
const r1 = await http.get("http://127.0.0.1:18451/hello?name=ada");
const r2 = await http.post("http://127.0.0.1:18451/echo", "payload");
const r3 = await http.get("http://127.0.0.1:18451/missing");
http.close(18451);
srv.host + ":" + srv.port + "|" + r1.status + ":" + r1.body + "|" +
  r2.status + ":" + r2.body + "|" + r3.status + ":" + r3.body;
""", "")
  check res.code == 0
  check res.output ==
    "127.0.0.1:18451|200:hi ada|201:POST:payload|404:nope"
  var threw = ""
  try:
    discard runWithBase("""
const http = require("std/http");
http.serve(18452, () => { throw new Error("kaboom"); });
await http.get("http://127.0.0.1:18452/x");
http.close(18452);
""", "")
  except CatchableError as e:
    threw = e.msg
  check threw.contains("kaboom")

test "vancode modules: native std/watcher events and watchOnce":
  let dir = freshDir("watcher")
  defer: removeDir(dir)
  let watched = dir / "watched.txt"
  writeFile(watched, "start\n")
  let marker = dir / "events.txt"
  let res = runWithBase("""
const os = require("std/os");
const watcher = require("std/watcher");
const f = "$MARKER";
os.writeFile(f, "");
const w = watcher.watch("$WATCHED", (events) => {
  os.appendFile(f, events.join(",") + "\n");
  w.close();
});
setTimeout(() => { os.appendFile("$WATCHED", "more\n"); }, 50);
w.path === "$WATCHED";
""".replace("$MARKER", marker.replace('\\', '/'))
   .replace("$WATCHED", watched.replace('\\', '/')), "")
  check res.code == 0
  check res.output == "true"
  check readFile(marker) == "modified\n"
  let once = runWithBase("""
const watcher = require("std/watcher");
const os = require("std/os");
setTimeout(() => os.appendFile("$WATCHED", "again\n"), 30);
watcher.watchOnce("$WATCHED", 2000).join(",");
""".replace("$WATCHED", watched.replace('\\', '/')), "")
  check once.code == 0
  check once.output == "modified"
  var timedOut = ""
  try:
    discard runWithBase("""
require("std/watcher").watchOnce("$WATCHED", 30);
""".replace("$WATCHED", watched.replace('\\', '/')), "")
  except CatchableError as e:
    timedOut = e.msg
  check timedOut.contains("timed out after 30ms")

test "vancode modules: native std/ws echo roundtrip (async connect)":
  let dir = freshDir("ws")
  defer: removeDir(dir)
  let marker = dir / "ws.txt"
  let res = runWithBase("""
const os = require("std/os");
const ws = require("std/ws");
const f = "$MARKER";
os.writeFile(f, "");
const srv = ws.serve(18461, {
  onOpen: (conn) => os.appendFile(f, "open\n"),
  onMessage: (conn, msg) => {
    os.appendFile(f, "srv:" + msg.data + ":" + msg.isBinary + "\n");
    conn.send("echo:" + msg.data);
  }
});
const c = await ws.connect("ws://127.0.0.1:18461/chat", {
  onMessage: (msg) => {
    os.appendFile(f, "got:" + msg.data + "\n");
    if (msg.data === "echo:bye") {
      c.close();
      ws.close(18461);
    }
  }
});
setTimeout(() => { c.send("hello"); c.send("bye"); }, 50);
srv.host + ":" + srv.port;
""".replace("$MARKER", marker.replace('\\', '/')), "")
  check res.code == 0
  check res.output == "127.0.0.1:18461"
  check readFile(marker) ==
    "open\nsrv:hello:false\nsrv:bye:false\ngot:echo:hello\ngot:echo:bye\n"

test "vancode modules: libsystem statics as objects":
  let res = runWithBase("""
const r = Math.round;
const parts = [
  r(2.5), Math.max(1, 9, 3), Math.min(), typeof Math,
  JSON.stringify({a: [1]}), JSON.parse("{\"n\": 42}").n,
  Object.keys({b: 1, a: 2}).join(","), Array.isArray([]),
  String.fromCharCode(72, 105), Number("42"), Boolean(0),
  parseInt("0x1f"), Number.parseInt("12px"),
  [1] instanceof Array, ({} instanceof Object), ("s" instanceof String)
];
parts.join("|");
""", "")
  check res.code == 0
  check res.output ==
    "3|9|Infinity|object|{\"a\":[1]}|42|b,a|true|Hi|42|false|31|12|true|true|false"

test "vancode modules: promise, await, sleep, and top-level await":
  let dir = freshDir("promise")
  defer: removeDir(dir)
  let marker = dir / "promise.txt"
  let res = runWithBase("""
const os = require("std/os");
const f = "$MARKER";
os.writeFile(f, "");
(async () => {
  os.appendFile(f, "a");
  const v = await sleep(5);
  os.appendFile(f, "b");
  try {
    await Promise.reject(new Error("boom"));
    os.appendFile(f, "X");
  } catch (e) {
    os.appendFile(f, "caught:" + e.message + ";");
  }
  const all = await Promise.all([Promise.resolve(1), sleep(1).then(() => 2), 3]);
  os.appendFile(f, "all=" + all.join(",") + ";");
  const race = await Promise.race([sleep(20).then(() => "slow"), Promise.resolve("fast")]);
  os.appendFile(f, "race=" + race + ";");
  await Promise.resolve(9).finally(() => os.appendFile(f, "fin;"))
    .then((x) => os.appendFile(f, "finv=" + x + ";"));
  os.appendFile(f, "inst=" + (sleep(0) instanceof Promise) + ";");
})();
os.appendFile(f, "c");
"ok";
""".replace("$MARKER", marker.replace('\\', '/')), "")
  check res.code == 0
  check res.output == "ok"
  check readFile(marker) ==
    "acbcaught:boom;all=1,2,3;race=fast;fin;finv=9;inst=true;"

  let tla = runWithBase("""
const os = require("std/os");
const f = "$MARKER";
os.writeFile(f, "");
const x = await sleep(1).then(() => 7);
os.appendFile(f, "tla");
x;
""".replace("$MARKER", marker.replace('\\', '/')), "")
  check tla.code == 0
  check tla.output == "7"
  check readFile(marker) == "tla"

  var rejMsg = ""
  try:
    discard runWithBase("""
await Promise.reject(new Error("tlarej"));
""", "")
  except CatchableError as e:
    rejMsg = e.msg
  check rejMsg.contains("tlarej")

  # Floating rejection: silent like JSC (no uncaught).
  let floating = runWithBase("""
(async () => { throw new Error("oops"); })();
"done";
""", "")
  check floating.code == 0
  check floating.output == "done"

  # `arguments` object: actual argc and parameter slots.
  let args = runWithBase("""
function f() { return arguments.length; }
function g(a, b) { return arguments.length + ":" + arguments[0]; }
f(1, 2, 3) + "," + f() + "," + g("x");
""", "")
  check args.code == 0
  check args.output == "3,0,1:x"

  # Top-level await inside a required module is a loud parse error.
  writeFile(dir / "bad.js", "await Promise.resolve(1);\n")
  let bad = runWithBase("""
let msg = "";
try { require("./bad.js"); } catch (e) { msg = e.message; }
msg;
""", dir)
  check bad.code == 0
  check bad.output.contains("await")

test "vancode modules: constructors, prototypes, and this":
  let res = runWithBase("""
function Box(v) { this.v = v; }
Box.prototype.get = function() { return this.v; };
Box.prototype.set = function(v) { this.v = v; return this.get(); };
const b = new Box(41);
const parts = [b.get(), b.set(42), b.v, b instanceof Box,
  typeof Box.prototype, new Box(1) instanceof Box];
Box.extra = 7;
parts.push(Box.extra);
parts.join("|");
""", "")
  check res.code == 0
  check res.output == "41|42|42|true|object|true|7"

test "vancode modules: native std/db driver and ORM over sqlite":
  let home = freshDir("dbhome")
  defer: removeDir(home)
  createDir(home / "std" / "js")
  let repoDb = currentSourcePath().parentDir.parentDir /
    "src" / "carne" / "std" / "js" / "db.js"
  writeFile(home / "std" / "js" / "db.js", readFile(repoDb))
  putEnv("CARNE_HOME", home)
  let res = runWithBase("""
const db = require("std/db");
const s = await db.connect("sqlite::memory:");
await s.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)");
await s.table("t").insert([{name: "ana"}, {name: "bo"}]).run();
const rows = await s.table("t").orderBy("id", "desc").select(["name"]).all();
const first = await s.table("t").where({name: "ana"}).first();
let closedMsg = "";
await s.close();
try { await s.query("SELECT 1"); } catch (e) { closedMsg = e.message; }
rows.map((r) => r.name).join(",") + "|" + first.name + "|" + closedMsg;
""", "")
  check res.code == 0
  # (the rejection message carries the bridge JSDoc suffix)
  check res.output.startswith("bo,ana|ana|query: connection is closed")
  let syncRes = runWithBase("""
const driver = require("std/db/driver");
const s = driver.connectSync("sqlite::memory:");
s.execSync("CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)");
s.execSync("INSERT INTO t (n) VALUES (?)", [7]);
const r = s.querySync("SELECT n FROM t");
s.close();
r.rows[0].n + "|" + r.rowCount + "|" + s.dialect;
""", "")
  check syncRes.code == 0
  check syncRes.output == "7|1|sqlite"

test "vancode modules: typed arrays and ArrayBuffer":
  let res = runWithBase("""
const u = new Uint8Array([300, -1, 1.7, "5", null, true]);
const c = new Uint8ClampedArray([300, -1, 1.5, 2.5]);
const z = new Uint8Array(3);
z[1] = 300;
const sub = u.subarray(1, 3);
sub[0] = 9;
const sl = u.slice(0, 2);
const buf = new ArrayBuffer(6);
const v = new Uint8Array(buf, 2, 3);
v[0] = 7;
const delRes = delete u[0];
u.length = 99;
const t = new Uint8Array(4);
t.set([9, 8], 2);
t.fill(5, 0, 1);
const parts = [
  u.join(","), c.join(","), z[1], sl.join(","), sl instanceof Uint8Array,
  v.byteOffset, v.byteLength, buf.byteLength, v[0],
  u instanceof Uint8Array, c instanceof Uint8Array,
  c instanceof Uint8ClampedArray, buf instanceof ArrayBuffer,
  Array.isArray(u), u instanceof Object,
  JSON.stringify(new Uint8Array([1, 2])),
  String(new Uint8Array([1, 2])),
  Array.from(new Uint8Array([5, 6])).join(","),
  Uint8Array.from([300, 4]).join(","),
  Uint8Array.of(300, 4).join(","),
  typeof Uint8Array, delRes, u.length, t.join(","),
  t.indexOf(8), t.includes(5), new Uint8Array([3, 1, 20]).sort().join(",")
];
let total = [...u].reduce((a, x) => a + x, 0);
parts.push(total);
parts.join("|");
""", "")
  check res.code == 0
  check res.output ==
    "44,9,1,5,0,1|255,0,2,2|44|44,9|true|2|3|6|7|true|false|true|true|" &
    "false|true|{\"0\":1,\"1\":2}|1,2|5,6|44,4|44,4|function|false|6|" &
    "5,0,9,8|3|true|1,3,20|60"

test "vancode modules: native std/buffer utf8 strict":
  let res = runWithBase("""
const b = require("std/buffer");
const u = new Uint8Array(16);
const n = b.utf8EncodeInto(u, 3, "hé");
const s = b.utf8DecodeStrict(u, 3, 3 + n);
const sub = new Uint8Array([0, 0, 104, 195, 169, 0]).subarray(2, 5);
const s2 = b.utf8DecodeStrict(sub, 0, sub.length);
let bad = "";
try { b.utf8DecodeStrict(new Uint8Array([0xC3]), 0, 1); } catch (e) { bad = "caught"; }
let oob = "";
try { b.utf8EncodeInto(new Uint8Array(2), 0, "abc"); } catch (e) { oob = "caught"; }
[n, u[3] + "," + u[4] + "," + u[5], s, s2, bad, oob].join("|");
""", "")
  check res.code == 0
  check res.output == "3|104,195,169|hé|hé|caught|caught"

test "vancode modules: native std/archive roundtrips":
  let dir = freshDir("archive")
  defer: removeDir(dir)
  writeFile(dir / "data.txt", "file payload")
  let blobPath = (dir / "mem.tar").replace("\\", "/")
  let srcPath = (dir / "data.txt").replace("\\", "/")
  let gzPath = (dir / "data.txt.gz").replace("\\", "/")
  let res = runWithBase("""
const a = require("std/archive");
const os = require("std/os");
const c = a.compress("gz", "hello world hello world");
const back = a.decompress("gz", c);
const src = new Uint8Array(256);
for (let i = 0; i < 256; i++) src[i] = i;
const rt = a.decompress("gz", a.compress("gz", src));
let bytesOk = rt.length === 256;
for (let i = 0; i < 256 && bytesOk; i++) bytesOk = rt[i] === i;
const blob = a.create("tar", [
  {name: "a.txt", data: "alpha"},
  {name: "bin.dat", data: new Uint8Array([0, 1, 255, 128])},
  {name: "sub/"},
  {name: "sub/b.txt", data: "beta"}
]);
os.writeFileBytes("$BLOB", blob);
const names = a.list("$BLOB").sort().join(",");
const items = a.read("$BLOB");
const m = {};
for (const e of items) m[e.name] = Array.from(e.data).join(",");
a.compressFile("gz", "$GZSRC", "$GZ");
const ident = a.identify("$GZ");
[c instanceof Uint8Array, c[0] + "," + c[1], back[0] + "," + back[4],
 bytesOk, blob instanceof Uint8Array, names, m["a.txt"], m["bin.dat"],
 ident.archive, ident.compression].join("|");
""".replace("$BLOB", blobPath).replace("$GZSRC", srcPath).replace(
    "$GZ", gzPath), "")
  check res.code == 0
  check res.output ==
    "true|31,139|104,111|true|true|a.txt,bin.dat,sub,sub/b.txt|" &
    "97,108,112,104,97|0,1,255,128||gz"

test "vancode modules: db blob cells are Uint8Array":
  let res = runWithBase("""
const driver = require("std/db/driver");
const s = driver.connectSync("sqlite::memory:");
s.execSync("CREATE TABLE t (id INTEGER PRIMARY KEY, b BLOB)");
s.execSync("INSERT INTO t (b) VALUES (?)", [new Uint8Array([0, 1, 255])]);
const r = s.querySync("SELECT b FROM t");
s.close();
const cell = r.rows[0].b;
(cell instanceof Uint8Array) + "|" + cell.join(",");
""", "")
  check res.code == 0
  check res.output == "true|0,1,255"

test "vancode modules: regex literals, RegExp, and division":
  let res = runWithBase("""
const m = /^(https?):\/\/([^\s/?#]+)([\s\S]*)$/.exec("https://x.dev/a?b=1");
const g = /a/g;
const gt1 = g.test("a");
const gl1 = g.lastIndex;
const gt2 = g.test("a");
const gl2 = g.lastIndex;
const gt3 = g.test("a");
let badFlag = "";
try { new RegExp("x", "z"); } catch (e) { badFlag = e.name; }
let x = 8;
x /= 2;
const cap = "2026-12-22".match(/(\d+)-(\d+)-(\d+)/);
const parts = [
  /^[0-9a-fA-F]+$/.test("deadBEEF"), /^[0-9a-fA-F]+$/.test("xyz"),
  m[1], m[2], m[3], m.index, m.input,
  gt1, gl1, gt2, gl2, gt3,
  String(/x/gi), /x/.source, /x/.flags, typeof /x/,
  "a1b22c".replace(/[0-9]+/g, "#"),
  "a1b2".replace(/([a-z])([0-9])/, function (mm, a, b, off) { return b + a + off; }),
  "John Smith".replace(/(\w+)\s(\w+)/, "$2 $1 $$ $&"),
  "a1b22c".split(/([0-9]+)/).join("|"),
  "a  b\tc".split(/\s+/).join(","),
  "a1b22".match(/[0-9]+/g).join(","),
  cap[1] + "/" + cap[2] + "/" + cap[3] + "@" + cap.index,
  "hello".search(/l+/),
  new RegExp("a+", "i").test("AA"), RegExp("b").source,
  /x/ instanceof RegExp, ({} instanceof RegExp),
  10 / 2, (v => v / 2)(10), x, badFlag,
  /^b/m.test("a\nb"), /\x41/.test("A"), /\//.test("/")
];
parts.join("|");
""", "")
  check res.code == 0
  check res.output ==
    "true|false|https|x.dev|/a?b=1|0|https://x.dev/a?b=1|true|1|false|0|true|" &
    "/x/gi|x||object|a#b#c|1a0b2|Smith John $ John Smith|a|1|b|22|c|" &
    "a,b,c|1,22|2026/12/22@0|2|true|b|true|false|5|5|4|SyntaxError|true|true|true"

test "vancode modules: DataView over ArrayBuffer and typed arrays":
  let res = runWithBase("""
const buf = new ArrayBuffer(16);
const dv = new DataView(buf);
dv.setInt32(0, 42, true);
dv.setFloat64(8, 1.5, true);
dv.setUint8(4, 255);
const u = new Uint8Array(buf);
dv.setInt16(2, -3, false);
const sub = new Uint8Array(buf).subarray(8, 16);
const dv2 = new DataView(sub);
let oob = "";
try { dv.getInt32(14, true); } catch (e) { oob = e.name; }
const parts = [
  dv.getInt32(0, true), dv.getFloat64(8, true), dv.getUint8(4),
  dv.getInt16(2, false), u[0], u[2], u[3],
  dv.byteOffset, dv.byteLength, dv.buffer === buf,
  sub.byteOffset, dv2.byteOffset, dv2.byteLength, dv2.getFloat64(0, true),
  dv instanceof DataView, ({} instanceof DataView), oob
];
parts.join("|");
""", "")
  check res.code == 0
  check res.output ==
    "-33619926|1.5|255|-3|42|255|253|0|16|true|8|8|8|1.5|true|false|RangeError"

test "vancode modules: postfix and prefix updates evaluate target once":
  let res = runWithBase("""
var calls = 0;
const arr = [10, 9, 30];
function getArr() { calls++; return arr; }
function getIdx() { calls++; return 1; }
const o = {x: 5};
let i = 0;
const parts = [
  getArr()[getIdx()]++, calls, arr[1],
  o.x++, o.x, ++o.x, o.x,
  arr[i++] + "," + i, ++i, i
];
parts.join("|");
""", "")
  check res.code == 0
  check res.output == "9|2|10|5|6|7|7|10,1|2|2"

test "vancode modules: Object.is, prototype hasOwnProperty, call/apply, timer values":
  let res = runWithBase("""
function addTo(a) { return this.x + a; }
const parts = [
  Object.is(NaN, NaN), Object.is(0, -0), Object.is(0, 0),
  Object.prototype.hasOwnProperty.call({a: 1}, "a"),
  Object.prototype.hasOwnProperty.call({a: 1}, "b"),
  addTo.call({x: 1}, 2), addTo.apply({x: 1}, [2]),
  typeof setTimeout, typeof clearTimeout, typeof setInterval
];
parts.join("|");
""", "")
  check res.code == 0
  check res.output == "true|false|true|true|false|3|3|function|function|function"

test "vancode modules: js std store modules load and run":
  let home = freshDir("store")
  defer: removeDir(home)
  createDir(home / "std" / "js")
  for name in ["str", "bson", "url", "colors", "test"]:
    let repoFile = currentSourcePath().parentDir.parentDir /
      "src" / "carne" / "std" / "js" / (name & ".js")
    writeFile(home / "std" / "js" / (name & ".js"), readFile(repoFile))
  putEnv("CARNE_HOME", home)
  let res = runWithBase("""
const s = require("std/str");
const b = require("std/bson");
const u = require("std/url");
const c = require("std/colors");
const t = require("std/test");
const rt = b.parse(b.stringifyBytes({n: 42, s: "x"}));
let slugErr = "";
try { s.slugify("café"); } catch (e) { slugErr = e.name; }
const parts = [
  s.escapeHtml("<a>&"), s.words("a  b").join(","), s.isEmail("a@b.co"),
  rt.n, rt.s, typeof u.parse, typeof c, typeof t.expect, slugErr
];
parts.join("|");
""", home)
  check res.code == 0
  check res.output ==
    "&lt;a&gt;&amp;|a,b|true|42|x|function|object|function|SyntaxError"

test "vancode modules: Array constructor and null/undefined distinction":
  let res = runWithBase("""
const a = new Array(3);
const b = Array(1, 2);
const c = new Array();
const o = {n: null};
const parts = [
  a.length, a[0] === undefined, b.join(","), c.length,
  Array.isArray(a), typeof Array, Array.from([9]).join(","),
  o.n === null, o.n === undefined, o.missing === undefined,
  o.missing === null, o.n == undefined, undefined === undefined,
  null === null, typeof undefined, typeof null
];
parts.join("|");
""", "")
  check res.code == 0
  check res.output ==
    "3|true|1,2|0|true|function|9|true|false|true|false|true|true|true|undefined|object"

test "vancode modules: invalid native addons are rejected clearly":
  let dir = freshDir("addon")
  defer: removeDir(dir)
  writeFile(dir / "x.addon", "not-a-real-addon")
  let res = runWithBase("""
let msg = "";
try { require("./x.addon"); } catch (e) { msg = e.message; }
msg;
""", dir)
  check res.code == 0
  check res.output.contains("could not load addon")
