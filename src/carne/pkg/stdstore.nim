# Pure JS-std store paths and manifest helpers.
#
# Shared by `stdsync` (download/status/install) and the native vanjit
# loader. No JavaScriptCore dependency.

import std/[json, os, strutils, tables]

import pkg/nimcypher/hash

import ./pkgman

const stdManifestFile* = "manifest.json"

const stdKnownJs*: array[6, string] = ["colors", "str", "test", "db", "url", "bson"]
  ## Well-known JS modules. Hint quality on fresh installs only; the
  ## fetched manifest is authoritative once present.

type
  StdFile* = tuple[file, sha256: string]
    ## One manifest entry: repo filename + expected hex digest.

  StdManifest* = object
    ## Parsed manifest.json plus the ref it was fetched from.
    version*: string
    refUsed*: string
    files*: Table[string, StdFile]

proc stdRoot*(home = carneHome()): string =
  ## Store root: <home>/std.
  home / "std"

proc defaultStdHome*(): string =
  ## The current Carne home, used when no explicit std home is supplied.
  carneHome()

proc stdJsStore*(home = carneHome()): string =
  ## JS module directory: <home>/std/js.
  stdRoot(home) / "js"

proc stdManifestPath*(home = carneHome()): string =
  ## Local manifest copy: <home>/std/manifest.json.
  stdRoot(home) / stdManifestFile

proc stdJsFile*(name: string; home = carneHome()): string =
  ## Expected store path for one JS std module.
  stdJsStore(home) / name & ".js"

proc parseStdManifest*(src: string): StdManifest =
  ## Parses manifest.json. Raises ValueError on malformed input.
  var j: JsonNode
  try:
    j = parseJson(src)
  except CatchableError as e:
    raise newException(ValueError, "manifest: invalid JSON (" & e.msg & ")")
  if j.kind != JObject:
    raise newException(ValueError, "manifest: expected an object")
  if not j.hasKey("version") or j["version"].kind != JString:
    raise newException(ValueError, "manifest: missing \"version\"")
  if not j.hasKey("files") or j["files"].kind != JObject:
    raise newException(ValueError, "manifest: missing \"files\"")
  result.version = j["version"].getStr()
  result.refUsed =
    if j.hasKey("ref") and j["ref"].kind == JString: j["ref"].getStr()
    else: ""
  result.files = initTable[string, StdFile]()
  for name, entry in j["files"].pairs:
    if entry.kind != JObject or not entry.hasKey("file") or
        entry["file"].kind != JString or not entry.hasKey("sha256") or
        entry["sha256"].kind != JString:
      raise newException(ValueError,
        "manifest: bad entry for \"" & name & "\"")
    result.files[name] = (entry["file"].getStr(),
      entry["sha256"].getStr())

proc readLocalManifest*(home = carneHome()):
    tuple[found: bool, m: StdManifest] =
  ## Reads the local manifest copy. found=false when missing or broken.
  try:
    let m = parseStdManifest(readFile(stdManifestPath(home)))
    return (true, m)
  except CatchableError:
    return (false, StdManifest(files: initTable[string, StdFile]()))

proc isKnownJs*(name: string; home = carneHome()): bool =
  ## True when name is a JS module: local manifest first, the
  ## compile-time list on fresh installs.
  if name in stdKnownJs:
    return true
  let (found, m) = readLocalManifest(home)
  found and m.files.hasKey(name)

proc verifySha*(content, wantHex: string): bool =
  ## True when the sha256 of content matches wantHex (case-insensitive).
  sha256Hex(content).toLowerAscii() == wantHex.strip().toLowerAscii()
