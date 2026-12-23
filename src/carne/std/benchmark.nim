# Native std/benchmark provider for the vancode JS engine.
#
# In-process microbenchmarking on Nim clocks. The measured JS
# function is invoked reentrantly through the backend
# `callFunctionValue` facility (`hostapi.callJsFunctionOrThrow`),
# so the same host-callback path works for any DSL frontend.
# Member bodies mirror `src/carne/std/benchmark.nim` (the JSC
# version); a throw mid-run propagates the original JS exception.

import std/[algorithm, math, monotimes, posix, tables, times]

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

const
  defaultIterations = 100
  defaultWarmup = 10
  maxIterations = 1_000_000

type BenchOpts = tuple[iterations, warmup: int]

proc benchErr(msg: string): ref CatchableError =
  newException(CatchableError, msg)

proc numField(opts: HostValue; key, name: string;
    value: var int): bool =
  ## Reads one optional numeric option. Absent/undefined keeps the
  ## default; anything non-numeric or non-integral raises.
  if opts.kind != hvObject or key notin opts.objVal:
    return true
  let f = opts.objVal[key]
  if f.kind == hvUndefined:
    return true
  var n: float
  case f.kind
  of hvInt:
    n = float(f.intVal)
  of hvFloat:
    n = f.floatVal
  else:
    raise benchErr(name & ": options." & key &
      " must be a number, got `" & hostTypeName(f) & "`")
  if n != n or n != floor(n):
    raise benchErr(name & ": options." & key & " must be an integer")
  value = int(n)
  true

proc benchOpts(opts: HostValue; name: string): BenchOpts =
  ## Fills defaults then overlays {iterations?, warmup?}.
  result = (iterations: defaultIterations, warmup: defaultWarmup)
  if opts.kind in {hvUndefined, hvNull}:
    return
  if opts.kind != hvObject:
    raise benchErr(name & ": options must be an object")
  discard numField(opts, "iterations", name, result.iterations)
  discard numField(opts, "warmup", name, result.warmup)
  if result.iterations < 1:
    raise benchErr(name & ": options.iterations must be >= 1")
  if result.iterations > maxIterations:
    raise benchErr(name & ": options.iterations capped at " &
      $maxIterations)
  if result.warmup < 0:
    raise benchErr(name & ": options.warmup must be >= 0")

proc peakRss(): int64 =
  ## Process high-water RSS in bytes (macOS getrusage unit).
  var r: Rusage
  if posix.getrusage(RUSAGE_SELF, addr r) == 0:
    int64(r.ru_maxrss)
  else:
    0

proc isFunctionValue(v: Value): bool =
  isCell(v) and kindOfCell(v) == cellFunction

proc measureFn(rt: Runtime, fn: Value; opts: BenchOpts): HostValue =
  ## Warmup (discarded), then N monotonic-timed calls. JS throws
  ## propagate as HostThrow; run failures as CatchableError.
  for _ in 0 ..< opts.warmup:
    discard callJsFunctionOrThrow(rt, fn, [])
  GC_fullCollect()
  let heapBefore = getOccupiedMem()
  let cpuBefore = cpuTime()
  var samples = newSeq[float](opts.iterations)
  for i in 0 ..< opts.iterations:
    let t0 = getMonoTime()
    discard callJsFunctionOrThrow(rt, fn, [])
    samples[i] = float((getMonoTime() - t0).inNanoseconds) / 1e6
  let cpuMs = (cpuTime() - cpuBefore) * 1000.0
  let heapDelta = getOccupiedMem() - heapBefore
  var total = 0.0
  var lo = samples[0]
  var hi = samples[0]
  for s in samples:
    total += s
    if s < lo:
      lo = s
    if s > hi:
      hi = s
  let mean = total / float(opts.iterations)
  var variance = 0.0
  for s in samples:
    variance += (s - mean) * (s - mean)
  variance /= float(opts.iterations)
  sort(samples)
  let mid = opts.iterations div 2
  let median =
    if opts.iterations mod 2 == 1:
      samples[mid]
    else:
      (samples[mid - 1] + samples[mid]) / 2.0
  var obj = initOrderedTable[string, HostValue]()
  obj["iterations"] = hvInt(int64(opts.iterations))
  obj["totalMs"] = hvFloat(total)
  obj["meanMs"] = hvFloat(mean)
  obj["medianMs"] = hvFloat(median)
  obj["minMs"] = hvFloat(lo)
  obj["maxMs"] = hvFloat(hi)
  obj["stddevMs"] = hvFloat(sqrt(variance))
  obj["opsPerSec"] = hvFloat(
    if total > 0.0: float(opts.iterations) / (total / 1000.0) else: 0.0)
  obj["cpuMs"] = hvFloat(cpuMs)
  obj["rssPeak"] = hvInt(peakRss())
  obj["heapDelta"] = hvInt(int64(heapDelta))
  hvObject(obj)

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn measure(fn: Value, opts ?: HostValue):
      ## benchmark.measure(fn[, {iterations, warmup}]) -> stats object
      if not isFunctionValue(fn):
        return throwError(ctx,
          "type mismatch parameter: `fn`. Got `" &
          valueTypeName(ctx, fn) & "`, expected `function`" &
          (if docBlock.len > 0: "\n" & docBlock else: ""),
          exception, "TypeError")
      var o: BenchOpts
      try:
        o = benchOpts(opts, "measure")
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      try:
        toJS(ctx, measureFn(ctx, fn, o))
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, "measure: " & e.msg, exception)

    module.registerFn compare(fns: Value, opts ?: HostValue):
      ## benchmark.compare({name: fn}[, {iterations, warmup}])
      ##   -> {results, ranking, fastest, speedup}
      var o: BenchOpts
      try:
        o = benchOpts(opts, "compare")
      except CatchableError as e:
        return throwError(ctx, e.msg, exception)
      let snap = try:
          toHostValue(ctx, fns)
        except CatchableError as e:
          return throwError(ctx, "compare: " & e.msg, exception)
      if snap.kind != hvObject:
        return throwError(ctx,
          "type mismatch parameter: `fns`. Got `" &
          valueTypeName(ctx, fns) & "`, expected `object`" &
          (if docBlock.len > 0: "\n" & docBlock else: ""),
          exception, "TypeError")
      if snap.objVal.len == 0:
        return throwError(ctx,
          "compare: needs at least one function", exception)
      try:
        var results = initOrderedTable[string, HostValue]()
        var means: seq[(string, float64)] = @[]
        for key in snap.objVal.keys:
          let fv = getProp(ctx, fns, key)
          if not isFunctionValue(fv):
            return throwError(ctx, "compare: \"" & key &
              "\" must be a function, got `" &
              valueTypeName(ctx, fv) & "`", exception)
          let st = measureFn(ctx, fv, o)
          results[key] = st
          means.add((key, st.objVal["meanMs"].floatVal))
        sort(means, proc(a, b: tuple[key: string, mean: float64]): int =
          let c = cmp(a[1], b[1])
          # Equal means (coarse timers, trivial bodies) rank by name so
          # output is deterministic, never table order.
          if c != 0: c else: cmp(a[0], b[0]))
        let slowest = means[^1][1]
        var rank: seq[HostValue] = @[]
        var speedup = initOrderedTable[string, HostValue]()
        for (k, mean) in means:
          rank.add(hvString(k))
          # Clamp sub-picosecond means (exact-zero samples on coarse
          # timers): otherwise slowest/0 is +Inf, which JSON drops to
          # null and `> 1` comparisons go false.
          speedup[k] = hvFloat(
            if slowest > 0.0: slowest / max(mean, 1e-9) else: 1.0)
        var resp = initOrderedTable[string, HostValue]()
        resp["results"] = hvObject(results)
        resp["ranking"] = hvArray(rank)
        resp["fastest"] = hvString(means[0][0])
        resp["speedup"] = hvObject(speedup)
        toJS(ctx, hvObject(resp))
      except HostThrow:
        raise
      except CatchableError as e:
        return throwError(ctx, "compare: " & e.msg, exception)

    module.registerFn now():
      ## benchmark.now() -> wall ms since the Unix epoch
      toJS(ctx, getTime().toUnixFloat() * 1000.0)

    module.registerFn cpu():
      ## benchmark.cpu() -> process CPU ms
      toJS(ctx, cpuTime() * 1000.0)

    module.registerFn memory():
      ## benchmark.memory() -> {rssPeak, heap} in bytes
      var mem = initOrderedTable[string, HostValue]()
      mem["rssPeak"] = hvInt(peakRss())
      mem["heap"] = hvInt(int64(getOccupiedMem()))
      toJS(ctx, hvObject(mem))
