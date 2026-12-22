# Pure catalog of native std module names.
#
# The vanjit JS engine serves these from Nim providers registered in
# `jsnative/native_std_registry.nim`; the JSC engine serves them from
# the JavaScriptCore bridge modules in `std/`. Keeping the names in a
# pure module lets the loaders classify specs without importing
# javascriptcore or pulling the full std implementation graph.

const nativeStdNames* = [
  "std/env", "std/os", "std/archive", "std/yaml", "std/toml", "std/ical",
  "std/plist", "std/vcard", "std/feed", "std/csv", "std/xml", "std/html",
  "std/markdown", "std/sql", "std/crypto", "std/path", "std/css",
  "std/diff", "std/gettext", "std/mimetype", "std/benchmark", "std/qr",
  "std/svg", "std/http", "std/ws", "std/tcp", "std/udp", "std/uuid",
  "std/nanoid", "std/watcher", "std/terminal", "std/db/driver",
  "std/buffer"
]

proc isNativeStd*(spec: string): bool =
  ## True when `spec` names a native Nim std module. Matches the
  ## `registerStd` names in `std/all.nim`; keep both lists in sync.
  for name in nativeStdNames:
    if name == spec:
      return true
  false
