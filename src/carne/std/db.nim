# Native std/db/driver provider for the vancode JS engine.
#
# Async + sync database executor (sqlite, postgres), mirroring
# `src/carne/std/db.nim` (the JSC version) through the native
# bridge: everything runs on the JS thread, async calls execute on
# the calling tick and settle on the next loop turn (zero-delay
# timer), sync twins block and return directly. Statements are
# validated with the std/sql dialect grammars before executing.
#
# BLOB cells become Uint8Array values, like JSC.
#
# Handles are JS objects built by the wrapper factory (`__dbHandle`
# kept exported for the connect path); entries are keyed by a
# JS-visible id counter.

import std/[math, strutils, tables]

import pkg/db_connector/sqlite3
import pkg/openparser/sql
import ./pgdyn

import powpow/loop

import vancode/abi/value
import vancode/abi/instr
from vancode/frontend/symbols import paramDef, ttyAny, ttyFloat, ttyString
import vancode/ffi/client

import ../bridge
import ../jsnative/promises as jsPromises

type
  DbDialect = enum
    ddSqlite, ddPostgres

  DbEntry = object
    process: ProcessState
    id: int
    dialect: DbDialect
    dialectName: string
    sqliteDb: PSqlite3
    pgConn: PPGconn
    handle: Value
    closed: bool

  DbParamKind = enum
    dpkNull, dpkInt, dpkFloat, dpkText, dpkBool, dpkBlob

  DbParam = object
    case kind: DbParamKind
    of dpkNull: discard
    of dpkInt: i: int64
    of dpkFloat: f: float
    of dpkText, dpkBlob: s: string
    of dpkBool: b: bool

  DbCellKind = enum
    dckNull, dckInt, dckFloat, dckText, dckBlob, dckBool

  DbCell = object
    case kind: DbCellKind
    of dckNull: discard
    of dckInt: i: int64
    of dckFloat: f: float
    of dckText: s: string
    of dckBlob: b: string
    of dckBool: bl: bool

  DbResult = object
    cols: seq[string]
    rows: seq[seq[DbCell]]
    changes: int64
    lastId: int64
    hasLastId: bool

var dbConns {.threadvar.}: Table[int, DbEntry]
var nextDbId {.threadvar.}: int
var dbFactoryCache {.threadvar.}: tuple[process: ProcessState,
  factory: Value]

proc dbErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc ensureLoop(p: ProcessState): Loop =
  if p.loop == nil:
    p.loop = newLoop()
  p.loop

proc escConnVal(v: string): string =
  ## libpq keyword/value escaping for built conninfo strings.
  if v.len == 0:
    return "''"
  var needsQuote = false
  for c in v:
    if c in {' ', '\'', '\\', '='}:
      needsQuote = true
      break
  if not needsQuote:
    return v
  result = "'"
  for c in v:
    if c in {'\'', '\\'}:
      result.add('\\')
    result.add(c)
  result.add('\'')

proc specOpt(obj: HostValue; key: string; def: HostValue): HostValue =
  if obj.kind != hvObject or key notin obj.objVal:
    return def
  obj.objVal[key]

proc specInt(v: HostValue): int =
  ## Integer spec field (port/connectTimeout); raises CatchableError
  ## on anything non-integral (callers rephrase).
  case v.kind
  of hvInt: int(v.intVal)
  of hvFloat:
    if v.floatVal == trunc(v.floatVal) and
        v.floatVal >= float64(low(int)) and
        v.floatVal <= float64(high(int)):
      int(v.floatVal)
    else:
      raise dbErr("not an integer")
  else:
    raise dbErr("not an integer")

proc parseSpec(v: HostValue): tuple[dialect: DbDialect, path,
    conninfo: string] =
  ## Connection spec -> dialect + sqlite path or pg conninfo. Raises
  ## with usage examples on anything else (messages mirror JSC).
  if v.kind == hvString:
    let s = v.strVal
    if s.startsWith("sqlite:"):
      let p = s["sqlite:".len .. ^1]
      if p.len == 0:
        raise dbErr(
          "connect: sqlite path is empty (try \"sqlite::memory:\")")
      return (ddSqlite, p, "")
    if s.startsWith("postgres://") or s.startsWith("postgresql://"):
      return (ddPostgres, "", s)
    raise dbErr(
      "connect: expected \"sqlite:<path>\" or \"postgres://...\", got \"" &
      s & "\"")
  if v.kind != hvObject:
    raise dbErr(
      "connect: expected a connection string or object, got " &
      hostTypeName(v))
  let d = specOpt(v, "dialect", hvUndefined())
  if d.kind != hvString or (d.strVal != "sqlite" and
      d.strVal != "postgres"):
    raise dbErr(
      "connect: object spec needs {dialect: \"sqlite\" | \"postgres\"}")
  if d.strVal == "sqlite":
    let p = specOpt(v, "path", hvUndefined())
    if p.kind != hvString or p.strVal.len == 0:
      raise dbErr(
        "connect: sqlite object spec needs {dialect: \"sqlite\", path}")
    return (ddSqlite, p.strVal, "")
  let host = specOpt(v, "host", hvString("127.0.0.1"))
  let user = specOpt(v, "user", hvString(""))
  let password = specOpt(v, "password", hvString(""))
  let database = specOpt(v, "database", hvUndefined())
  if host.kind != hvString or user.kind != hvString or
      password.kind != hvString:
    raise dbErr("connect: postgres host/user/password must be strings")
  if database.kind != hvString or database.strVal.len == 0:
    raise dbErr("connect: postgres object spec needs {database}")
  let port = specOpt(v, "port", hvInt(5432))
  let timeout = specOpt(v, "connectTimeout", hvInt(10))
  var portNum = 5432
  var timeoutNum = 10
  try:
    portNum = specInt(port)
    timeoutNum = specInt(timeout)
  except CatchableError:
    raise dbErr("connect: postgres port/connectTimeout must be integers")
  if portNum < 1 or portNum > 65535:
    raise dbErr("connect: postgres port must be 1..65535")
  if timeoutNum < 1:
    raise dbErr("connect: postgres connectTimeout must be >= 1 (seconds)")
  let info = "host=" & escConnVal(host.strVal) & " port=" & $portNum &
    " dbname=" & escConnVal(database.strVal) &
    " connect_timeout=" & $timeoutNum &
    (if user.strVal.len > 0: " user=" & escConnVal(user.strVal) else: "") &
    (if password.strVal.len > 0:
      " password=" & escConnVal(password.strVal) else: "")
  (ddPostgres, "", info)

proc openEntry(spec: HostValue; fname: string): DbEntry =
  ## Opens the native connection. Raises on bad specs or failures.
  let (dialect, path, conninfo) = parseSpec(spec)
  case dialect
  of ddSqlite:
    var db: PSqlite3 = nil
    let rc = sqlite3.open(path.cstring, db)
    if rc != SQLITE_OK or db == nil:
      raise dbErr(
        fname & ": could not open sqlite database \"" & path & "\"")
    DbEntry(dialect: ddSqlite, dialectName: "sqlite", sqliteDb: db)
  of ddPostgres:
    let conn = pqconnectdb(conninfo.cstring)
    if conn == nil:
      raise dbErr(fname & ": postgres connect failed (out of memory?)")
    if pqstatus(conn) != CONNECTION_OK:
      var msg = ""
      try:
        msg = ($pqerrorMessage(conn)).strip()
      except CatchableError:
        discard
      pqfinish(conn)
      if msg.len == 0:
        msg = "connection refused"
      raise dbErr(fname & ": postgres connect failed: " & msg)
    DbEntry(dialect: ddPostgres, dialectName: "postgres", pgConn: conn)

proc isTxControl(text: string): bool =
  ## Transaction verbs the std/sql grammars don't cover (BEGIN, COMMIT,
  ## ROLLBACK, SAVEPOINT ...): fixed shapes emitted by
  ## Database.transaction only, with identifier-only names.
  let u = text.strip().toUpperAscii()
  if u == "BEGIN" or u == "COMMIT" or u == "ROLLBACK":
    return true
  for verb in ["SAVEPOINT ", "RELEASE SAVEPOINT ",
      "ROLLBACK TO SAVEPOINT "]:
    if u.startsWith(verb):
      let name = text.strip()[verb.len .. ^1].strip()
      if name.len == 0 or name[0] in {'0' .. '9'}:
        return false
      for c in name:
        if c notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_'}:
          return false
      return true
  false

proc validateSql(text: string; dialect: DbDialect; fname: string) =
  ## std/sql dialect grammar over the raw statement (placeholders are
  ## grammar-native: ? for sqlite, $N for postgres). Raises with the
  ## dialect error on invalid SQL.
  if isTxControl(text):
    return
  let driver = if dialect == ddSqlite: sqlite else: pgsql
  try:
    discard parseSql(text, driver)
  except CatchableError as e:
    raise dbErr(fname & ": invalid SQL (" &
      (if dialect == ddSqlite: "sqlite" else: "postgres") & "): " & e.msg)

proc sqliteErr(db: PSqlite3): string =
  try:
    ($sqlite3.errmsg(db)).strip()
  except CatchableError:
    "unknown error"

proc runSqlite(db: PSqlite3; text: string; params: seq[DbParam];
    fname: string): DbResult =
  var stmt: PStmt = nil
  if prepare_v2(db, text.cstring, text.len.cint, stmt, nil) != SQLITE_OK:
    raise dbErr(fname & ": " & sqliteErr(db))
  try:
    if int(bind_parameter_count(stmt)) != params.len:
      raise dbErr(fname & ": expected " & $int(bind_parameter_count(stmt)) &
        " parameter(s), got " & $params.len)
    for i, p in params:
      let idx = int32(i + 1)
      let brc =
        case p.kind
        of dpkNull: bind_null(stmt, idx)
        of dpkInt: bind_int64(stmt, idx, p.i)
        of dpkFloat: bind_double(stmt, idx, p.f)
        of dpkText:
          if p.s.len == 0:
            bind_text(stmt, idx, "".cstring, 0, SQLITE_TRANSIENT)
          else:
            bind_text(stmt, idx, p.s.cstring, p.s.len.int32,
              SQLITE_TRANSIENT)
        of dpkBool: bind_int(stmt, idx, if p.b: 1 else: 0)
        of dpkBlob:
          bind_blob(stmt, idx,
            if p.s.len == 0: nil else: cast[pointer](addr p.s[0]),
            int32(p.s.len), SQLITE_TRANSIENT)
      if brc != SQLITE_OK:
        raise dbErr(fname & ": could not bind parameter " & $(i + 1) &
          ": " & sqliteErr(db))
    let ncol = int(column_count(stmt))
    for c in 0 ..< ncol:
      let n = column_name(stmt, int32(c))
      result.cols.add(if n == nil: "col" & $c else: $n)
    var rc = step(stmt)
    while rc == SQLITE_ROW:
      var row: seq[DbCell] = @[]
      for c in 0 ..< ncol:
        let ci = int32(c)
        case column_type(stmt, ci)
        of SQLITE_INTEGER:
          row.add(DbCell(kind: dckInt, i: column_int64(stmt, ci)))
        of SQLITE_FLOAT:
          row.add(DbCell(kind: dckFloat, f: column_double(stmt, ci)))
        of SQLITE_TEXT:
          let n = int(column_bytes(stmt, ci))
          var s = newString(n)
          if n > 0:
            copyMem(addr s[0], column_text(stmt, ci), n)
          row.add(DbCell(kind: dckText, s: s))
        of SQLITE_BLOB:
          let n = int(column_bytes(stmt, ci))
          var s = newString(n)
          if n > 0:
            copyMem(addr s[0], column_blob(stmt, ci), n)
          row.add(DbCell(kind: dckBlob, b: s))
        else:
          row.add(DbCell(kind: dckNull))
      result.rows.add(row)
      rc = step(stmt)
    if rc != SQLITE_DONE:
      raise dbErr(fname & ": " & sqliteErr(db))
    result.changes = int64(changes(db))
    result.lastId = last_insert_rowid(db)
    result.hasLastId = true
  finally:
    discard finalize(stmt)

proc pgCellText(res: PPGresult; r, c: int32): string =
  let n = int(pqgetlength(res, r, c))
  result = newString(n)
  if n > 0:
    copyMem(addr result[0], pqgetvalue(res, r, c), n)

proc pgHexByte(p: char): int =
  case p
  of '0' .. '9': ord(p) - ord('0')
  of 'a' .. 'f': ord(p) - ord('a') + 10
  of 'A' .. 'F': ord(p) - ord('A') + 10
  else: -1

proc runPg(conn: PPGconn; text: string; params: seq[DbParam];
    fname: string): DbResult =
  var held: seq[string] = @[]
  var isNull: seq[bool] = @[]
  for p in params:
    case p.kind
    of dpkNull:
      held.add("")
      isNull.add(true)
    of dpkInt:
      held.add($p.i)
      isNull.add(false)
    of dpkFloat:
      held.add($p.f)
      isNull.add(false)
    of dpkText:
      held.add(p.s)
      isNull.add(false)
    of dpkBool:
      held.add(if p.b: "TRUE" else: "FALSE")
      isNull.add(false)
    of dpkBlob:
      var hx = "\\x"
      for ch in p.s:
        hx.add(toHex(uint8(ch), 2).toLowerAscii())
      held.add(hx)
      isNull.add(false)
  var arr: cstringArray = nil
  if params.len > 0:
    arr = cast[cstringArray](alloc(params.len * sizeof(cstring)))
    let p = cast[ptr UncheckedArray[cstring]](arr)
    for i in 0 ..< params.len:
      p[i] = if isNull[i]: nil else: held[i].cstring
  let res =
    try:
      pqexecParams(conn, text.cstring, params.len.int32, nil, arr,
        nil, nil, 0)
    finally:
      if arr != nil:
        dealloc(arr)
  if res == nil:
    var msg = ""
    try:
      msg = ($pqerrorMessage(conn)).strip()
    except CatchableError:
      discard
    if msg.len == 0:
      msg = "connection lost"
    raise dbErr(fname & ": " & msg)
  try:
    case pqresultStatus(res)
    of PGRES_TUPLES_OK:
      let nfields = pqnfields(res)
      let ntuples = pqntuples(res)
      for c in 0 ..< nfields:
        let n = pqfname(res, c)
        result.cols.add(if n == nil: "col" & $c else: $n)
      for r in 0 ..< ntuples:
        var row: seq[DbCell] = @[]
        for c in 0 ..< nfields:
          if pqgetisnull(res, r, c) != 0:
            row.add(DbCell(kind: dckNull))
            continue
          let ft = int(pqftype(res, c))
          let s = pgCellText(res, r, c)
          case ft
          of 16:
            row.add(DbCell(kind: dckBool, bl: s == "t"))
          of 20, 21, 23:
            try:
              row.add(DbCell(kind: dckInt, i: parseBiggestInt(s)))
            except ValueError:
              raise dbErr(
                fname & ": unparseable integer \"" & s & "\"")
          of 700, 701:
            try:
              row.add(DbCell(kind: dckFloat, f: parseFloat(s)))
            except ValueError:
              raise dbErr(fname & ": unparseable float \"" & s & "\"")
          of 1700:
            try:
              let f = parseFloat(s)
              if f == trunc(f) and abs(f) < 9007199254740991.0:
                row.add(DbCell(kind: dckInt, i: int64(f)))
              else:
                row.add(DbCell(kind: dckFloat, f: f))
            except ValueError:
              row.add(DbCell(kind: dckText, s: s))
          of 17:
            if not s.startsWith("\\x"):
              raise dbErr(fname & ": unparseable bytea value")
            let hx = s[2 .. ^1]
            if hx.len mod 2 != 0:
              raise dbErr(fname & ": unparseable bytea value")
            var raw = newString(hx.len div 2)
            for i in 0 ..< raw.len:
              let hi = pgHexByte(hx[2 * i])
              let lo = pgHexByte(hx[2 * i + 1])
              if hi < 0 or lo < 0:
                raise dbErr(fname & ": unparseable bytea value")
              raw[i] = char(hi * 16 + lo)
            row.add(DbCell(kind: dckBlob, b: raw))
          else:
            row.add(DbCell(kind: dckText, s: s))
        result.rows.add(row)
    of PGRES_COMMAND_OK:
      var n = ""
      try:
        n = ($pqcmdTuples(res)).strip()
      except CatchableError:
        discard
      if n.len > 0:
        try:
          result.changes = parseBiggestInt(n)
        except ValueError:
          discard
    else:
      var msg = ""
      try:
        msg = ($pqresultErrorMessage(res)).strip()
      except CatchableError:
        discard
      if msg.len == 0:
        msg = "query failed"
      raise dbErr(fname & ": " & msg)
  finally:
    pqclear(res)

proc runDb(e: DbEntry; text: string; params: seq[DbParam];
    fname: string): DbResult =
  validateSql(text, e.dialect, fname)
  case e.dialect
  of ddSqlite:
    runSqlite(e.sqliteDb, text, params, fname)
  of ddPostgres:
    runPg(e.pgConn, text, params, fname)

proc toParams(v: HostValue; fname: string): seq[DbParam] =
  ## Snapshot array -> bind params. Raises on non-arrays or exotic
  ## items (objects, functions, undefined): pass null explicitly.
  if v.kind != hvArray:
    raise dbErr(fname & ": params must be an array, got " &
      hostTypeName(v))
  result = @[]
  for item in v.arrVal:
    case item.kind
    of hvNull:
      result.add(DbParam(kind: dpkNull))
    of hvInt:
      result.add(DbParam(kind: dpkInt, i: item.intVal))
    of hvFloat:
      result.add(DbParam(kind: dpkFloat, f: item.floatVal))
    of hvString:
      result.add(DbParam(kind: dpkText, s: item.strVal))
    of hvBool:
      result.add(DbParam(kind: dpkBool, b: item.boolVal))
    of hvBytes:
      result.add(DbParam(kind: dpkBlob, s: item.strVal))
    else:
      raise dbErr(
        fname & ": params must be strings, numbers, booleans or null" &
        " (got " & hostTypeName(item) & ")")

proc resultToHost(r: DbResult): HostValue =
  ## DbResult -> {rows, rowCount, changes, lastInsertRowId?} as a
  ## HostValue snapshot. Blobs become hvBytes (materialized as
  ## Uint8Array values).
  var rowVals: seq[HostValue] = @[]
  for row in r.rows:
    var o = initOrderedTable[string, HostValue]()
    for i, c in row:
      o[r.cols[i]] =
        case c.kind
        of dckNull: hvNull()
        of dckInt: hvInt(c.i)
        of dckFloat: hvFloat(c.f)
        of dckText: hvString(c.s)
        of dckBool: hvBool(c.bl)
        of dckBlob:
          hvBytes(c.b)
    rowVals.add(hvObject(o))
  var obj = initOrderedTable[string, HostValue]()
  obj["rows"] = hvArray(rowVals)
  obj["rowCount"] = hvInt(int64(r.rows.len))
  obj["changes"] = hvInt(r.changes)
  if r.hasLastId:
    obj["lastInsertRowId"] = hvInt(r.lastId)
  hvObject(obj)

proc closeNative(e: DbEntry) =
  ## Closes the native connection without touching the handle table.
  case e.dialect
  of ddSqlite:
    if e.sqliteDb != nil:
      discard sqlite3.close(e.sqliteDb)
  of ddPostgres:
    if e.pgConn != nil:
      pqfinish(e.pgConn)

proc closeEntry(id: int) =
  ## Removes the handle and closes the native connection. Safe with
  ## missing keys (idempotent close).
  if not dbConns.hasKey(id):
    return
  let e = dbConns[id]
  dbConns.del(id)
  if e.closed:
    return
  closeNative(e)

proc findEntry(id: int64): tuple[entry: DbEntry, found: bool] =
  let key = int(id)
  if dbConns.hasKey(key):
    (dbConns[key], true)
  else:
    (DbEntry(), false)

proc dbFactory(p: ProcessState, moduleId: uint32): Value =
  ## The wrapper-source `__dbHandle` factory for this run's module,
  ## cached per process (rooted on first lookup).
  if dbFactoryCache.process == p and
      not isEmpty(dbFactoryCache.factory):
    return dbFactoryCache.factory
  let rt = p.rt
  let modObj = moduleNamespace(rt, uint64(moduleId))
  let exportsObj = getProp(rt, modObj, "exports")
  let f = getProp(rt, exportsObj, "__dbHandle")
  dbFactoryCache = (p, f)
  if not isEmpty(f):
    rootAsyncValue(p, rt, f)
  f

proc makeHandle(p: ProcessState, moduleId: uint32, id: int;
    dialectName: string): Value =
  ## Builds a JS db handle via the wrapper factory. Empty on failure.
  let rt = p.rt
  let factory = dbFactory(p, moduleId)
  if isEmpty(factory) or p.executor == nil:
    return emptyValue()
  var info = initOrderedTable[string, HostValue]()
  info["id"] = hvInt(int64(id))
  info["dialect"] = hvString(dialectName)
  let infoV = fromHostValue(rt, hvObject(info))
  discard pushRoot(rt, infoV)
  var argArr: array[1, Value]
  argArr[0] = infoV
  let (handle, status) = p.executor(factory,
    cast[ptr UncheckedArray[Value]](unsafeAddr argArr[0]), 1,
    undefinedValue())
  discard popRoot(rt)
  if not isRunOk(status) or isEmpty(handle):
    return emptyValue()
  handle

proc registerEntry(p: ProcessState, opened: var DbEntry,
    handle: Value): int =
  inc nextDbId
  result = nextDbId
  opened.process = p
  opened.id = result
  opened.handle = handle
  opened.closed = false
  dbConns[result] = opened
  rootAsyncValue(p, p.rt, handle)

proc scheduleSettle(p: ProcessState; promise: Value;
    rejected: bool; v: Value; errMsg: string) =
  ## Settles `promise` on the next loop turn (JSC parity): the work
  ## already ran on the calling tick; the zero-delay timer queues
  ## the settlement. Settle-then-decrement ordering keeps
  ## `maybeStopLoop` from stranding the queued resume.
  inc p.pendingWork
  let rt = p.rt
  proc fire(id: int) {.closure.} =
    discard id
    if rejected:
      jsPromises.settlePromise(p, rt, promise, true,
        makeError(rt, "Error", errMsg))
    else:
      jsPromises.settlePromise(p, rt, promise, false, v)
    decPendingWork(p)
  let lp = ensureLoop(p)
  try:
    discard lp.addTimer(0, fire)
  except CatchableError:
    fire(0)

proc runAsyncQuery(p: ProcessState; rt: Runtime; id: int64;
    text: string; params: HostValue; fname: string): Value =
  ## Shared async query/exec core. Raises CatchableError for the
  ## synchronous failure classes (closed connection, bad params);
  ## statement failures reject the returned promise.
  let (entry, found) = findEntry(id)
  if not found or entry.closed:
    raise dbErr(fname & ": connection is closed")
  var ps: seq[DbParam] = @[]
  if params.kind != hvUndefined:
    ps = toParams(params, fname)
  var settledOk = false
  var resultVal = emptyValue()
  var errMsg = ""
  try:
    let r = runDb(entry, text, ps, fname)
    resultVal = fromHostValue(rt, resultToHost(r))
    settledOk = true
  except CatchableError as ex:
    errMsg = ex.msg
  let promise = jsPromises.newPendingPromise(p, rt)
  scheduleSettle(p, promise, not settledOk, resultVal, errMsg)
  promise

bridge.init proc(module: bridge.Module) =
  exportObject:

    module.registerFn dbConnect(spec: HostValue):
      ## db.connect(spec) -> Promise<conn>
      let p = module.ctx.process
      let rt2 = ctx
      var opened: DbEntry
      var errMsg = ""
      try:
        opened = openEntry(spec, "connect")
      except CatchableError as e:
        errMsg = e.msg
      let promise = jsPromises.newPendingPromise(p, rt2)
      var handle = emptyValue()
      if errMsg == "":
        handle = makeHandle(p, module.ctx.module.id, nextDbId + 1,
          opened.dialectName)
        if isEmpty(handle):
          errMsg = "connect: could not create connection"
          closeNative(opened)
        else:
          discard registerEntry(p, opened, handle)
      scheduleSettle(p, promise, errMsg.len > 0, handle, errMsg)
      promise

    module.registerFn dbConnectSync(spec: HostValue):
      ## db.connectSync(spec) -> conn (blocks)
      let p = module.ctx.process
      var opened: DbEntry
      try:
        opened = openEntry(spec, "connectSync")
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      let handle = makeHandle(p, module.ctx.module.id, nextDbId + 1,
        opened.dialectName)
      if isEmpty(handle):
        closeNative(opened)
        return throwError(ctx,
          "connectSync: could not create connection", exception)
      let id = registerEntry(p, opened, handle)
      var info = initOrderedTable[string, HostValue]()
      info["id"] = hvInt(int64(id))
      info["dialect"] = hvString(opened.dialectName)
      toJS(ctx, hvObject(info))

    module.registerFn dbQuery(id: int64, text: string,
        params ?: HostValue):
      ## conn.query(text[, params]) -> Promise<result>
      try:
        runAsyncQuery(module.ctx.process, ctx, id, text, params,
          "query")
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn dbQuerySync(id: int64, text: string,
        params ?: HostValue):
      ## conn.querySync(text[, params]) -> result (blocks)
      let (entry, found) = findEntry(id)
      if not found or entry.closed:
        return throwError(ctx, "querySync: connection is closed",
          exception)
      var ps: seq[DbParam] = @[]
      try:
        if params.kind != hvUndefined:
          ps = toParams(params, "querySync")
        toJS(ctx, resultToHost(runDb(entry, text, ps, "querySync")))
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn dbExec(id: int64, text: string,
        params ?: HostValue):
      ## conn.exec(text[, params]) -> Promise<result>
      try:
        runAsyncQuery(module.ctx.process, ctx, id, text, params,
          "exec")
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn dbExecSync(id: int64, text: string,
        params ?: HostValue):
      ## conn.execSync(text[, params]) -> result (blocks)
      let (entry, found) = findEntry(id)
      if not found or entry.closed:
        return throwError(ctx, "execSync: connection is closed",
          exception)
      var ps: seq[DbParam] = @[]
      try:
        if params.kind != hvUndefined:
          ps = toParams(params, "execSync")
        toJS(ctx, resultToHost(runDb(entry, text, ps, "execSync")))
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)

    module.registerFn dbCloseConn(id: int64):
      ## conn.close() -> true
      closeEntry(int(id))
      toJS(ctx, true)

  # Handles are JS objects (closures over the conn id) built by the
  # factory below.
  module.addWrapperLine("""
function __dbHandle(info) {
  const id = info.id;
  return {
    dialect: info.dialect,
    query: function(text, params) { return __native_dbQuery(id, text, params); },
    querySync: function(text, params) { return __native_dbQuerySync(id, text, params); },
    exec: function(text, params) { return __native_dbExec(id, text, params); },
    execSync: function(text, params) { return __native_dbExecSync(id, text, params); },
    close: function() { return __native_dbCloseConn(id); }
  };
}
exports.__dbHandle = __dbHandle;
exports.connect = function(spec) { return __native_dbConnect(spec); };
exports.connectSync = function(spec) { return __dbHandle(__native_dbConnectSync(spec)); };
""")
  for internal in ["dbConnect", "dbConnectSync", "dbQuery",
      "dbQuerySync", "dbExec", "dbExecSync", "dbCloseConn"]:
    module.addWrapperLine("delete exports." & internal & ";\n")
