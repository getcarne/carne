import std/[os, unittest]
import carne/runtime

# Native file mode (`carne run`, `allowExprResult = false`) completion
# hygiene: bare `any`-typed statements must discard their values.
# Without `features.vancode.discardAny` (see `tests/config.nims`),
# `any` matches `void` in `sameType`, so no `opcDiscard` is emitted
# and whatever lands on top of the stack at halt — e.g. a leaked
# subscript value, or a routed defect after a later try/catch —
# surfaces as program output. (Typed bare calls stay a strict-mode
# compile error; only `any` — the JS-dynamic case — discards.)

suite "native file mode discards bare any-typed statements":

  test "bare subscripts print nothing extra":
    let dir = getTempDir() / "carne_test_filemode"
    removeDir(dir)
    createDir(dir)
    let path = dir / "leak.js"
    writeFile(path, "const a = [7, 8];\na[0];\na[1];\n")
    let res = runFileEx(path, engine = ekNative)
    check res.code == 0
    check res.output == ""
    removeDir(dir)
