# Native std/os provider for the vanjit JS engine.
#
# Synchronous filesystem, path, process-info and exec helpers. Async
# `spawn` is not part of the vanjit sync subset yet.

import std/[algorithm, os, osproc, times]

import vanjit/abi/value
import vanjit/abi/instr
import vanjit/frontend/symbols
import vanjit/ffi/client

import ./nativebridge

proc setNumberProp(rt: Runtime, obj: Value, name: string, v: int64) =
  if v >= int64(low(int32)) and v <= int64(high(int32)):
    setProp(rt, obj, name, int32Value(int32(v)))
  else:
    setProp(rt, obj, name, doubleValue(float64(v)))

proc kindName(pc: PathComponent): string =
  case pc
  of pcFile: "file"
  of pcDir: "dir"
  of pcLinkToFile, pcLinkToDir: "symlink"

proc toMs(t: times.Time): int64 =
  int64(t.toUnix()) * 1000 + int64(t.nanosecond div 1_000_000)

proc permsToMode(perms: set[FilePermission]): int =
  if fpUserRead in perms: result += 0o400
  if fpUserWrite in perms: result += 0o200
  if fpUserExec in perms: result += 0o100
  if fpGroupRead in perms: result += 0o040
  if fpGroupWrite in perms: result += 0o020
  if fpGroupExec in perms: result += 0o010
  if fpOthersRead in perms: result += 0o004
  if fpOthersWrite in perms: result += 0o002
  if fpOthersExec in perms: result += 0o001

proc modeToPerms(mode: int): set[FilePermission] =
  let m = mode and 0o777
  if (m and 0o400) != 0: result.incl(fpUserRead)
  if (m and 0o200) != 0: result.incl(fpUserWrite)
  if (m and 0o100) != 0: result.incl(fpUserExec)
  if (m and 0o040) != 0: result.incl(fpGroupRead)
  if (m and 0o020) != 0: result.incl(fpGroupWrite)
  if (m and 0o010) != 0: result.incl(fpGroupExec)
  if (m and 0o004) != 0: result.incl(fpOthersRead)
  if (m and 0o002) != 0: result.incl(fpOthersWrite)
  if (m and 0o001) != 0: result.incl(fpOthersExec)

proc mkdirRecursive(path: string) =
  var missing: seq[string] = @[]
  var cur = path
  while cur.len > 0 and not dirExists(cur) and not fileExists(cur):
    missing.add(cur)
    let parent = parentDir(cur)
    if parent == cur:
      break
    cur = parent
  for i in countdown(missing.high, 0):
    createDir(missing[i])

proc removeDirRecursive(path: string) =
  var files: seq[string] = @[]
  for p in walkDirRec(path, yieldFilter = {pcFile, pcLinkToFile,
      pcLinkToDir}, followFilter = {}):
    files.add(p)
  var dirs: seq[string] = @[]
  for p in walkDirRec(path, yieldFilter = {pcDir}, followFilter = {}):
    dirs.add(p)
  for f in files:
    removeFile(f)
  dirs.sort(proc(a, b: string): int = cmp(b.len, a.len))
  for d in dirs:
    removeDir(d)
  removeDir(path)

proc hostOsName(): string =
  when defined(macosx): "macos"
  elif defined(linux): "linux"
  else: hostOS

proc hostArchName(): string =
  when defined(arm64): "arm64"
  elif defined(amd64): "x86_64"
  else: hostCPU

proc bytesArg(rt: Runtime, v: Value, fname: string): string =
  ## `writeFileBytes` data arg: string bytes or a number array.
  ## Raises CatchableError with the old message shapes.
  if isStringValue(v):
    return asString(rt, v)
  if isArrayValue(v):
    var data = newString(arrayLength(v))
    for i in 0 ..< arrayLength(v):
      let item = arrayGet(v, i)
      if isInt32(item) or isDouble(item):
        let n = int64(toNumberValue(item))
        data[i] = char(uint8(n and 0xFF))
      else:
        raise newException(CatchableError,
          fname & ": byte array entries must be numbers, got " &
          valueTypeName(rt, item))
    return data
  raise newException(CatchableError,
    fname & ": expected string or byte array for 'data', got " &
    valueTypeName(rt, v))

init proc(module: Module) =
  exportObject:

    module.registerFn readFile(path: string):
      ## os.readFile(path) -> string
      try:
        toJS(ctx, readFile(path))
      except CatchableError as e:
        return throwError(ctx, "readFile: " & e.msg, exception)

    module.registerFn readFileBytes(path: string):
      ## os.readFileBytes(path) -> array of byte numbers
      try:
        let data = readFile(path)
        let arr = newArrayValue(ctx, data.len)
        discard pushRoot(ctx, arr)
        for i in 0 ..< data.len:
          arrayPush(arr, int32Value(int32(uint8(data[i]))))
        discard popRoot(ctx)
        arr
      except CatchableError as e:
        return throwError(ctx, "readFileBytes: " & e.msg, exception)

    module.registerFn writeFile(path: string, data: string):
      ## os.writeFile(path, data) -> undefined
      try:
        writeFile(path, data)
      except CatchableError as e:
        return throwError(ctx, "writeFile: " & e.msg, exception)
      undefinedValue()

    module.registerFn writeFileBytes(path: string, data: Value):
      ## os.writeFileBytes(path, data) -> undefined
      try:
        writeFile(path, bytesArg(ctx, data, "writeFileBytes"))
      except CatchableError as e:
        return throwError(ctx, "writeFileBytes: " & e.msg, exception)
      undefinedValue()

    module.registerFn appendFile(path: string, data: string):
      ## os.appendFile(path, data) -> undefined
      try:
        var f = system.open(path, fmAppend)
        try:
          f.write(data)
        finally:
          f.close()
      except CatchableError as e:
        return throwError(ctx, "appendFile: " & e.msg, exception)
      undefinedValue()

    module.registerFn exists(path: string):
      ## os.exists(path) -> bool
      toJS(ctx, fileExists(path) or dirExists(path))

    module.registerFn isFile(path: string):
      ## os.isFile(path) -> bool
      toJS(ctx, fileExists(path))

    module.registerFn isDir(path: string):
      ## os.isDir(path) -> bool
      toJS(ctx, dirExists(path))

    module.registerFn readDir(path: string):
      ## os.readDir(path) -> array of {name, kind}
      try:
        var entries: seq[tuple[name, kind: string]] = @[]
        for pc, entry in walkDir(path, checkDir = true):
          entries.add((entry.extractFilename(), kindName(pc)))
        let arr = newArrayValue(ctx, entries.len)
        discard pushRoot(ctx, arr)
        for entry in entries:
          let obj = newObjectValue(ctx)
          discard pushRoot(ctx, obj)
          setStringProp(ctx, obj, "name", entry.name)
          setStringProp(ctx, obj, "kind", entry.kind)
          arrayPush(arr, obj)
          discard popRoot(ctx)
        discard popRoot(ctx)
        arr
      except CatchableError as e:
        return throwError(ctx, "readDir: " & e.msg, exception)

    module.registerFn mkdir(path: string, recursive ?: bool):
      ## os.mkdir(path[, recursive]) -> undefined
      try:
        if recursive:
          mkdirRecursive(path)
        else:
          createDir(path)
      except CatchableError as e:
        return throwError(ctx, "mkdir: " & e.msg, exception)
      undefinedValue()

    module.registerFn remove(path: string):
      ## os.remove(path) -> undefined
      try:
        removeFile(path)
      except CatchableError as e:
        return throwError(ctx, "remove: " & e.msg, exception)
      undefinedValue()

    module.registerFn removeDir(path: string, recursive ?: bool):
      ## os.removeDir(path[, recursive]) -> undefined
      try:
        if recursive:
          removeDirRecursive(path)
        else:
          removeDir(path)
      except CatchableError as e:
        return throwError(ctx, "removeDir: " & e.msg, exception)
      undefinedValue()

    module.registerFn copy(src: string, dst: string):
      ## os.copy(src, dst) -> undefined
      try:
        copyFile(src, dst)
      except CatchableError as e:
        return throwError(ctx, "copy: " & e.msg, exception)
      undefinedValue()

    module.registerFn move(src: string, dst: string):
      ## os.move(src, dst) -> undefined
      try:
        moveFile(src, dst)
      except CatchableError as e:
        return throwError(ctx, "move: " & e.msg, exception)
      undefinedValue()

    module.registerFn stat(path: string):
      ## os.stat(path) -> {size, kind, mtimeMs, atimeMs, mode}
      try:
        let info = getFileInfo(path)
        let obj = newObjectValue(ctx)
        discard pushRoot(ctx, obj)
        setNumberProp(ctx, obj, "size", int64(info.size))
        setStringProp(ctx, obj, "kind", kindName(info.kind))
        setNumberProp(ctx, obj, "mtimeMs", toMs(info.lastWriteTime))
        setNumberProp(ctx, obj, "atimeMs", toMs(info.lastAccessTime))
        var mode = 0
        try:
          mode = permsToMode(getFilePermissions(path))
        except OSError, IOError:
          mode = 0
        setIntProp(ctx, obj, "mode", int32(mode))
        discard popRoot(ctx)
        obj
      except CatchableError as e:
        return throwError(ctx, "stat: " & e.msg, exception)

    module.registerFn chmod(path: string, mode: float):
      ## os.chmod(path, mode) -> undefined
      let m = int(mode)
      if m < 0 or m > 0o777:
        return throwError(ctx, "chmod: mode out of range (0..511)",
          exception)
      try:
        setFilePermissions(path, modeToPerms(m))
      except CatchableError as e:
        return throwError(ctx, "chmod: " & e.msg, exception)
      undefinedValue()

    module.registerFn symlink(target: string, path: string):
      ## os.symlink(target, path) -> undefined
      try:
        createSymlink(target, path)
      except CatchableError as e:
        return throwError(ctx, "symlink: " & e.msg, exception)
      undefinedValue()

    module.registerFn readLink(path: string):
      ## os.readLink(path) -> string
      try:
        toJS(ctx, expandSymlink(path))
      except CatchableError as e:
        return throwError(ctx, "readLink: " & e.msg, exception)

    module.registerFn isSymlink(path: string):
      ## os.isSymlink(path) -> bool
      toJS(ctx, symlinkExists(path))

    module.registerFn tmpdir():
      ## os.tmpdir() -> string
      try:
        toJS(ctx, getTempDir())
      except CatchableError as e:
        return throwError(ctx, "tmpdir: " & e.msg, exception)

    module.registerFn homedir():
      ## os.homedir() -> string
      try:
        toJS(ctx, getHomeDir())
      except CatchableError as e:
        return throwError(ctx, "homedir: " & e.msg, exception)

    module.registerFn configDir():
      ## os.configDir() -> string
      try:
        toJS(ctx, getConfigDir())
      except CatchableError as e:
        return throwError(ctx, "configDir: " & e.msg, exception)

    module.registerFn cacheDir():
      ## os.cacheDir() -> string
      try:
        toJS(ctx, getCacheDir())
      except CatchableError as e:
        return throwError(ctx, "cacheDir: " & e.msg, exception)

    module.registerFn pid():
      ## os.pid() -> number
      toJS(ctx, int64(getCurrentProcessId()))

    module.registerFn cpuCount():
      ## os.cpuCount() -> number
      toJS(ctx, int64(max(countProcessors(), 1)))

    module.registerFn platform():
      ## os.platform() -> string
      toJS(ctx, hostOsName())

    module.registerFn arch():
      ## os.arch() -> string
      toJS(ctx, hostArchName())

    module.registerFn exec(cmd: string):
      ## os.exec(cmd) -> {code, output}
      try:
        let res = execCmdEx(cmd)
        let obj = newObjectValue(ctx)
        discard pushRoot(ctx, obj)
        setIntProp(ctx, obj, "code", int32(res.exitCode))
        let outVal = hostStringValue(ctx, res.output)
        discard pushRoot(ctx, outVal)
        setProp(ctx, obj, "output", outVal)
        discard popRoot(ctx)
        discard popRoot(ctx)
        obj
      except CatchableError as e:
        return throwError(ctx, "exec: " & e.msg, exception)
