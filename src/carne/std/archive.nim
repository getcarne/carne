# Native std/archive provider for the vancode JS engine.
#
# Archive creation/extraction and compression, mirroring
# `src/carne/std/archive.nim` (the JSC version) through the typed
# array surface: `data` is a string (UTF-8 bytes) or Uint8Array;
# results are always Uint8Array so NUL bytes survive. Backed by
# pkg/archive (pure Nim codecs), like the JSC version.

import std/[options, strutils]

import pkg/archive
import pkg/archive/files

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../jsnative/hostapi
import ../bridge

const maxArchiveEntries = 100_000

proc typeName(rt: Runtime, v: Value): string =
  jsDisplayString(rt, jsTypeofValue(rt, v))

proc normFmt(s: string): string =
  s.strip().toLowerAscii().strip(chars = {'.'})

proc parseCompression(s: string): CompressionFormat =
  case normFmt(s)
  of "gz", "gzip": cfGz
  of "zz", "zlib": cfZlib
  of "lz4": cfLz4
  of "bz2", "bzip2": cfBz2
  of "br", "brotli": cfBrotli
  of "zst", "zstd": cfZstd
  else:
    raise newException(ValueError, "unknown compression format \"" & s &
      "\" (want gz, zz, lz4, bz2, br or zst)")

proc parseArchive(s: string): ArchiveFormat =
  case normFmt(s)
  of "tar": afTar
  of "zip": afZip
  of "rar": afRar
  else:
    raise newException(ValueError, "unknown archive format \"" & s &
      "\" (want tar, zip or rar)")

proc compressionName(f: CompressionFormat): string =
  case f
  of cfGz: "gz"
  of cfZlib: "zz"
  of cfLz4: "lz4"
  of cfBz2: "bz2"
  of cfBrotli: "br"
  of cfZstd: "zst"

proc archiveName(f: ArchiveFormat): string =
  case f
  of afTar: "tar"
  of afZip: "zip"
  of afRar: "rar"
  of af7z: "7z"

proc checkEntryName(name: string): string =
  if name.len == 0 or name == ".":
    raise newException(ValueError, "entry name must not be empty")
  if name.startsWith("/"):
    raise newException(ValueError,
      "entry name must not be absolute: \"" & name & "\"")
  for part in name.split('/'):
    if part == "..":
      raise newException(ValueError,
        "entry name must not contain \"..\": \"" & name & "\"")
  name

proc stripTrailingSlashes(s: string): string =
  result = s
  while result.len > 0 and result[^1] == '/':
    result.setLen(result.len - 1)

proc diskBase(p: string): string =
  var i = p.len - 1
  while i >= 0 and (p[i] == '/' or p[i] == '\\'):
    dec i
  if i < 0:
    return ""
  var j = i
  while j >= 0 and p[j] != '/' and p[j] != '\\':
    dec j
  p[j + 1 .. i]

proc dataBytes(rt: Runtime, v: Value, fname, pname: string): string =
  ## String/Uint8Array/ArrayBuffer (or plain number array) -> host
  ## bytes. Raises ValueError with the JSC message shapes.
  let (ok, s) = valueBytes(rt, v)
  if not ok:
    raise newException(ValueError, fname & ": " & pname &
      " must be string or Uint8Array, got " & typeName(rt, v))
  s

proc readEntries(rt: Runtime, arrVal: Value, fname: string):
    tuple[mems: seq[tuple[name, data: string; isDir: bool]],
      disks: seq[tuple[disk, name: string]]] =
  ## Entries array -> memory blobs plus (disk path, archive name)
  ## pairs. Raises ValueError on any shape violation.
  result.mems = @[]
  result.disks = @[]
  if not isArrayValue(arrVal):
    raise newException(ValueError, fname &
      ": entries must be an array, got " & typeName(rt, arrVal))
  let n = arrayLength(arrVal)
  if n > maxArchiveEntries:
    raise newException(ValueError, fname & ": too many entries (" &
      $n & ", cap " & $maxArchiveEntries & ")")
  for i in 0 ..< n:
    let item = arrayGet(arrVal, i)
    let what = "entries[" & $i & "]"
    if not isObjectValue(item):
      raise newException(ValueError, fname & ": " & what &
        " must be an object")
    var name = ""
    var hasName = false
    let nName = getProp(rt, item, "name")
    if not (isEmpty(nName) or isUndefined(nName)):
      if not isStringValue(nName):
        raise newException(ValueError, fname & ": " & what &
          ".name must be a string, got " & typeName(rt, nName))
      name = asString(rt, nName)
      hasName = true
    var path = ""
    var hasPath = false
    let nPath = getProp(rt, item, "path")
    if not (isEmpty(nPath) or isUndefined(nPath)):
      if not isStringValue(nPath):
        raise newException(ValueError, fname & ": " & what &
          ".path must be a string, got " & typeName(rt, nPath))
      path = asString(rt, nPath)
      hasPath = true
    var isDir = false
    let nDir = getProp(rt, item, "dir")
    if not (isEmpty(nDir) or isUndefined(nDir)):
      if not isBool(nDir):
        raise newException(ValueError, fname & ": " & what &
          ".dir must be a boolean, got " & typeName(rt, nDir))
      isDir = asBool(nDir)
    var data = ""
    var hasData = false
    let dataProp = getProp(rt, item, "data")
    if not (isEmpty(dataProp) or isUndefined(dataProp)):
      data = dataBytes(rt, dataProp, fname, what & ".data")
      hasData = true
    if hasData and hasPath:
      raise newException(ValueError, fname & ": " & what &
        " takes data or path, not both")
    if isDir and (hasData or hasPath):
      raise newException(ValueError, fname & ": " & what &
        " is a directory and takes no data or path")
    var entryName = name
    if not hasName:
      if not hasPath:
        raise newException(ValueError, fname & ": " & what &
          " needs a name")
      entryName = diskBase(path)
      if entryName.len == 0:
        raise newException(ValueError, fname & ": " & what &
          ".path has no file name: \"" & path & "\"")
    entryName = stripTrailingSlashes(entryName)
    try:
      entryName = checkEntryName(entryName)
    except ValueError as e:
      raise newException(ValueError, fname & ": " & what & ": " & e.msg)
    if isDir or (not hasData and not hasPath):
      result.mems.add((entryName, "", true))
    elif hasData:
      result.mems.add((entryName, data, false))
    else:
      result.disks.add((path, entryName))

proc buildFiles(mems: seq[tuple[name, data: string; isDir: bool]];
    disks: seq[tuple[disk, name: string]]): seq[FileInfo] =
  var ctxA: ArchiveContext
  var fsEntries: seq[FsEntry] = @[]
  for m in mems:
    if m.isDir:
      fsEntries.add(FsEntry(path: m.name,
        meta: FileMeta(name: baseNameV(m.name), isDir: true), data: ""))
    else:
      fsEntries.add(FsEntry(path: m.name,
        meta: FileMeta(name: baseNameV(m.name), size: m.data.len.int64,
          isRegular: true), data: m.data))
  result = filesFromEntries(ctxA, FromFSOptions(), fsEntries, ".", "")
  for d in disks:
    for f in filesFromDisk(ctxA, FromDiskOptions(), [(d.disk, d.name)]):
      result.add(f)

proc optsPresent(rt: Runtime, opts: Value, fname: string): bool =
  ## True when opts carries a value; raises when it is present but
  ## not an object (absent/undefined/null mean defaults).
  if isEmpty(opts) or isUndefined(opts) or isNull(opts):
    return false
  if not isObjectValue(opts):
    raise newException(ValueError, fname & ": opts must be an object, got " &
      typeName(rt, opts))
  true

proc optsCompression(rt: Runtime, opts: Value,
    fname: string): Option[CompressionFormat] =
  if not optsPresent(rt, opts, fname):
    return none(CompressionFormat)
  let c = getProp(rt, opts, "compression")
  if isEmpty(c) or isUndefined(c) or isNull(c):
    return none(CompressionFormat)
  if not isStringValue(c):
    raise newException(ValueError,
      fname & ": opts.compression must be a string")
  some(parseCompression(asString(rt, c)))

proc optsRoot(rt: Runtime, opts: Value, fname: string): string =
  if not optsPresent(rt, opts, fname):
    return ""
  let r = getProp(rt, opts, "root")
  if isEmpty(r) or isUndefined(r) or isNull(r):
    return ""
  if not isStringValue(r):
    raise newException(ValueError,
      fname & ": opts.root must be a string")
  asString(rt, r)

proc makeArchiveBytes(rt: Runtime, format: string, entries: Value,
    opts: Value, fname: string): string =
  let (mems, disks) = readEntries(rt, entries, fname)
  let af = parseArchive(format)
  let cfOpt = optsCompression(rt, opts, fname)
  let files = buildFiles(mems, disks)
  var ctxA: ArchiveContext
  let dst = newOutput()
  if cfOpt.isSome:
    CompressedArchive(archival: af,
      compression: cfOpt.get).archiveTo(ctxA, dst, files)
  else:
    archiveFormat(af, ctxA, dst, files)
  take(dst)

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn compress(format: string, data: Value,
        level: default(int, 0)):
      ## archive.compress(format, data[, level]) -> Uint8Array
      try:
        let bytes = dataBytes(ctx, data, "compress", "data")
        let cf = parseCompression(format)
        bytesValue(ctx, compress(cf, bytes, level))
      except CatchableError as e:
        return throwError(ctx, "compress: " & e.msg, exception)

    module.registerFn decompress(format: string, data: Value):
      ## archive.decompress(format, data) -> Uint8Array
      try:
        let bytes = dataBytes(ctx, data, "decompress", "data")
        let cf = parseCompression(format)
        bytesValue(ctx, decompress(cf, bytes))
      except CatchableError as e:
        return throwError(ctx, "decompress: " & e.msg, exception)

    module.registerFn compressFile(format: string, src: string,
        dst: string, level: default(int, 0)):
      ## archive.compressFile(format, src, dst[, level]) -> undefined
      try:
        let cf = parseCompression(format)
        compressFile(cf, src, dst, level)
      except CatchableError as e:
        return throwError(ctx, "compressFile: " & e.msg, exception)
      undefinedValue()

    module.registerFn decompressFile(format: string, src: string,
        dst: string):
      ## archive.decompressFile(format, src, dst) -> undefined
      try:
        let cf = parseCompression(format)
        decompressFile(cf, src, dst)
      except CatchableError as e:
        return throwError(ctx, "decompressFile: " & e.msg, exception)
      undefinedValue()

    module.registerFn create(format: string, entries: Value,
        opts ?: Value):
      ## archive.create(format, entries[, {compression}]) -> Uint8Array
      try:
        bytesValue(ctx, makeArchiveBytes(ctx, format, entries, opts,
          "create"))
      except CatchableError as e:
        return throwError(ctx, "create: " & e.msg, exception)

    module.registerFn createFile(format: string, entries: Value,
        outPath: string, opts ?: Value):
      ## archive.createFile(format, entries, out[, {compression}])
      ## -> undefined
      try:
        writeFile(outPath, makeArchiveBytes(ctx, format, entries, opts,
          "createFile"))
      except CatchableError as e:
        return throwError(ctx, "createFile: " & e.msg, exception)
      undefinedValue()

    module.registerFn archiveDir(format: string, srcDir: string,
        dstPath: string, opts ?: Value):
      ## archive.archiveDir(format, srcDir, dst[, {compression, root}])
      ## -> undefined
      try:
        let af = parseArchive(format)
        let cfOpt = optsCompression(ctx, opts, "archiveDir")
        let root = optsRoot(ctx, opts, "archiveDir")
        var ctxA: ArchiveContext
        archiveDir(af, srcDir, dstPath, root, ctxA, cfOpt)
      except CatchableError as e:
        return throwError(ctx, "archiveDir: " & e.msg, exception)
      undefinedValue()

    module.registerFn extract(path: string, outDir: string):
      ## archive.extract(path, outDir) -> undefined
      try:
        extractFile(path, outDir)
      except CatchableError as e:
        return throwError(ctx, "extract: " & e.msg, exception)
      undefinedValue()

    module.registerFn list(path: string):
      ## archive.list(path) -> [entry names]
      try:
        let names = listEntries(path)
        let arr = newArrayValue(ctx, names.len)
        discard pushRoot(ctx, arr)
        for name in names:
          let sv = hostStringValue(ctx, name)
          discard pushRoot(ctx, sv)
          arrayPush(arr, sv)
          discard popRoot(ctx)
        discard popRoot(ctx)
        arr
      except CatchableError as e:
        return throwError(ctx, "list: " & e.msg, exception)

    module.registerFn read(path: string):
      ## archive.read(path) -> [{name, data}]
      try:
        var ctxA: ArchiveContext
        let arr = newArrayValue(ctx, 0)
        discard pushRoot(ctx, arr)
        for e in extractAll(path, ctxA):
          let obj = newObjectValue(ctx)
          discard pushRoot(ctx, obj)
          let nv = hostStringValue(ctx, e.name)
          discard pushRoot(ctx, nv)
          setProp(ctx, obj, "name", nv)
          discard popRoot(ctx)
          let dv = bytesValue(ctx, e.data)
          discard pushRoot(ctx, dv)
          setProp(ctx, obj, "data", dv)
          discard popRoot(ctx)
          arrayPush(arr, obj)
          discard popRoot(ctx)
        discard popRoot(ctx)
        arr
      except CatchableError as e:
        return throwError(ctx, "read: " & e.msg, exception)

    module.registerFn identify(path: string):
      ## archive.identify(path) -> {archive, compression}
      try:
        let res = identifyPath(path)
        let obj = newObjectValue(ctx)
        discard pushRoot(ctx, obj)
        if res.archival.isSome:
          let av = hostStringValue(ctx, archiveName(res.archival.get))
          discard pushRoot(ctx, av)
          setProp(ctx, obj, "archive", av)
          discard popRoot(ctx)
        else:
          setProp(ctx, obj, "archive", nullValue())
        if res.compression.isSome:
          let cv = hostStringValue(ctx, compressionName(res.compression.get))
          discard pushRoot(ctx, cv)
          setProp(ctx, obj, "compression", cv)
          discard popRoot(ctx)
        else:
          setProp(ctx, obj, "compression", nullValue())
        discard popRoot(ctx)
        obj
      except CatchableError as e:
        return throwError(ctx, "identify: " & e.msg, exception)
