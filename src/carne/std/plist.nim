# Native std/plist provider for the vancode JS engine.

import std/json
import std/tables

import pkg/openparser/plist

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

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

proc skipped(v: HostValue): bool =
  v.kind in {hvUndefined, hvOther}

proc hostToJson(v: HostValue, depth: int): JsonNode =
  if depth > maxHostValueDepth:
    raise newException(CatchableError,
      "value is too deeply nested or circular")
  case v.kind
  of hvUndefined, hvBytes, hvOther:
    raise newException(CatchableError, "value is not JSON-serializable")
  of hvNull:
    result = newJNull()
  of hvBool:
    result = %v.boolVal
  of hvInt:
    result = %v.intVal
  of hvFloat:
    result = %v.floatVal
  of hvString:
    result = %v.strVal
  of hvArray:
    result = newJArray()
    for item in v.arrVal:
      if skipped(item):
        result.add(newJNull())
      else:
        result.add(hostToJson(item, depth + 1))
  of hvObject:
    result = newJObject()
    for k, item in v.objVal.pairs:
      if skipped(item):
        continue
      result[k] = hostToJson(item, depth + 1)

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(text: string):
      ## plist.parse(text) -> object
      try:
        toJS(ctx, jsonToHost(parsePlist(text)))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn stringify(value: HostValue):
      ## plist.stringify(value) -> string
      try:
        toJS(ctx, toXmlPlist(hostToJson(value, 0)))
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
