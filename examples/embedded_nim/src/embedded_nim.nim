# Embedded Carne example: a Nim app using Carne purely as a JS engine
# (engine-only build — no stdlib feature, no pkg manager).
#
# Install/run:
#   clue install --depsOnly   # or: nimble install
#   clue build src/embedded_nim.nim
#   ./embedded_nim
#
# The thin API lives in `carne`'s library branch (src/carne.nim):
# `evalJs`/`runJsFile` raise on JS failure, `tryEvalJs`/`tryRunJsFile`
# return (ok, output, error) instead.

import std/strutils
import carne

proc sumViaJs(a, b: int): int =
  ## Call back into JS and parse the completion value.
  let code = "let a = " & $a & ";\nlet b = " & $b & ";\na + b;"
  evalJs(code).parseInt()

when isMainModule:
  echo "1 + 2 = ", evalJs("1 + 2")
  echo "sumViaJs(19, 23) = ", sumViaJs(19, 23)

  let bad = tryEvalJs("class User {}\nUser();")
  echo "class-without-new ok=", bad.ok
  echo bad.error
