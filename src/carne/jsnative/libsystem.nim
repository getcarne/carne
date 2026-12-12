# Carne native JS: system library (tim `loadLibrary` shape).
#
# Single entry point for building the `jsnative` module. Mirrors
# tim's `engine/stdlib/libsystem.loadLibrary` step for step:
# - `newModule("jsnative", ...)` like `newModule("system", ...)`
# - `initSystemTypes` / `initSystemOps` (same calls tim makes)
# - host surface via `host` section registrars (ForeignProc bodies stay
#   in `host.nim`; registration order lives here, following the
#   classlib table: base, operators, patterns, namespaces, prototypes,
#   classes). JIT fast bridges register here too, with the bridge
#   bodies exported from `host`.
# - class-table coverage: every impl the `classlib` registry names must
#   resolve in the finished module (the table is the single source of
#   truth for the JS-visible surface, so a missing registration fails
#   every native run loudly instead of degrading to `undefined`)
# - `classlib.validateRegistry` (static table consistency: cids,
#   bases, arities, callback separation)
#
# Next: table-driven `addProc` loops over the classlib rows, with host
# keeping the impl bodies as named `ForeignProc`s. A further follow-up
# can materialize builtin class objects with the user-class metadata
# shape (`wires.genClassDef` name/cid/base/ctor/__new/methods/statics);
# the registry section of `classlib` already carries the identity half
# (cids, bases, ctor kinds) for that.

import ./wires
import std/[options, tables, random]
import pkg/vancode/interpreter/[chunk, sym]
import pkg/vancode/interpreter/stdlib/syslib
import pkg/vancode/interpreter/jit/[jit_values, compiler_bridge]
import ./host
import ./classlib

proc loadLibrary*(script: Script, sourceURL: string,
    argv: seq[string] = @[]): Module =
  ## Create and initialize the `jsnative` module (tim `loadLibrary`
  ## shape). `sourceURL` names the entry script; `argv` is captured
  ## per run for `process.argv`. Raises `CatchableError` when the
  ## class table names an impl the module does not register.
  result = newModule("jsnative", some(sourceURL))
  result.initSystemTypes()
  script.initSystemOps(result)
  # JIT fast bridges (bodies in `host.nim`): keyed by (name, arity),
  # both the registration spelling and the lowered runtime name.
  for (nm, ar, fn) in [("arrCmp", 4, fastArrCmp), ("arrcmp", 4, fastArrCmp),
      ("optIdx", 2, fastOptIdx), ("optidx", 2, fastOptIdx),
      ("optSet", 3, fastOptSet), ("optset", 3, fastOptSet),
      ("jsAdd", 2, fastAdd), ("jsadd", 2, fastAdd),
      ("jsLenOf", 1, fastLenOf), ("jslenof", 1, fastLenOf)]:
    registerJitForeignFast(nm, JitForeignFast(arity: ar,
      bridgeFn: cast[pointer](fn)))
  randomize()
  registerJsBase(script, result, argv)
  registerJsOperators(script, result)
  registerJsPatterns(script, result)
  registerJsNamespaces(script, result)
  registerJsPrototypes(script, result)
  registerJsClasses(script, result)
  validateRegistry()
  for impl in hostImplNames():
    # Registration keys are `lowerName`d by `newProc`, so the check
    # normalizes the same way instead of guessing case.
    if not result.functions.hasKey(lowerName(impl)):
      raise newException(CatchableError,
        "jsnative: class table impl not registered: " & impl)
