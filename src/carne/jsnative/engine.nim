# Carne JS engine selection.
#
# JSC remains the default. `--vanjit` selects the pure-Nim vanjit
# pipeline in `jsnative/runtime`. The old VanCode native engine
# (`ekNative` / `--native`) has been removed.

type
  EngineKind* = enum
    ekJsc    ## JavaScriptCore (default, full std/require/async).
    ekVanjit ## Pure-Nim vanjit engine via the JS adapter (sync subset; CommonJS require for relative/pkg/JS std modules).
