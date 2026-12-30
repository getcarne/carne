from std/os import getTempDir, `/`, createDir, dirExists, fileExists,
  removeDir, removeFile
from std/strutils import repeat
import unittest

import carne
## Both std/os (above) and carne/std/os bind the name `os`: never
## qualify with bare `os` in this file, use the aliases unqualified.


proc tmpPath(name: string): string =
  getTempDir() / ("carne_archive_" & name)

proc rmTree(d: string) =
  if dirExists(d):
    removeDir(d)

test "compress roundtrips every format":
  check runCode(
    "const a = require('std/archive'); " &
    "const s = 'hello world, '.repeat(20); " &
    "const bad = []; " &
    "for (const f of ['gz','zz','lz4','bz2','br']) { " &
    "  const c = a.compress(f, s); " &
    "  if (!(c instanceof Uint8Array) || c.length === 0) { bad.push(f + ':compress'); continue; } " &
    "  const b = a.decompress(f, c); " &
    "  if (b.length !== s.length) { bad.push(f + ':len'); continue; } " &
    "  for (let i = 0; i < s.length; i++) " &
    "    if (b[i] !== s.charCodeAt(i)) { bad.push(f + ':byte'); break; } " &
    "} " &
    "JSON.stringify(bad)") == "[]"

# TEMP DIAGNOSTIC (diag/arm-archive): isolate the ARM-only status-4
# failure in the test above by format and by shape (compress-only,
# length-only roundtrip, full byte loop), plus a control loop with
# the same nested-loop shape but no archive calls.
proc rtCompressOnly(f: string): string =
  runCode("const a = require('std/archive'); " &
    "const s = 'hello world, '.repeat(20); " &
    "const c = a.compress('" & f & "', s); " &
    "c instanceof Uint8Array && c.length > 0")

proc rtLenOnly(f: string): string =
  runCode("const a = require('std/archive'); " &
    "const s = 'hello world, '.repeat(20); " &
    "const b = a.decompress('" & f & "', a.compress('" & f & "', s)); " &
    "b.length === s.length")

proc rtFull(f: string): string =
  runCode("const a = require('std/archive'); " &
    "const s = 'hello world, '.repeat(20); " &
    "const b = a.decompress('" & f & "', a.compress('" & f & "', s)); " &
    "let ok = b.length === s.length; " &
    "for (let i = 0; i < s.length; i++) " &
    "  if (b[i] !== s.charCodeAt(i)) { ok = false; break; } " &
    "ok")

test "diag gz compress only": check rtCompressOnly("gz") == "true"
test "diag zz compress only": check rtCompressOnly("zz") == "true"
test "diag lz4 compress only": check rtCompressOnly("lz4") == "true"
test "diag bz2 compress only": check rtCompressOnly("bz2") == "true"
test "diag br compress only": check rtCompressOnly("br") == "true"

test "diag gz len only": check rtLenOnly("gz") == "true"
test "diag zz len only": check rtLenOnly("zz") == "true"
test "diag lz4 len only": check rtLenOnly("lz4") == "true"
test "diag bz2 len only": check rtLenOnly("bz2") == "true"
test "diag br len only": check rtLenOnly("br") == "true"

test "diag gz full loop": check rtFull("gz") == "true"
test "diag zz full loop": check rtFull("zz") == "true"
test "diag lz4 full loop": check rtFull("lz4") == "true"
test "diag bz2 full loop": check rtFull("bz2") == "true"
test "diag br full loop": check rtFull("br") == "true"

test "diag control loop no archive":
  check runCode(
    "const s = 'hello world, '.repeat(20); " &
    "const bad = []; " &
    "for (const f of ['gz','zz','lz4','bz2','br']) { " &
    "  for (let i = 0; i < s.length; i++) " &
    "    if (s.charCodeAt(i) !== s.charCodeAt(i)) { bad.push(f); break; } " &
    "} " &
    "JSON.stringify(bad)") == "[]"

# TEMP DIAGNOSTIC round 2: which ingredient of the control loop
# trips ARM status 4?
test "diag2 single loop charCodeAt self-compare":
  check runCode(
    "const s = 'hello world, '.repeat(20); " &
    "let ok = true; " &
    "for (let i = 0; i < s.length; i++) " &
    "  if (s.charCodeAt(i) !== s.charCodeAt(i)) { ok = false; break; } " &
    "ok") == "true"

test "diag2 index outer plus charCodeAt inner":
  check runCode(
    "const s = 'hello world, '.repeat(20); " &
    "const bad = []; " &
    "const fs = ['gz','zz','lz4','bz2','br']; " &
    "for (let k = 0; k < fs.length; k++) { " &
    "  const f = fs[k]; " &
    "  for (let i = 0; i < s.length; i++) " &
    "    if (s.charCodeAt(i) !== s.charCodeAt(i)) { bad.push(f); break; } " &
    "} " &
    "JSON.stringify(bad)") == "[]"

test "diag2 for-of outer plus numeric inner":
  check runCode(
    "const bad = []; let sum = 0; " &
    "for (const f of ['gz','zz','lz4','bz2','br']) { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "sum") == "168350"

test "diag2 for-of outer charCodeAt accumulate":
  check runCode(
    "const s = 'hello world, '.repeat(20); " &
    "let sum = 0; " &
    "for (const f of ['gz','zz','lz4','bz2','br']) { " &
    "  for (let i = 0; i < s.length; i++) sum += s.charCodeAt(i); " &
    "} " &
    "sum > 0") == "true"

test "diag2 for-of outer charCodeAt compare no break":
  check runCode(
    "const s = 'hello world, '.repeat(20); " &
    "let bad = 0; " &
    "for (const f of ['gz','zz','lz4','bz2','br']) { " &
    "  for (let i = 0; i < s.length; i++) " &
    "    if (s.charCodeAt(i) !== s.charCodeAt(i)) bad++; " &
    "} " &
    "bad") == "0"

test "diag2 control literal bound":
  check runCode(
    "const s = 'hello world, '.repeat(20); " &
    "const bad = []; " &
    "for (const f of ['gz','zz','lz4','bz2','br']) { " &
    "  for (let i = 0; i < 260; i++) " &
    "    if (s.charCodeAt(i) !== s.charCodeAt(i)) { bad.push(f); break; } " &
    "} " &
    "JSON.stringify(bad)") == "[]"

# TEMP DIAGNOSTIC round 3: for-of alone at scale, for-in (shares
# the desugar shell), and a user-level try/finally while(true)
# dead-branch mimic followed by nested index loops.
test "diag3 for-of 260 elements trivial body":
  check runCode(
    "const a = []; for (let i = 0; i < 260; i++) a.push(i); " &
    "let sum = 0; for (const f of a) sum += f; sum") == "33670"

test "diag3 for-of 5 elements trivial body":
  check runCode(
    "let sum = 0; for (const f of ['gz','zz','lz4','bz2','br']) sum++; " &
    "sum") == "5"

test "diag3 for-in nested numeric":
  check runCode(
    "let sum = 0; " &
    "for (const k in {a: 1, b: 2, c: 3, d: 4, e: 5}) { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "sum") == "168350"

test "diag3 try-finally dead while plus nested index loops":
  check runCode(
    "let sum = 0; " &
    "try { while (true) { break; } } finally { sum += 1; } " &
    "for (let k = 0; k < 5; k++) { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "sum") == "168351"

test "diag3 for-of nested numeric over string":
  check runCode(
    "let sum = 0; " &
    "for (const ch of 'gzlz4') { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "sum") == "168350"

# TEMP DIAGNOSTIC round 4: isolate the try/finally + while(true)
# mimic ingredients against nested/single loops and order.
test "diag4 try-finally plain plus nested":
  check runCode(
    "let sum = 0; " &
    "try { sum += 1; } finally { sum += 2; } " &
    "for (let k = 0; k < 5; k++) { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "sum") == "168353"

test "diag4 while-true break only plus nested":
  check runCode(
    "let sum = 0; " &
    "while (true) { break; } " &
    "for (let k = 0; k < 5; k++) { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "sum") == "168350"

test "diag4 try-catch while-true plus nested":
  check runCode(
    "let sum = 0; " &
    "try { while (true) { break; } } catch (e) { sum += 99; } " &
    "for (let k = 0; k < 5; k++) { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "sum") == "168350"

test "diag4 mimic plus single long loop":
  check runCode(
    "let sum = 0; " &
    "try { while (true) { break; } } finally { sum += 1; } " &
    "for (let i = 0; i < 1300; i++) sum += i; " &
    "sum") == "844351"

test "diag4 nested first then mimic":
  check runCode(
    "let sum = 0; " &
    "for (let k = 0; k < 5; k++) { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "try { while (true) { break; } } finally { sum += 1; } " &
    "sum") == "168351"

test "diag4 mimic empty finally plus nested":
  check runCode(
    "let sum = 0; " &
    "try { while (true) { break; } } finally { } " &
    "for (let k = 0; k < 5; k++) { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "sum") == "168350"

test "diag4 mimic counted while plus nested":
  check runCode(
    "let sum = 0; let n = 0; " &
    "try { while (true) { n++; if (n > 2) break; } } finally { sum += 1; } " &
    "for (let k = 0; k < 5; k++) { " &
    "  for (let i = 0; i < 260; i++) sum += i; " &
    "} " &
    "sum") == "168351"

test "compress preserves NUL and high bytes":
  check runCode(
    "const a = require('std/archive'); " &
    "const src = new Uint8Array(256); " &
    "for (let i = 0; i < 256; i++) src[i] = i; " &
    "const back = a.decompress('gz', a.compress('gz', src)); " &
    "let ok = back.length === 256; " &
    "for (let i = 0; i < 256 && ok; i++) ok = back[i] === i; " &
    "ok") == "true"

test "compress aliases, level and magic bytes":
  check runCode(
    "const a = require('std/archive'); " &
    "const c = a.compress('gzip', 'hello', 1); " &
    "c[0] + ',' + c[1]") == "31,139"
  check runCode(
    "const a = require('std/archive'); " &
    "const c = a.compress('.GZ', 'hello'); " &
    "c[0] + ',' + c[1]") == "31,139"
  check runCode(
    "const a = require('std/archive'); " &
    "const c = a.compress('bz2', 'hello', 9); " &
    "c[0] + ',' + c[1] + ',' + c[2] + ',' + c[3]") == "66,90,104,57"
  expect CarneError:
    discard runCode("require('std/archive').compress('nope', 'x')")
  expect CarneError:
    discard runCode("require('std/archive').decompress('tar', 'x')")

test "compressFile roundtrip":
  let src = tmpPath("src.txt")
  let enc = tmpPath("src.txt.gz")
  let back = tmpPath("back.txt")
  defer: removeFile(src)
  defer: removeFile(enc)
  defer: removeFile(back)
  writeFile(src, "file payload ".repeat(50))
  discard runCode("require('std/archive').compressFile('gz', '" &
    src & "', '" & enc & "')")
  check fileExists(enc)
  discard runCode("require('std/archive').decompressFile('gz', '" &
    enc & "', '" & back & "')")
  check readFile(back) == "file payload ".repeat(50)

test "create, writeFileBytes, list and read roundtrip":
  let p = tmpPath("mem.tar")
  defer: removeFile(p)
  check runCode(
    "const a = require('std/archive'); " &
    "const os = require('std/os'); " &
    "const blob = a.create('tar', [" &
    "  {name: 'a.txt', data: 'alpha'}, " &
    "  {name: 'bin.dat', data: new Uint8Array([0, 1, 255, 128])}, " &
    "  {name: 'sub/'}, " &
    "  {name: 'sub/b.txt', data: 'beta'}]); " &
    "blob instanceof Uint8Array && blob.length > 0") == "true"
  discard runCode(
    "const a = require('std/archive'); " &
    "const os = require('std/os'); " &
    "os.writeFileBytes('" & p & "', a.create('tar', [" &
    "  {name: 'a.txt', data: 'alpha'}, " &
    "  {name: 'bin.dat', data: new Uint8Array([0, 1, 255, 128])}, " &
    "  {name: 'sub/'}, " &
    "  {name: 'sub/b.txt', data: 'beta'}]))")
  check runCode(
    "JSON.stringify(require('std/archive').list('" & p &
    "').sort())") == """["a.txt","bin.dat","sub","sub/b.txt"]"""
  check runCode(
    "const items = require('std/archive').read('" & p & "'); " &
    "const m = {}; " &
    "for (const e of items) m[e.name] = Array.from(e.data); " &
    "JSON.stringify(m)") ==
    """{"a.txt":[97,108,112,104,97],"bin.dat":[0,1,255,128],""" &
    """"sub/b.txt":[98,101,116,97]}"""

test "createFile zip with compression extracts to disk":
  let z = tmpPath("out.zip")
  let dst = tmpPath("zip_out")
  defer: removeFile(z)
  defer: rmTree(dst)
  discard runCode(
    "require('std/archive').createFile('zip', [" &
    "  {name: 'a.txt', data: 'alpha'}, " &
    "  {name: 'sub/b.txt', data: 'beta'}], '" & z & "')")
  check fileExists(z)
  check runCode(
    "JSON.stringify(require('std/archive').list('" & z &
    "').sort())") == """["a.txt","sub","sub/b.txt"]"""
  discard runCode(
    "require('std/archive').extract('" & z & "', '" & dst & "')")
  check readFile(dst / "a.txt") == "alpha"
  check readFile(dst / "sub" / "b.txt") == "beta"

test "create entries from disk paths":
  let f1 = tmpPath("disk1.txt")
  let f2 = tmpPath("disk2.txt")
  let z = tmpPath("disk.tar")
  defer: removeFile(f1)
  defer: removeFile(f2)
  defer: removeFile(z)
  writeFile(f1, "one")
  writeFile(f2, "two")
  discard runCode(
    "require('std/archive').createFile('tar', [" &
    "  {name: 'renamed.txt', path: '" & f1 & "'}, " &
    "  {path: '" & f2 & "'}], '" & z & "')")
  check runCode(
    "JSON.stringify(require('std/archive').list('" & z &
    "').sort())") == """["carne_archive_disk2.txt","renamed.txt"]"""
  check runCode(
    "const items = require('std/archive').read('" & z & "'); " &
    "const m = {}; " &
    "for (const e of items) m[e.name] = e.data.length; " &
    "JSON.stringify(m)") ==
    """{"renamed.txt":3,"carne_archive_disk2.txt":3}"""

test "archiveDir, identify and extract roundtrip":
  let tree = tmpPath("tree")
  let blob = tmpPath("tree.tar.gz")
  let dst = tmpPath("tree_out")
  let gzOnly = tmpPath("only.gz")
  defer: rmTree(tree)
  defer: removeFile(blob)
  defer: rmTree(dst)
  defer: removeFile(gzOnly)
  createDir(tree / "sub")
  writeFile(tree / "a.txt", "alpha")
  writeFile(tree / "sub" / "b.txt", "beta")
  discard runCode("require('std/archive').archiveDir('tar', '" & tree &
    "', '" & blob & "', {compression: 'gz', root: 'site'})")
  check runCode("JSON.stringify(require('std/archive').identify('" &
    blob & "'))") == """{"archive":"tar","compression":"gz"}"""
  discard runCode("require('std/archive').extract('" & blob & "', '" &
    dst & "')")
  check readFile(dst / "site" / "a.txt") == "alpha"
  check readFile(dst / "site" / "sub" / "b.txt") == "beta"
  discard runCode("require('std/archive').compressFile('gz', '" &
    tree / "a.txt" & "', '" & gzOnly & "')")
  check runCode("JSON.stringify(require('std/archive').identify('" &
    gzOnly & "'))") == """{"archive":null,"compression":"gz"}"""

test "archiveDir root option renames the top dir":
  let tree = tmpPath("roottree")
  let blob = tmpPath("roottree.tar")
  defer: rmTree(tree)
  defer: removeFile(blob)
  createDir(tree)
  writeFile(tree / "a.txt", "alpha")
  discard runCode("require('std/archive').archiveDir('tar', '" & tree &
    "', '" & blob & "', {root: 'docs'})")
  check runCode(
    "JSON.stringify(require('std/archive').list('" & blob &
    "').sort())") == """["docs","docs/a.txt"]"""

test "os writeFileBytes roundtrips binary":
  let p = tmpPath("bytes.bin")
  defer: removeFile(p)
  check runCode(
    "const os = require('std/os'); " &
    "const src = new Uint8Array(256); " &
    "for (let i = 0; i < 256; i++) src[i] = i; " &
    "os.writeFileBytes('" & p & "', src); " &
    "const back = os.readFileBytes('" & p & "'); " &
    "let ok = back.length === 256; " &
    "for (let i = 0; i < 256 && ok; i++) ok = back[i] === i; " &
    "ok") == "true"
  check runCode(
    "const os = require('std/os'); " &
    "os.writeFileBytes('" & p & "', 'hi'); " &
    "os.readFile('" & p & "')") == "hi"

test "archive rejects bad input":
  expect CarneError:
    discard runCode("require('std/archive').compress('gz')")
  expect CarneError:
    discard runCode("require('std/archive').compress('gz', 42)")
  expect CarneError:
    discard runCode(
      "require('std/archive').create('tar', 'nope')")
  expect CarneError:
    discard runCode(
      "require('std/archive').create('tar', [42])")
  expect CarneError:
    discard runCode(
      "require('std/archive').create('tar', [{}])")
  expect CarneError:
    discard runCode(
      "require('std/archive').create('tar', " &
      "[{name: 'x', data: 'a', path: 'b'}])")
  expect CarneError:
    discard runCode(
      "require('std/archive').create('tar', [{name: '../evil'}])")
  expect CarneError:
    discard runCode(
      "require('std/archive').create('tar', [{name: '/abs'}])")
  expect CarneError:
    discard runCode(
      "require('std/archive').create('tar', [], 'gz')")
  expect CarneError:
    discard runCode(
      "require('std/archive').decompress('gz', new Uint8Array([1,2,3]))")
  expect CarneError:
    discard runCode(
      "require('std/archive').list('/no/such/carne_archive_xyz')")
  expect CarneError:
    discard runCode(
      "require('std/archive').extract('/no/such/carne_archive_xyz', '/tmp/x')")
  expect CarneError:
    discard runCode(
      "require('std/archive').compressFile('gz', '/no/such/src', '/tmp/x')")
