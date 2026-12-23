# Engine-neutral package and relative CommonJS module resolution.
#
# Shared by the JavaScriptCore loader and the native vancode loader. This
# module has no JavaScriptCore dependency; it only maps specs to files and
# classifies the result.

import std/[atomics, locks, options, os, strutils]

import ./pkgman
import ./paths

type
  ResolvedKind* = enum
    rkJsFile
    rkAddon
    rkMissing

  ResolvedModule* = object
    kind*: ResolvedKind
    path*: string
    cacheKey*: string
    error*: string
      ## Full user-facing error message when `kind == rkMissing`.

var pkgLoaderCfg: DatpkgrConfig = nil

var resolveLock: Lock
var resolveLockState: Atomic[int]
  ## Process-wide package resolution lock. The package store is not
  ## thread-safe, so concurrent workers serialize resolution. Loading and
  ## running modules stays per-runtime and happens after the lock is
  ## released.

proc ensureResolveLock() =
  if resolveLockState.load(moAcquire) != 2:
    if resolveLockState.exchange(1, moAcquireRelease) == 0:
      initLock(resolveLock)
      resolveLockState.store(2, moRelease)
    else:
      while resolveLockState.load(moAcquire) != 2:
        cpuRelax()

proc setPkgLoaderConfig*(cfg: DatpkgrConfig) =
  pkgLoaderCfg = cfg

proc getPkgLoaderConfig*(): DatpkgrConfig =
  pkgLoaderCfg

proc platformTag(): string =
  let osName =
    when defined(macosx): "macos"
    elif defined(linux): "linux"
    else: hostOS
  let archName =
    when defined(arm64): "arm64"
    elif defined(amd64): "x86_64"
    else: hostCPU
  osName & "-" & archName

proc looksEsm*(code: string): bool =
  ## Line-anchored import/export keyword heuristic (`//` comments
  ## skipped). Block comments and strings can fool it; v1 accepts that.
  for line in code.splitLines():
    let t = line.strip()
    if t.startsWith("//"):
      continue
    for kw in ["import", "export"]:
      if t.startsWith(kw):
        if t.len == kw.len:
          return true
        if t[kw.len] in {' ', '\t', '{', '*', '"', '\''}:
          return true
  false

proc missing(error: string): ResolvedModule =
  ResolvedModule(kind: rkMissing, error: error)

proc classifyPath(path: string): ResolvedModule =
  result.path = path
  result.cacheKey = normalizedPath(path)
  if isAddonPath(path):
    result.kind = rkAddon
  else:
    result.kind = rkJsFile

type
  ParsedPkgSpec = object
    name: string
    ver: string
    rest: string
    ok: bool
    error: string

proc parsePkgSpec(spec: string): ParsedPkgSpec =
  if not spec.startsWith("pkg/"):
    return ParsedPkgSpec(error: "require: unknown module \"" & spec & "\"")
  let tail = spec["pkg/".len .. ^1]
  var head, rest: string
  if tail.startsWith("@"):
    let slash1 = tail.find('/')
    if slash1 <= 1 or slash1 == tail.high:
      return ParsedPkgSpec(
        error: "require: unknown module \"" & spec & "\"")
    let slash2 = tail.find('/', slash1 + 1)
    if slash2 < 0:
      head = tail
      rest = ""
    else:
      head = tail[0 ..< slash2]
      rest = tail[slash2 + 1 .. ^1]
  else:
    let slash = tail.find('/')
    head = if slash < 0: tail else: tail[0 ..< slash]
    rest = if slash < 0: "" else: tail[slash + 1 .. ^1]
  let at = head.find('@', if tail.startsWith("@"): 1 else: 0)
  var name = head
  var ver = ""
  if at >= 0:
    name = head[0 ..< at]
    ver = head[at + 1 .. ^1]
  if name.len == 0 or name == "." or name == ".." or '\0' in name or
      '\\' in name:
    return ParsedPkgSpec(
      error: "require: unknown module \"" & spec & "\"")
  # Fail closed on malformed pins: an empty or dot-only version would
  # otherwise silently fall back to the latest installed version, and
  # a second `@` makes the pin ambiguous.
  if at >= 0 and (ver.len == 0 or ver == "." or ver == ".." or
      '@' in ver or '\\' in ver or '\0' in ver):
    return ParsedPkgSpec(error: "require: invalid package version in \"" &
      spec & "\"")
  # Any `..` segment in the subpath is rejected outright, even one that
  # would stay inside the package: `pkg/<name>/sub/...` never leaves the
  # package root. The resolver re-checks this plus symlink containment.
  for seg in rest.split('/'):
    if seg == ".." or '\0' in seg:
      return ParsedPkgSpec(error: "require: invalid package path \"" &
        spec & "\"")
  ParsedPkgSpec(name: name, ver: ver, rest: rest, ok: true)

proc resolvePkgModule*(spec: string): ResolvedModule =
  ## Resolve `pkg/<name>[@ver][/sub]` against the configured package store.
  let parsed = parsePkgSpec(spec)
  if not parsed.ok:
    return missing(parsed.error)
  var path = ""
  var err = ""
  ensureResolveLock()
  withLock resolveLock:
    if pkgLoaderCfg == nil:
      pkgLoaderCfg = newCarnePkgConfig(ensureSource = false)
    let root = pkgLoaderCfg.resolveInstalledPath(parsed.name, parsed.ver)
    if root.len == 0 or not dirExists(root):
      err = "require: unknown package \"" & spec &
        "\" (is it installed? see `carne pkg list`)"
    else:
      let sub = if parsed.rest.len > 0: "/" & parsed.rest else: ""
      let resolved = pkgLoaderCfg.resolvePkgImport(
        "pkg/" & parsed.name & sub, parsed.ver)
      if resolved.isNone:
        err = "require: package \"" & spec &
          "\" has no loadable entry (no main/exports/index.js)"
      else:
        path = resolved.get
  if err.len > 0:
    return missing(err)
  classifyPath(path)

proc resolveRelativeModule*(importerDir, spec: string): ResolvedModule =
  ## Resolve `./x`/`../x` against the requiring file's directory. Native
  ## addons are classified separately; JS candidates use the same
  ## `x`, `x.js`, `x/index.js` order as Node/CommonJS.
  if importerDir.len == 0:
    return missing("require: relative import \"" & spec &
      "\" outside a package (only pkg files can use ./...)")
  let joined = normalizedPath(importerDir / spec)
  let tag = platformTag()
  for cand in [joined, joined & "." & tag & ".addon",
      joined & ".addon", joined & ".node"]:
    if isAddonPath(cand) and fileExists(cand):
      if not insideDir(importerDir, cand):
        return missing("require: cannot find \"" & spec & "\"")
      return classifyPath(cand)
  for cand in [joined, joined & ".js", joined / "index.js"]:
    if fileExists(cand):
      return classifyPath(cand)
  missing("require: cannot find \"" & spec & "\"")

proc resolveSpec*(spec, importerDir: string,
    compat: bool = false): ResolvedModule =
  ## Resolve a package, relative, or (under `--compat`) bare spec.
  if spec.startsWith("pkg/"):
    return resolvePkgModule(spec)
  if spec.startsWith("./") or spec.startsWith("../") or
      spec == "." or spec == "..":
    return resolveRelativeModule(importerDir, spec)
  if compat and isCompatBare(spec):
    return resolvePkgModule("pkg/" & spec)
  missing("require: unknown module \"" & spec & "\"")
