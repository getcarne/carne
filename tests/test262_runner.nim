# Test262 runner for the Carne JS engine.
#
# Executes a (sub)set of the tc39/test262 suite (cloned into
# `tests/test262/`, gitignored) against the pure-Nim vancode engine:
# each test's harness includes (`assert.js`, `sta.js`, plus the files
# named in its `includes:` metadata) and a minimal `$262` host stub
# are concatenated with the test source and run in a fresh session
# via `runJavaScript`.
#
# Verdicts follow INTERPRETING.md: positive tests pass when execution
# completes without an uncaught exception; `negative` tests must
# throw the declared error type at the declared phase. Module-flag
# tests are skipped (static ESM is a deliberate rejection in Carne),
# as are tests tagged with denied features. Async tests use the
# harness `doneprintHandle.js` `$DONE`, whose `print` markers
# (`Test262:AsyncTestComplete` / `Test262:AsyncTestFailure`) are
# read from the run's captured console output; never calling
# `$DONE` classifies as `async-not-completed`.
#
# CLI:
#   test262_runner [--root DIR] [--mode run|parse] [--max N]
#                  [--deny-feature NAME]... [--json FILE] [prefix...]
# Prefixes are paths under `test/` (e.g. `language/expressions`) or
# individual files relative to the suite root. Defaults to
# `test/language`.
#
# The unit suite in `test_test262.nim` drives `runSuites` over a
# curated, known-passing selection so CI stays green while the
# corpus grows.

import std/[algorithm, json, os, osproc, strutils, tables]

import carne/jsnative/parser
import carne/jsnative/vancode_adapter

type
  Test262Meta* = object
    flags*: seq[string]
    includes*: seq[string]
    features*: seq[string]
    negativePhase*: string ## "" when not a negative test
    negativeType*: string

  Test262Result* = object
    path*: string ## path relative to the suite root, forward slashes
    verdict*: string ## "pass" | "fail" | "skip"
    category*: string ## machine-readable outcome detail
    msg*: string
    features*: seq[string]
    flags*: seq[string]

const deferredHostMsg = "Test262HostSkip:"

const builtinDenyFeatures = ["IsHTMLDDA", "tail-call-optimization"]

const asyncCompleteMsg = "Test262:AsyncTestComplete"
const asyncFailureMsg = "Test262:AsyncTestFailure"

const hostStub = """
var $262 = {
  global: globalThis,
  createRealm: function () { throw new Error("Test262HostSkip: $262.createRealm"); },
  detachArrayBuffer: function () { throw new Error("Test262HostSkip: $262.detachArrayBuffer"); },
  evalScript: function (code) { throw new Error("Test262HostSkip: $262.evalScript"); },
  gc: function () { throw new Error("Test262HostSkip: $262.gc"); },
  agent: {
    start: function () { throw new Error("Test262HostSkip: $262.agent.start"); },
    broadcast: function () { throw new Error("Test262HostSkip: $262.agent.broadcast"); },
    getReport: function () { throw new Error("Test262HostSkip: $262.agent.getReport"); },
    sleep: function () { throw new Error("Test262HostSkip: $262.agent.sleep"); },
    monotonicNow: function () { throw new Error("Test262HostSkip: $262.agent.monotonicNow"); }
  }
};
"""

proc defaultRoot*: string =
  ## Locate the cloned suite: beside this file (`tests/test262`) or
  ## below the current directory.
  let beside = parentDir(currentSourcePath()) / "test262"
  if dirExists(beside):
    return beside
  if dirExists("tests" / "test262"):
    return "tests" / "test262"
  beside

proc parseFlowList(s: string): seq[string] =
  ## `[a, b]` flow sequence (possibly empty) on one logical value.
  let t = s.strip()
  if not t.startsWith("["):
    return @[]
  var inner = t[1 ..< t.len]
  if inner.endsWith("]"):
    inner = inner[0 ..< inner.len - 1]
  for part in inner.split(','):
    let v = part.strip().strip(chars = {'"', '\''})
    if v.len > 0:
      result.add(v)

proc parseMeta*(source: string): Test262Meta =
  ## Extract the YAML frontmatter subset test262 uses (`flags`,
  ## `includes`, `features` as flow or block sequences, and the
  ## `negative: {phase, type}` pair). Returns empty meta when the
  ## file carries no `/*--- ... ---*/` block.
  let open = source.find("/*---")
  if open < 0:
    return
  let close = source.find("---*/", open)
  if close < 0:
    return
  let body = source[open + 5 ..< close]
  var key = ""
  var keyIndent = -1
  for rawLine in body.splitLines():
    let line = rawLine.strip()
    if line.len == 0 or line.startsWith("#"):
      continue
    var indent = 0
    while indent < rawLine.len and rawLine[indent] in {' ', '\t'}:
      inc indent
    # Top-level keys sit at (or left of) the first key's indent;
    # deeper-indented lines are block items or `negative:` subkeys.
    # Indent-relative (not column-0) so indented callers' fixtures
    # parse the same as real test262 files.
    if (keyIndent < 0 or indent <= keyIndent) and ':' in line and
        not line.startsWith("- "):
      # top-level `key: value` (or bare `key:` introducing a block)
      let idx = line.find(':')
      key = line[0 ..< idx].strip()
      keyIndent = indent
      let val = line[idx + 1 ..< line.len].strip()
      case key
      of "flags":
        if val.startsWith("["):
          result.flags = parseFlowList(val)
      of "includes":
        if val.startsWith("["):
          result.includes = parseFlowList(val)
      of "features":
        if val.startsWith("["):
          result.features = parseFlowList(val)
      of "negative":
        discard
      else:
        discard
      continue
    if line.startsWith("- "):
      let v = line[2 ..< line.len].strip()
      case key
      of "flags": result.flags.add(v)
      of "includes": result.includes.add(v)
      of "features": result.features.add(v)
      continue
    if key == "negative" and ':' in line:
      let idx = line.find(':')
      let sub = line[0 ..< idx].strip()
      let val = line[idx + 1 ..< line.len].strip()
      case sub
      of "phase": result.negativePhase = val
      of "type": result.negativeType = val

proc errorTypeName(uncaught: string): string =
  ## `TypeError: msg` -> `TypeError`; plain messages -> "". Uncaught
  ## reports may carry leading source-context lines (path:ln, source,
  ## caret) before the `Name: msg` line, so scan line by line.
  const names = ["Error", "TypeError", "RangeError", "SyntaxError",
    "ReferenceError", "EvalError", "URIError", "AggregateError",
    "Test262Error", "InternalError"]
  for line in uncaught.splitLines():
    let idx = line.find(": ")
    if idx > 0 and line[0 ..< idx] in names:
      return line[0 ..< idx]
  ""

proc readHarness(root, name: string): tuple[ok: bool, text: string] =
  let p = root / "harness" / name
  if not fileExists(p):
    return (false, "")
  (true, readFile(p))

proc assembleProgram(root: string, meta: Test262Meta,
    source: string): tuple[ok: bool, code: string, why: string] =
  ## Concatenate strict directive (onlyStrict), `$262` stub, harness
  ## (`assert.js`, `sta.js`, async `doneprintHandle.js`, then the
  ## declared includes in order) and the test source.
  var parts: seq[string] = @[]
  if "onlyStrict" in meta.flags:
    parts.add("\"use strict\";\n")
  parts.add(hostStub)
  if "raw" notin meta.flags:
    for name in ["assert.js", "sta.js"]:
      let (ok, text) = readHarness(root, name)
      if not ok:
        return (false, "", "missing harness file: " & name)
      parts.add(text)
    if "async" in meta.flags:
      let (ok, text) = readHarness(root, "doneprintHandle.js")
      if not ok:
        return (false, "", "missing harness file: doneprintHandle.js")
      parts.add(text)
    for inc in meta.includes:
      let (ok, text) = readHarness(root, inc)
      if not ok:
        return (false, "", "missing include: " & inc)
      parts.add(text)
  parts.add(source)
  (true, parts.join("\n"), "")

proc runOne*(root, relPath: string, mode: string,
    denyFeatures: seq[string]): Test262Result =
  ## Run one test file (path relative to the suite root). `mode` is
  ## "run" (full verdict) or "parse" (parse-phase verdict only).
  result.path = relPath.replace('\\', '/')
  let full = root / relPath
  let base = relPath.extractFilename()
  if "_FIXTURE" in base:
    result.verdict = "skip"
    result.category = "fixture"
    return
  if not fileExists(full):
    result.verdict = "fail"
    result.category = "missing-file"
    result.msg = "no such test file: " & relPath
    return
  let source = readFile(full)
  let meta = parseMeta(source)
  result.features = meta.features
  result.flags = meta.flags
  if "module" in meta.flags:
    result.verdict = "skip"
    result.category = "skip-module"
    return
  for f in meta.features:
    if f in denyFeatures:
      result.verdict = "skip"
      result.category = "skip-feature:" & f
      return
  let (okAsm, code, why) = assembleProgram(root, meta, source)
  if not okAsm:
    result.verdict = "skip"
    result.category = "skip-harness"
    result.msg = why
    return

  let isNegative = meta.negativePhase.len > 0
  let expectType = meta.negativeType

  if mode == "parse":
    # Parse-only: no execution, so runtime hangs (e.g. loops over
    # truthy-"" conditions) cannot stall the sweep. Wires/codegen
    # rejections are not detected in this mode.
    if isNegative and meta.negativePhase != "parse":
      result.verdict = "skip"
      result.category = "skip-negative-runtime"
      return
    var pMsg = ""
    var pFailed = false
    try:
      discard parseJavaScript(code, relPath)
    except JsParseError as e:
      pFailed = true
      pMsg = e.msg
    except Defect as e:
      pFailed = true
      pMsg = "Defect: " & e.msg
    except CatchableError as e:
      pFailed = true
      pMsg = e.msg
    if pFailed:
      if isNegative:
        result.verdict = "pass"
        result.category = "pass-expected-parse-error"
      else:
        result.verdict = "fail"
        result.category = "unexpected-parse-error"
        result.msg = pMsg
    elif isNegative:
      result.verdict = "fail"
      result.category = "negative-not-thrown"
      result.msg = "expected parse error, program parsed"
    else:
      result.verdict = "pass"
      result.category = "pass-parses"
    return

  var parseFailed = false
  var parseMsg = ""
  var uncaught = ""
  var exitCode = 0
  var printed = ""
  try:
    let res = runJavaScript(code, sourceURL = relPath)
    uncaught = res.uncaught
    exitCode = res.exitCode
    printed = res.printed
  except JsParseError as e:
    parseFailed = true
    parseMsg = e.msg
  except Defect as e:
    # Engine defects (overflow etc.) must not kill the sweep; the
    # run is simply a runtime failure for this test.
    uncaught = "Defect: " & e.msg
  except CatchableError as e:
    # Host-level peaks (e.g. CarneError wrapping) classify by text.
    if "SyntaxError" in e.msg or "parse" in e.msg.toLowerAscii():
      parseFailed = true
      parseMsg = e.msg
    else:
      uncaught = e.msg

  # run mode
  if isNegative and meta.negativePhase == "parse":
    if parseFailed and (expectType == "" or expectType == "SyntaxError"):
      result.verdict = "pass"
      result.category = "pass-expected-parse-error"
    elif parseFailed:
      result.verdict = "fail"
      result.category = "negative-wrong-type"
      result.msg = "parse error '" & parseMsg & "', expected " & expectType
    else:
      result.verdict = "fail"
      result.category = "negative-not-thrown"
      result.msg = "expected parse " & expectType & ", none thrown"
    return

  if parseFailed:
    result.verdict = "fail"
    result.category = "unexpected-parse-error"
    result.msg = parseMsg
    return

  if deferredHostMsg in uncaught:
    result.verdict = "skip"
    result.category = "skip-host"
    result.msg = uncaught
    return

  if exitCode != 0 and uncaught.len == 0:
    uncaught = "exit code " & $exitCode

  if "async" in meta.flags:
    # Async completion protocol via the harness $DONE print
    # markers in captured console output: failure marker fails,
    # completion marker passes (negatives: completion means the
    # expected throw never happened), and no marker with no
    # uncaught means $DONE was never called.
    if asyncFailureMsg in printed:
      result.verdict = "fail"
      result.category = "runtime-error"
      for line in printed.splitLines():
        if asyncFailureMsg in line:
          result.msg = line
          break
      return
    if asyncCompleteMsg in printed:
      if isNegative:
        result.verdict = "fail"
        result.category = "negative-not-thrown"
        result.msg = "async test completed without throwing"
      else:
        result.verdict = "pass"
        result.category = "pass"
      return
    if uncaught.len == 0 and not isNegative:
      result.verdict = "fail"
      result.category = "async-not-completed"
      result.msg = "$DONE never called"
      return

  if isNegative:
    # runtime (or resolution, treated as runtime here) negatives
    let got = errorTypeName(uncaught)
    if uncaught.len == 0:
      result.verdict = "fail"
      result.category = "negative-not-thrown"
      result.msg = "expected " & expectType & ", completed normally"
    elif expectType == "" or got == expectType:
      result.verdict = "pass"
      result.category = "pass-expected-throw"
    else:
      result.verdict = "fail"
      result.category = "negative-wrong-type"
      result.msg = "expected " & expectType & ", got: " & uncaught
    return

  if uncaught.len == 0:
    result.verdict = "pass"
    result.category = "pass"
  else:
    result.verdict = "fail"
    result.category = "runtime-error"
    result.msg = uncaught

var workerCounter = 0

proc resultFromJson(node: JsonNode): Test262Result =
  result.path = node["path"].getStr()
  result.verdict = node["verdict"].getStr()
  result.category = node["category"].getStr()
  result.msg = node["msg"].getStr()
  for f in node["flags"].getElems():
    result.flags.add(f.getStr())
  for f in node["features"].getElems():
    result.features.add(f.getStr())

proc runOneIsolated*(root, relPath, mode: string,
    denyFeatures: seq[string], timeoutMs = 10_000): Test262Result =
  ## Run one test in a worker subprocess (this binary with
  ## `--worker`), so engine hangs/crashes on pathological tests
  ## (e.g. loops over truthy-`""` conditions) classify as
  ## `timeout`/`worker-crash` instead of killing the sweep.
  result.path = relPath.replace('\\', '/')
  inc workerCounter
  let tmp = getTempDir() / ("t262_worker_" &
    $getCurrentProcessId() & "_" & $workerCounter & ".json")
  if fileExists(tmp):
    removeFile(tmp)
  var args = @["--worker", relPath, "--worker-out", tmp,
    "--root", root, "--mode", mode]
  for f in denyFeatures:
    args.add "--deny-feature"
    args.add f
  let p = startProcess(getAppFilename(), args = args,
    options = {poParentStreams})
  let code = waitForExit(p, timeoutMs)
  if code == -1:
    kill(p)
    discard waitForExit(p)
    close(p)
    result.verdict = "fail"
    result.category = "timeout"
    result.msg = "exceeded " & $timeoutMs & " ms"
    return
  close(p)
  if fileExists(tmp):
    try:
      let node = parseJson(readFile(tmp))
      removeFile(tmp)
      return resultFromJson(node)
    except CatchableError:
      discard
  result.verdict = "fail"
  result.category = "worker-crash"
  result.msg = "worker exit code " & $code & ", no verdict file"

proc collectTests*(root: string, prefixes: seq[string]): seq[string] =
  ## Resolve prefixes (under `test/`, or a single file) to sorted
  ## suite-relative `.js` paths.
  var outp: seq[string] = @[]
  for p in prefixes:
    let rel = p.replace('\\', '/').strip(chars = {'/'})
    let full = root / rel
    if fileExists(full) and rel.endsWith(".js"):
      outp.add(rel)
    elif dirExists(full):
      for f in walkDirRec(full):
        if f.endsWith(".js"):
          outp.add(relativePath(f, root).replace('\\', '/'))
    elif fileExists(root / "test" / rel):
      outp.add("test/" & rel)
    elif dirExists(root / "test" / rel):
      for f in walkDirRec(root / "test" / rel):
        if f.endsWith(".js"):
          outp.add(relativePath(f, root).replace('\\', '/'))
  outp.sort()
  outp

proc runSuites*(root: string, prefixes: seq[string], mode = "run",
    denyFeatures: seq[string] = @[],
    maxTests = 0, progressEvery = 0, isolate = false,
    timeoutMs = 10_000): tuple[results: seq[Test262Result],
    counts: Table[string, int]] =
  ## Run every collected test and tally verdicts by category.
  ## `progressEvery > 0` prints the test about to run to stderr
  ## (flushed) every N tests, so an engine crash mid-sweep still
  ## identifies the offending file.
  var deny = @builtinDenyFeatures
  for f in denyFeatures:
    if f notin deny:
      deny.add(f)
  let files = collectTests(root, prefixes)
  var idx = 0
  for rel in files:
    if maxTests > 0 and result.results.len >= maxTests:
      break
    if progressEvery > 0 and idx mod progressEvery == 0:
      stderr.writeLine("[" & $idx & "/" & $files.len & "] " & rel)
      flushFile(stderr)
    inc idx
    let r = if isolate:
      runOneIsolated(root, rel, mode, deny, timeoutMs)
    else:
      runOne(root, rel, mode, deny)
    result.results.add(r)
    result.counts[r.category] = result.counts.getOrDefault(r.category, 0) + 1

proc resultsToJson*(results: seq[Test262Result]): JsonNode =
  result = newJArray()
  for r in results:
    result.add(%*{
      "path": r.path,
      "verdict": r.verdict,
      "category": r.category,
      "msg": r.msg,
      "flags": r.flags,
      "features": r.features,
    })

when isMainModule:
  # `clue test` discovers every tests/t*.nim and executes it with
  # no arguments; this file is a tool, not a suite, so a bare
  # invocation must not sweep the corpus (in-process, exit 1 on
  # any expected failure). Sweeps always pass explicit args.
  if commandLineParams().len == 0:
    echo "test262_runner: no arguments; pass --mode and test dirs to sweep"
    quit(0)
  var root = defaultRoot()
  var mode = "run"
  var maxTests = 0
  var deny: seq[string] = @[]
  var jsonOut = ""
  var onlyCategory = ""
  var progressEvery = 0
  var isolated = false
  var passList = false
  var timeoutMs = 10_000
  var workerPath = ""
  var workerOut = ""
  var prefixes: seq[string] = @[]
  # Manual scan: accepts both `--opt=value` and `--opt value`.
  let argv = commandLineParams()
  var i = 0
  while i < argv.len:
    let arg = argv[i]
    inc i
    if arg == "--isolated":
      isolated = true
      continue
    if arg == "--pass-list":
      passList = true
      continue
    if not arg.startsWith("--"):
      prefixes.add(arg)
      continue
    var key = arg[2 ..< arg.len]
    var value = ""
    let eq = key.find('=')
    if eq >= 0:
      value = key[eq + 1 ..< key.len]
      key = key[0 ..< eq]
    elif i < argv.len:
      value = argv[i]
      inc i
    case key
    of "root": root = value
    of "mode": mode = value
    of "max": maxTests = parseInt(value)
    of "deny-feature": deny.add(value)
    of "json": jsonOut = value
    of "category": onlyCategory = value
    of "progress": progressEvery = parseInt(value)
    of "timeout-ms": timeoutMs = parseInt(value)
    of "worker": workerPath = value
    of "worker-out": workerOut = value
    else:
      stderr.writeLine("unknown option: --" & key)
      quit(2)
  if workerPath.len > 0:
    # Worker subprocess: run exactly one test, write its verdict as
    # JSON, exit. Used by --isolated sweeps in runOneIsolated.
    var denyAll = @builtinDenyFeatures
    for f in deny:
      if f notin denyAll:
        denyAll.add(f)
    let r = runOne(root, workerPath, mode, denyAll)
    writeFile(workerOut, resultsToJson(@[r])[0].pretty() & "\n")
    quit(0)
  if prefixes.len == 0:
    prefixes = @["test/language"]
  let (results, counts) = runSuites(root, prefixes, mode, deny, maxTests,
    progressEvery, isolated, timeoutMs)
  var npass, nfail, nskip = 0
  var cats: seq[string] = @[]
  for c in counts.keys:
    cats.add(c)
  cats.sort()
  echo "root: ", root, "  mode: ", mode, "  tests: ", results.len
  for r in results:
    case r.verdict
    of "pass": inc npass
    of "fail": inc nfail
    else: inc nskip
    if onlyCategory.len > 0 and r.category != onlyCategory and
        r.verdict == "pass":
      continue
    if r.verdict != "pass" and (onlyCategory.len == 0 or
        r.category == onlyCategory):
      echo "FAIL ", r.path, " [", r.category, "] ",
        (if r.msg.len > 160: r.msg[0 ..< 160] else: r.msg)
  if passList:
    for r in results:
      if r.verdict == "pass":
        echo r.path
  echo "pass=", npass, " fail=", nfail, " skip=", nskip
  for c in cats:
    echo "  ", c, ": ", counts[c]
  if jsonOut.len > 0:
    writeFile(jsonOut, resultsToJson(results).pretty() & "\n")
    echo "json: ", jsonOut
  quit(if nfail == 0: 0 else: 1)
