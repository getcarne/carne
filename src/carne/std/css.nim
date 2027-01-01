# Native std/css provider for the vancode JS engine.
#
# CSS parsing, validation and serialization via openparser.
# Conversion helpers mirror `src/carne/std/css.nim` (the JSC
# version) over HostValue snapshots.

import std/[strutils, tables]

import pkg/openparser/css

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

const maxDumpDepth = 64

proc cssValueToHost(v: CssValue): HostValue =
  ## CssValue -> HostValue (mirrors the JSC live-object shape).
  var obj = initOrderedTable[string, HostValue]()
  obj["kind"] = hvString(($v.kind)[3 .. ^1])
  case v.kind
  of cvkFunction:
    obj["name"] = hvString(v.funcName)
    var vals: seq[HostValue] = @[]
    for a in v.args:
      vals.add(cssValueToHost(a))
    obj["args"] = hvArray(vals)
  of cvkNumber:
    obj["value"] = hvString(v.numValue)
  of cvkDimension:
    obj["value"] = hvString(v.dimValue)
    obj["unit"] = hvString(v.dimUnit)
  of cvkPercentage:
    obj["value"] = hvString(v.pctValue)
  of cvkString:
    obj["value"] = hvString(v.strValue)
  of cvkUrl:
    obj["value"] = hvString(v.urlValue)
  of cvkIdent:
    obj["value"] = hvString(v.identValue)
  of cvkHash:
    obj["value"] = hvString(v.hashValue)
  of cvkImportant:
    obj["important"] = hvBool(true)
  of cvkBlock:
    var vals: seq[HostValue] = @[]
    for b in v.blockValues:
      vals.add(cssValueToHost(b))
    obj["values"] = hvArray(vals)
    obj["blockKind"] = hvString($v.blockKind)
  of cvkPreserved:
    obj["value"] = hvString(v.preservedValue)
  of cvkComment:
    obj["text"] = hvString(v.commentText)
  hvObject(obj)

proc cssValsToHost(vals: seq[CssValue]): HostValue =
  var outs: seq[HostValue] = @[]
  for v in vals:
    outs.add(cssValueToHost(v))
  hvArray(outs)

proc cssNodeToHost(n: CssNode): HostValue =
  ## CssNode -> HostValue (mirrors the JSC live-object shape).
  var obj = initOrderedTable[string, HostValue]()
  obj["kind"] = hvString(($n.kind)[3 .. ^1])
  case n.kind
  of cssStyleSheet:
    var vals: seq[HostValue] = @[]
    for r in n.rules:
      vals.add(cssNodeToHost(r))
    obj["rules"] = hvArray(vals)
  of cssRuleSet:
    var sels: seq[HostValue] = @[]
    for s in n.selectors:
      sels.add(cssNodeToHost(s))
    obj["selectors"] = hvArray(sels)
    var decls: seq[HostValue] = @[]
    for d in n.declarations:
      decls.add(cssNodeToHost(d))
    obj["declarations"] = hvArray(decls)
  of cssSelector:
    obj["selectorKind"] = hvString(($n.selectorKind)[8 .. ^1])
    var parts: seq[HostValue] = @[]
    for p in n.parts:
      parts.add(hvString(p))
    obj["parts"] = hvArray(parts)
  of cssDeclaration:
    obj["property"] = hvString(n.property)
    obj["value"] = hvString(n.rawValue)
    obj["important"] = hvBool(n.important)
  of cssComment:
    obj["text"] = hvString(n.text)
  of cssAtRule:
    obj["name"] = hvString(n.atName)
    obj["prelude"] = hvString(n.prelude)
    var rvals: seq[HostValue] = @[]
    for r in n.atRules:
      rvals.add(cssNodeToHost(r))
    obj["rules"] = hvArray(rvals)
    obj["values"] = cssValsToHost(n.blockValues)
  of cssValue:
    obj["raw"] = hvString(n.raw)
    obj["values"] = cssValsToHost(n.components)
  hvObject(obj)

const VendorPrefixes = ["-webkit-", "-moz-", "-ms-", "-o-"]

proc knownProperty(data: CssData; prop: string): bool =
  ## Custom properties are always valid; otherwise the name (modulo a
  ## single vendor prefix) must exist in the spec tables.
  if prop.startsWith("--"):
    return true
  if getPropertySyntax(data, prop) != nil:
    return true
  for prefix in VendorPrefixes:
    if prop.startsWith(prefix) and
        getPropertySyntax(data, prop[prefix.len .. ^1]) != nil:
      return true
  false

proc problemObj(prop, value: string;
    errors: seq[HostValue]): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["property"] = hvString(prop)
  obj["value"] = hvString(value)
  obj["valid"] = hvBool(false)
  obj["errors"] = hvArray(errors)
  hvObject(obj)

proc declError(message, prop, value: string): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["message"] = hvString(message)
  obj["property"] = hvString(prop)
  obj["value"] = hvString(value)
  hvObject(obj)

proc checkDecl(data: CssData; decl: CssNode;
    arr: var seq[HostValue]) =
  ## Appends a problem object when the declaration is invalid.
  if decl.kind != cssDeclaration:
    return
  if not knownProperty(data, decl.property):
    arr.add(problemObj(decl.property, decl.rawValue,
      @[declError("Unknown property", decl.property, decl.rawValue)]))
    return
  let res = validateDeclaration(data, decl)
  if not res.valid:
    var errs: seq[HostValue] = @[]
    for e in res.errors:
      errs.add(declError(e.message, e.property, e.value))
    arr.add(problemObj(decl.property, decl.rawValue, errs))

proc checkNode(data: CssData; node: CssNode;
    arr: var seq[HostValue]) =
  case node.kind
  of cssRuleSet:
    for decl in node.declarations:
      checkDecl(data, decl, arr)
  of cssAtRule:
    for child in node.atRules:
      if child.kind == cssDeclaration:
        checkDecl(data, child, arr)
      else:
        checkNode(data, child, arr)
  else:
    discard

var cssDataReady = false
var cssData: CssData

proc getCssData(): CssData =
  ## loadCssData parses the embedded spec tables; cache across calls.
  if not cssDataReady:
    cssData = loadCssData()
    cssDataReady = true
  cssData

proc cssErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc cHas(obj: HostValue; key: string): bool =
  obj.kind == hvObject and key in obj.objVal and
    obj.objVal[key].kind != hvUndefined

proc cRequireObj(v: HostValue; what: string): HostValue =
  if v.kind != hvObject:
    raise cssErr(what)
  v

proc cReadStr(v: HostValue; what: string): string =
  if v.kind != hvString:
    raise cssErr(what)
  v.strVal

proc cReadReqStr(obj: HostValue; key: string): string =
  if not cHas(obj, key):
    raise cssErr("\"" & key & "\" is required")
  cReadStr(obj.objVal[key], "\"" & key & "\" must be a string")

proc cReadOptStr(obj: HostValue; key: string): string =
  if not cHas(obj, key):
    return ""
  cReadStr(obj.objVal[key], "\"" & key & "\" must be a string")

proc cReadBool(obj: HostValue; key: string): bool =
  if not cHas(obj, key):
    return false
  let v = obj.objVal[key]
  if v.kind != hvBool:
    raise cssErr("\"" & key & "\" must be a boolean")
  v.boolVal

proc cRequireArr(v: HostValue; what: string): HostValue =
  if v.kind != hvArray:
    raise cssErr(what)
  v

proc cReadStrs(obj: HostValue; key: string): seq[string] =
  if not cHas(obj, key):
    return @[]
  let v = cRequireArr(obj.objVal[key],
    "\"" & key & "\" must be an array")
  for item in v.arrVal:
    result.add(cReadStr(item, "\"" & key & "\" must list strings"))

proc hostToCssValue(v: HostValue, depth: int): CssValue =
  if depth > maxDumpDepth:
    raise cssErr("value is too deeply nested or circular")
  let o = cRequireObj(v, "values must be objects with {kind, ...}")
  if not cHas(o, "kind"):
    raise cssErr("values must be objects with {kind, ...}")
  let kind = cReadStr(o.objVal["kind"],
    "values must be objects with {kind, ...}")
  case kind
  of "Function":
    var args: seq[CssValue] = @[]
    if cHas(o, "args"):
      let av = cRequireArr(o.objVal["args"], "\"args\" must be an array")
      for item in av.arrVal:
        args.add(hostToCssValue(item, depth + 1))
    CssValue(kind: cvkFunction, funcName: cReadReqStr(o, "name"),
      args: args)
  of "Number":
    let s = cReadReqStr(o, "value")
    var f = 0.0
    try: f = parseFloat(s)
    except ValueError: discard
    CssValue(kind: cvkNumber, numValue: s, numFloat: f)
  of "Dimension":
    let s = cReadReqStr(o, "value")
    var f = 0.0
    try: f = parseFloat(s)
    except ValueError: discard
    CssValue(kind: cvkDimension, dimValue: s,
      dimUnit: cReadOptStr(o, "unit"), dimFloat: f)
  of "Percentage":
    let s = cReadReqStr(o, "value")
    var f = 0.0
    try: f = parseFloat(s.strip(chars = {'%'}))
    except ValueError: discard
    CssValue(kind: cvkPercentage, pctValue: s, pctFloat: f)
  of "String":
    CssValue(kind: cvkString, strValue: cReadReqStr(o, "value"))
  of "Url":
    CssValue(kind: cvkUrl, urlValue: cReadReqStr(o, "value"))
  of "Ident":
    CssValue(kind: cvkIdent, identValue: cReadReqStr(o, "value"))
  of "Hash":
    CssValue(kind: cvkHash, hashValue: cReadReqStr(o, "value"),
      hashFlag: "")
  of "Important":
    CssValue(kind: cvkImportant)
  of "Block":
    var vals: seq[CssValue] = @[]
    if cHas(o, "values"):
      let av = cRequireArr(o.objVal["values"],
        "\"values\" must be an array")
      for item in av.arrVal:
        vals.add(hostToCssValue(item, depth + 1))
    var bk = '('
    if cHas(o, "blockKind"):
      let bs = cReadStr(o.objVal["blockKind"],
        "\"blockKind\" must be a string")
      if bs.len > 0 and bs[0] in {'{', '(', '['}:
        bk = bs[0]
    CssValue(kind: cvkBlock, blockKind: bk, blockValues: vals)
  of "Preserved":
    CssValue(kind: cvkPreserved, preservedValue: cReadReqStr(o, "value"))
  of "Comment":
    CssValue(kind: cvkComment, commentText: cReadReqStr(o, "text"))
  else:
    raise cssErr("unknown value kind \"" & kind & "\"")

proc hostToCssValues(obj: HostValue; key: string): seq[CssValue] =
  if not cHas(obj, key):
    return @[]
  let v = cRequireArr(obj.objVal[key],
    "\"" & key & "\" must be an array")
  for item in v.arrVal:
    result.add(hostToCssValue(item, 0))

proc hostToCssNode(v: HostValue, depth: int): CssNode =
  if depth > maxDumpDepth:
    raise cssErr("node is too deeply nested or circular")
  let o = cRequireObj(v, "rules must be objects with {kind, ...}")
  if not cHas(o, "kind"):
    raise cssErr("rules must be objects with {kind, ...}")
  let kind = cReadStr(o.objVal["kind"],
    "rules must be objects with {kind, ...}")
  case kind
  of "RuleSet":
    var sels: seq[CssNode] = @[]
    var decls: seq[CssNode] = @[]
    if cHas(o, "selectors"):
      let sv = cRequireArr(o.objVal["selectors"],
        "\"selectors\" must be an array")
      for item in sv.arrVal:
        sels.add(hostToCssNode(item, depth + 1))
    if cHas(o, "declarations"):
      let dv = cRequireArr(o.objVal["declarations"],
        "\"declarations\" must be an array")
      for item in dv.arrVal:
        decls.add(hostToCssNode(item, depth + 1))
    CssNode(kind: cssRuleSet, selectors: sels, declarations: decls)
  of "Selector":
    var sk = selectorType
    if cHas(o, "selectorKind"):
      let s = cReadStr(o.objVal["selectorKind"],
        "\"selectorKind\" must be a string")
      case s
      of "Class": sk = selectorClass
      of "Id": sk = selectorId
      of "Type": sk = selectorType
      of "Pseudo": sk = selectorPseudo
      of "PseudoElement": sk = selectorPseudoElement
      of "Attribute": sk = selectorAttribute
      of "Universal": sk = selectorUniversal
      of "Combinator": sk = selectorCombinator
      else: raise cssErr("unknown selectorKind \"" & s & "\"")
    CssNode(kind: cssSelector, selectorKind: sk,
      parts: cReadStrs(o, "parts"))
  of "Declaration":
    CssNode(kind: cssDeclaration,
      property: cReadReqStr(o, "property"),
      rawValue: if cHas(o, "value"):
        cReadStr(o.objVal["value"], "\"value\" must be a string") else: "",
      valueComponents: @[],
      important: cReadBool(o, "important"))
  of "Comment":
    CssNode(kind: cssComment, text: cReadReqStr(o, "text"))
  of "AtRule":
    var rules: seq[CssNode] = @[]
    if cHas(o, "rules"):
      let rv = cRequireArr(o.objVal["rules"],
        "\"rules\" must be an array")
      for item in rv.arrVal:
        rules.add(hostToCssNode(item, depth + 1))
    CssNode(kind: cssAtRule, atName: cReadReqStr(o, "name"),
      prelude: cReadOptStr(o, "prelude"), atRules: rules,
      blockValues: hostToCssValues(o, "values"))
  of "Value":
    CssNode(kind: cssValue, raw: cReadReqStr(o, "raw"),
      components: hostToCssValues(o, "values"))
  else:
    raise cssErr("unknown node kind \"" & kind & "\"")

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(text: string):
      ## css.parse(text) -> {rules: [...]}
      try:
        let sheet = parseCss(text)
        var vals: seq[HostValue] = @[]
        for r in sheet.nodes:
          vals.add(cssNodeToHost(r))
        var obj = initOrderedTable[string, HostValue]()
        obj["rules"] = hvArray(vals)
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn validate(text: string):
      ## css.validate(text) -> problems per declaration ([] when clean)
      try:
        let data = getCssData()
        var vals: seq[HostValue] = @[]
        for node in parseCss(text).nodes:
          checkNode(data, node, vals)
        toJS(ctx, hvArray(vals))
      except CatchableError as e:
        return throwError(ctx, "validate: " & e.msg, exception)

    module.registerFn stringify(value: HostValue):
      ## css.stringify({rules}) -> string
      try:
        let o = cRequireObj(value, "stylesheet must be an object")
        if not cHas(o, "rules"):
          raise cssErr("stylesheet needs {rules}")
        let rv = cRequireArr(o.objVal["rules"],
          "\"rules\" must be an array")
        var sheet = CssStyleSheet(nodes: @[])
        for item in rv.arrVal:
          sheet.nodes.add(hostToCssNode(item, 0))
        toJS(ctx, $sheet)
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
