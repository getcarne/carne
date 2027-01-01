# Native std/html provider for the vancode JS engine.

import std/[strutils, tables]

import pkg/openparser/html

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

proc htmlToHost(n: HtmlNode): HostValue =
  case n.kind
  of htmlTag:
    var attrs = initOrderedTable[string, HostValue]()
    if n.attributes != nil:
      for k, v in n.attributes.pairs:
        attrs[k] = hvString(v)
    var children: seq[HostValue] = @[]
    for c in n.children:
      case c.kind
      of htmlTag, htmlInnerText:
        children.add(htmlToHost(c))
      else:
        discard
    var obj = initOrderedTable[string, HostValue]()
    obj["tag"] = hvString($n.tag)
    obj["attrs"] = hvObject(attrs)
    obj["children"] = hvArray(children)
    hvObject(obj)
  of htmlInnerText:
    hvString(n.value.text)
  else:
    hvNull()

proc appendPiece(res: var string; piece: string) =
  if piece.len == 0:
    return
  if res.len > 0 and res[^1] != ' ' and piece[0] != ' ':
    res.add(' ')
  res.add(piece)

proc innerTextOf(v: HostValue, depth: int): string =
  if depth > maxHostValueDepth:
    raise newException(CatchableError,
      "is too deeply nested or circular")
  case v.kind
  of hvString:
    return v.strVal
  of hvArray:
    for item in v.arrVal:
      appendPiece(result, innerTextOf(item, depth + 1))
    return result
  of hvObject:
    if "children" notin v.objVal or v.objVal["children"].kind != hvArray:
      raise newException(CatchableError,
        "needs a node with a children array")
    return innerTextOf(v.objVal["children"], depth + 1)
  else:
    raise newException(CatchableError,
      "needs a node, text or array of nodes")

proc hEscText(s: string): string =
  result = newStringOfCap(s.len)
  for c in s:
    case c
    of '&': result.add("&amp;")
    of '<': result.add("&lt;")
    of '>': result.add("&gt;")
    else: result.add(c)

proc hEscAttr(s: string): string =
  result = newStringOfCap(s.len)
  for c in s:
    case c
    of '&': result.add("&amp;")
    of '"': result.add("&quot;")
    of '<': result.add("&lt;")
    of '>': result.add("&gt;")
    else: result.add(c)

const htmlVoids = ["area", "base", "br", "col", "embed", "hr", "img",
  "input", "link", "meta", "param", "source", "track", "wbr"]

proc hIsVoid(tag: string): bool =
  for v in htmlVoids:
    if tag == v:
      return true
  false

proc hWriteNode(v: HostValue, depth: int, res: var string) =
  if depth > maxHostValueDepth:
    raise newException(CatchableError,
      "node is too deeply nested or circular")
  case v.kind
  of hvString:
    res.add(hEscText(v.strVal))
  of hvArray:
    for item in v.arrVal:
      hWriteNode(item, depth + 1, res)
  of hvObject:
    if "tag" notin v.objVal or v.objVal["tag"].kind != hvString:
      raise newException(CatchableError,
        "element nodes need {tag, attrs, children}")
    let tag = v.objVal["tag"].strVal
    res.add("<")
    res.add(tag)
    if "attrs" in v.objVal and v.objVal["attrs"].kind == hvObject:
      for k, av in v.objVal["attrs"].objVal.pairs:
        if av.kind != hvString:
          raise newException(CatchableError,
            "attribute values must be strings")
        res.add(" " & k & "=\"" & hEscAttr(av.strVal) & "\"")
    if hIsVoid(tag):
      res.add(">")
    else:
      res.add(">")
      if "children" in v.objVal:
        hWriteNode(v.objVal["children"], depth + 1, res)
      res.add("</" & tag & ">")
  else:
    raise newException(CatchableError,
      "nodes must be {tag, attrs, children}, text, or arrays")

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(text: string):
      ## html.parse(text) -> array
      try:
        let doc = parseHtml(text)
        var nodes: seq[HostValue] = @[]
        for n in doc.nodes:
          case n.kind
          of htmlTag, htmlInnerText:
            nodes.add(htmlToHost(n))
          else:
            discard
        toJS(ctx, hvArray(nodes))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn innerText(value: HostValue):
      ## html.innerText(value) -> string
      try:
        toJS(ctx, innerTextOf(value, 0))
      except CatchableError as e:
        return throwError(ctx, "innerText: value " & e.msg, exception)

    module.registerFn isInline(tag: string):
      ## html.isInline(tag) -> bool
      toJS(ctx, isInline(getHtmlTag(tag.toLowerAscii())))

    module.registerFn isBlock(tag: string):
      ## html.isBlock(tag) -> bool
      toJS(ctx, isBlock(getHtmlTag(tag.toLowerAscii())))

    module.registerFn stringify(value: HostValue):
      ## html.stringify(value) -> string
      try:
        var res = ""
        hWriteNode(value, 0, res)
        toJS(ctx, res)
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
