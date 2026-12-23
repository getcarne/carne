# Native std/vcard provider for the vancode JS engine.
#
# vCard contact parsing and serialization via openparser.
# Conversion helpers mirror `src/carne/std/vcard.nim` (the JSC
# version) over HostValue snapshots; absent options stay absent and
# unknown input keys are ignored (all followed paths depth-capped
# by the snapshot).

import std/[math, options, tables]

import pkg/openparser/vcard

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

const maxDumpDepth = 64

proc strsToHost(strs: seq[string]): HostValue =
  var vals: seq[HostValue] = @[]
  for s in strs:
    vals.add(hvString(s))
  hvArray(vals)

proc optStr(obj: var OrderedTable[string, HostValue], key: string;
    v: Option[string]) =
  if v.isSome:
    obj[key] = hvString(v.get())

proc optInt(obj: var OrderedTable[string, HostValue], key: string;
    v: Option[int]) =
  if v.isSome:
    obj[key] = hvInt(int64(v.get()))

proc paramsToHost(params: seq[VCardParam]): HostValue =
  var vals: seq[HostValue] = @[]
  for p in params:
    var vvals: seq[HostValue] = @[]
    for v in p.values:
      vvals.add(hvString(v))
    var obj = initOrderedTable[string, HostValue]()
    obj["name"] = hvString(p.name)
    obj["values"] = hvArray(vvals)
    vals.add(hvObject(obj))
  hvArray(vals)

proc commonAdd(obj: var OrderedTable[string, HostValue];
    types: seq[string]; pref: Option[int]; altId: Option[string];
    params: seq[VCardParam]) =
  obj["types"] = strsToHost(types)
  optInt(obj, "pref", pref)
  optStr(obj, "altId", altId)
  if params.len > 0:
    obj["params"] = paramsToHost(params)

proc valueObj(value: string): OrderedTable[string, HostValue] =
  result = initOrderedTable[string, HostValue]()
  result["value"] = hvString(value)

proc photoToHost(p: VCardPhoto): HostValue =
  var obj = valueObj(p.value)
  optStr(obj, "mediaType", p.mediaType)
  commonAdd(obj, p.types, p.pref, p.altId, p.params)
  hvObject(obj)

proc adrToHost(a: VCardAdr): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["poBox"] = hvString(a.poBox)
  obj["ext"] = hvString(a.ext)
  obj["street"] = hvString(a.street)
  obj["locality"] = hvString(a.locality)
  obj["region"] = hvString(a.region)
  obj["postal"] = hvString(a.postal)
  obj["country"] = hvString(a.country)
  optStr(obj, "label", a.label)
  optStr(obj, "geo", a.geo)
  optStr(obj, "tz", a.tz)
  optStr(obj, "altId", a.altId)
  optInt(obj, "pref", a.pref)
  obj["types"] = strsToHost(a.types)
  if a.params.len > 0:
    obj["params"] = paramsToHost(a.params)
  hvObject(obj)

proc labeledToHost(value: string; label: Option[string];
    types: seq[string]; pref: Option[int]; altId: Option[string];
    params: seq[VCardParam]): HostValue =
  ## value + label + common tail (tel, url shapes).
  var obj = valueObj(value)
  optStr(obj, "label", label)
  commonAdd(obj, types, pref, altId, params)
  hvObject(obj)

proc plainToHost(value: string; types: seq[string];
    pref: Option[int]; altId: Option[string];
    params: seq[VCardParam]): HostValue =
  ## value + common tail, no label (email, impp, lang shapes).
  var obj = valueObj(value)
  commonAdd(obj, types, pref, altId, params)
  hvObject(obj)

proc telToHost(t: VCardTel): HostValue =
  labeledToHost(t.value, t.label, t.types, t.pref, t.altId, t.params)

proc emailToHost(e: VCardEmail): HostValue =
  plainToHost(e.value, e.types, e.pref, e.altId, e.params)

proc imppToHost(i: VCardImpp): HostValue =
  plainToHost(i.value, i.types, i.pref, i.altId, i.params)

proc langToHost(l: VCardLang): HostValue =
  plainToHost(l.value, l.types, l.pref, l.altId, l.params)

proc urlToHost(u: VCardUrl): HostValue =
  labeledToHost(u.value, u.label, u.types, u.pref, u.altId, u.params)

proc memberToHost(m: VCardMember): HostValue =
  var obj = valueObj(m.value)
  optInt(obj, "pref", m.pref)
  optStr(obj, "altId", m.altId)
  if m.params.len > 0:
    obj["params"] = paramsToHost(m.params)
  hvObject(obj)

proc relatedToHost(r: VCardRelated): HostValue =
  var obj = valueObj(r.value)
  optStr(obj, "relType", r.relType)
  commonAdd(obj, r.types, r.pref, r.altId, r.params)
  hvObject(obj)

proc datePropToHost(d: VCardDateProp): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["value"] = hvString(d.value)
  obj["valueType"] = hvString(d.valueType)
  optStr(obj, "altId", d.altId)
  optStr(obj, "calscale", d.calscale)
  if d.params.len > 0:
    obj["params"] = paramsToHost(d.params)
  hvObject(obj)

proc kindToHost(k: VCardKindValue): HostValue =
  case k.kind
  of vkIndividual: hvString("individual")
  of vkGroup: hvString("group")
  of vkOrg: hvString("org")
  of vkLocation: hvString("location")
  of vkApplication: hvString("application")
  of vkCustom: hvString(k.custom)

proc hostSeq[T](items: seq[T];
    conv: proc(x: T): HostValue {.closure.}): HostValue =
  var vals: seq[HostValue] = @[]
  for item in items:
    vals.add(conv(item))
  HostValue(kind: hvArray, arrVal: vals)

proc cardToHost(c: VCard): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["version"] = hvString($c.version)
  obj["fn"] = hvString(c.fn)
  if c.n.isSome:
    let n = c.n.get()
    var nobj = initOrderedTable[string, HostValue]()
    nobj["family"] = hvString(n.family)
    nobj["given"] = hvString(n.given)
    nobj["additional"] = hvString(n.additional)
    nobj["prefix"] = hvString(n.prefix)
    nobj["suffix"] = hvString(n.suffix)
    obj["n"] = hvObject(nobj)
  obj["nicknames"] = strsToHost(c.nicknames)
  obj["photos"] = hostSeq(c.photos, photoToHost)
  if c.bday.isSome:
    obj["bday"] = datePropToHost(c.bday.get())
  if c.anniversary.isSome:
    obj["anniversary"] = datePropToHost(c.anniversary.get())
  if c.gender.isSome:
    let g = c.gender.get()
    var gobj = initOrderedTable[string, HostValue]()
    gobj["sex"] = hvString(g.sex)
    gobj["identity"] = hvString(g.identity)
    obj["gender"] = hvObject(gobj)
  obj["adrs"] = hostSeq(c.adrs, adrToHost)
  obj["tels"] = hostSeq(c.tels, telToHost)
  obj["emails"] = hostSeq(c.emails, emailToHost)
  obj["impps"] = hostSeq(c.impps, imppToHost)
  obj["langs"] = hostSeq(c.langs, langToHost)
  optStr(obj, "tz", c.tz)
  optStr(obj, "geo", c.geo)
  optStr(obj, "title", c.title)
  optStr(obj, "role", c.role)
  optStr(obj, "logo", c.logo)
  if c.org.isSome:
    let o = c.org.get()
    var oobj = initOrderedTable[string, HostValue]()
    oobj["name"] = hvString(o.name)
    oobj["units"] = strsToHost(o.units)
    obj["org"] = hvObject(oobj)
  obj["members"] = hostSeq(c.members, memberToHost)
  obj["related"] = hostSeq(c.related, relatedToHost)
  obj["categories"] = strsToHost(c.categories)
  optStr(obj, "note", c.note)
  optStr(obj, "prodId", c.prodId)
  optStr(obj, "rev", c.rev)
  optStr(obj, "sortString", c.sortString)
  optStr(obj, "sound", c.sound)
  optStr(obj, "uid", c.uid)
  if c.kind.isSome:
    obj["kind"] = kindToHost(c.kind.get())
  var pidVals: seq[HostValue] = @[]
  for pid in c.clientPidMaps:
    var pobj = initOrderedTable[string, HostValue]()
    pobj["pid"] = hvInt(int64(pid.pid))
    pobj["uri"] = hvString(pid.uri)
    pidVals.add(hvObject(pobj))
  obj["clientPidMaps"] = hvArray(pidVals)
  obj["urls"] = hostSeq(c.urls, urlToHost)
  optStr(obj, "key", c.key)
  optStr(obj, "fbUrl", c.fbUrl)
  optStr(obj, "calAdrUri", c.calAdrUri)
  optStr(obj, "calUri", c.calUri)
  obj["xml"] = strsToHost(c.xml)
  if c.extraProps.len > 0:
    var evals: seq[HostValue] = @[]
    for p in c.extraProps:
      var pobj = initOrderedTable[string, HostValue]()
      pobj["group"] = hvString(p.group)
      pobj["name"] = hvString(p.name)
      pobj["params"] = paramsToHost(p.params)
      pobj["value"] = hvString(p.value)
      evals.add(hvObject(pobj))
    obj["extraProps"] = hvArray(evals)
  hvObject(obj)

proc vcardErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc vHas(obj: HostValue; key: string): bool =
  obj.kind == hvObject and key in obj.objVal and
    obj.objVal[key].kind != hvUndefined

proc vRequireObj(v: HostValue; what: string): HostValue =
  if v.kind != hvObject:
    raise vcardErr(what)
  v

proc vReadStr(v: HostValue; what: string): string =
  if v.kind != hvString:
    raise vcardErr(what)
  v.strVal

proc vReadOptStr(obj: HostValue; key: string): Option[string] =
  if not vHas(obj, key):
    return none(string)
  some(vReadStr(obj.objVal[key], "\"" & key & "\" must be a string"))

proc vReadOptInt(obj: HostValue; key: string): Option[int] =
  if not vHas(obj, key):
    return none(int)
  let v = obj.objVal[key]
  case v.kind
  of hvInt:
    some(int(v.intVal))
  of hvFloat:
    if v.floatVal == trunc(v.floatVal) and
        abs(v.floatVal) < 9223372036854775808.0:
      some(int(v.floatVal))
    else:
      raise vcardErr("\"" & key & "\" must be an integer")
  else:
    raise vcardErr("\"" & key & "\" must be an integer")

proc vRequireArr(v: HostValue; what: string): HostValue =
  if v.kind != hvArray:
    raise vcardErr(what)
  v

proc vReadStrs(obj: HostValue; key: string): seq[string] =
  if not vHas(obj, key):
    return @[]
  let v = vRequireArr(obj.objVal[key],
    "\"" & key & "\" must be an array")
  for item in v.arrVal:
    result.add(vReadStr(item, "\"" & key & "\" must list strings"))

proc vReadParams(v: HostValue): seq[VCardParam] =
  let arr = vRequireArr(v, "\"params\" must be an array")
  for item in arr.arrVal:
    let o = vRequireObj(item, "params entries need {name, values}")
    if not vHas(o, "name") or not vHas(o, "values"):
      raise vcardErr("params entries need {name, values}")
    let name = vReadStr(o.objVal["name"],
      "params entries need {name, values}")
    let vv = vRequireArr(o.objVal["values"],
      "\"values\" must be an array")
    var values: seq[string] = @[]
    for val in vv.arrVal:
      values.add(vReadStr(val, "\"values\" must list strings"))
    result.add(VCardParam(name: name, values: values))

proc vReadOptParams(obj: HostValue; key: string): seq[VCardParam] =
  if not vHas(obj, key):
    return @[]
  vReadParams(obj.objVal[key])

proc vReadCommon(obj: HostValue;
    types: var seq[string]; pref: var Option[int];
    altId: var Option[string]; params: var seq[VCardParam]) =
  types = vReadStrs(obj, "types")
  pref = vReadOptInt(obj, "pref")
  altId = vReadOptStr(obj, "altId")
  params = vReadOptParams(obj, "params")

proc vReadPhoto(v: HostValue): VCardPhoto =
  let o = vRequireObj(v, "photos entries must be {value, ...}")
  if not vHas(o, "value"):
    raise vcardErr("photos entries must be {value, ...}")
  result = VCardPhoto(value: vReadStr(o.objVal["value"],
    "photos entries must be {value, ...}"))
  result.mediaType = vReadOptStr(o, "mediaType")
  vReadCommon(o, result.types, result.pref, result.altId,
    result.params)

proc vReadAdr(v: HostValue): VCardAdr =
  let o = vRequireObj(v, "adrs entries must be objects")
  proc f(key: string): string =
    if not vHas(o, key):
      return ""
    vReadStr(o.objVal[key], "\"" & key & "\" must be a string")
  result = VCardAdr(poBox: f("poBox"), ext: f("ext"), street: f("street"),
    locality: f("locality"), region: f("region"), postal: f("postal"),
    country: f("country"))
  result.label = vReadOptStr(o, "label")
  result.geo = vReadOptStr(o, "geo")
  result.tz = vReadOptStr(o, "tz")
  result.altId = vReadOptStr(o, "altId")
  result.pref = vReadOptInt(o, "pref")
  result.types = vReadStrs(o, "types")
  result.params = vReadOptParams(o, "params")

proc vReadLabeled(v: HostValue; what: string;
    withLabel: bool): tuple[value: string; label: Option[string];
    types: seq[string]; pref: Option[int]; altId: Option[string];
    params: seq[VCardParam]] =
  let o = vRequireObj(v, what)
  if not vHas(o, "value"):
    raise vcardErr(what)
  result.value = vReadStr(o.objVal["value"], what)
  if withLabel:
    result.label = vReadOptStr(o, "label")
  vReadCommon(o, result.types, result.pref, result.altId,
    result.params)

proc vReadTel(v: HostValue): VCardTel =
  let t = vReadLabeled(v, "tels entries must be {value, ...}", true)
  VCardTel(value: t.value, types: t.types, pref: t.pref, altId: t.altId,
    label: t.label, params: t.params)

proc vReadEmail(v: HostValue): VCardEmail =
  let t = vReadLabeled(v, "emails entries must be {value, ...}", false)
  VCardEmail(value: t.value, types: t.types, pref: t.pref,
    altId: t.altId, params: t.params)

proc vReadImpp(v: HostValue): VCardImpp =
  let t = vReadLabeled(v, "impps entries must be {value, ...}", false)
  VCardImpp(value: t.value, types: t.types, pref: t.pref,
    altId: t.altId, params: t.params)

proc vReadLang(v: HostValue): VCardLang =
  let t = vReadLabeled(v, "langs entries must be {value, ...}", false)
  VCardLang(value: t.value, types: t.types, pref: t.pref,
    altId: t.altId, params: t.params)

proc vReadUrl(v: HostValue): VCardUrl =
  let t = vReadLabeled(v, "urls entries must be {value, ...}", true)
  VCardUrl(value: t.value, types: t.types, pref: t.pref, altId: t.altId,
    params: t.params, label: t.label)

proc vReadMember(v: HostValue): VCardMember =
  let o = vRequireObj(v, "members entries must be {value, ...}")
  if not vHas(o, "value"):
    raise vcardErr("members entries must be {value, ...}")
  result = VCardMember(value: vReadStr(o.objVal["value"],
    "members entries must be {value, ...}"))
  result.pref = vReadOptInt(o, "pref")
  result.altId = vReadOptStr(o, "altId")
  result.params = vReadOptParams(o, "params")

proc vReadRelated(v: HostValue): VCardRelated =
  let o = vRequireObj(v, "related entries must be {value, ...}")
  if not vHas(o, "value"):
    raise vcardErr("related entries must be {value, ...}")
  result = VCardRelated(value: vReadStr(o.objVal["value"],
    "related entries must be {value, ...}"))
  result.relType = vReadOptStr(o, "relType")
  vReadCommon(o, result.types, result.pref, result.altId,
    result.params)

proc vReadDateProp(obj: HostValue;
    key: string): Option[VCardDateProp] =
  if not vHas(obj, key):
    return none(VCardDateProp)
  let o = vRequireObj(obj.objVal[key],
    "\"" & key & "\" must be {value, ...}")
  if not vHas(o, "value"):
    raise vcardErr("\"" & key & "\" must be {value, ...}")
  var d = VCardDateProp(value: vReadStr(o.objVal["value"],
    "\"" & key & "\" must be {value, ...}"),
    valueType: if vHas(o, "valueType"):
      vReadStr(o.objVal["valueType"],
        "\"valueType\" must be a string") else: "")
  d.altId = vReadOptStr(o, "altId")
  d.calscale = vReadOptStr(o, "calscale")
  d.params = vReadOptParams(o, "params")
  some(d)

proc vReadSeq[T](obj: HostValue; key: string;
    what: string; conv: proc(v: HostValue): T {.closure.}): seq[T] =
  if not vHas(obj, key):
    return @[]
  let v = vRequireArr(obj.objVal[key], what)
  for item in v.arrVal:
    result.add(conv(item))

proc vReadProp(v: HostValue): VCardProp =
  let o = vRequireObj(v, "extraProps entries need {name, value}")
  if not vHas(o, "name") or not vHas(o, "value"):
    raise vcardErr("extraProps entries need {name, value}")
  var group = ""
  if vHas(o, "group"):
    group = vReadStr(o.objVal["group"],
      "extraProps entries need {name, value}")
  result = VCardProp(group: group,
    name: vReadStr(o.objVal["name"],
      "extraProps entries need {name, value}"),
    value: vReadStr(o.objVal["value"],
      "extraProps entries need {name, value}"))
  if vHas(o, "params"):
    result.params = vReadParams(o.objVal["params"])

proc hostToCard(v: HostValue, depth: int): VCard =
  if depth > maxDumpDepth:
    raise vcardErr("contact is too deeply nested or circular")
  let o = vRequireObj(v, "contacts must be objects")
  result = VCard()
  if vHas(o, "version"):
    let vs = vReadStr(o.objVal["version"],
      "\"version\" must be a string")
    result.version = if vs == "3.0": vv30 else: vv40
  else:
    result.version = vv40
  result.fn = if vHas(o, "fn"):
    vReadStr(o.objVal["fn"], "\"fn\" must be a string")
  else: ""
  if vHas(o, "n"):
    let n = vRequireObj(o.objVal["n"],
      "\"n\" must be {family, ...}")
    proc nf(key: string): string =
      if not vHas(n, key):
        return ""
      vReadStr(n.objVal[key], "\"" & key & "\" must be a string")
    result.n = some(VCardName(family: nf("family"), given: nf("given"),
      additional: nf("additional"), prefix: nf("prefix"),
      suffix: nf("suffix")))
  result.nicknames = vReadStrs(o, "nicknames")
  result.photos = vReadSeq(o, "photos",
    "photos must be an array", vReadPhoto)
  result.bday = vReadDateProp(o, "bday")
  result.anniversary = vReadDateProp(o, "anniversary")
  if vHas(o, "gender"):
    let g = vRequireObj(o.objVal["gender"],
      "\"gender\" must be {sex, identity}")
    var sex = ""
    var ident = ""
    if vHas(g, "sex"):
      sex = vReadStr(g.objVal["sex"], "\"sex\" must be a string")
    if vHas(g, "identity"):
      ident = vReadStr(g.objVal["identity"],
        "\"identity\" must be a string")
    result.gender = some(VCardGender(sex: sex, identity: ident))
  result.adrs = vReadSeq(o, "adrs", "adrs must be an array", vReadAdr)
  result.tels = vReadSeq(o, "tels", "tels must be an array", vReadTel)
  result.emails = vReadSeq(o, "emails", "emails must be an array",
    vReadEmail)
  result.impps = vReadSeq(o, "impps", "impps must be an array",
    vReadImpp)
  result.langs = vReadSeq(o, "langs", "langs must be an array",
    vReadLang)
  result.tz = vReadOptStr(o, "tz")
  result.geo = vReadOptStr(o, "geo")
  result.title = vReadOptStr(o, "title")
  result.role = vReadOptStr(o, "role")
  result.logo = vReadOptStr(o, "logo")
  if vHas(o, "org"):
    let oo = vRequireObj(o.objVal["org"],
      "\"org\" must be {name, units}")
    if not vHas(oo, "name"):
      raise vcardErr("\"org\" must be {name, units}")
    result.org = some(VCardOrg(name: vReadStr(oo.objVal["name"],
      "\"org\" must be {name, units}"), units: vReadStrs(oo, "units")))
  result.members = vReadSeq(o, "members", "members must be an array",
    vReadMember)
  result.related = vReadSeq(o, "related", "related must be an array",
    vReadRelated)
  result.categories = vReadStrs(o, "categories")
  result.note = vReadOptStr(o, "note")
  result.prodId = vReadOptStr(o, "prodId")
  result.rev = vReadOptStr(o, "rev")
  result.sortString = vReadOptStr(o, "sortString")
  result.sound = vReadOptStr(o, "sound")
  result.uid = vReadOptStr(o, "uid")
  if vHas(o, "kind"):
    let ks = vReadStr(o.objVal["kind"], "\"kind\" must be a string")
    case ks
    of "individual": result.kind = some(VCardKindValue(kind: vkIndividual))
    of "group": result.kind = some(VCardKindValue(kind: vkGroup))
    of "org": result.kind = some(VCardKindValue(kind: vkOrg))
    of "location": result.kind = some(VCardKindValue(kind: vkLocation))
    of "application":
      result.kind = some(VCardKindValue(kind: vkApplication))
    else:
      result.kind = some(VCardKindValue(kind: vkCustom, custom: ks))
  if vHas(o, "clientPidMaps"):
    let arr = vRequireArr(o.objVal["clientPidMaps"],
      "clientPidMaps must be an array")
    for item in arr.arrVal:
      let io = vRequireObj(item,
        "clientPidMaps entries need {pid, uri}")
      if not vHas(io, "pid") or not vHas(io, "uri"):
        raise vcardErr("clientPidMaps entries need {pid, uri}")
      let pv = io.objVal["pid"]
      var pid = 0
      case pv.kind
      of hvInt:
        pid = int(pv.intVal)
      of hvFloat:
        if pv.floatVal != trunc(pv.floatVal):
          raise vcardErr("\"pid\" must be an integer")
        pid = int(pv.floatVal)
      else:
        raise vcardErr("\"pid\" must be an integer")
      result.clientPidMaps.add(VCardClientPid(pid: pid,
        uri: vReadStr(io.objVal["uri"],
          "clientPidMaps entries need {pid, uri}")))
  result.urls = vReadSeq(o, "urls", "urls must be an array", vReadUrl)
  result.key = vReadOptStr(o, "key")
  result.fbUrl = vReadOptStr(o, "fbUrl")
  result.calAdrUri = vReadOptStr(o, "calAdrUri")
  result.calUri = vReadOptStr(o, "calUri")
  result.xml = vReadStrs(o, "xml")
  if vHas(o, "extraProps"):
    let arr = vRequireArr(o.objVal["extraProps"],
      "extraProps must be an array")
    for item in arr.arrVal:
      result.extraProps.add(vReadProp(item))

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parse(text: string):
      ## vcard.parse(text) -> contact[] (one object per VCARD)
      try:
        var vals: seq[HostValue] = @[]
        for c in parseVCards(text):
          vals.add(cardToHost(c))
        toJS(ctx, hvArray(vals))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn stringify(value: HostValue):
      ## vcard.stringify(contacts) -> string (VCARD documents, CRLF)
      try:
        var cards: seq[VCard] = @[]
        if value.kind == hvArray:
          for item in value.arrVal:
            cards.add(hostToCard(item, 0))
        else:
          cards.add(hostToCard(value, 0))
        toJS(ctx, toVCards(cards))
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
