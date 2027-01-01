# Pure package/module path helpers shared by the JavaScriptCore and
# native vancode loaders. No JavaScriptCore dependency.

import std/[os, strutils]

const addonExts* = [".addon", ".so", ".dylib", ".node"]
  ## Loadable native addon extensions. `.addon` is the canonical,
  ## platform-independent name (`carne build` emits it); platform
  ## files and Node-style `.node` load as-is.

proc isAddonPath*(path: string): bool =
  ## True when `path` names a native addon by extension.
  let ext = splitFile(path).ext
  for e in addonExts:
    if ext == e:
      return true
  false

proc isCompatBare*(spec: string): bool =
  ## Bare package shape for --compat: not a path, URL, or builtin
  ## scheme. Everything else (scoped names, subpaths, `@ver` pins)
  ## passes through to the pkg loader, which validates.
  if spec.len == 0 or spec[0] in {'/', '.', '\\'}:
    return false
  if "://" in spec or spec.startsWith("node:"):
    return false
  true

proc insideDir*(root, candidate: string): bool =
  ## True when `candidate` resolves inside `root` (both through
  ## realpath, so symlinks pointing out fail closed). Non-existent
  ## paths fail closed too.
  try:
    let r = expandFilename(root)
    let p = expandFilename(candidate)
    p == r or p.startsWith(r & DirSep)
  except OSError:
    false
