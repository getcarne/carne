# Native std/svg provider for the vancode JS engine.

import std/tables

import pkg/openparser/svg/parser
import pkg/openparser/svg/ast
import pkg/openparser/svg/serializer

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

proc svgToHost(n: SvgNode): HostValue =
  case n.kind
  of svgElement:
    var attrs = initOrderedTable[string, HostValue]()
    for k, v in n.attrsRaw.pairs:
      attrs[k] = hvString(v)
    var children: seq[HostValue] = @[]
    for c in n.children:
      children.add(svgToHost(c))
    var obj = initOrderedTable[string, HostValue]()
    obj["kind"] = hvString("element")
    obj["tag"] = hvString(tagName(n))
    obj["attrs"] = hvObject(attrs)
    obj["children"] = hvArray(children)
    hvObject(obj)
  of svgTextNode:
    var obj = initOrderedTable[string, HostValue]()
    obj["kind"] = hvString("text")
    obj["text"] = hvString(n.text)
    hvObject(obj)
  of svgCommentNode:
    var obj = initOrderedTable[string, HostValue]()
    obj["kind"] = hvString("comment")
    obj["text"] = hvString(n.comment)
    hvObject(obj)
  of svgCdataNode:
    var obj = initOrderedTable[string, HostValue]()
    obj["kind"] = hvString("cdata")
    obj["text"] = hvString(n.cdata)
    hvObject(obj)

proc reqProp(obj: OrderedTable[string, HostValue], key: string): HostValue =
  if key notin obj:
    raise newException(CatchableError,
      "node object needs \"" & key & "\"")
  obj[key]

proc hostToSvg(v: HostValue, depth: int): SvgNode =
  if depth > maxHostValueDepth:
    raise newException(CatchableError,
      "node is too deeply nested or circular")
  if v.kind == hvString:
    return newSvgText(v.strVal)
  if v.kind != hvObject:
    raise newException(CatchableError,
      "node must be an svg object or text string")
  var kind = ""
  if "kind" in v.objVal and v.objVal["kind"].kind == hvString:
    kind = v.objVal["kind"].strVal
  if kind == "text":
    let tv = reqProp(v.objVal, "text")
    if tv.kind != hvString:
      raise newException(CatchableError, "text node must be a string")
    return newSvgText(tv.strVal)
  if kind == "comment":
    let tv = reqProp(v.objVal, "text")
    if tv.kind != hvString:
      raise newException(CatchableError, "comment node must be a string")
    return newSvgComment(tv.strVal)
  if kind == "cdata":
    let tv = reqProp(v.objVal, "text")
    if tv.kind != hvString:
      raise newException(CatchableError, "cdata node must be a string")
    return newSvgCdata(tv.strVal)
  if kind.len > 0 and kind != "element":
    raise newException(CatchableError, "unknown node kind \"" & kind & "\"")
  let tagV = reqProp(v.objVal, "tag")
  if tagV.kind != hvString:
    raise newException(CatchableError, "\"tag\" must be a string")
  let attrsV = reqProp(v.objVal, "attrs")
  if attrsV.kind != hvObject:
    raise newException(CatchableError,
      "node object needs an object \"attrs\"")
  let childrenV = reqProp(v.objVal, "children")
  if childrenV.kind != hvArray:
    raise newException(CatchableError,
      "node object needs an array \"children\"")
  let node = newSvgElement(getSvgTag(tagV.strVal), tagV.strVal)
  for k, av in attrsV.objVal.pairs:
    if av.kind != hvString:
      raise newException(CatchableError,
        "attribute \"" & k & "\" must be a string")
    node.attrsRaw[k] = av.strVal
  for item in childrenV.arrVal:
    node.children.add(hostToSvg(item, depth + 1))
  node

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(text: string):
      ## svg.parse(text) -> object
      try:
        let doc = parseSvg(text)
        if doc.root == nil:
          return throwError(ctx, "parse: no root element", exception)
        toJS(ctx, svgToHost(doc.root))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn stringify(value: HostValue, opts ?: HostValue):
      ## svg.stringify(value[, opts]) -> string
      var sopts = defaultSvgSerializeOptions()
      if opts.kind == hvObject:
        if "pretty" in opts.objVal:
          let pv = opts.objVal["pretty"]
          if pv.kind == hvBool:
            sopts.pretty = pv.boolVal
          elif pv.kind notin {hvUndefined, hvNull}:
            return throwError(ctx,
              "stringify: options.pretty must be a boolean", exception)
        if "minify" in opts.objVal:
          let mv = opts.objVal["minify"]
          if mv.kind == hvBool:
            sopts.minify = mv.boolVal
          elif mv.kind notin {hvUndefined, hvNull}:
            return throwError(ctx,
              "stringify: options.minify must be a boolean", exception)
      elif opts.kind notin {hvUndefined, hvNull}:
        return throwError(ctx, "stringify: options must be an object",
          exception)
      try:
        let node = hostToSvg(value, 0)
        if node.kind != svgElement:
          return throwError(ctx,
            "stringify: root must be an element node", exception)
        toJS(ctx, toSvg(node, sopts))
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
