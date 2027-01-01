# Native std/csv provider for the vancode JS engine.

import std/[math, strutils, tables]

import pkg/openparser/csv

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

type
  CsvNativeOptions = object
    headers: bool
    delimiter: char
    quote: char

proc readOptions(ov: HostValue, defaultHeaders: bool): CsvNativeOptions =
  ## Options snapshot -> CsvNativeOptions (defaults when absent).
  ## Raises CatchableError on a non-object options value.
  result = CsvNativeOptions(headers: defaultHeaders, delimiter: ',',
    quote: '"')
  if ov.kind in {hvUndefined, hvNull}:
    return
  if ov.kind != hvObject:
    raise newException(CatchableError, "options must be an object")
  if "headers" in ov.objVal:
    let h = ov.objVal["headers"]
    if h.kind == hvBool:
      result.headers = h.boolVal
  if "delimiter" in ov.objVal:
    let d = ov.objVal["delimiter"]
    if d.kind == hvString and d.strVal.len > 0:
      result.delimiter = d.strVal[0]
  if "quote" in ov.objVal:
    let q = ov.objVal["quote"]
    if q.kind == hvString and q.strVal.len > 0:
      result.quote = q.strVal[0]

proc cellText(v: HostValue): string =
  case v.kind
  of hvString: v.strVal
  of hvInt: $v.intVal
  of hvFloat:
    if v.floatVal == trunc(v.floatVal) and abs(v.floatVal) < 9007199254740991.0:
      $(int64(v.floatVal))
    else:
      $v.floatVal
  of hvBool:
    if v.boolVal: "true" else: "false"
  of hvNull, hvUndefined: ""
  else: ""

proc isScalar(v: HostValue): bool =
  v.kind notin {hvObject, hvArray, hvOther}

proc escField(s: string, delim, quote: char): string =
  var needs = false
  for c in s:
    if c == delim or c == quote or c == '\n' or c == '\r':
      needs = true
      break
  if not needs:
    return s
  result = newStringOfCap(s.len + 2)
  result.add(quote)
  for c in s:
    if c == quote:
      result.add(quote)
      result.add(quote)
    else:
      result.add(c)
  result.add(quote)

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(data: string, opts ?: HostValue):
      ## csv.parse(data[, opts]) -> array
      try:
        let o = readOptions(opts, false)
        var rows: seq[seq[string]] = @[]
        var copts = defaultCsvOptions()
        copts.delimiter = o.delimiter
        copts.quote = o.quote
        parseCsvString(data,
          proc (fields: openArray[CsvFieldSlice], row: int): bool =
            var rowVals: seq[string] = @[]
            for f in fields:
              rowVals.add($f)
            rows.add(rowVals)
            true,
          copts)
        var parsed: HostValue
        if o.headers and rows.len > 0:
          let heads = rows[0]
          var arr: seq[HostValue] = @[]
          for ri in 1 ..< rows.len:
            var obj = initOrderedTable[string, HostValue]()
            for i, h in heads:
              obj[h] = hvString(if i < rows[ri].len: rows[ri][i] else: "")
            arr.add(hvObject(obj))
          parsed = hvArray(arr)
        else:
          var arr: seq[HostValue] = @[]
          for rowVals in rows:
            var rowArr: seq[HostValue] = @[]
            for cell in rowVals:
              rowArr.add(hvString(cell))
            arr.add(hvArray(rowArr))
          parsed = hvArray(arr)
        toJS(ctx, parsed)
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn stringify(value: HostValue, opts ?: HostValue):
      ## csv.stringify(value[, opts]) -> string
      try:
        let o = readOptions(opts, true)
        if value.kind != hvArray:
          return throwError(ctx, "stringify: expected array, got " &
            hostTypeName(value), exception)
        if value.arrVal.len == 0:
          return toJS(ctx, "")
        var rows: seq[seq[string]] = @[]
        if value.arrVal[0].kind == hvArray:
          for item in value.arrVal:
            if item.kind != hvArray:
              return throwError(ctx, "stringify: expected array of " &
                "arrays or array of objects, got mixed kinds", exception)
            var row: seq[string] = @[]
            for cell in item.arrVal:
              if not isScalar(cell):
                return throwError(ctx,
                  "stringify: cells must be scalars, got " &
                  hostTypeName(cell), exception)
              row.add(escField(cellText(cell), o.delimiter, o.quote))
            rows.add(row)
        elif value.arrVal[0].kind == hvObject:
          var colKeys: seq[string] = @[]
          for k in value.arrVal[0].objVal.keys:
            colKeys.add(k)
          if o.headers:
            var hr: seq[string] = @[]
            for k in colKeys:
              hr.add(escField(k, o.delimiter, o.quote))
            rows.add(hr)
          for item in value.arrVal:
            if item.kind != hvObject:
              return throwError(ctx, "stringify: expected array of " &
                "arrays or array of objects, got mixed kinds", exception)
            var row: seq[string] = @[]
            for k in colKeys:
              if k in item.objVal:
                let cell = item.objVal[k]
                if not isScalar(cell):
                  return throwError(ctx,
                    "stringify: cells must be scalars, got " &
                    hostTypeName(cell), exception)
                row.add(escField(cellText(cell), o.delimiter, o.quote))
              else:
                row.add("")
            rows.add(row)
        else:
          return throwError(ctx,
            "stringify: expected array of arrays or array of objects",
            exception)
        var outLines: seq[string] = @[]
        for row in rows:
          outLines.add(row.join($o.delimiter))
        toJS(ctx, outLines.join("\n"))
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
