# Native std/markdown provider for the vancode JS engine.
#
# Markdown rendering via marvdown. Member bodies mirror
# `src/carne/std/markdown.nim` (the JSC version) through the native
# bridge. Options are the JSON-safe subset of marvdown's
# MarkdownOptions (unknown keys throw); data params accept a string,
# a Uint8Array, or a plain byte-number array.

import std/[json, options, strutils, tables]

import pkg/marvdown
from pkg/openparser/html import getHtmlTag, tagUnknown

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

const mdOptionKeys = ["allowed", "allowTagsByType", "allowInlineStyle",
  "allowHtmlAttributes", "enableAnchors", "anchorIcon", "showFootnotes",
  "htmlTableClasses", "enableEmailAutolinks", "enableComponents",
  "componentBaseDir", "lazyloadIframes", "lazyloadVideos", "lazyloadImages",
  "parseYaml"]

proc bytesParam(rt: Runtime, v: Value, pname: string): string =
  ## String-or-byte-array data arg. Raises CatchableError in the
  ## bridge type-mismatch format (first line, like the JSC helper).
  if isStringValue(v):
    return asString(rt, v)
  if isBytesValue(v) or isArrayBufferValue(v):
    let (ok, s) = valueBytes(rt, v)
    if ok:
      return s
  if isArrayValue(v):
    var data = newString(arrayLength(v))
    for i in 0 ..< arrayLength(v):
      let item = arrayGet(v, i)
      if isInt32(item) or isDouble(item):
        data[i] = char(uint8(int64(toNumberValue(item)) and 0xFF))
      else:
        raise newException(CatchableError,
          "type mismatch parameter: `" & pname & "`. Got `" &
          valueTypeName(rt, item) & "`, expected `string`")
    return data
  raise newException(CatchableError,
    "type mismatch parameter: `" & pname & "`. Got `" &
    valueTypeName(rt, v) & "`, expected `string`")

proc jsonToHost(n: JsonNode): HostValue =
  case n.kind
  of JNull:
    hvNull()
  of JBool:
    hvBool(n.getBool())
  of JInt:
    hvInt(int64(n.getInt()))
  of JFloat:
    hvFloat(n.getFloat())
  of JString:
    hvString(n.getStr())
  of JArray:
    var xs: seq[HostValue] = @[]
    for item in n:
      xs.add(jsonToHost(item))
    hvArray(xs)
  of JObject:
    var obj = initOrderedTable[string, HostValue]()
    for k, v in n.pairs:
      obj[k] = jsonToHost(v)
    hvObject(obj)

proc optField(opts: HostValue; key: string): HostValue =
  ## opts[key] or undefined (absent and nullish read as undefined).
  if opts.kind != hvObject or key notin opts.objVal:
    return hvUndefined()
  opts.objVal[key]

proc typeErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc readMarkdownOptions(optsObj: HostValue;
    fname: string): MarkdownOptions =
  ## Overlay a JS options object onto marvdown's defaults. Raises
  ## CatchableError with the full `fname: ...` message (callers
  ## rethrow as TypeError without re-prefixing).
  result = defaultOptions
  if optsObj.kind in {hvUndefined, hvNull}:
    return
  if optsObj.kind != hvObject:
    raise typeErr("type mismatch parameter: `optsObj`. Got `" &
      hostTypeName(optsObj) & "`, expected `object`")
  for key in optsObj.objVal.keys:
    if key notin mdOptionKeys:
      raise typeErr(fname & ": unknown option \"" & key & "\"")
  template optBool(key: string; field: untyped) =
    block:
      let fv = optField(optsObj, key)
      case fv.kind
      of hvUndefined, hvNull:
        discard
      of hvBool:
        result.field = fv.boolVal
      else:
        raise typeErr(fname & ": options." & key &
          " must be a boolean, got " & hostTypeName(fv))
  template optString(key: string; field: untyped) =
    block:
      let fv = optField(optsObj, key)
      case fv.kind
      of hvUndefined, hvNull:
        discard
      of hvString:
        result.field = fv.strVal
      else:
        raise typeErr(fname & ": options." & key &
          " must be a string, got " & hostTypeName(fv))
  optBool("allowInlineStyle", allowInlineStyle)
  optBool("allowHtmlAttributes", allowHtmlAttributes)
  optBool("enableAnchors", enableAnchors)
  optBool("showFootnotes", showFootnotes)
  optBool("enableEmailAutolinks", enableEmailAutolinks)
  optBool("enableComponents", enableComponents)
  optBool("lazyloadIframes", lazyloadIframes)
  optBool("lazyloadVideos", lazyloadVideos)
  optBool("lazyloadImages", lazyloadImages)
  optBool("parseYaml", parseYaml)
  optString("anchorIcon", anchorIcon)
  optString("componentBaseDir", componentBaseDir)
  let tv = optField(optsObj, "allowTagsByType")
  case tv.kind
  of hvUndefined, hvNull:
    discard
  of hvString:
    let v = tv.strVal.strip().toLowerAscii()
    let norm = if v.startsWith("tag"): v[3 .. ^1] else: v
    case norm
    of "none":
      result.allowTagsByType = none(TagType)
    of "inline":
      result.allowTagsByType = some(tagInline)
    of "block":
      result.allowTagsByType = some(tagBlock)
    of "all":
      result.allowTagsByType = some(tagAll)
    else:
      raise typeErr(fname &
        ": options.allowTagsByType must be one of none|inline|block|all, got \"" &
        tv.strVal & "\"")
  else:
    raise typeErr(fname &
      ": options.allowTagsByType must be a string, got " &
      hostTypeName(tv))
  let av = optField(optsObj, "allowed")
  case av.kind
  of hvUndefined, hvNull:
    discard
  of hvArray:
    var tags: seq[HtmlTag] = @[]
    for item in av.arrVal:
      if item.kind != hvString:
        raise typeErr(fname &
          ": options.allowed must be an array of tag names, got " &
          hostTypeName(item))
      let tag = getHtmlTag(item.strVal.strip().toLowerAscii())
      if tag == tagUnknown:
        raise typeErr(fname &
          ": unknown html tag in options.allowed: \"" & item.strVal & "\"")
      tags.add(tag)
    result.allowed = tags
  else:
    raise typeErr(fname &
      ": options.allowed must be an array of tag names, got " &
      hostTypeName(av))
  let cv = optField(optsObj, "htmlTableClasses")
  case cv.kind
  of hvUndefined, hvNull:
    discard
  of hvArray:
    var classes: seq[string] = @[]
    for item in cv.arrVal:
      if item.kind != hvString:
        raise typeErr(fname &
          ": options.htmlTableClasses must be an array of strings, got " &
          hostTypeName(item))
      classes.add(item.strVal)
    result.htmlTableClasses = some(classes)
  else:
    raise typeErr(fname &
      ": options.htmlTableClasses must be an array of strings, got " &
      hostTypeName(cv))

proc mdParams(rt: Runtime, data: Value, optsObj: HostValue,
    fname: string): tuple[src: string, opts: MarkdownOptions] =
  ## Shared data+options decode for every member (errors already
  ## carry their final message/wording; bodies rethrow as TypeError).
  (bytesParam(rt, data, "data"), readMarkdownOptions(optsObj, fname))

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn toHtml(data: Value, optsObj ?: HostValue):
      ## md.toHtml(data[, options]) -> string (anchors on, front matter
      ## parsed by default; components off unless enabled in options)
      ## (data: string or byte array)
      try:
        let (src, opts) = mdParams(ctx, data, optsObj, "toHtml")
        var md = newMarkdown(src, opts)
        toJS(ctx, md.toHtml())
      except CatchableError as e:
        if e.msg.startsWith("type mismatch") or
            e.msg.startsWith("toHtml: "):
          return throwError(ctx, e.msg, exception, "TypeError")
        return throwError(ctx, "toHtml: " & e.msg, exception)

    module.registerFn toAst(data: Value, optsObj ?: HostValue):
      ## md.toAst(data[, options]) -> AST as JS arrays/objects/strings
      ## (data: string or byte array)
      try:
        let (src, opts) = mdParams(ctx, data, optsObj, "toAst")
        var md = newMarkdown(src, opts)
        toJS(ctx, jsonToHost(parseJson(md.toJson())))
      except CatchableError as e:
        if e.msg.startsWith("type mismatch") or
            e.msg.startsWith("toAst: "):
          return throwError(ctx, e.msg, exception, "TypeError")
        return throwError(ctx, "toAst: " & e.msg, exception)

    module.registerFn frontMatter(data: Value, optsObj ?: HostValue):
      ## md.frontMatter(data[, options]) -> object ({} when the document
      ## has no front matter)
      ## (data: string or byte array)
      try:
        let (src, opts) = mdParams(ctx, data, optsObj, "frontMatter")
        var md = newMarkdown(src, opts)
        toJS(ctx, jsonToHost(md.headerJson()))
      except CatchableError as e:
        if e.msg.startsWith("type mismatch") or
            e.msg.startsWith("frontMatter: "):
          return throwError(ctx, e.msg, exception, "TypeError")
        return throwError(ctx, "frontMatter: " & e.msg, exception)

    module.registerFn toc(data: Value, optsObj ?: HostValue):
      ## md.toc(data[, options]) -> [{level, anchor, title}] in document order
      ## (data: string or byte array)
      try:
        let (src, opts) = mdParams(ctx, data, optsObj, "toc")
        var md = newMarkdown(src, opts)
        # Selectors populate at render time, so render once (discarded)
        # before reading the table of contents.
        discard md.toHtml()
        var items: seq[HostValue] = @[]
        for item in md.getSelectorItems():
          var obj = initOrderedTable[string, HostValue]()
          obj["level"] = hvInt(int64(item.level))
          obj["anchor"] = hvString(item.anchor)
          obj["title"] = hvString(item.title)
          items.add(hvObject(obj))
        toJS(ctx, hvArray(items))
      except CatchableError as e:
        if e.msg.startsWith("type mismatch") or
            e.msg.startsWith("toc: "):
          return throwError(ctx, e.msg, exception, "TypeError")
        return throwError(ctx, "toc: " & e.msg, exception)

    module.registerFn title(data: Value, optsObj ?: HostValue):
      ## md.title(data[, options]) -> first heading text ("Untitled
      ## document" when the document has no headings)
      ## (data: string or byte array)
      try:
        let (src, opts) = mdParams(ctx, data, optsObj, "title")
        var md = newMarkdown(src, opts)
        # The title is the first heading anchor, which is generated at
        # render time, so render once (discarded) before reading it.
        discard md.toHtml()
        toJS(ctx, md.getTitle())
      except CatchableError as e:
        if e.msg.startsWith("type mismatch") or
            e.msg.startsWith("title: "):
          return throwError(ctx, e.msg, exception, "TypeError")
        return throwError(ctx, "title: " & e.msg, exception)
