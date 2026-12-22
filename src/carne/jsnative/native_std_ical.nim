# Native std/ical provider for the vanjit JS engine.
#
# iCalendar parsing and serialization via openparser. Conversion
# helpers mirror `src/carne/std/ical.nim` (the JSC version) over
# HostValue snapshots; absent options stay absent, sequences are
# always present, unknown input keys are ignored on stringify.

import std/[math, options, tables]

import pkg/openparser/ical

import vanjit/abi/value
import vanjit/abi/instr
import vanjit/frontend/symbols
import vanjit/ffi/client

import ./nativebridge

const maxDumpDepth = 64

proc icalErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc optStr(obj: var OrderedTable[string, HostValue], key: string;
    v: Option[string]) =
  if v.isSome:
    obj[key] = hvString(v.get())

proc optInt(obj: var OrderedTable[string, HostValue], key: string;
    v: Option[int]) =
  if v.isSome:
    obj[key] = hvInt(int64(v.get()))

# -- typed model -> HostValue --------------------------------------------

proc dtToHost(d: IcalDt): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["value"] = hvString(formatIcalDateTime(d.dt))
  optStr(obj, "tzid", d.tzid)
  hvObject(obj)

proc optSetDt(obj: var OrderedTable[string, HostValue], key: string;
    v: Option[IcalDt]) =
  if v.isSome:
    obj[key] = dtToHost(v.get())

proc paramsToHost(params: seq[IcalParam]): HostValue =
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

proc personToHost(p: IcalPerson): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["uri"] = hvString(p.uri)
  optStr(obj, "cn", p.cn)
  if p.params.len > 0:
    obj["params"] = paramsToHost(p.params)
  hvObject(obj)

proc optSetPerson(obj: var OrderedTable[string, HostValue], key: string;
    v: Option[IcalPerson]) =
  if v.isSome:
    obj[key] = personToHost(v.get())

proc formatDur(d: IcalDuration): string =
  result = if d.negative: "-P" else: "P"
  if d.weeks != 0:
    result &= $d.weeks & "W"
  if d.days != 0:
    result &= $d.days & "D"
  var t = ""
  if d.hours != 0:
    t &= $d.hours & "H"
  if d.minutes != 0:
    t &= $d.minutes & "M"
  if d.seconds != 0:
    t &= $d.seconds & "S"
  if t.len > 0:
    result &= "T" & t
  if result == "P" or result == "-P":
    result &= "T0S"

proc triggerToHost(t: IcalTrigger): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  case t.kind
  of trkRelative:
    obj["kind"] = hvString("relative")
    obj["duration"] = hvString(formatDur(t.dur))
  of trkAbsolute:
    obj["kind"] = hvString("absolute")
    obj["dateTime"] = hvString(formatIcalDateTime(t.dt))
  hvObject(obj)

proc hostSeq[T](items: seq[T];
    conv: proc(x: T): HostValue {.closure.}): HostValue =
  var vals: seq[HostValue] = @[]
  for item in items:
    vals.add(conv(item))
  HostValue(kind: hvArray, arrVal: vals)

proc strsToHost(strs: seq[string]): HostValue =
  var vals: seq[HostValue] = @[]
  for s in strs:
    vals.add(hvString(s))
  hvArray(vals)

proc alarmToHost(a: IcalAlarm): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["action"] = hvString(a.action)
  if a.trigger.isSome:
    obj["trigger"] = triggerToHost(a.trigger.get())
  optStr(obj, "description", a.description)
  optStr(obj, "summary", a.summary)
  if a.repeatCount.isSome:
    obj["repeat"] = hvInt(int64(a.repeatCount.get()))
  if a.duration.isSome:
    obj["duration"] = hvString(formatDur(a.duration.get()))
  obj["attendees"] = hostSeq(a.attendees, personToHost)
  hvObject(obj)

proc propToHost(p: IcalProp): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["name"] = hvString(p.name)
  obj["params"] = paramsToHost(p.params)
  obj["value"] = hvString(p.value)
  hvObject(obj)

proc propsToHost(props: seq[IcalProp]): HostValue =
  hostSeq(props, propToHost)

proc optExtraProps(obj: var OrderedTable[string, HostValue];
    props: seq[IcalProp]) =
  if props.len > 0:
    obj["extraProps"] = propsToHost(props)

proc eventToHost(e: IcalEvent): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["uid"] = hvString(e.uid)
  optSetDt(obj, "dtstamp", e.dtstamp)
  optSetDt(obj, "dtstart", e.dtStart)
  optSetDt(obj, "dtend", e.dtEnd)
  if e.duration.isSome:
    obj["duration"] = hvString(formatDur(e.duration.get()))
  optStr(obj, "summary", e.summary)
  optStr(obj, "description", e.description)
  optStr(obj, "location", e.location)
  optStr(obj, "status", e.status)
  optStr(obj, "transparency", e.transparency)
  optStr(obj, "classification", e.classification)
  if e.priority.isSome:
    obj["priority"] = hvInt(int64(e.priority.get()))
  if e.sequenceNum.isSome:
    obj["sequence"] = hvInt(int64(e.sequenceNum.get()))
  optSetDt(obj, "created", e.created)
  optSetDt(obj, "lastModified", e.lastModified)
  optStr(obj, "url", e.url)
  optSetPerson(obj, "organizer", e.organizer)
  obj["attendees"] = hostSeq(e.attendees, personToHost)
  obj["categories"] = strsToHost(e.categories)
  optStr(obj, "rrule", e.rrule)
  obj["exdates"] = hostSeq(e.exdates, dtToHost)
  obj["attachments"] = strsToHost(e.attachments)
  optSetDt(obj, "recurrenceId", e.recurrenceId)
  obj["alarms"] = hostSeq(e.alarms, alarmToHost)
  optExtraProps(obj, e.extraProps)
  hvObject(obj)

proc todoToHost(t: IcalTodo): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["uid"] = hvString(t.uid)
  optSetDt(obj, "dtstamp", t.dtstamp)
  optSetDt(obj, "dtstart", t.dtStart)
  optSetDt(obj, "due", t.due)
  optSetDt(obj, "completed", t.completed)
  optStr(obj, "summary", t.summary)
  optStr(obj, "description", t.description)
  optStr(obj, "location", t.location)
  optStr(obj, "status", t.status)
  optStr(obj, "classification", t.classification)
  if t.priority.isSome:
    obj["priority"] = hvInt(int64(t.priority.get()))
  if t.sequenceNum.isSome:
    obj["sequence"] = hvInt(int64(t.sequenceNum.get()))
  optSetDt(obj, "created", t.created)
  optSetDt(obj, "lastModified", t.lastModified)
  optStr(obj, "url", t.url)
  optSetPerson(obj, "organizer", t.organizer)
  obj["attendees"] = hostSeq(t.attendees, personToHost)
  obj["categories"] = strsToHost(t.categories)
  optStr(obj, "rrule", t.rrule)
  if t.percentComplete.isSome:
    obj["percentComplete"] = hvInt(int64(t.percentComplete.get()))
  obj["alarms"] = hostSeq(t.alarms, alarmToHost)
  optExtraProps(obj, t.extraProps)
  hvObject(obj)

proc journalToHost(j: IcalJournal): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["uid"] = hvString(j.uid)
  optSetDt(obj, "dtstamp", j.dtstamp)
  optStr(obj, "summary", j.summary)
  optStr(obj, "description", j.description)
  optStr(obj, "status", j.status)
  optStr(obj, "classification", j.classification)
  optSetPerson(obj, "organizer", j.organizer)
  obj["categories"] = strsToHost(j.categories)
  obj["attendees"] = hostSeq(j.attendees, personToHost)
  optExtraProps(obj, j.extraProps)
  hvObject(obj)

proc tzObsToHost(o: IcalTzObservance): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  if o.dtstart.isSome:
    obj["dtstart"] = hvString(formatIcalDateTime(o.dtstart.get()))
  optStr(obj, "offsetFrom", o.offsetFrom)
  optStr(obj, "offsetTo", o.offsetTo)
  obj["names"] = strsToHost(o.names)
  optStr(obj, "rrule", o.rrule)
  optExtraProps(obj, o.extraProps)
  hvObject(obj)

proc tzToHost(t: IcalTimezone): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["tzid"] = hvString(t.tzid)
  obj["standard"] = hostSeq(t.standard, tzObsToHost)
  obj["daylight"] = hostSeq(t.daylight, tzObsToHost)
  optExtraProps(obj, t.extraProps)
  hvObject(obj)

proc genericToHost(g: IcalGenericSub): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["name"] = hvString(g.name)
  obj["props"] = propsToHost(g.props)
  obj["children"] = hostSeq(g.children, genericToHost)
  hvObject(obj)

proc otherToHost(o: IcalOther): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["name"] = hvString(o.name)
  obj["props"] = propsToHost(o.props)
  obj["children"] = hostSeq(o.children, genericToHost)
  hvObject(obj)

proc calToHost(cal: IcalCalendar): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  optStr(obj, "prodid", cal.prodId)
  optStr(obj, "version", cal.version)
  optStr(obj, "calscale", cal.calscale)
  optStr(obj, "method", cal.`method`)
  optExtraProps(obj, cal.extraProps)
  var events: seq[HostValue] = @[]
  var todos: seq[HostValue] = @[]
  var journals: seq[HostValue] = @[]
  var timezones: seq[HostValue] = @[]
  var others: seq[HostValue] = @[]
  for c in cal.components:
    case c.kind
    of cckEvent:
      events.add(eventToHost(c.event))
    of cckTodo:
      todos.add(todoToHost(c.todo))
    of cckJournal:
      journals.add(journalToHost(c.journal))
    of cckTimezone:
      timezones.add(tzToHost(c.timezone))
    of cckOther:
      others.add(otherToHost(c.other))
  obj["events"] = hvArray(events)
  obj["todos"] = hvArray(todos)
  obj["journals"] = hvArray(journals)
  obj["timezones"] = hvArray(timezones)
  obj["others"] = hvArray(others)
  hvObject(obj)

# -- HostValue -> typed model ----------------------------------------------

proc rawHas(obj: HostValue; key: string): bool =
  ## Present and not undefined (JSON drops undefined keys, so the old
  ## readers never saw them either).
  obj.kind == hvObject and key in obj.objVal and
    obj.objVal[key].kind != hvUndefined

proc requireObj(v: HostValue; what: string): HostValue =
  ## Plain-object check with the caller's shape message.
  if v.kind != hvObject:
    raise icalErr(what)
  v

proc readStr(v: HostValue; what: string): string =
  if v.kind != hvString:
    raise icalErr(what)
  v.strVal

proc readOptStr(obj: HostValue; key: string): Option[string] =
  if not rawHas(obj, key):
    return none(string)
  some(readStr(obj.objVal[key], "\"" & key & "\" must be a string"))

proc readOptInt(obj: HostValue; key: string): Option[int] =
  if not rawHas(obj, key):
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
      raise icalErr("\"" & key & "\" must be an integer")
  else:
    raise icalErr("\"" & key & "\" must be an integer")

proc requireArr(v: HostValue; what: string): HostValue =
  if v.kind != hvArray:
    raise icalErr(what)
  v

proc readStrs(obj: HostValue; key: string): seq[string] =
  if not rawHas(obj, key):
    return @[]
  let v = requireArr(obj.objVal[key],
    "\"" & key & "\" must be an array")
  for item in v.arrVal:
    result.add(readStr(item, "\"" & key & "\" must list strings"))

proc readParams(v: HostValue): seq[IcalParam] =
  let arr = requireArr(v, "\"params\" must be an array")
  for item in arr.arrVal:
    let o = requireObj(item, "params entries need {name, values}")
    if not rawHas(o, "name") or not rawHas(o, "values"):
      raise icalErr("params entries need {name, values}")
    let name = readStr(o.objVal["name"],
      "params entries need {name, values}")
    let vv = requireArr(o.objVal["values"],
      "\"values\" must be an array")
    var values: seq[string] = @[]
    for val in vv.arrVal:
      values.add(readStr(val, "\"values\" must list strings"))
    result.add(IcalParam(name: name, values: values))

proc readOptParams(obj: HostValue; key: string): seq[IcalParam] =
  if not rawHas(obj, key):
    return @[]
  readParams(obj.objVal[key])

proc readDt(v: HostValue; key: string): IcalDt =
  let o = requireObj(v, "\"" & key & "\" must be {value, tzid?}")
  if not rawHas(o, "value"):
    raise icalErr("\"" & key & "\" must be {value, tzid?}")
  try:
    var d = IcalDt(dt: parseIcalDateTime(readStr(o.objVal["value"],
      "\"" & key & "\" must be {value, tzid?}")))
    let tz = readOptStr(o, "tzid")
    if tz.isSome:
      d.tzid = tz
    d
  except CatchableError as e:
    raise icalErr("\"" & key & "\": " & e.msg)

proc readOptDt(obj: HostValue; key: string): Option[IcalDt] =
  if not rawHas(obj, key):
    return none(IcalDt)
  some(readDt(obj.objVal[key], key))

proc readPerson(v: HostValue; key: string): IcalPerson =
  let o = requireObj(v, "\"" & key & "\" must be {uri, cn?, params?}")
  if not rawHas(o, "uri"):
    raise icalErr("\"" & key & "\" must be {uri, cn?, params?}")
  var p = IcalPerson(uri: readStr(o.objVal["uri"],
    "\"" & key & "\" must be {uri, cn?, params?}"))
  p.cn = readOptStr(o, "cn")
  if rawHas(o, "params"):
    p.params = readParams(o.objVal["params"])
  p

proc readOptPerson(obj: HostValue; key: string): Option[IcalPerson] =
  if not rawHas(obj, key):
    return none(IcalPerson)
  some(readPerson(obj.objVal[key], key))

proc readPersons(obj: HostValue; key: string): seq[IcalPerson] =
  if not rawHas(obj, key):
    return @[]
  let v = requireArr(obj.objVal[key],
    "\"" & key & "\" must be an array")
  for item in v.arrVal:
    result.add(readPerson(item, key))

proc readDts(obj: HostValue; key: string): seq[IcalDt] =
  if not rawHas(obj, key):
    return @[]
  let v = requireArr(obj.objVal[key],
    "\"" & key & "\" must be an array")
  for item in v.arrVal:
    result.add(readDt(item, key))

proc readDur(obj: HostValue; key: string): Option[IcalDuration] =
  let s = readOptStr(obj, key)
  if s.isNone:
    return none(IcalDuration)
  try:
    some(parseIcalDuration(s.get()))
  except CatchableError as e:
    raise icalErr("\"" & key & "\": " & e.msg)

proc readOptTrigger(obj: HostValue;
    key: string): Option[IcalTrigger] =
  if not rawHas(obj, key):
    return none(IcalTrigger)
  let v = requireObj(obj.objVal[key],
    "\"" & key & "\" must be {kind, ...}")
  if not rawHas(v, "kind"):
    raise icalErr("\"" & key & "\" must be {kind, ...}")
  let kind = readStr(v.objVal["kind"],
    "\"" & key & "\" must be {kind, ...}")
  if kind == "relative":
    if not rawHas(v, "duration"):
      raise icalErr("relative trigger needs \"duration\"")
    try:
      some(IcalTrigger(kind: trkRelative, dur: parseIcalDuration(
        readStr(v.objVal["duration"],
          "relative trigger needs \"duration\""))))
    except CatchableError as e:
      raise icalErr("\"" & key & "\": " & e.msg)
  elif kind == "absolute":
    if not rawHas(v, "dateTime"):
      raise icalErr("absolute trigger needs \"dateTime\"")
    try:
      some(IcalTrigger(kind: trkAbsolute, dt: parseIcalDateTime(
        readStr(v.objVal["dateTime"],
          "absolute trigger needs \"dateTime\""))))
    except CatchableError as e:
      raise icalErr("\"" & key & "\": " & e.msg)
  else:
    raise icalErr("\"" & key & "\": unknown trigger kind \"" & kind & "\"")

proc readProp(v: HostValue): IcalProp =
  let o = requireObj(v, "props entries need {name, params?, value}")
  if not rawHas(o, "name") or not rawHas(o, "value"):
    raise icalErr("props entries need {name, params?, value}")
  var params: seq[IcalParam] = @[]
  if rawHas(o, "params"):
    params = readParams(o.objVal["params"])
  IcalProp(name: readStr(o.objVal["name"],
    "props entries need {name, params?, value}"), params: params,
    value: readStr(o.objVal["value"],
      "props entries need {name, params?, value}"))

proc readProps(obj: HostValue; key: string): seq[IcalProp] =
  if not rawHas(obj, key):
    return @[]
  let v = requireArr(obj.objVal[key],
    "\"" & key & "\" must be an array")
  for item in v.arrVal:
    result.add(readProp(item))

proc readAlarms(obj: HostValue; key: string): seq[IcalAlarm] =
  if not rawHas(obj, key):
    return @[]
  let v = requireArr(obj.objVal[key],
    "\"" & key & "\" must be an array")
  for item in v.arrVal:
    let o = requireObj(item, "alarms entries need {action, ...}")
    if not rawHas(o, "action"):
      raise icalErr("alarms entries need {action, ...}")
    var a = IcalAlarm(action: readStr(o.objVal["action"],
      "alarms entries need {action, ...}"))
    a.trigger = readOptTrigger(o, "trigger")
    a.description = readOptStr(o, "description")
    a.summary = readOptStr(o, "summary")
    a.repeatCount = readOptInt(o, "repeat")
    a.duration = readDur(o, "duration")
    a.attendees = readPersons(o, "attendees")
    result.add(a)

proc hostToEvent(v: HostValue, depth: int): IcalEvent =
  if depth > maxDumpDepth:
    raise icalErr("event is too deeply nested or circular")
  let o = requireObj(v, "events entries must be objects")
  result = IcalEvent(uid: readOptStr(o, "uid").get(""))
  result.dtstamp = readOptDt(o, "dtstamp")
  result.dtStart = readOptDt(o, "dtstart")
  result.dtEnd = readOptDt(o, "dtend")
  result.duration = readDur(o, "duration")
  result.summary = readOptStr(o, "summary")
  result.description = readOptStr(o, "description")
  result.location = readOptStr(o, "location")
  result.status = readOptStr(o, "status")
  result.transparency = readOptStr(o, "transparency")
  result.classification = readOptStr(o, "classification")
  result.priority = readOptInt(o, "priority")
  result.sequenceNum = readOptInt(o, "sequence")
  result.created = readOptDt(o, "created")
  result.lastModified = readOptDt(o, "lastModified")
  result.url = readOptStr(o, "url")
  result.organizer = readOptPerson(o, "organizer")
  result.attendees = readPersons(o, "attendees")
  result.categories = readStrs(o, "categories")
  result.rrule = readOptStr(o, "rrule")
  result.exdates = readDts(o, "exdates")
  result.attachments = readStrs(o, "attachments")
  result.recurrenceId = readOptDt(o, "recurrenceId")
  result.alarms = readAlarms(o, "alarms")
  result.extraProps = readProps(o, "extraProps")

proc hostToTodo(v: HostValue, depth: int): IcalTodo =
  if depth > maxDumpDepth:
    raise icalErr("todo is too deeply nested or circular")
  let o = requireObj(v, "todos entries must be objects")
  result = IcalTodo(uid: readOptStr(o, "uid").get(""))
  result.dtstamp = readOptDt(o, "dtstamp")
  result.dtStart = readOptDt(o, "dtstart")
  result.due = readOptDt(o, "due")
  result.completed = readOptDt(o, "completed")
  result.summary = readOptStr(o, "summary")
  result.description = readOptStr(o, "description")
  result.location = readOptStr(o, "location")
  result.status = readOptStr(o, "status")
  result.classification = readOptStr(o, "classification")
  result.priority = readOptInt(o, "priority")
  result.sequenceNum = readOptInt(o, "sequence")
  result.created = readOptDt(o, "created")
  result.lastModified = readOptDt(o, "lastModified")
  result.url = readOptStr(o, "url")
  result.organizer = readOptPerson(o, "organizer")
  result.attendees = readPersons(o, "attendees")
  result.categories = readStrs(o, "categories")
  result.rrule = readOptStr(o, "rrule")
  result.percentComplete = readOptInt(o, "percentComplete")
  result.alarms = readAlarms(o, "alarms")
  result.extraProps = readProps(o, "extraProps")

proc hostToJournal(v: HostValue, depth: int): IcalJournal =
  if depth > maxDumpDepth:
    raise icalErr("journal is too deeply nested or circular")
  let o = requireObj(v, "journals entries must be objects")
  result = IcalJournal(uid: readOptStr(o, "uid").get(""))
  result.dtstamp = readOptDt(o, "dtstamp")
  result.summary = readOptStr(o, "summary")
  result.description = readOptStr(o, "description")
  result.status = readOptStr(o, "status")
  result.classification = readOptStr(o, "classification")
  result.organizer = readOptPerson(o, "organizer")
  result.categories = readStrs(o, "categories")
  result.attendees = readPersons(o, "attendees")
  result.extraProps = readProps(o, "extraProps")

proc hostToTzObs(v: HostValue): IcalTzObservance =
  let o = requireObj(v, "timezone observances must be objects")
  result = IcalTzObservance()
  let ds = readOptStr(o, "dtstart")
  if ds.isSome:
    try:
      result.dtstart = some(parseIcalDateTime(ds.get()))
    except CatchableError as e:
      raise icalErr("\"dtstart\": " & e.msg)
  result.offsetFrom = readOptStr(o, "offsetFrom")
  result.offsetTo = readOptStr(o, "offsetTo")
  result.names = readStrs(o, "names")
  result.rrule = readOptStr(o, "rrule")
  result.extraProps = readProps(o, "extraProps")

proc hostToTz(v: HostValue): IcalTimezone =
  let o = requireObj(v, "timezones entries need {tzid, ...}")
  if not rawHas(o, "tzid"):
    raise icalErr("timezones entries need {tzid, ...}")
  result = IcalTimezone(tzid: readStr(o.objVal["tzid"],
    "timezones entries need {tzid, ...}"))
  if rawHas(o, "standard"):
    let s = requireArr(o.objVal["standard"],
      "timezones entries need {tzid, ...}")
    for item in s.arrVal:
      result.standard.add(hostToTzObs(item))
  if rawHas(o, "daylight"):
    let s = requireArr(o.objVal["daylight"],
      "timezones entries need {tzid, ...}")
    for item in s.arrVal:
      result.daylight.add(hostToTzObs(item))
  result.extraProps = readProps(o, "extraProps")

proc hostToGeneric(v: HostValue, depth: int): IcalGenericSub =
  if depth > maxDumpDepth:
    raise icalErr("component is too deeply nested or circular")
  let o = requireObj(v, "generic components need {name, ...}")
  if not rawHas(o, "name"):
    raise icalErr("generic components need {name, ...}")
  result = IcalGenericSub(name: readStr(o.objVal["name"],
    "generic components need {name, ...}"))
  result.props = readProps(o, "props")
  if rawHas(o, "children"):
    let c = requireArr(o.objVal["children"],
      "generic components need {name, ...}")
    for item in c.arrVal:
      result.children.add(hostToGeneric(item, depth + 1))

proc hostToOther(v: HostValue, depth: int): IcalOther =
  if depth > maxDumpDepth:
    raise icalErr("component is too deeply nested or circular")
  let o = requireObj(v, "other components need {name, ...}")
  if not rawHas(o, "name"):
    raise icalErr("other components need {name, ...}")
  result = IcalOther(name: readStr(o.objVal["name"],
    "other components need {name, ...}"))
  result.props = readProps(o, "props")
  if rawHas(o, "children"):
    let c = requireArr(o.objVal["children"],
      "other components need {name, ...}")
    for item in c.arrVal:
      result.children.add(hostToGeneric(item, depth + 1))

proc hostToCal(v: HostValue): IcalCalendar =
  let node = requireObj(v, "calendar must be an object")
  result = IcalCalendar()
  result.prodId = readOptStr(node, "prodid")
  result.version = readOptStr(node, "version")
  result.calscale = readOptStr(node, "calscale")
  result.`method` = readOptStr(node, "method")
  result.extraProps = readProps(node, "extraProps")
  if rawHas(node, "events"):
    let e = requireArr(node.objVal["events"],
      "calendar must be an object")
    for item in e.arrVal:
      result.components.add(IcalComponent(kind: cckEvent,
        event: hostToEvent(item, 0)))
  if rawHas(node, "todos"):
    let e = requireArr(node.objVal["todos"],
      "calendar must be an object")
    for item in e.arrVal:
      result.components.add(IcalComponent(kind: cckTodo,
        todo: hostToTodo(item, 0)))
  if rawHas(node, "journals"):
    let e = requireArr(node.objVal["journals"],
      "calendar must be an object")
    for item in e.arrVal:
      result.components.add(IcalComponent(kind: cckJournal,
        journal: hostToJournal(item, 0)))
  if rawHas(node, "timezones"):
    let e = requireArr(node.objVal["timezones"],
      "calendar must be an object")
    for item in e.arrVal:
      result.components.add(IcalComponent(kind: cckTimezone,
        timezone: hostToTz(item)))
  if rawHas(node, "others"):
    let e = requireArr(node.objVal["others"],
      "calendar must be an object")
    for item in e.arrVal:
      result.components.add(IcalComponent(kind: cckOther,
        other: hostToOther(item, 0)))

init proc(module: Module) =
  exportObject:

    module.registerFn parse(text: string):
      ## ical.parse(text) -> {events, todos, journals, timezones, others}
      try:
        toJS(ctx, calToHost(parseIcal(text)))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn stringify(value: HostValue):
      ## ical.stringify(cal) -> string (a VCALENDAR document)
      try:
        toJS(ctx, toIcal(hostToCal(value)))
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)
