# Native std/gettext provider for the vancode JS engine.
#
# .po/.mo parsing and translation via openparser. Member bodies
# mirror `src/carne/std/gettext.nim` (the JSC version) through the
# native bridge. One-shot fns take the catalog inline and re-parse
# every call; compiled handles (openCatalog) hold plain strings.
# Note: handles are process-global (no per-run teardown hook in the
# vancode loader), so ids keep increasing across runs in one process
# and closeCatalog is the explicit cleanup.

import std/[os, strutils, tables]

import pkg/openparser/gettext/po
import pkg/openparser/gettext/mo

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

proc openTemp(text, name, docBlock: string; tmp: var string;
    cat: var PoCatalog) =
  ## Writes text to a temp file and opens it. Raises CatchableError
  ## with the full (doc-prefixed) message. Callers must closeTemp.
  proc oerr(msg: string): ref CatchableError =
    newException(CatchableError,
      (if docBlock.len > 0: docBlock & "\n" else: "") & msg)
  tmp = getTempDir() / "carne_gettext_parse.tmp"
  try:
    writeFile(tmp, text)
  except CatchableError as e:
    raise oerr(name & ": " & e.msg)
  try:
    cat = openPoCatalog(tmp)
  except CatchableError as e:
    try: removeFile(tmp)
    except OSError: discard
    raise oerr(name & ": " & e.msg)

proc closeTemp(tmp: string; cat: PoCatalog) =
  close(cat)
  try: removeFile(tmp)
  except OSError: discard

proc entryToHost(cat: PoCatalog; e: PoEntry): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["msgid"] = hvString(decodeField(cat, e.msgid))
  let plural = decodeField(cat, e.msgidPlural)
  if plural.len > 0:
    obj["msgidPlural"] = hvString(plural)
  let context = decodeField(cat, e.msgctxt)
  if context.len > 0:
    obj["msgctxt"] = hvString(context)
  var forms: seq[HostValue] = @[]
  for m in e.msgstr:
    forms.add(hvString(decodeMsgStr(cat, e, m.idx)))
  obj["msgstr"] = hvArray(forms)
  var fuzzy = false
  for c in e.comments:
    if c.kind == pckFlag and "fuzzy" in toString(cat, c.text):
      fuzzy = true
      break
  if fuzzy:
    obj["fuzzy"] = hvBool(true)
  hvObject(obj)

proc openMo(path, name, docBlock: string; cat: var MoCatalog) =
  ## Opens a .mo catalog from a file path. Raises CatchableError.
  try:
    cat = openMoCatalog(path)
  except CatchableError as e:
    raise newException(CatchableError,
      (if docBlock.len > 0: docBlock & "\n" else: "") & name & ": " &
      e.msg)

proc moEntryToHost(cat: MoCatalog; m: MoMessage): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["msgid"] = hvString(toString(cat, m.msgid))
  let plural = toString(cat, m.msgidPlural)
  if plural.len > 0:
    obj["msgidPlural"] = hvString(plural)
  let context = toString(cat, m.msgctxt)
  if context.len > 0:
    obj["msgctxt"] = hvString(context)
  var forms: seq[HostValue] = @[]
  for s in m.forms:
    forms.add(hvString(toString(cat, s)))
  obj["msgstr"] = hvArray(forms)
  hvObject(obj)

type
  CatalogKind = enum ckPo, ckMo
  CatalogEntry = object
    case kind: CatalogKind
    of ckPo: po: PoCompiledCatalog
    of ckMo: mo: MoCompiledCatalog

var catalogHandles {.threadvar.}: Table[int64, CatalogEntry]
var nextCatalogId {.threadvar.}: int64

proc lookupCatalog(id: int64): tuple[ok: bool, e: CatalogEntry] =
  ## Fetches a live handle. Fails closed: unknown or closed ids never
  ## resolve.
  if catalogHandles.hasKey(id):
    (true, catalogHandles[id])
  else:
    (false, CatalogEntry(kind: ckPo))

proc hasForm(e: CatalogEntry; key: string): bool =
  ## True when a plain lookup for key would translate instead of
  ## falling back (mirrors translate's empty-form fallback).
  case e.kind
  of ckPo:
    if not e.po.index.hasKey(key):
      return false
    let m = e.po.messages[e.po.index[key]]
    m.forms.len > 0 and m.forms[0] != ""
  of ckMo:
    if not e.mo.index.hasKey(key):
      return false
    let m = e.mo.messages[e.mo.index[key]]
    m.forms.len > 0 and m.forms[0] != ""

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(text: string):
      ## gettext.parse(text) -> {headers, entries}
      var tmp = ""
      var cat: PoCatalog
      try:
        openTemp(text, "parse", docBlock, tmp, cat)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        var headers = initOrderedTable[string, HostValue]()
        for k, v in parsePoHeaders(cat):
          headers[k] = hvString(v)
        var entries: seq[HostValue] = @[]
        for e in cat.entries:
          if e.obsolete:
            continue
          if decodeField(cat, e.msgid).len == 0:
            continue
          entries.add(entryToHost(cat, e))
        var obj = initOrderedTable[string, HostValue]()
        obj["headers"] = hvObject(headers)
        obj["entries"] = hvArray(entries)
        closeTemp(tmp, cat)
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        closeTemp(tmp, cat)
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn translate(text: string, msgid: string,
        msgctxt ?: string):
      ## gettext.translate(text, msgid[, msgctxt]) -> string
      var tmp = ""
      var cat: PoCatalog
      try:
        openTemp(text, "translate", docBlock, tmp, cat)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        let s = translate(compilePo(cat), msgid, msgctxt)
        closeTemp(tmp, cat)
        toJS(ctx, s)
      except CatchableError as e:
        closeTemp(tmp, cat)
        return throwError(ctx, "translate: " & e.msg, exception)

    module.registerFn ntranslate(text: string, singular: string,
        plural: string, n: int64, msgctxt ?: string):
      ## gettext.ntranslate(text, singular, plural, n[, msgctxt]) -> string
      var tmp = ""
      var cat: PoCatalog
      try:
        openTemp(text, "ntranslate", docBlock, tmp, cat)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        let s = ntranslate(compilePo(cat), singular, plural, int(n),
          msgctxt)
        closeTemp(tmp, cat)
        toJS(ctx, s)
      except CatchableError as e:
        closeTemp(tmp, cat)
        return throwError(ctx, "ntranslate: " & e.msg, exception)

    module.registerFn parseMoFile(path: string):
      ## gettext.parseMoFile(path) -> {headers, entries}
      var cat: MoCatalog
      try:
        openMo(path, "parseMoFile", docBlock, cat)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        var headers = initOrderedTable[string, HostValue]()
        for k, v in cat.headers.pairs:
          headers[k] = hvString(v)
        var entries: seq[HostValue] = @[]
        for m in cat.messages:
          if toString(cat, m.msgid).len == 0:
            continue
          entries.add(moEntryToHost(cat, m))
        var obj = initOrderedTable[string, HostValue]()
        obj["headers"] = hvObject(headers)
        obj["entries"] = hvArray(entries)
        close(cat)
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        close(cat)
        return throwError(ctx, "parseMoFile: " & e.msg, exception)

    module.registerFn translateMo(path: string, msgid: string,
        msgctxt ?: string):
      ## gettext.translateMo(path, msgid[, msgctxt]) -> string
      var cat: MoCatalog
      try:
        openMo(path, "translateMo", docBlock, cat)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        let s = translate(compileMo(cat), msgid, msgctxt)
        close(cat)
        toJS(ctx, s)
      except CatchableError as e:
        close(cat)
        return throwError(ctx, "translateMo: " & e.msg, exception)

    module.registerFn ntranslateMo(path: string, singular: string,
        plural: string, n: int64, msgctxt ?: string):
      ## gettext.ntranslateMo(path, singular, plural, n[, msgctxt]) -> string
      var cat: MoCatalog
      try:
        openMo(path, "ntranslateMo", docBlock, cat)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        let s = ntranslate(compileMo(cat), singular, plural, int(n),
          msgctxt)
        close(cat)
        toJS(ctx, s)
      except CatchableError as e:
        close(cat)
        return throwError(ctx, "ntranslateMo: " & e.msg, exception)

    module.registerFn writeMo(text: string, path: string):
      ## gettext.writeMo(text, path) -> undefined
      var tmp = ""
      var cat: PoCatalog
      try:
        openTemp(text, "writeMo", docBlock, tmp, cat)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        writeMoFile(compilePo(cat), path)
        closeTemp(tmp, cat)
      except CatchableError as e:
        closeTemp(tmp, cat)
        return throwError(ctx, "writeMo: " & e.msg, exception)
      undefinedValue()

    module.registerFn openCatalog(text: string):
      ## gettext.openCatalog(text) -> catalog id
      var tmp = ""
      var cat: PoCatalog
      try:
        openTemp(text, "openCatalog", docBlock, tmp, cat)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        let compiled = compilePo(cat)
        closeTemp(tmp, cat)
        inc nextCatalogId
        let id = nextCatalogId
        catalogHandles[id] = CatalogEntry(kind: ckPo, po: compiled)
        toJS(ctx, id)
      except CatchableError as e:
        closeTemp(tmp, cat)
        return throwError(ctx, "openCatalog: " & e.msg, exception)

    module.registerFn openCatalogMo(path: string):
      ## gettext.openCatalogMo(path) -> catalog id
      var cat: MoCatalog
      try:
        openMo(path, "openCatalogMo", docBlock, cat)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        let compiled = compileMo(cat)
        close(cat)
        inc nextCatalogId
        let id = nextCatalogId
        catalogHandles[id] = CatalogEntry(kind: ckMo, mo: compiled)
        toJS(ctx, id)
      except CatchableError as e:
        close(cat)
        return throwError(ctx, "openCatalogMo: " & e.msg, exception)

    module.registerFn translateCatalog(id: int64, msgid: string,
        msgctxt ?: string):
      ## gettext.translateCatalog(id, msgid[, msgctxt]) -> string
      let (ok, e) = lookupCatalog(id)
      if not ok:
        return throwError(ctx,
          "translateCatalog: unknown or closed catalog", exception)
      try:
        case e.kind
        of ckPo: toJS(ctx, translate(e.po, msgid, msgctxt))
        of ckMo: toJS(ctx, translate(e.mo, msgid, msgctxt))
      except CatchableError as ex:
        return throwError(ctx, "translateCatalog: " & ex.msg, exception)

    module.registerFn ntranslateCatalog(id: int64, singular: string,
        plural: string, n: int64, msgctxt ?: string):
      ## gettext.ntranslateCatalog(id, singular, plural, n[, msgctxt])
      ##   -> string
      let (ok, e) = lookupCatalog(id)
      if not ok:
        return throwError(ctx,
          "ntranslateCatalog: unknown or closed catalog", exception)
      try:
        case e.kind
        of ckPo:
          toJS(ctx, ntranslate(e.po, singular, plural, int(n), msgctxt))
        of ckMo:
          toJS(ctx, ntranslate(e.mo, singular, plural, int(n), msgctxt))
      except CatchableError as ex:
        return throwError(ctx, "ntranslateCatalog: " & ex.msg, exception)

    module.registerFn hasCatalog(id: int64, key: string,
        msgctxt ?: string):
      ## gettext.hasCatalog(id, key[, msgctxt]) -> bool (true when a lookup
      ## would translate instead of falling back to the key)
      let (ok, e) = lookupCatalog(id)
      if not ok:
        return throwError(ctx, "hasCatalog: unknown or closed catalog",
          exception)
      let ctxKey = if msgctxt == "": key else: msgctxt & "\x04" & key
      toJS(ctx, hasForm(e, ctxKey))

    module.registerFn pluralIndexCatalog(id: int64, n: int64):
      ## gettext.pluralIndexCatalog(id, n) -> form index for the catalog's
      ## own plural rule (drives handle-based ntranslate from JS)
      let (ok, e) = lookupCatalog(id)
      if not ok:
        return throwError(ctx,
          "pluralIndexCatalog: unknown or closed catalog", exception)
      case e.kind
      of ckPo: toJS(ctx, int64(pluralIndex(e.po, int(n))))
      of ckMo: toJS(ctx, int64(pluralIndex(e.mo, int(n))))

    module.registerFn closeCatalog(id: int64):
      ## gettext.closeCatalog(id) -> undefined (idempotent)
      if catalogHandles.hasKey(id):
        catalogHandles.del(id)
      undefinedValue()
