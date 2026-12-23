# Native std/sql provider for the vancode JS engine.

import std/[strutils, tables]

import pkg/openparser/sql

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

const literalKinds = {nkIdent, nkQuotedIdent, nkStringLit, nkBitStringLit,
  nkHexStringLit, nkIntegerLit, nkNumericLit, nkPlaceholder, nkRaw}

proc sqlToHost(n: SqlNode): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["kind"] = hvString(($n.kind)[2 .. ^1])
  if n.kind in literalKinds:
    obj["value"] = hvString(n.strVal)
    if n.quote != qkNone:
      obj["quote"] = hvString(($n.quote)[2 .. ^1])
  else:
    var kids: seq[HostValue] = @[]
    for child in n.sons:
      kids.add(sqlToHost(child))
    obj["children"] = hvArray(kids)
  hvObject(obj)

proc hostToSql(v: HostValue, depth: int): SqlNode =
  if depth > maxHostValueDepth:
    raise newException(CatchableError,
      "AST is too deeply nested or circular")
  if v.kind != hvObject:
    raise newException(CatchableError, "AST nodes must be objects")
  if "kind" notin v.objVal or v.objVal["kind"].kind != hvString:
    raise newException(CatchableError, "AST nodes need {kind, ...}")
  let kindStr = v.objVal["kind"].strVal
  var kind: SqlNodeKind
  try:
    kind = parseEnum[SqlNodeKind]("nk" & kindStr)
  except ValueError:
    raise newException(CatchableError,
      "unknown AST kind \"" & kindStr & "\"")
  if kind in literalKinds:
    var val = ""
    if "value" in v.objVal:
      if v.objVal["value"].kind != hvString:
        raise newException(CatchableError,
          "AST \"value\" must be a string")
      val = v.objVal["value"].strVal
    var q = qkNone
    if "quote" in v.objVal:
      if v.objVal["quote"].kind != hvString:
        raise newException(CatchableError,
          "AST \"quote\" must be a string")
      let qs = v.objVal["quote"].strVal
      try:
        q = parseEnum[QuoteKind]("qk" & qs)
      except ValueError:
        raise newException(CatchableError,
          "unknown AST quote \"" & qs & "\"")
    return newNode(kind, val, q)
  var sons: seq[SqlNode] = @[]
  if "children" in v.objVal:
    let cv = v.objVal["children"]
    if cv.kind != hvArray:
      raise newException(CatchableError,
        "AST \"children\" must be an array")
    for item in cv.arrVal:
      sons.add(hostToSql(item, depth + 1))
  newNode(kind, sons)

proc parseDriver(s: string): SqlDriver =
  case s
  of "sqlite": sqlite
  of "postgres", "pgsql": pgsql
  of "mysql": mysql
  else:
    raise newException(CatchableError, "unknown SQL dialect \"" & s & "\"")

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn sqlParse(dialect: string, sql: string):
      ## sql dialect parse (internal; exported per-dialect below)
      let dname = if dialect == "postgres": "postgres" else: dialect
      try:
        toJS(ctx, sqlToHost(parseSql(sql, parseDriver(dialect))))
      except CatchableError as e:
        return throwError(ctx, dname & ".parse: " & e.msg, exception)

    module.registerFn sqlStringify(dialect: string, ast: HostValue):
      ## sql dialect stringify (internal; exported per-dialect below)
      let dname = if dialect == "postgres": "postgres" else: dialect
      try:
        toJS(ctx, renderSql(hostToSql(ast, 0), false,
          parseDriver(dialect)))
      except CatchableError as e:
        return throwError(ctx, dname & ".stringify: " & e.msg, exception)

    module.registerFn sqlFormat(dialect: string, sql: string,
        opts ?: HostValue):
      ## sql dialect format (internal; exported per-dialect below)
      let dname = if dialect == "postgres": "postgres" else: dialect
      var upper = false
      if opts.kind == hvObject:
        if "upperCase" in opts.objVal:
          let uv = opts.objVal["upperCase"]
          if uv.kind == hvBool:
            upper = uv.boolVal
          elif uv.kind notin {hvUndefined, hvNull}:
            return throwError(ctx, dname &
              ".format: options.upperCase must be a boolean, got " &
              hostTypeName(uv), exception, "TypeError")
      elif opts.kind notin {hvUndefined, hvNull}:
        return throwError(ctx,
          dname & ".format: options must be an object", exception,
          "TypeError")
      try:
        toJS(ctx, renderSql(parseSql(sql, parseDriver(dialect)), upper,
          parseDriver(dialect)))
      except CatchableError as e:
        return throwError(ctx, dname & ".format: " & e.msg, exception)

    module.registerFn sqlValidate(dialect: string, sql: string):
      ## sql dialect validate (internal; exported per-dialect below)
      var obj = initOrderedTable[string, HostValue]()
      try:
        discard parseSql(sql, parseDriver(dialect))
        obj["valid"] = hvBool(true)
      except CatchableError as e:
        obj["valid"] = hvBool(false)
        obj["error"] = hvString(e.msg)
      toJS(ctx, hvObject(obj))

  # Per-dialect namespace objects over the internal host procs; the
  # direct `sqlParse` etc. exports are removed again so the surface
  # matches the JSC module (dialect objects only).
  for d in ["sqlite", "postgres", "mysql"]:
    module.addWrapperLine("const " & d & " = {};\n" &
      d & ".parse = function (sql) { return __native_sqlParse(\"" & d &
      "\", sql); };\n" &
      d & ".stringify = function (ast) { return __native_sqlStringify(\"" &
      d & "\", ast); };\n" &
      d & ".format = function (sql, opts) { return __native_sqlFormat(\"" &
      d & "\", sql, opts); };\n" &
      d & ".validate = function (sql) { return __native_sqlValidate(\"" &
      d & "\", sql); };\n" &
      "exports." & d & " = " & d & ";\n")
  module.addWrapperLine("""
delete exports.sqlParse;
delete exports.sqlStringify;
delete exports.sqlFormat;
delete exports.sqlValidate;
""")
