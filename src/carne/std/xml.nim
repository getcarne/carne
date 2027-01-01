# Native std/xml provider for the vancode JS engine.

import std/tables

import pkg/openparser/xml

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

proc xmlToHost(n: XmlNode): HostValue =
  case n.kind
  of xnElement:
    var attrs = initOrderedTable[string, HostValue]()
    for k, v in n.attrs.pairs:
      attrs[k] = hvString(v)
    var children: seq[HostValue] = @[]
    for c in n.children:
      case c.kind
      of xnElement, xnText, xnCdata:
        children.add(xmlToHost(c))
      else:
        discard
    var obj = initOrderedTable[string, HostValue]()
    obj["tag"] = hvString(n.tag)
    obj["attrs"] = hvObject(attrs)
    obj["children"] = hvArray(children)
    hvObject(obj)
  of xnText:
    hvString(n.text)
  of xnCdata:
    hvString(n.cdata)
  else:
    hvNull()

proc reqProp(obj: OrderedTable[string, HostValue], key: string): HostValue =
  if key notin obj:
    raise newException(CatchableError,
      "node object needs \"" & key & "\"")
  obj[key]

proc hostToXml(v: HostValue, depth: int): XmlNode =
  if depth > maxHostValueDepth:
    raise newException(CatchableError,
      "node is too deeply nested or circular")
  case v.kind
  of hvString:
    return XmlNode(kind: xnText, text: v.strVal)
  of hvObject:
    discard
  else:
    raise newException(CatchableError,
      "node must be an object with tag/attrs/children")
  let tagV = reqProp(v.objVal, "tag")
  if tagV.kind != hvString:
    raise newException(CatchableError,
      "node object needs a string \"tag\"")
  let attrsV = reqProp(v.objVal, "attrs")
  if attrsV.kind != hvObject:
    raise newException(CatchableError,
      "node object needs an object \"attrs\"")
  let childrenV = reqProp(v.objVal, "children")
  if childrenV.kind != hvArray:
    raise newException(CatchableError,
      "node object needs an array \"children\"")
  var attrs = initOrderedTable[string, string]()
  for k, av in attrsV.objVal.pairs:
    if av.kind != hvString:
      raise newException(CatchableError,
        "attribute \"" & k & "\" must be a string")
    attrs[k] = av.strVal
  var children: seq[XmlNode] = @[]
  for item in childrenV.arrVal:
    children.add(hostToXml(item, depth + 1))
  XmlNode(kind: xnElement, tag: tagV.strVal, attrs: attrs,
    children: children)

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(data: string):
      ## xml.parse(data) -> object
      try:
        let node = fromXml(data)
        if node == nil or node.kind != xnElement:
          return throwError(ctx, "parse: no root element", exception)
        toJS(ctx, xmlToHost(node))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn stringify(value: HostValue):
      ## xml.stringify(value) -> string
      try:
        let node = hostToXml(value, 0)
        if node.kind != xnElement:
          return throwError(ctx,
            "stringify: root must be an object with tag/attrs/children",
            exception)
        toJS(ctx, toXml(node))
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
