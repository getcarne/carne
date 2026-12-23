import std/[os, strutils, unittest]

import carne/runtime
import carne/pkg/build

test "native addon builds with carne build and loads via require":
  let dir = getTempDir() / "carne_vancode_addon_test"
  if dirExists(dir):
    removeDir(dir)
  createDir(dir)
  defer: removeDir(dir)
  let src = currentSourcePath.parentDir() / ".." / "examples" / "addon" /
    "native" / "hello.nim"
  let dest = dir / "hello.addon"
  check buildCommand(src, dest) == 0
  check fileExists(dest)
  let res = runCodeEx("""
const h = require("./hello.addon");
let msg = "";
try { h.add("x", 1); } catch (e) { msg = e.message; }
h.hello() + "|" + h.hello("ada") + "|" + h.add(2, 3) + "|" + msg;
""", baseDir = dir)
  check res.code == 0
  check res.output.contains("Hello, world!|Hello, ada!|5|")
  check res.output.contains(
    "type mismatch parameter: `a`. Got `string`, expected `integer`")
  # second require in a fresh run reuses the loaded library with a
  # fresh exports object
  let again = runCodeEx("require('./hello.addon').add(40, 2);",
    baseDir = dir)
  check again.code == 0
  check again.output == "42"
