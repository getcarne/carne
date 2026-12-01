# Carne native JS: VanCode wires (Voodoo macro extensions).
#
# Mirrors `dfkup/src/lang/transformers.nim`: VanCode AST/Codegen/VM are
# extended at compile time through `pkg/voodoo/extensibles`.
# The parser deliberately desugars JS to base nodes
# (`nkVar/nkLet/nkConst/nkIf/nkWhile/nkCall/nkInfix/...`), so no custom
# nodes are needed yet: arrows become `nkProc`, templates/`??`/ternary
# become `+`/`nkIf` chains, `for-of` becomes indexed `while`, `?.`
# becomes `optGet`/`optIdx` host calls. This module is the home for the
# wires desugaring cannot reach (see plans/js-native-vancode.md):
#
# - `nkClassDef` + `extendModule` `genClassDef` (prototype model)
# - `extendCaseStmt "codegenGetField"` for `this`/dynamic member lookup
#   (would retire `optGet` and fix field-0 fallback reads on `any`)
# - exception opcodes + `nkTry` (throw/try/catch/finally)
# - dynamic dispatch for operators on `any`-typed values (retire the
#   `forceAddProc` fallbacks and the int-family substitution crashes)
# - `nkSwitch`, `nkForInOf`, ESM module nodes
#
# Kept imported by `jsnative/runtime` so the extension site stays wired
# even while empty (same pattern as dfkup re-exporting transformers).

import pkg/voodoo/extensibles

const
  CodegenModule* = "vancode/interpreter/codegen.nim"

# Intentionally no `extendEnum`/`extendCase` yet: Phase 0 stays on base
# VanCode nodes. Add JS nodes here when the parser starts emitting them.
