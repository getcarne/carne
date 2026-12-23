# Native std/feed provider for the vancode JS engine.
#
# RSS and Atom feed parsing and serialization via openparser.
# Conversion helpers mirror `src/carne/std/feed.nim` (the JSC
# version) over HostValue snapshots; absent options stay absent and
# unknown input keys are ignored.

import std/[math, options, tables]

import pkg/openparser/[feed, rss]

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

proc optStr(obj: var OrderedTable[string, HostValue], key: string;
    v: Option[string]) =
  if v.isSome:
    obj[key] = hvString(v.get())

proc optInt(obj: var OrderedTable[string, HostValue], key: string;
    v: Option[int]) =
  if v.isSome:
    obj[key] = hvInt(int64(v.get()))

# -- RSS ---------------------------------------------------------------

proc rssMediaToHost(m: RssMediaContent): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  optStr(obj, "url", m.url)
  optStr(obj, "mediaType", m.mediaType)
  optStr(obj, "medium", m.medium)
  optInt(obj, "height", m.height)
  optInt(obj, "width", m.width)
  hvObject(obj)

proc rssItemToHost(item: RssItem): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  optStr(obj, "title", item.title)
  optStr(obj, "link", item.link)
  optStr(obj, "description", item.description)
  optStr(obj, "pubDate", item.pubDate)
  optStr(obj, "category", item.category)
  optStr(obj, "guid", item.guid)
  optStr(obj, "source", item.source)
  if item.mediaContent.isSome:
    obj["mediaContent"] = rssMediaToHost(item.mediaContent.get())
  hvObject(obj)

proc rssToHost(f: RssFeed): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["title"] = hvString(f.title)
  obj["link"] = hvString(f.link)
  obj["description"] = hvString(f.description)
  obj["copyright"] = hvString(f.copyright)
  obj["pubDate"] = hvString(f.pubDate)
  obj["lastBuildDate"] = hvString(f.lastBuildDate)
  obj["ttl"] = hvInt(int64(f.ttl))
  optStr(obj, "atomSelfLink", f.atomSelfLink)
  var img = initOrderedTable[string, HostValue]()
  img["url"] = hvString(f.image.url)
  img["title"] = hvString(f.image.title)
  img["link"] = hvString(f.image.link)
  obj["image"] = hvObject(img)
  var items: seq[HostValue] = @[]
  for item in f.items:
    items.add(rssItemToHost(item))
  obj["items"] = hvArray(items)
  hvObject(obj)

# -- Atom --------------------------------------------------------------

proc atomTextToHost(t: AtomText): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["kind"] = hvString(t.kind)
  obj["value"] = hvString(t.value)
  hvObject(obj)

proc atomPersonToHost(p: AtomPerson): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["name"] = hvString(p.name)
  optStr(obj, "uri", p.uri)
  optStr(obj, "email", p.email)
  hvObject(obj)

proc atomLinkToHost(l: AtomLink): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["href"] = hvString(l.href)
  optStr(obj, "rel", l.rel)
  optStr(obj, "type", l.mimeType)
  optStr(obj, "hreflang", l.hreflang)
  optStr(obj, "title", l.title)
  optInt(obj, "length", l.length)
  hvObject(obj)

proc atomCategoryToHost(c: AtomCategory): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["term"] = hvString(c.term)
  optStr(obj, "scheme", c.scheme)
  optStr(obj, "label", c.label)
  hvObject(obj)

proc atomEntryToHost(e: AtomEntry): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["id"] = hvString(e.id)
  obj["title"] = atomTextToHost(e.title)
  obj["updated"] = hvString(e.updated)
  var authors: seq[HostValue] = @[]
  for p in e.authors:
    authors.add(atomPersonToHost(p))
  obj["authors"] = hvArray(authors)
  var contributors: seq[HostValue] = @[]
  for p in e.contributors:
    contributors.add(atomPersonToHost(p))
  obj["contributors"] = hvArray(contributors)
  var links: seq[HostValue] = @[]
  for l in e.links:
    links.add(atomLinkToHost(l))
  obj["links"] = hvArray(links)
  var categories: seq[HostValue] = @[]
  for c in e.categories:
    categories.add(atomCategoryToHost(c))
  obj["categories"] = hvArray(categories)
  if e.summary.isSome:
    obj["summary"] = atomTextToHost(e.summary.get())
  if e.content.isSome:
    let c = e.content.get()
    var cobj = initOrderedTable[string, HostValue]()
    optStr(cobj, "kind", c.kind)
    optStr(cobj, "src", c.src)
    optStr(cobj, "value", c.value)
    obj["content"] = hvObject(cobj)
  if e.rights.isSome:
    obj["rights"] = atomTextToHost(e.rights.get())
  optStr(obj, "published", e.published)
  hvObject(obj)

proc atomToHost(f: AtomFeed): HostValue =
  var obj = initOrderedTable[string, HostValue]()
  obj["id"] = hvString(f.id)
  obj["title"] = atomTextToHost(f.title)
  obj["updated"] = hvString(f.updated)
  var authors: seq[HostValue] = @[]
  for p in f.authors:
    authors.add(atomPersonToHost(p))
  obj["authors"] = hvArray(authors)
  var contributors: seq[HostValue] = @[]
  for p in f.contributors:
    contributors.add(atomPersonToHost(p))
  obj["contributors"] = hvArray(contributors)
  var links: seq[HostValue] = @[]
  for l in f.links:
    links.add(atomLinkToHost(l))
  obj["links"] = hvArray(links)
  var categories: seq[HostValue] = @[]
  for c in f.categories:
    categories.add(atomCategoryToHost(c))
  obj["categories"] = hvArray(categories)
  if f.subtitle.isSome:
    obj["subtitle"] = atomTextToHost(f.subtitle.get())
  if f.rights.isSome:
    obj["rights"] = atomTextToHost(f.rights.get())
  if f.generator.isSome:
    let g = f.generator.get()
    var gobj = initOrderedTable[string, HostValue]()
    gobj["value"] = hvString(g.value)
    optStr(gobj, "uri", g.uri)
    optStr(gobj, "version", g.version)
    obj["generator"] = hvObject(gobj)
  optStr(obj, "icon", f.icon)
  optStr(obj, "logo", f.logo)
  var entries: seq[HostValue] = @[]
  for e in f.entries:
    entries.add(atomEntryToHost(e))
  obj["entries"] = hvArray(entries)
  optStr(obj, "lang", f.lang)
  optStr(obj, "base", f.base)
  hvObject(obj)

# -- JS -> native (stringify) ------------------------------------------

proc feedErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc fHas(obj: HostValue; key: string): bool =
  obj.kind == hvObject and key in obj.objVal and
    obj.objVal[key].kind != hvUndefined

proc fGet(obj: HostValue; key: string): HostValue =
  obj.objVal[key]

proc fRequireObj(v: HostValue; what: string): HostValue =
  if v.kind != hvObject:
    raise feedErr(what)
  v

proc fReadStr(v: HostValue; what: string): string =
  if v.kind != hvString:
    raise feedErr(what)
  v.strVal

proc fReadOptStr(obj: HostValue; key: string): Option[string] =
  if not fHas(obj, key):
    return none(string)
  some(fReadStr(fGet(obj, key), "\"" & key & "\" must be a string"))

proc fReadReqStr(obj: HostValue; key: string): string =
  if not fHas(obj, key):
    return ""
  fReadStr(fGet(obj, key), "\"" & key & "\" must be a string")

proc fReadOptInt(obj: HostValue; key: string): Option[int] =
  if not fHas(obj, key):
    return none(int)
  let v = fGet(obj, key)
  case v.kind
  of hvInt:
    some(int(v.intVal))
  of hvFloat:
    if v.floatVal == trunc(v.floatVal) and
        abs(v.floatVal) < 9223372036854775808.0:
      some(int(v.floatVal))
    else:
      raise feedErr("\"" & key & "\" must be an integer")
  else:
    raise feedErr("\"" & key & "\" must be an integer")

proc fReadSeq[T](obj: HostValue; key: string; what: string;
    conv: proc(v: HostValue): T {.closure.}): seq[T] =
  if not fHas(obj, key):
    return @[]
  let v = fGet(obj, key)
  if v.kind != hvArray:
    raise feedErr(what)
  if v.arrVal.len > maxHostValueDepth * 1000:
    raise feedErr("array is too large")
  for item in v.arrVal:
    result.add(conv(item))

proc fReadMedia(v: HostValue): RssMediaContent =
  let o = fRequireObj(v, "mediaContent must be an object")
  result = RssMediaContent()
  result.url = fReadOptStr(o, "url")
  result.mediaType = fReadOptStr(o, "mediaType")
  result.medium = fReadOptStr(o, "medium")
  result.height = fReadOptInt(o, "height")
  result.width = fReadOptInt(o, "width")

proc fReadRssItem(v: HostValue): RssItem =
  let o = fRequireObj(v, "items entries must be objects")
  result = RssItem()
  result.title = fReadOptStr(o, "title")
  result.link = fReadOptStr(o, "link")
  result.description = fReadOptStr(o, "description")
  result.pubDate = fReadOptStr(o, "pubDate")
  result.category = fReadOptStr(o, "category")
  result.guid = fReadOptStr(o, "guid")
  result.source = fReadOptStr(o, "source")
  if fHas(o, "mediaContent"):
    result.mediaContent = some(fReadMedia(fGet(o, "mediaContent")))

proc hostToRss(v: HostValue): RssFeed =
  let o = fRequireObj(v, "feed must be an object")
  result = RssFeed()
  result.title = fReadReqStr(o, "title")
  result.link = fReadReqStr(o, "link")
  result.description = fReadReqStr(o, "description")
  result.copyright = fReadReqStr(o, "copyright")
  result.pubDate = fReadReqStr(o, "pubDate")
  result.lastBuildDate = fReadReqStr(o, "lastBuildDate")
  if fHas(o, "ttl"):
    let tv = fGet(o, "ttl")
    case tv.kind
    of hvInt:
      result.ttl = int(tv.intVal)
    of hvFloat:
      result.ttl = int(tv.floatVal)
    else:
      discard
  result.atomSelfLink = fReadOptStr(o, "atomSelfLink")
  if fHas(o, "image"):
    let io = fRequireObj(fGet(o, "image"), "\"image\" must be an object")
    result.image.url = fReadReqStr(io, "url")
    result.image.title = fReadReqStr(io, "title")
    result.image.link = fReadReqStr(io, "link")
  result.items = fReadSeq(o, "items", "items must be an array",
    fReadRssItem)

proc fReadText(v: HostValue; what: string): AtomText =
  let o = fRequireObj(v, what)
  result = AtomText(kind: "text", value: "")
  if fHas(o, "kind"):
    result.kind = fReadStr(fGet(o, "kind"), what)
  if fHas(o, "value"):
    result.value = fReadStr(fGet(o, "value"), what)

proc fReadPerson(v: HostValue): AtomPerson =
  let o = fRequireObj(v, "authors entries must be {name, ...}")
  if not fHas(o, "name"):
    raise feedErr("authors entries must be {name, ...}")
  result = AtomPerson(name: fReadStr(fGet(o, "name"),
    "authors entries must be {name, ...}"))
  result.uri = fReadOptStr(o, "uri")
  result.email = fReadOptStr(o, "email")

proc fReadLink(v: HostValue): AtomLink =
  let o = fRequireObj(v, "links entries must be {href, ...}")
  if not fHas(o, "href"):
    raise feedErr("links entries must be {href, ...}")
  result = AtomLink(href: fReadStr(fGet(o, "href"),
    "links entries must be {href, ...}"))
  result.rel = fReadOptStr(o, "rel")
  if fHas(o, "type"):
    result.mimeType = some(fReadStr(fGet(o, "type"),
      "links entries must be {href, ...}"))
  result.hreflang = fReadOptStr(o, "hreflang")
  result.title = fReadOptStr(o, "title")
  result.length = fReadOptInt(o, "length")

proc fReadCategory(v: HostValue): AtomCategory =
  let o = fRequireObj(v, "categories entries must be {term, ...}")
  if not fHas(o, "term"):
    raise feedErr("categories entries must be {term, ...}")
  result = AtomCategory(term: fReadStr(fGet(o, "term"),
    "categories entries must be {term, ...}"))
  result.scheme = fReadOptStr(o, "scheme")
  result.label = fReadOptStr(o, "label")

proc fReadOptText(obj: HostValue;
    key: string): Option[AtomText] =
  if not fHas(obj, key):
    return none(AtomText)
  some(fReadText(fGet(obj, key),
    "\"" & key & "\" must be {kind, value}"))

proc fReadContent(obj: HostValue;
    key: string): Option[AtomContent] =
  if not fHas(obj, key):
    return none(AtomContent)
  let o = fRequireObj(fGet(obj, key),
    "\"" & key & "\" must be an object")
  var c = AtomContent()
  c.kind = fReadOptStr(o, "kind")
  c.src = fReadOptStr(o, "src")
  c.value = fReadOptStr(o, "value")
  some(c)

proc fReadEntry(v: HostValue): AtomEntry =
  let o = fRequireObj(v, "entries must be objects")
  if not fHas(o, "id"):
    raise feedErr("entries must be objects")
  result = AtomEntry(id: fReadStr(fGet(o, "id"),
    "entries must be objects"))
  if not fHas(o, "title"):
    raise feedErr("entries must be objects")
  result.title = fReadText(fGet(o, "title"),
    "\"title\" must be {kind, value}")
  result.updated = fReadReqStr(o, "updated")
  result.authors = fReadSeq(o, "authors", "authors must be an array",
    fReadPerson)
  result.contributors = fReadSeq(o, "contributors",
    "contributors must be an array", fReadPerson)
  result.links = fReadSeq(o, "links", "links must be an array",
    fReadLink)
  result.categories = fReadSeq(o, "categories",
    "categories must be an array", fReadCategory)
  result.summary = fReadOptText(o, "summary")
  result.content = fReadContent(o, "content")
  result.rights = fReadOptText(o, "rights")
  result.published = fReadOptStr(o, "published")

proc hostToAtom(v: HostValue): AtomFeed =
  let o = fRequireObj(v, "feed must be an object")
  if not fHas(o, "id"):
    raise feedErr("feed must be an object")
  result = AtomFeed(id: fReadStr(fGet(o, "id"),
    "feed must be an object"))
  if not fHas(o, "title"):
    raise feedErr("feed must be an object")
  result.title = fReadText(fGet(o, "title"),
    "\"title\" must be {kind, value}")
  result.updated = fReadReqStr(o, "updated")
  result.authors = fReadSeq(o, "authors", "authors must be an array",
    fReadPerson)
  result.contributors = fReadSeq(o, "contributors",
    "contributors must be an array", fReadPerson)
  result.links = fReadSeq(o, "links", "links must be an array",
    fReadLink)
  result.categories = fReadSeq(o, "categories",
    "categories must be an array", fReadCategory)
  result.subtitle = fReadOptText(o, "subtitle")
  result.rights = fReadOptText(o, "rights")
  if fHas(o, "generator"):
    let go = fRequireObj(fGet(o, "generator"),
      "\"generator\" must be an object")
    if not fHas(go, "value"):
      raise feedErr("\"generator\" must be an object")
    var g = AtomGenerator(value: fReadStr(fGet(go, "value"),
      "\"generator\" must be an object"))
    g.uri = fReadOptStr(go, "uri")
    g.version = fReadOptStr(go, "version")
    result.generator = some(g)
  result.icon = fReadOptStr(o, "icon")
  result.logo = fReadOptStr(o, "logo")
  result.entries = fReadSeq(o, "entries", "entries must be an array",
    fReadEntry)
  result.lang = fReadOptStr(o, "lang")
  result.base = fReadOptStr(o, "base")

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn parseRss(text: string):
      ## feed.parseRss(text) -> feed object with items[]
      try:
        toJS(ctx, rssToHost(parseRss(text)))
      except CatchableError as e:
        return throwError(ctx, "parseRss: " & e.msg, exception)

    module.registerFn stringifyRss(value: HostValue):
      ## feed.stringifyRss(feed) -> string (RSS 2.0 XML)
      try:
        toJS(ctx, toRssXml(hostToRss(value)))
      except CatchableError as e:
        return throwError(ctx, "stringifyRss: " & e.msg, exception)

    module.registerFn parseAtom(text: string):
      ## feed.parseAtom(text) -> feed object with entries[]
      try:
        toJS(ctx, atomToHost(parseAtom(text)))
      except CatchableError as e:
        return throwError(ctx, "parseAtom: " & e.msg, exception)

    module.registerFn stringifyAtom(value: HostValue):
      ## feed.stringifyAtom(feed) -> string (Atom XML)
      try:
        toJS(ctx, toAtomXml(hostToAtom(value)))
      except CatchableError as e:
        return throwError(ctx, "stringifyAtom: " & e.msg, exception)
