# Native std/mimetype provider for the vanjit JS engine.
#
# Pure lookup over pkg/mimedb plus vanjit value bindings. No JavaScriptCore
# types are used.

import std/options

import pkg/mimedb

import vanjit/abi/value
import vanjit/abi/instr
import vanjit/frontend/symbols
import vanjit/ffi/client

import ./nativebridge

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

proc mimeCharset(mimeType: string): Option[string] =
  if not hasMimeType(mimeType):
    return none(string)
  for (name, cs) in mimeCharsets:
    if name == mimeType:
      return some(cs)
  none(string)

init proc(module: Module) =
  exportObject:

    module.registerFn lookup(ext: string):
      ## mimetype.lookup(ext) -> string | null
      let t = getMimeType(ext)
      if t.isSome:
        toJS(ctx, t.get())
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
      toJS(ctx, isExtension(ext))

    module.registerFn has(mimeType: string):
      ## mimetype.has(mimeType) -> bool
      toJS(ctx, hasMimeType(mimeType))

    module.registerFn charset(mimeType: string):
      ## mimetype.charset(mimeType) -> string | null
      let cs = mimeCharset(mimeType)
      if cs.isSome:
        toJS(ctx, cs.get())
      else:
        nullValue()
