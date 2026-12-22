# Carne pkg imports: `require("pkg/<name>[/sub][@ver]")` and relative requires.
#
# Loads package JS as CommonJS: the file is wrapped in
# `(function(module, exports) { ... })` and called; `module.exports` is
# returned and cached per spec. The exports object is cached *before*
# the call, so circular requires see partial exports like Node. Like
# std instances, cached values are referenced from `rt.instances` only
# (no extra GC protection).
#
# Wired via `pkgRequireHook` in ../modules so that module stays free of
# the package-manager dependency: tests link only what they import.
# v1 out of scope with explicit errors: ESM (import/export syntax),
# non-JS entries. Bare `require("name")` needs `--compat` (see
# `compatNpm` in ../modules): without it only `pkg/...` resolves.

import std/[os, strutils, tables]

import javascriptcore

import ../bridge
import ../modules
import ./pkgman
import ./addon
import ./resolve

proc loadJsFile*(ctx: JSContextRef; rt: Runtime; spec, path: string;
    exception: ptr JSValueRef): JSValueRef =
  ## CommonJS-loads one file, returns `module.exports`.
  var code: string
  try:
    code = readFile(path)
  except IOError as e:
    throwError(ctx, "require: cannot read \"" & spec & "\": " & e.msg,
      exception)
    return nil
  if looksEsm(code):
    throwError(ctx, "require: pkg \"" & spec &
      "\" uses ESM (import/export) - only CommonJS is supported",
      exception)
    return nil
  let moduleObj = newObject(ctx)
  let exportsObj = newObject(ctx)
  var setupEx: JSValueRef = nil
  setProp(ctx, moduleObj, "exports", exportsObj, addr setupEx)
  if setupEx != nil:
    throwError(ctx, "require: failed to initialize \"" & spec & "\"",
      exception)
    return nil
  rt.instances[spec] = exportsObj
  let wrapped = "(function(module, exports) {\n" & code & "\n})"
  var ex: JSValueRef = nil
  let fn = evalScript(ctx, wrapped, sourceURL = path, exception = ex)
  if ex != nil or fn == nil or not JSValueIsObject(ctx, fn) or
      not JSObjectIsFunction(ctx, cast[JSObjectRef](fn)):
    rt.instances.del(spec)
    let msg = if ex != nil: valueToString(ctx, ex) else: "not a function"
    throwError(ctx, "require: failed to load \"" & spec & "\": " & msg,
      exception)
    return nil
  rt.moduleStack.add(path.parentDir())
  try:
    var callEx: JSValueRef = nil
    var args: array[2, JSValueRef]
    args[0] = moduleObj
    args[1] = exportsObj
    discard JSObjectCallAsFunction(ctx, cast[JSObjectRef](fn), nil, 2,
      addr args[0], addr callEx)
    if callEx != nil:
      rt.instances.del(spec)
      throwError(ctx, "require: error in \"" & spec & "\": " &
        valueToString(ctx, callEx), exception)
      return nil
  finally:
    discard rt.moduleStack.pop()
  # `module.exports` may have been reassigned; that is the result.
  var getEx: JSValueRef = nil
  let key = newJSString("exports")
  defer: JSStringRelease(key)
  let finalExp = JSObjectGetProperty(ctx, moduleObj, key, addr getEx)
  if getEx != nil or finalExp == nil:
    rt.instances.del(spec)
    throwError(ctx, "require: failed to read exports of \"" & spec & "\"",
      exception)
    return nil
  rt.instances[spec] = finalExp
  finalExp

proc requirePkg(ctx: JSContextRef; rt: Runtime; spec: string;
    exception: ptr JSValueRef): JSValueRef =
  ## Resolves `pkg/<name>[@ver][/sub]` against the store and loads it.
  let res = resolvePkgModule(spec)
  if res.kind == rkMissing:
    throwError(ctx, res.error, exception)
    return nil
  if res.kind == rkAddon:
    loadAddonFile(ctx, rt, spec, res.path, exception)
  else:
    loadJsFile(ctx, rt, spec, res.path, exception)

proc requireRelative(ctx: JSContextRef; rt: Runtime; spec: string;
    exception: ptr JSValueRef): JSValueRef =
  ## Resolves `./x` against the requiring file's directory. Cache key is
  ## the absolute path so different spellings share one instance.
  if rt.moduleStack.len == 0:
    throwError(ctx, "require: relative import \"" & spec &
      "\" outside a package (only pkg files can use ./...)", exception)
    return nil
  let res = resolveRelativeModule(rt.moduleStack[^1], spec)
  if res.kind == rkMissing:
    throwError(ctx, res.error, exception)
    return nil
  if rt.instances.hasKey(res.cacheKey):
    return rt.instances[res.cacheKey]
  if res.kind == rkAddon:
    return loadAddonFile(ctx, rt, res.cacheKey, res.path, exception)
  loadJsFile(ctx, rt, res.cacheKey, res.path, exception)

proc pkgRequireImpl(ctx: JSContextRef; spec: string;
    exception: ptr JSValueRef): JSValueRef =
  let rt = currentRt()
  if rt == nil:
    throwError(ctx, "require: no runtime", exception)
    return nil
  if rt.instances.hasKey(spec):
    return rt.instances[spec]
  if spec.startsWith("pkg/"):
    return requirePkg(ctx, rt, spec, exception)
  requireRelative(ctx, rt, spec, exception)

proc initPkgLoader*(cfg: DatpkgrConfig) =
  ## Binds `require("pkg/...")` to `cfg` (tests pass a fixture home).
  setPkgLoaderConfig(cfg)
  pkgRequireHook = pkgRequireImpl

proc initPkgLoaderLazy*() =
  ## Binary wiring: the CARNE_HOME config is built on the first pkg
  ## require, so plain `carne run` never touches the home dir for
  ## std-only scripts.
  pkgRequireHook = pkgRequireImpl
