# Native std/terminal provider for the vanjit JS engine.
#
# Terminal styling, size, raw output, interactive reads and CLI arg
# parsing. Member bodies mirror `src/carne/std/terminal.nim` (the
# JSC version) through the native bridge. Colors honor the same CLI
# --isatty override (`bridge.colorTtyOverride`, set by carne.nim for
# both engines); reads block like os.exec (sync engine).

import std/[options, strutils, tables, terminal]

import vanjit/abi/value
import vanjit/abi/instr
import vanjit/frontend/symbols
import vanjit/ffi/client

from ../bridge import colorTtyOverride
import ./nativebridge

const ansiReset = "\e[0m"

proc colorsOn(): bool =
  ## Colors only reach a live terminal, unless the CLI --isatty flag
  ## says otherwise: the override wins, else stdout must be a TTY.
  ## No env vars involved: color control lives at the CLI level.
  if colorTtyOverride.isSome:
    return colorTtyOverride.get
  isatty(stdout)

proc paint(code, text: string): string =
  ## Wraps text in one SGR code, or returns it untouched when colors
  ## are off. One reset at the end (no nesting support: callers pass
  ## plain text, like every other styler in this ecosystem).
  if colorsOn():
    "\e[" & code & "m" & text & ansiReset
  else:
    text

proc stripAnsiCodes(s: string): string =
  ## Drops CSI sequences (ESC [ params intermediates final). Covers
  ## everything this module emits (SGR) plus cursor/screen codes from
  ## elsewhere. A bare ESC not followed by `[` is kept verbatim.
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '\e' and i + 1 < s.len and s[i + 1] == '[':
      i += 2
      while i < s.len and s[i] notin {'@' .. '~'}:
        inc i
      if i < s.len:
        inc i
    else:
      result.add(s[i])
      inc i

type
  ParsedArgs = object
    ## parseArgs working state: values in first-set order, positionals
    ## in arrival order.
    vals: OrderedTable[string, HostValue]
    pos: seq[string]

proc aliasesOf(groups: Table[string, seq[string]];
    name: string): seq[string] =
  ## The full alias set for name (itself when unaliased).
  if groups.hasKey(name):
    groups[name]
  else:
    @[name]

proc setArg(dst: var ParsedArgs; groups: Table[string, seq[string]];
    key: string; val: HostValue) =
  ## Sets key and every alias to val (last write wins everywhere).
  for name in aliasesOf(groups, key):
    dst.vals[name] = val

proc setArgAbsent(dst: var ParsedArgs; groups: Table[string, seq[string]];
    key: string; val: HostValue) =
  ## setArg only for names with no value yet (positionals lose to
  ## explicit flags, defaults lose to everything).
  for name in aliasesOf(groups, key):
    if not dst.vals.hasKey(name):
      dst.vals[name] = val

proc readStrSeq(opts: HostValue, key, fname: string): seq[string] =
  ## Reads opts[key] as an array of strings. Absent (or undefined)
  ## means empty; anything else raises with the full message.
  result = @[]
  if opts.kind != hvObject or key notin opts.objVal:
    return
  let v = opts.objVal[key]
  if v.kind == hvUndefined:
    return
  if v.kind != hvArray:
    raise newException(CatchableError, fname & ": \"" & key &
      "\" must be an array of strings")
  for item in v.arrVal:
    if item.kind != hvString:
      raise newException(CatchableError, fname & ": \"" & key &
        "\" must be an array of strings")
    result.add(item.strVal)

proc readAliases(opts: HostValue, fname: string):
    Table[string, seq[string]] =
  ## Reads opts.alias as {name: string | string[]} into connected
  ## alias groups (transitive: {a: "b"} plus {b: "c"} links a, b and c).
  result = initTable[string, seq[string]]()
  if opts.kind != hvObject or "alias" notin opts.objVal:
    return
  let v = opts.objVal["alias"]
  if v.kind == hvUndefined:
    return
  if v.kind != hvObject:
    raise newException(CatchableError,
      fname & ": \"alias\" must be an object")
  var pairs: seq[(string, string)] = @[]
  for name, av in v.objVal.pairs:
    case av.kind
    of hvString:
      pairs.add((name, av.strVal))
    of hvArray:
      for item in av.arrVal:
        if item.kind != hvString:
          raise newException(CatchableError,
            fname & ": \"alias\" values must be strings")
        pairs.add((name, item.strVal))
    of hvUndefined:
      discard
    else:
      raise newException(CatchableError,
        fname & ": \"alias\" values must be strings")
  var compOf = initTable[string, int]()
  var comps: seq[seq[string]] = @[]
  proc find(m: var Table[string, int]; x: string): int =
    if not m.hasKey(x):
      m[x] = m.len
    m[x]
  for (a, b) in pairs:
    let ca = find(compOf, a)
    let cb = find(compOf, b)
    if ca != cb:
      for k, c in compOf.mpairs:
        if c == cb:
          c = ca
  for k, c in compOf.pairs:
    while comps.len <= c:
      comps.add(@[])
    comps[c].add(k)
  for members in comps:
    for m in members:
      result[m] = members

proc isFlagToken(s: string): bool =
  ## True when s must not be swallowed as an option value: starts with
  ## `-`, except the lone `-` (stdin convention, a value like any).
  s.len > 1 and s[0] == '-' and s != "-"

proc parseArgv(args: seq[string]; boolOpts, strOpts: seq[string];
    groups: Table[string, seq[string]]): ParsedArgs =
  ## The actual scan. Values are never coerced: everything stays a
  ## string or a boolean (a deliberate split from minimist, whose
  ## numeric guessing surprises; callers convert explicitly). `--key`
  ## and single `-k` consume the next token as their value unless it
  ## looks like a flag (declared strings take "" then, anything else
  ## reads true); combined shorts (`-abc`) never reach past their own
  ## token. Known booleans never consume: `--flag value` reads the
  ## flag true and parks value as positional.
  result = ParsedArgs(vals: initOrderedTable[string, HostValue](), pos: @[])
  var i = 0
  var onlyPos = false
  while i < args.len:
    let a = args[i]
    if onlyPos:
      result.pos.add(a)
    elif a == "--":
      onlyPos = true
    elif a.len > 2 and a[0] == '-' and a[1] == '-':
      let rest = a[2 .. ^1]
      let eq = rest.find('=')
      if eq >= 0:
        let key = rest[0 ..< eq]
        if key == "":
          result.pos.add(a)
        else:
          setArg(result, groups, key, hvString(rest[eq + 1 .. ^1]))
      elif rest.len > 3 and rest[0 .. 2] == "no-" and
          rest[3 .. ^1] notin strOpts:
        # `--no-cache` reads false, unless the key is a declared
        # string (then it is just an oddly named option).
        setArg(result, groups, rest[3 .. ^1], hvBool(false))
      elif rest in boolOpts:
        setArg(result, groups, rest, hvBool(true))
      elif i + 1 < args.len and not isFlagToken(args[i + 1]):
        setArg(result, groups, rest, hvString(args[i + 1]))
        inc i
      elif rest in strOpts:
        setArg(result, groups, rest, hvString(""))
      else:
        setArg(result, groups, rest, hvBool(true))
    elif a.len > 1 and a[0] == '-' and a != "-" and
        not (a[1] in {'0' .. '9'}):
      # A lone `-5` is a positional, not flag "5".
      if a.len == 2:
        let ch = $a[1]
        if ch in boolOpts:
          setArg(result, groups, ch, hvBool(true))
        elif i + 1 < args.len and not isFlagToken(args[i + 1]):
          setArg(result, groups, ch, hvString(args[i + 1]))
          inc i
        elif ch in strOpts:
          setArg(result, groups, ch, hvString(""))
        else:
          setArg(result, groups, ch, hvBool(true))
      else:
        let rest = a[1 .. ^1]
        let eq = rest.find('=')
        if eq >= 0:
          setArg(result, groups, rest[0 ..< eq],
            hvString(rest[eq + 1 .. ^1]))
        else:
          var j = 0
          while j < rest.len:
            let ch = $rest[j]
            if ch in strOpts:
              if j < rest.len - 1:
                setArg(result, groups, ch,
                  hvString(rest[j + 1 .. ^1]))
              else:
                var val = ""
                if i + 1 < args.len and not isFlagToken(args[i + 1]):
                  val = args[i + 1]
                  inc i
                setArg(result, groups, ch, hvString(val))
              break
            else:
              setArg(result, groups, ch, hvBool(true))
              inc j
    else:
      result.pos.add(a)
    inc i

init proc(module: Module) =
  exportObject:

    module.registerFn green(text: string):
      ## terminal.green(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("32", text))

    module.registerFn red(text: string):
      ## terminal.red(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("31", text))

    module.registerFn yellow(text: string):
      ## terminal.yellow(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("33", text))

    module.registerFn blue(text: string):
      ## terminal.blue(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("34", text))

    module.registerFn magenta(text: string):
      ## terminal.magenta(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("35", text))

    module.registerFn cyan(text: string):
      ## terminal.cyan(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("36", text))

    module.registerFn gray(text: string):
      ## terminal.gray(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("90", text))

    module.registerFn bold(text: string):
      ## terminal.bold(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("1", text))

    module.registerFn dim(text: string):
      ## terminal.dim(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("2", text))

    module.registerFn underline(text: string):
      ## terminal.underline(text) -> styled string (plain when colors are off)
      toJS(ctx, paint("4", text))

    module.registerFn colorEnabled():
      ## terminal.colorEnabled() -> whether styling emits ANSI codes
      ## (true under CLI --isatty:true, false under --isatty:false,
      ## else true only when stdout is a TTY)
      toJS(ctx, colorsOn())

    module.registerFn stripAnsi(text: string):
      ## terminal.stripAnsi(text) -> text without CSI escape sequences
      toJS(ctx, stripAnsiCodes(text))

    module.registerFn write(text: string):
      ## terminal.write(text) -> undefined (stdout, no trailing newline)
      stdout.write(text)
      flushFile(stdout)
      undefinedValue()

    module.registerFn isTTY():
      ## terminal.isTTY() -> whether stdout is a terminal
      toJS(ctx, isatty(stdout))

    module.registerFn columns():
      ## terminal.columns() -> terminal width (80 when unknown)
      let w = terminalWidth()
      toJS(ctx, int64(if w > 0: w else: 80))

    module.registerFn rows():
      ## terminal.rows() -> terminal height (24 when unknown)
      let h = terminalHeight()
      toJS(ctx, int64(if h > 0: h else: 24))

    module.registerFn readLine(prompt ?: string):
      ## terminal.readLine([prompt]) -> line | null (null on EOF,
      ## blocks the loop like os.exec)
      if prompt.len > 0:
        stdout.write(prompt)
        flushFile(stdout)
      var line = ""
      try:
        line = stdin.readLine()
      except EOFError:
        return nullValue()
      except IOError as e:
        return throwError(ctx, "readLine: " & e.msg, exception)
      toJS(ctx, line)

    module.registerFn readPassword(prompt ?: string):
      ## terminal.readPassword([prompt]) -> password | null (no echo,
      ## null on EOF, blocks the loop like os.exec)
      try:
        toJS(ctx, readPasswordFromStdin(prompt))
      except EOFError:
        return nullValue()
      except IOError as e:
        return throwError(ctx, "readPassword: " & e.msg, exception)

    module.registerFn parseArgs(argv ?: HostValue, opts ?: HostValue):
      ## terminal.parseArgs([argv][, opts]) -> {_: [...], ...}
      ## argv defaults to the script's own args (past `carne script.js`).
      ## opts takes {boolean?, string?, alias?, default?, positional?}.
      ## Values never coerce: strings stay strings (no minimist-style
      ## numeric guessing), flags are booleans, repeats last-win.
      try:
        var argList: seq[string] = @[]
        # The vanjit parser conflates `undefined` with `null` (nil),
        # so explicit null reads as omitted here (JSC distinguishes).
        if argv.kind in {hvUndefined, hvNull}:
          let p = module.ctx.process
          let a = if p != nil: p.argv else: @[]
          if a.len > 2:
            argList = a[2 .. ^1]
        elif argv.kind == hvArray:
          for item in argv.arrVal:
            if item.kind != hvString:
              raise newException(CatchableError,
                "type mismatch parameter: `argv`. Got `" &
                hostTypeName(item) & "`, expected `array`")
            argList.add(item.strVal)
        else:
          raise newException(CatchableError,
            "type mismatch parameter: `argv`. Got `" &
            hostTypeName(argv) & "`, expected `array`")
        var optObj = hvUndefined()
        if opts.kind notin {hvUndefined, hvNull}:
          if opts.kind != hvObject:
            raise newException(CatchableError,
              "type mismatch parameter: `opts`. Got `" &
              hostTypeName(opts) & "`, expected `object`")
          optObj = opts
        let boolOpts = readStrSeq(optObj, "boolean", "parseArgs")
        let strOpts = readStrSeq(optObj, "string", "parseArgs")
        let posNames = readStrSeq(optObj, "positional", "parseArgs")
        let groups = readAliases(optObj, "parseArgs")
        var parsed = parseArgv(argList, boolOpts, strOpts, groups)
        # Defaults lose to everything arrived so far.
        if optObj.kind == hvObject and "default" in optObj.objVal:
          let d = optObj.objVal["default"]
          if d.kind == hvUndefined:
            discard
          elif d.kind != hvObject:
            raise newException(CatchableError,
              "parseArgs: \"default\" must be an object")
          else:
            for k, v in d.objVal.pairs:
              if v.kind notin {hvString, hvBool, hvInt, hvFloat}:
                raise newException(CatchableError,
                  "parseArgs: default \"" & k &
                  "\" must be a string, boolean or number")
              setArgAbsent(parsed, groups, k, v)
        # Positional names lose to explicit flags, beat defaults.
        for idx, name in posNames:
          if idx < parsed.pos.len:
            setArgAbsent(parsed, groups, name,
              hvString(parsed.pos[idx]))
        # Unused boolean declarations still read false (minimist parity:
        # a known flag that never appears is false, not absent).
        for name in boolOpts:
          setArgAbsent(parsed, groups, name, hvBool(false))
        var obj = initOrderedTable[string, HostValue]()
        for k, v in parsed.vals.pairs:
          obj[k] = v
        var posVals: seq[HostValue] = @[]
        for p in parsed.pos:
          posVals.add(hvString(p))
        obj["_"] = hvArray(posVals)
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        return throwError(ctx, e.msg, exception,
          if e.msg.startsWith("type mismatch"): "TypeError" else: "Error")
