# Native std/mimetype provider for the vancode JS engine.
#
# Pure lookup over pkg/mimedb plus vancode value bindings. No JavaScriptCore
# types are used.

import std/[options, tables]

import pkg/mimedb

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

const mimeCharsets = [
  ("application/3gpdash-qoe-report+xml", "UTF-8"),
  ("application/beep+xml", "UTF-8"),
  ("application/cda+xml", "UTF-8"),
  ("application/elm+json", "UTF-8"),
  ("application/emergencycalldata.cap+xml", "UTF-8"),
  ("application/fhir+json", "UTF-8"),
  ("application/fhir+xml", "UTF-8"),
  ("application/hl7v2+xml", "UTF-8"),
  ("application/im-iscomposing+xml", "UTF-8"),
  ("application/javascript", "UTF-8"),
  ("application/json", "UTF-8"),
  ("application/manifest+json", "UTF-8"),
  ("application/msc-ivr+xml", "UTF-8"),
  ("application/msc-mixer+xml", "UTF-8"),
  ("application/news-checkgroups", "US-ASCII"),
  ("application/news-groupinfo", "US-ASCII"),
  ("application/pidf+xml", "UTF-8"),
  ("application/pidf-diff+xml", "UTF-8"),
  ("application/poc-settings+xml", "UTF-8"),
  ("application/prs.cyn", "7-BIT"),
  ("application/vnd.fdsn.stationxml+xml", "XML-BASED"),
  ("application/vnd.omads-email+xml", "UTF-8"),
  ("application/vnd.omads-file+xml", "UTF-8"),
  ("application/vnd.omads-folder+xml", "UTF-8"),
  ("application/vnd.syncml+xml", "UTF-8"),
  ("application/vnd.syncml.dm+wbxml", "UTF-8"),
  ("application/vnd.syncml.dm+xml", "UTF-8"),
  ("application/vnd.syncml.dmddf+xml", "UTF-8"),
  ("application/vnd.syncml.dmtnds+xml", "UTF-8"),
  ("application/vnd.wap.wbxml", "UTF-8"),
  ("text/css", "UTF-8"),
  ("text/javascript", "UTF-8"),
  ("text/n3", "UTF-8"),
  ("text/parameters", "UTF-8"),
  ("text/provenance-notation", "UTF-8"),
  ("text/turtle", "UTF-8"),
  ("text/vnd.debian.copyright", "UTF-8"),
  ("text/vnd.esmertec.theme-descriptor", "UTF-8"),
  ("text/vnd.sun.j2me.app-descriptor", "UTF-8"),
  ("text/vnd.trolltech.linguist", "UTF-8"),
  ("text/vtt", "UTF-8"),
]

# Memoized query results: the mime database is immutable once loaded
# (lazy init wins on first query), and server workloads repeat the
# same extensions/types constantly. Caches hold Nim strings only, so
# they stay valid across runs; cleared wholesale at the cap.
var mimeLookupCache = initTable[string, string]()
var mimeCharsetCache = initTable[string, string]() # "" caches a miss
var mimeHasCache = initTable[string, bool]()
var mimeExtCache = initTable[string, bool]()

proc cachePut[T](t: var Table[string, T], k: string, v: T) =
  if t.len >= 8192:
    t.clear()
  t[k] = v

proc mimeCharset(mimeType: string): Option[string] =
  if not hasMimeType(mimeType):
    return none(string)
  for (name, cs) in mimeCharsets:
    if name == mimeType:
      return some(cs)
  none(string)

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn lookup(ext: string):
      ## mimetype.lookup(ext) -> string | null
      let hit = mimeLookupCache.getOrDefault(ext)
      if hit.len > 0:
        return latinStringValue(ctx, hit)
      let t = getMimeType(ext)
      if t.isSome:
        cachePut(mimeLookupCache, ext, t.get())
        latinStringValue(ctx, t.get())
      else:
        nullValue()

    module.registerFn info(mimeType: string):
      ## mimetype.info(mimeType) -> object | null
      let i = getMimeInfo(mimeType)
      if i.isNone:
        return nullValue()
      let info = i.get()
      let opt = some(info)
      let obj = newObjectValue(ctx)
      discard pushRoot(ctx, obj)
      setStringProp(ctx, obj, "source", $opt.getSource())
      setBoolProp(ctx, obj, "compressible", opt.isCompressible())
      var exts: seq[string] = @[]
      let known = opt.getExtensions()
      if known.isSome:
        for e in known.get():
          exts.add(e)
      let arr = newArrayValue(ctx, exts.len)
      discard pushRoot(ctx, arr)
      for e in exts:
        let ev = hostStringValue(ctx, e)
        discard pushRoot(ctx, ev)
        arrayPush(arr, ev)
        discard popRoot(ctx)
      setProp(ctx, obj, "extensions", arr)
      discard popRoot(ctx)
      discard popRoot(ctx)
      obj

    module.registerFn isExtension(ext: string):
      ## mimetype.isExtension(ext) -> bool
      if mimeExtCache.hasKey(ext):
        return boolValue(mimeExtCache[ext])
      let r = isExtension(ext)
      cachePut(mimeExtCache, ext, r)
      boolValue(r)

    module.registerFn has(mimeType: string):
      ## mimetype.has(mimeType) -> bool
      if mimeHasCache.hasKey(mimeType):
        return boolValue(mimeHasCache[mimeType])
      let r = hasMimeType(mimeType)
      cachePut(mimeHasCache, mimeType, r)
      boolValue(r)

    module.registerFn charset(mimeType: string):
      ## mimetype.charset(mimeType) -> string | null
      if mimeCharsetCache.hasKey(mimeType):
        let hit = mimeCharsetCache[mimeType]
        return if hit.len > 0: latinStringValue(ctx, hit) else: nullValue()
      let cs = mimeCharset(mimeType)
      if cs.isSome:
        cachePut(mimeCharsetCache, mimeType, cs.get())
        latinStringValue(ctx, cs.get())
      else:
        cachePut(mimeCharsetCache, mimeType, "")
        nullValue()
