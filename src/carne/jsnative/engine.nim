# Carne native JS engine: engine selection.
#
# JSC remains the default. `--native` selects the pure-Nim
# VanCode pipeline in `jsnative/runtime`.

type
  EngineKind* = enum
    ekJsc    ## JavaScriptCore (default, full std/require/async).
    ekNative ## Pure-Nim VanCode interpreter (sync subset, experimental).
