# Pure catalog of native (Nim/JavaScriptCore-backed) std modules.
#
# The native vanjit JS engine can load JS-source std modules from the
# std store, but not these JavaScriptCore bridge modules. Keeping the
# names in a pure module lets the native loader classify them without
# importing javascriptcore or pulling the full std implementation graph.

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
