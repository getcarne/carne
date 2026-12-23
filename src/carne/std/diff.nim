# Native std/diff provider for the vancode JS engine.
#
# Unified diffs via openparser (Myers/patience/histogram). Member
# bodies mirror `src/carne/std/diff.nim` (the JSC version).

import std/[math, strutils, tables]

import pkg/openparser/diff

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

proc readOpts(optsObj: HostValue, name, docBlock: string): DiffOptions =
  ## Reads {context?} lazily; absent and undefined both mean default.
  ## Raises CatchableError with the full (doc-prefixed) message.
  proc oerr(msg: string): ref CatchableError =
    newException(CatchableError,
      (if docBlock.len > 0: docBlock & "\n" else: "") & msg)
  result = DiffOptions()
  if optsObj.kind in {hvUndefined, hvNull}:
    return
  if optsObj.kind != hvObject:
    raise oerr(name & ": options must be an object")
  if "context" notin optsObj.objVal:
    return
  let f = optsObj.objVal["context"]
  var c = DiffContext
  case f.kind
  of hvUndefined, hvNull:
    return
  of hvInt:
    c = int(f.intVal)
  of hvFloat:
    if f.floatVal != trunc(f.floatVal):
      raise oerr(name & ": options.context must be an integer")
    c = int(f.floatVal)
  else:
    raise oerr(name & ": options.context must be an integer")
  if c < -1:
    raise oerr(name & ": options.context must be >= -1")
  result.context = c

proc diffToHost(d: Diff): HostValue =
  ## Diff -> HostValue (mirrors the JSC live-object shape).
  var stats = initOrderedTable[string, HostValue]()
  stats["added"] = hvInt(int64(d.stats.added))
  stats["removed"] = hvInt(int64(d.stats.removed))
  stats["changed"] = hvInt(int64(d.stats.changed))
  stats["hunks"] = hvInt(int64(d.stats.hunkCount))
  stats["bytesAdded"] = hvInt(int64(d.stats.bytesAdded))
  stats["bytesRemoved"] = hvInt(int64(d.stats.bytesRemoved))
  var hunks: seq[HostValue] = @[]
  for h in d.hunks:
    var lines: seq[HostValue] = @[]
    for line in h.lines:
      var ln = initOrderedTable[string, HostValue]()
      ln["kind"] = hvString($line.kind)
      let isA = line.kind == dlDelete
      ln["text"] = hvString(contentText(
        if isA: d.a.view else: d.b.view, line, isA))
      if line.spans.len > 0:
        var spanVals: seq[HostValue] = @[]
        for s in line.spans:
          var sp = initOrderedTable[string, HostValue]()
          sp["start"] = hvInt(int64(s.start))
          sp["stop"] = hvInt(int64(s.stop))
          spanVals.add(hvObject(sp))
        ln["spans"] = hvArray(spanVals)
      lines.add(hvObject(ln))
    var hobj = initOrderedTable[string, HostValue]()
    hobj["header"] = hvString(renderHunkHeader(h).strip())
    hobj["lines"] = hvArray(lines)
    hunks.add(hvObject(hobj))
  var obj = initOrderedTable[string, HostValue]()
  obj["identical"] = hvBool(isIdentical(d))
  obj["binary"] = hvBool(d.binary)
  obj["truncated"] = hvBool(d.truncated)
  obj["stats"] = hvObject(stats)
  obj["hunks"] = hvArray(hunks)
  hvObject(obj)

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn diff(a: string, b: string, optsObj ?: HostValue):
      ## diff.diff(a, b[, {context}]) -> {identical, stats, hunks}
      var opts: DiffOptions
      try:
        opts = readOpts(optsObj, "diff", docBlock)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        toJS(ctx, diffToHost(diff(a, b, opts)))
      except CatchableError as e:
        return throwError(ctx, "diff: " & e.msg, exception)

    module.registerFn unified(a: string, b: string, optsObj ?: HostValue):
      ## diff.unified(a, b[, {context}]) -> unified diff text
      var opts: DiffOptions
      try:
        opts = readOpts(optsObj, "unified", docBlock)
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        toJS(ctx, renderUnified(diff(a, b, opts), opts))
      except CatchableError as e:
        return throwError(ctx, "unified: " & e.msg, exception)
