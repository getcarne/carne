# Native std/yaml provider for the vancode JS engine.

import std/tables

import pkg/openparser/yaml

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

proc yamlToHost(n: YamlNode): HostValue =
  case n.kind
  of yamlNull:
    hvNull()
  of yamlBoolean:
    hvBool(n.boolValue)
  of yamlInteger:
    hvInt(n.intValue)
  of yamlFloat:
    hvFloat(n.floatValue)
  of yamlString:
    hvString(n.strValue)
  of yamlArray:
    var xs: seq[HostValue] = @[]
    for item in n.arrValue:
      xs.add(yamlToHost(item))
    hvArray(xs)
  of yamlObject:
    var obj = initOrderedTable[string, HostValue]()
    for k, v in n.objValue.pairs:
      obj[k] = yamlToHost(v)
    hvObject(obj)

proc skipped(v: HostValue): bool =
  v.kind in {hvUndefined, hvOther}

proc hostToYaml(v: HostValue, depth: int): YamlNode =
  if depth > maxHostValueDepth:
    raise newException(CatchableError,
      "value is too deeply nested or circular")
  case v.kind
  of hvUndefined, hvBytes, hvOther:
    raise newException(CatchableError, "value is not YAML-serializable")
  of hvNull:
    YamlNode(kind: yamlNull)
  of hvBool:
    YamlNode(kind: yamlBoolean, boolValue: v.boolVal)
  of hvInt:
    YamlNode(kind: yamlInteger, intValue: v.intVal)
  of hvFloat:
    let f = v.floatVal
    if f != f or f == Inf or f == -Inf:
      YamlNode(kind: yamlNull)
    else:
      YamlNode(kind: yamlFloat, floatValue: f)
  of hvString:
    YamlNode(kind: yamlString, strValue: v.strVal)
  of hvArray:
    let node = YamlNode(kind: yamlArray, arrValue: @[])
    for item in v.arrVal:
      if skipped(item):
        node.arrValue.add(YamlNode(kind: yamlNull))
      else:
        node.arrValue.add(hostToYaml(item, depth + 1))
    node
  of hvObject:
    let node = YamlNode(kind: yamlObject,
      objValue: newOrderedTable[string, YamlNode]())
    for k, item in v.objVal.pairs:
      if skipped(item):
        continue
      node.objValue[k] = hostToYaml(item, depth + 1)
    node

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(data: string):
      ## yaml.parse(data) -> object
      try:
        toJS(ctx, yamlToHost(parseYAMLNode(data)))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn stringify(value: HostValue):
      ## yaml.stringify(value) -> string
      try:
        toJS(ctx, dump(hostToYaml(value, 0)))
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
