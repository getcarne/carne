# Carne native JS: libsystem-level `require` and CommonJS loading.
#
# `require` is registered by libsystem (`registerJsRequire`, called from
# `loadLibrary`) as an ordinary foreign function, so it is available in
# every native run by default and its argument is a full expression
# evaluated by the VM (`require(name)`, `require("std/" & name)`, ...).
# The parser needs no special case: plain identifier calls already emit
# generic `nkCall` nodes and `ttyAny` results stay dynamic.
#
# Dispatch mirrors the JSC path (`src/carne/modules.nim` requireImpl and
# `src/carne/pkg/loader.nim`):
#   cache -> pkg/<name> (hook, see below) -> relative ./ ../ ->
#   native Nim std builders -> JS std store (~/.carne/std/js) ->
#   --compat bare names -> unknown module error.
#
# JS files execute in a child Script+Module pair (the VanCode import
# pattern: host procs are shared by prefix copy, the file's own
# declarations stay isolated in the child module). The body compiles
# as a script chunk, so top-level vars are module globals accessible
# from nested functions; `module`, `exports`, `__filename` and
# `__dirname` are predeclared globals in the child module, bound in
# vm.globals (name-keyed, VanCode's model) around the reentrant
# `interpret` on the run VM (state.vm, set by jsnative/runtime) and
# restored afterwards so nested loads do not clobber the importer.
# Caveat inherited from that model: same-named top-level variables in
# different loaded files share one vm.globals slot. Exported function
# values carry (procId, procScript) and resolve through the root
# script's `scripts` table / vm.importedModules. The cache is seeded
# with the initial exports object before execution, so circular
# requires see partial exports like Node.
#
# Native addons (.addon/.node) are JSC ABI and cannot run here: they
# fail with a clear error. Async std modules (http/ws/tcp/udp/db, ...)
# have no native builders yet and fail as unknown modules.
#
# Errors raise CatchableError with `require: ...` messages; the VM
# converts them to JS Error objects (catchable in JS), matching the
# host-wide contract in host.nim.

import ./wires
import std/[os, options, strutils, tables]
import pkg/vancode/interpreter/[ast, chunk, codegen, sym, value, vm]
import pkg/vancode/interpreter/stdlib/[syslib, utils]
import ../modules
import ./host
import ./parser

type
  NativeStdBuilder* = proc(state: NativeRequireState): Value {.closure.}
    ## Builds one native std namespace object (fields are proc values
    ## referencing procs registered at loadLibrary time).

  NativePkgHook* = proc(name, ver, rest: string): string {.closure.}
    ## Resolves a parsed pkg spec to an absolute entry path, "" when
    ## unresolvable. Wired by the binary (carne.nim main) over pkgman,
    ## keeping this module free of the datpkgr/threadpool graph; nil
    ## in library/tests that do not wire it.

  NativeRequireState* = ref object
    ## Per-run require state, captured by the `require` foreign proc.
    ## One VM and one root script per run, so no locking needed.
    rootScript*: Script
    rootModule*: Module
    rootFile*: string
      ## Root main chunk file: procScript for std proc values.
    hostProcCount*: int
      ## Root procs before the entry script compiles (host surface).
    hostKeys*: seq[string]
      ## Root module function keys at the same point (copied to child
      ## modules so loaded files see the host surface, not entry code).
    cache*: Table[string, Value]
      ## Spec-keyed for std/pkg, absolute-path-keyed for relative.
    moduleStack*: seq[string]
      ## Directory of the file currently executing (relative base).
    home*: string
    argv*: seq[string]
    compat*: bool
    vm*: Vm
      ## Run VM, set by jsnative/runtime between VM creation and
      ## interpret; nil outside a run.
    stdBuilders*: Table[string, NativeStdBuilder]
    stdPids*: Table[string, int]
      ## Mangled internal name -> root script proc id (std builders).

var nativePkgHook*: NativePkgHook = nil
  ## Set once by the binary before the first native run (same contract
  ## as modules.pkgRequireHook on the JSC side).

const nativeKnownJsStd = ["colors", "str", "test", "db", "url", "bson"]
  ## Well-known JS std modules (mirrors pkg/stdsync stdKnownJs):
  ## a missing store file for one of these gets the `carne std init`
  ## hint instead of the plain unknown-module error.

proc newNativeRequireState*(baseDir = "", argv: seq[string] = @[]):
    NativeRequireState =
  ## Fresh per-run state. `baseDir` is the entry file's directory
  ## ("" for inline eval, where relative requires fail like JSC).
  var stack: seq[string] = @[]
  if baseDir.len > 0:
    let dir = if fileExists(baseDir): baseDir.parentDir else: baseDir
    stack = @[dir.absolutePath]
  NativeRequireState(
    cache: initTable[string, Value](),
    moduleStack: stack,
    home: getEnv("CARNE_HOME", getHomeDir() / ".carne"),
    argv: argv,
    stdBuilders: initTable[string, NativeStdBuilder](),
    stdPids: initTable[string, int]())

proc platformTag(): string =
  ## `<os>-<arch>` for addon probe file names (mirrors bridge).
  let osName =
    when defined(macosx): "macos"
    elif defined(linux): "linux"
    else: hostOS
  let archName =
    when defined(arm64): "arm64"
    elif defined(amd64): "x86_64"
    else: hostCPU
  osName & "-" & archName

proc isAddonFile(path: string): bool =
  for ext in [".addon", ".node", ".so", ".dylib"]:
    if path.endsWith(ext):
      return true
  false

proc jsKindName*(v: Value): string =
  if v == nil or v.typeId == tyNil:
    return "undefined"
  case v.typeId
  of tyBool: "boolean"
  of tyInt, tyFloat: "number"
  of tyString: "string"
  of tyArrayObject: "array"
  of tyProc: "function"
  else: "object"

proc requireError(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc declareCjsGlobals(childModule: Module) =
  ## Predeclare the CommonJS wrapper names as child-module globals so
  ## the body resolves them via LoadG/StoreG (vm.globals slots).
  for name in ["module", "exports", "__filename", "__dirname"]:
    let sym = newSym(skVar, ast.newIdent(name))
    sym.varTy = childModule.sym"any"
    sym.varLocal = false
    sym.varSet = true
    discard childModule.addVariable(sym, sym.name)

proc loadJsModule(state: NativeRequireState; key, path: string): Value =
  ## CommonJS-loads one file (child script + wrapper proc), returns
  ## `module.exports`. Cache seeded before execution for cycles.
  if state.cache.hasKey(key):
    return state.cache[key]
  var code: string
  try:
    code = readFile(path)
  except IOError as e:
    raise requireError("require: cannot read \"" & key & "\": " & e.msg)
  var program: Ast
  try:
    program = parseJsToVanCode(code, path)
  except JsParseError as e:
    raise requireError("require: failed to load \"" & key & "\": " &
      path & "\n" & lineContext(code, e.ln, e.col) &
      "\nError (" & $e.ln & ":" & $e.col & ") " & e.msg)
  # Child script/module (VanCode import pattern): host procs shared by
  # prefix copy with aligned ids, file declarations isolated.
  let childChunk = newChunk(path)
  let childScript = newScript(childChunk)
  if state.hostProcCount > 0:
    childScript.procs = state.rootScript.procs[0 ..< state.hostProcCount]
  childScript.stdpos = state.rootScript.stdpos
  let childModule = newModule(path.extractFilename, some(path))
  let sysMod = state.rootModule.systemModule()
  if sysMod != nil:
    discard childModule.load(sysMod)
  else:
    childModule.initSystemTypes()
  for k in state.hostKeys:
    if state.rootModule.functions.hasKey(k):
      childModule.functions[k] = state.rootModule.functions[k]
  state.rootScript.scripts[path] = childScript
  declareCjsGlobals(childModule)
  # Compile the body as the child script chunk.
  var gen = initCompiler(childScript, childModule, childChunk, nil, nil)
  when compiles(gen.withStrictTypes(false)):
    discard gen.withStrictTypes(false)
  gen.allowExprResult = false
  try:
    gen.genScript(program, none(string))
  except Exception as e:
    raise requireError("require: failed to load \"" & key & "\": " & e.msg)
  let exportsObj = initObject(tyObjectStorage, 0)
  let moduleObj = initObject(tyObjectStorage, 1)
  moduleObj.objectVal.keys = @["exports"]
  moduleObj.objectVal.fields[0] = exportsObj.toStorage()
  state.cache[key] = exportsObj
  if state.vm == nil:
    raise requireError("require: native VM unavailable")
  state.vm.importedModules[path] = childScript
  # Bind CJS globals (saved/restored: nested loads rebind the same
  # name-keyed slots, the importer must see its own afterwards).
  var saved: seq[tuple[key: string, had: bool, val: Value]] = @[]
  for k in ["module", "exports", "__filename", "__dirname"]:
    saved.add((k, state.vm.globals.hasKey(k),
      state.vm.globals.getOrDefault(k)))
  state.vm.globals["module"] = moduleObj
  state.vm.globals["exports"] = exportsObj
  state.vm.globals["__filename"] = initValue(path)
  state.vm.globals["__dirname"] = initValue(path.parentDir)
  state.moduleStack.add(path.parentDir)
  try:
    discard state.vm.interpret(childScript, childChunk)
  except NativeExit:
    raise
  except Exception as e:
    state.cache.del(key)
    raise requireError("require: error in \"" & key & "\": " & e.msg)
  finally:
    for (k, had, val) in saved:
      if had:
        state.vm.globals[k] = val
      else:
        state.vm.globals.del(k)
    discard state.moduleStack.pop()
  let finalExp = classField(moduleObj, "exports")
  result = if finalExp == nil: exportsObj else: finalExp
  state.cache[key] = result

proc requireRelativeNative(state: NativeRequireState; spec: string): Value =
  ## `./x` against the requiring file's directory. Cache key is the
  ## absolute path so different spellings share one instance (mirrors
  ## pkg/loader requireRelative, minus addon loading).
  if state.moduleStack.len == 0:
    raise requireError("require: relative import \"" & spec &
      "\" outside a package (only pkg files can use ./...)")
  let joined = normalizedPath(state.moduleStack[^1] / spec)
  for cand in [joined, joined & "." & platformTag() & ".addon",
      joined & ".addon", joined & ".node"]:
    if isAddonFile(cand) and fileExists(cand):
      raise requireError("require: native addons are not supported " &
        "under --native (\"" & spec & "\")")
  for cand in [joined, joined & ".js", joined / "index.js"]:
    if fileExists(cand):
      let abs = cand.absolutePath
      return state.loadJsModule(abs, abs)
  raise requireError("require: cannot find \"" & spec & "\"")

proc requirePkgNative(state: NativeRequireState; spec: string): Value =
  ## `pkg/<name>[@ver][/sub]` against the store via the wired hook.
  ## Parsing/validation mirrors pkg/loader requirePkg.
  let tail = spec["pkg/".len .. ^1]
  var head, rest: string
  if tail.startsWith("@"):
    let slash1 = tail.find('/')
    if slash1 <= 1 or slash1 == tail.high:
      raise requireError("require: unknown module \"" & spec & "\"")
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
    raise requireError("require: unknown module \"" & spec & "\"")
  if at >= 0 and (ver.len == 0 or ver == "." or ver == ".." or
      '@' in ver or '\\' in ver or '\0' in ver):
    raise requireError("require: invalid package version in \"" &
      spec & "\"")
  for seg in rest.split('/'):
    if seg == ".." or '\0' in seg:
      raise requireError("require: invalid package path \"" & spec & "\"")
  if nativePkgHook == nil:
    raise requireError("require: package imports need pkg/loader (" &
      spec & ")")
  let path = nativePkgHook(name, ver, rest)
  if path.len == 0:
    raise requireError("require: unknown package \"" & spec &
      "\" (is it installed? see `carne pkg list`)")
  if isAddonFile(path):
    raise requireError("require: native addons are not supported " &
      "under --native (\"" & spec & "\")")
  state.loadJsModule(spec, path.absolutePath)

proc isCompatBare(spec: string): bool =
  ## Bare package shape for --compat (mirrors modules.isCompatBare).
  if spec.len == 0 or spec[0] in {'/', '.', '\\'}:
    return false
  if "://" in spec or spec.startsWith("node:"):
    return false
  true

proc nativeRequire*(state: NativeRequireState; spec: string): Value =
  ## One `require(spec)` dispatch. Raises CatchableError (converted to
  ## a JS Error by the VM) on every failure path.
  if state.cache.hasKey(spec):
    return state.cache[spec]
  if spec.startsWith("pkg/"):
    return state.requirePkgNative(spec)
  if spec.startsWith("./") or spec.startsWith("../") or
      spec == "." or spec == "..":
    return state.requireRelativeNative(spec)
  if state.stdBuilders.hasKey(spec):
    result = state.stdBuilders[spec](state)
    state.cache[spec] = result
    return result
  if spec.startsWith("std/"):
    let name = spec[4 .. ^1]
    let path = state.home / "std" / "js" / (name & ".js")
    if fileExists(path):
      return state.loadJsModule(spec, path.absolutePath)
    if name in nativeKnownJsStd:
      raise requireError("require: \"" & spec & "\" is not installed" &
        " (run `carne std init`)")
    raise requireError("require: unknown module \"" & spec & "\"")
  if (state.compat or compatNpm) and isCompatBare(spec):
    return state.nativeRequire("pkg/" & spec)
  raise requireError("require: unknown module \"" & spec & "\"")

proc requireForeign(state: NativeRequireState): ForeignProc =
  result = proc (args: StackView, argc: int): Value =
    if argc != 1:
      raise requireError("require: expected 1 argument(s), got " & $argc)
    let v = args[0]
    if v == nil or v.typeId != tyString or v.stringVal == nil:
      raise requireError("require: type mismatch parameter: `spec`. " &
        "Got `" & jsKindName(v) & "`, expected `string`")
    state.nativeRequire(strFlat(v))

proc registerJsRequire*(script: Script, module: Module,
    state: NativeRequireState) =
  ## Registers the libsystem `require` function and snapshots the host
  ## surface (proc count + function keys) that child modules inherit.
  ## Call last from loadLibrary, after every other registrar.
  state.rootScript = script
  state.rootModule = module
  state.rootFile = script.mainChunk.file
  script.addProc(module, "require", @[paramDef("spec", ttyAny)], ttyAny,
    impl = requireForeign(state))
  state.hostProcCount = script.procs.len
  state.hostKeys = @[]
  for k in module.functions.keys:
    state.hostKeys.add(k)
