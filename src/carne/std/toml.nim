# Native std/toml provider for the vancode JS engine.

import std/tables

import pkg/openparser/toml

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

proc tomlToHost(n: TomlNode): HostValue =
  case n.kind
  of tvkString:
    hvString(n.strVal)
  of tvkDateTime:
    hvString(n.dateRaw)
  of tvkInteger:
    hvInt(n.intVal)
  of tvkFloat:
    hvFloat(n.floatVal)
  of tvkBoolean:
    hvBool(n.boolVal)
  of tvkArray:
    var xs: seq[HostValue] = @[]
    for item in n.arrayVal:
      xs.add(tomlToHost(item))
    hvArray(xs)
  of tvkTable:
    var obj = initOrderedTable[string, HostValue]()
    for k, v in n.tableVal.pairs:
      obj[k] = tomlToHost(v)
    hvObject(obj)

proc skipped(v: HostValue): bool =
  v.kind in {hvUndefined, hvOther}

proc hostToToml(v: HostValue, depth: int): TomlNode =
  if depth > maxHostValueDepth:
    raise newException(CatchableError, "is too deeply nested or circular")
  case v.kind
  of hvUndefined, hvBytes, hvOther:
    raise newException(CatchableError, "value is not TOML-serializable")
  of hvNull:
    raise newException(CatchableError, "null has no TOML representation")
  of hvBool:
    TomlNode(kind: tvkBoolean, boolVal: v.boolVal)
  of hvInt:
    TomlNode(kind: tvkInteger, intVal: v.intVal)
  of hvFloat:
    let f = v.floatVal
    if f != f or f == Inf or f == -Inf:
      raise newException(CatchableError,
        "null has no TOML representation")
    TomlNode(kind: tvkFloat, floatVal: f)
  of hvString:
    TomlNode(kind: tvkString, strVal: v.strVal)
  of hvArray:
    let node = TomlNode(kind: tvkArray, arrayVal: @[], tableArray: false)
    for item in v.arrVal:
      if skipped(item):
        raise newException(CatchableError,
          "null has no TOML representation")
      node.arrayVal.add(hostToToml(item, depth + 1))
    node
  of hvObject:
    let node = TomlNode(kind: tvkTable,
      tableVal: newOrderedTable[string, TomlNode]())
    for k, item in v.objVal.pairs:
      if skipped(item):
        continue
      node.tableVal[k] = hostToToml(item, depth + 1)
    node

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(data: string):
      ## toml.parse(data) -> object
      try:
        toJS(ctx, tomlToHost(parseTOML(data)))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn stringify(value: HostValue):
      ## toml.stringify(value) -> string
      if value.kind != hvObject:
        return throwError(ctx,
          "stringify: TOML document root must be an object", exception)
      try:
        toJS(ctx, dumpTOML(hostToToml(value, 0)))
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
