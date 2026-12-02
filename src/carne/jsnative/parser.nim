# Carne native JS: JS-subset parser emitting VanCode AST.
#
# Handler logic ported from sweetsyntax `languages/js.nim` (LGPL-3.0,
# OpenPeeps): declarator, function, return, conditional, loop, do_loop,
# for_loop, class/block shapes adapted from `GenericParser` + sweet-AST
# to the local `Parser` + VanCode AST. sweetsyntax is not used as a
# library here; this file is the vendored, adapted home for JS parsing.
# Error context format mirrors sweetsyntax `sweetlexer.getContext`
# (capped snippet + `^` caret + `Error (ln:col) msg`, attached at the
# `runNativeCodeEx` boundary so `JsParseError.msg` stays clean).
#
# Supported (sync only, no modules):
# - `let|const|var x = expr [, ...]`, `function f(a, b) { ... }`,
#   `return expr?;`, `break`, `continue`, `do s while (c);`
# - `if (c) s [else s]`, `while (c) s`, `for (init; cond; upd) s`,
#   `for (x of arr)` / `for await (x of arr)`, `for (k in obj)`,
#   `switch (d)` (fallthrough, stacked cases, mid-switch default),
#   `{ stmts }`
# - arrows: `x => e`, `(a, b) => e`, `(a, b) => { ... }`, IIFE
#   `(() => e)()`; statement `let f = (...) => ...` and
#   `let f = function ...` become named procs
# - template literals `` `a${b}c` `` (nested supported, no tagged templates)
# - `cond ? a : b`, `a ?? b`, `a?.b` / `a?.[i]` / `f?.(args)`
# - expressions: full JS precedence (`=`, `?:`, `||`, `??`, `&&`, `|`,
#   `^`, `&`, `== != === !==`, `< <= > >=`, `<< >> >>>`, `+ -`, `* / %`,
#   `**`), assignment/compound forms, unary `- + ! ~ typeof`,
#   calls, `a.b`, `a[i]`, paren-group comma sequences (via `seq2`)
# - `Array.push(v[, ...])` / `Array.pop()`, `slice`, `concat`, `join`,
#   `indexOf` / `lastIndexOf` / `includes`, `reverse`, `shift`,
#   `unshift`, `at`, `fill`, `splice`, default `sort` (desugared to
#   `arr*` host calls; callbacks rejected, comparators unsupported)
# - `String` methods: `charAt`, `charCodeAt`, `slice`, `substring`,
#   `substr`, `split`, `toUpperCase`, `toLowerCase`, `trim` (+Start/End,
#   Left/Right aliases), `startsWith`, `endsWith`, `includes`,
#   `indexOf`, `lastIndexOf`, `repeat`, `padStart`, `padEnd`,
#   `replace` (string pattern, literal), `at`, `concat`, `toString`
#   (all rune-based, matching `s[i]` indexing). `slice` / `indexOf` /
#   `lastIndexOf` / `includes` / `at` / `concat` dispatch on the
#   runtime receiver type, so they work on arrays and strings alike.
# - `Object.assign`, `void e` (yields undefined), `delete o.k` /
#   `delete o[k]` (nil holes for arrays), `new F(...)` as a plain call,
#   labels on loops with `break`/`continue <label>` (flag-desugared;
#   labels on other statements stay unsupported)
# - int fast path with dynamic fallback: both sides statically numeric
#   stays on int/float opcodes; anything statically-`any` (params,
#   calls, subscripts) routes through `jsAdd/jsSub/jsMul/jsMod/jsEq/
#   jsNe/jsLt/jsLe/jsGt/jsGe` host procs (vancode substitutes the int
#   family for `any` and miscompiles floats otherwise)
# - literals: ints (decimal, `0x`/`0b`/`0o`, separators, legacy sloppy
#   octal), floats incl. exponents, "str", 'str', true/false, null,
#   undefined (-> nil). No BigInt literals (clear error).
# - comments `//` and `/* */`, semicolons optional (newline-tolerant;
#   ASI hazards like `)\\n(` split into two statements instead of
#   continuing the call — standard style unaffected)
#
# Explicitly rejected with a clear error (JSC fallback: drop `--native`):
# classes, `try/catch/finally`, `throw`, `import/export`,
# `this`/`super`, generators/`yield`, `await`, `instanceof`,
# object spread and methods (other than the supported prototype list),
# tagged templates, regex literals (a `/` starts division).
# First-class proc values (callbacks as arguments, methods, `a?.b()`
# optional method calls) are unsupported: indirect calls do not
# round-trip through the VM yet.
# Known desugar caveats (documented in plans/js-native-vancode.md):
# arrows do not close over locals, `??`/`?.` evaluate a side-effectful
# LHS twice, member compound assignment evaluates the receiver twice,
# `??` may not mix with `&&`/`||` in real JS (accepted here),
# `for await` desugars to sync, regex literals lex as division.

import std/[strutils, tables, unicode]
import pkg/vancode/interpreter/ast

type
  JsParseError* = object of ValueError
    ln*, col*: int

  TokKind = enum
    tkEof, tkIdent, tkInt, tkFloat, tkString, tkTemplate, tkBool, tkNull, tkUndef,
    tkLet, tkConst, tkVar, tkFunction, tkReturn, tkIf, tkElse,
    tkWhile, tkDo, tkFor, tkBreak, tkContinue, tkTypeof,
    tkIn, tkOf, tkInstanceof,
    tkSwitch, tkCase, tkDefault, tkTry, tkCatch, tkFinally,
    tkClass, tkExtends, tkThrow, tkImport, tkExport, tkNew,
    tkThis, tkSuper, tkDebugger, tkWith, tkPunct, tkOp

  Tok = object
    kind: TokKind
    s: string
    i: int64
    f: float64
    b: bool
    ln, col: int

  JsTy = enum
    ## Parser-side static-type lattice for int-fast-path gating.
    ## `jtUnknown` is statically-`any` (params, calls, subscripts):
    ## operators on it force explicit host dispatch, because vancode's
    ## `any` substitution emits the int family and miscompiles floats.
    jtUnknown
    jtInt
    jtFloat
    jtString
    jtBool
    jtArray
      ## Statically an array value (literal or array-preserving flow).
      ## Used for loop length-hoisting (length stability reasoning).

  Parser = object
    src: string
    pos: int
    ln, col: int
    ahead: seq[Tok]
      ## Token lookahead buffer (supports peekAt for arrow detection).
      ## Sliced (never mutated in place) so save/restore copies stay
      ## independent for backtracking.
    hoists: seq[Node]
      ## Gensym arrow procs pending flush at the current statement list.
    bareArrows: Table[string, tuple[ln, col: int]]
      ## Gensym arrow idents produced as values but not yet consumed by
      ## an immediate call; any survivor at statement end is an error
      ## (first-class proc values cannot round-trip through the VM yet).
    tmpSeq: int
      ## Counter for hygienic `__baseN` temporaries.
    loopDepth: int
      ## Lexical loop nesting (for/while/do). Reset to 0 inside function
      ## and arrow bodies (their `continue` never targets an outer loop).
      ## Used by switch desugaring: a bare `continue` in a switch body
      ## with no enclosing loop is a compile error, like JS.
    labels: seq[tuple[name: string, isLoop: bool, ln, col: int]]
      ## Labels in scope for `break`/`continue <label>` (innermost last).
      ## Only labels on loops are supported as targets (block/switch
      ## labels raise at the break/continue site). Saved/restored around
      ## function and arrow bodies: labels never cross functions.
    loopUpdates: Table[pointer, Node]
      ## Update statements of desugared loops (C-style `for` update,
      ## for-of/in index increment), keyed by the desugared `nkWhile`
      ## node. Used by the label transform so generated `continue`s run
      ## the update. Entries live as long as the AST (single parse).
    tyEnv: Table[string, JsTy]
      ## Function-scoped static types for int-fast-path gating.
      ## Monotonic: conflicting re-records decay to `jtUnknown`
      ## (gradual reassignment keeps the old static type, which would
      ## miscompile floats through int opcodes). Saved/restored around
      ## function and arrow bodies (params are always `jtUnknown`).

proc lineContext*(src: string, ln, col: int, maxContext = 80): string =
  ## Source window around (`ln`, `col`) with a `^` caret marker.
  ## Mirrors sweetsyntax `getContext`: the error line capped to
  ## `maxContext` chars on each side, `... ` ellipsis when truncated.
  var i = 0
  var curLn = 1
  while i < src.len and curLn < ln:
    if src[i] == '\n': inc curLn
    inc i
  let lineStart = i
  var lineEnd = i
  while lineEnd < src.len and src[lineEnd] notin {'\n', '\r'}: inc lineEnd
  let line = src[lineStart ..< lineEnd]
  let relCol = max(0, col - 1)
  let windowStart = max(0, min(relCol, line.len) - maxContext)
  let windowEnd = min(line.len, min(relCol, line.len) + maxContext)
  var prefix = ""
  var suffix = ""
  if windowStart > 0: prefix = "... "
  if windowEnd < line.len: suffix = " ..."
  let snippet = line[windowStart ..< windowEnd]
  prefix & snippet & suffix & "\n" &
    " ".repeat(prefix.len + (min(relCol, line.len) - windowStart)) & "^"

proc err(t: Tok, msg: string): ref JsParseError =
  result = (ref JsParseError)(msg: msg, ln: t.ln, col: t.col)

proc isSpace(c: char): bool = c in {' ', '\t', '\r', '\n'}
proc isDigit(c: char): bool = c in {'0'..'9'}
proc isIdentStart(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '_', '$'}
proc isIdentChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '$'}

proc skipWsAndComments(p: var Parser) =
  while p.pos < p.src.len:
    let c = p.src[p.pos]
    if c.isSpace():
      if c == '\n':
        inc p.ln
        p.col = 1
      else:
        inc p.col
      inc p.pos
    elif c == '/' and p.pos + 1 < p.src.len and p.src[p.pos+1] == '/':
      while p.pos < p.src.len and p.src[p.pos] != '\n':
        inc p.pos
        inc p.col
    elif c == '/' and p.pos + 1 < p.src.len and p.src[p.pos+1] == '*':
      inc p.pos, 2
      inc p.col, 2
      while p.pos + 1 < p.src.len and not (p.src[p.pos] == '*' and p.src[p.pos+1] == '/'):
        if p.src[p.pos] == '\n':
          inc p.ln
          p.col = 1
        else:
          inc p.col
        inc p.pos
      if p.pos + 1 < p.src.len:
        inc p.pos, 2
        inc p.col, 2
    else:
      break

proc readTemplate(p: var Parser, startLn, startCol: int): Tok =
  ## Scan a template literal starting at the opening backtick (`p.pos`
  ## points at it). Returns `tkTemplate` holding the raw inner source;
  ## `${...}` splitting happens at parse time (`parseTemplateLit`).
  ## Handles `\` escapes, `${}` nesting (with strings/comments inside),
  ## and nested backticks inside `${}`.
  assert p.src[p.pos] == '`'
  inc p.pos
  inc p.col
  var raw = ""
  var depth = 0 # `${}` brace depth (0 = literal text)
  while p.pos < p.src.len:
    let ch = p.src[p.pos]
    if ch == '\\' and p.pos + 1 < p.src.len:
      # keep the escape pair verbatim; cooking happens in parseTemplateLit
      raw.add(ch)
      raw.add(p.src[p.pos+1])
      if p.src[p.pos+1] == '\n':
        inc p.ln
        p.col = 1
      else:
        inc p.col, 2
      inc p.pos, 2
    elif ch == '`' and depth == 0:
      inc p.pos
      inc p.col
      return Tok(kind: tkTemplate, s: raw, ln: startLn, col: startCol)
    elif ch == '$' and p.pos + 1 < p.src.len and p.src[p.pos+1] == '{':
      raw.add("${")
      inc p.pos, 2
      inc p.col, 2
      inc depth
    elif ch == '{' and depth > 0:
      raw.add(ch)
      inc p.pos
      inc p.col
      inc depth
    elif ch == '}' and depth > 0:
      raw.add(ch)
      inc p.pos
      inc p.col
      dec depth
    elif ch == '\'' or ch == '"':
      # strings inside ${} may contain braces/backticks; keep verbatim
      let q = ch
      raw.add(ch)
      inc p.pos
      inc p.col
      while p.pos < p.src.len:
        let c2 = p.src[p.pos]
        raw.add(c2)
        if c2 == '\n':
          inc p.ln
          p.col = 1
        else:
          inc p.col
        inc p.pos
        if c2 == '\\' and p.pos < p.src.len:
          raw.add(p.src[p.pos])
          if p.src[p.pos] == '\n':
            inc p.ln
            p.col = 1
          else:
            inc p.col
          inc p.pos
        elif c2 == q:
          break
    elif ch == '/' and p.pos + 1 < p.src.len and p.src[p.pos+1] == '/' and depth > 0:
      # line comments inside ${} may contain braces; keep to end of line
      while p.pos < p.src.len and p.src[p.pos] != '\n':
        raw.add(p.src[p.pos])
        inc p.pos
        inc p.col
    elif ch == '\n':
      raw.add(ch)
      inc p.ln
      p.col = 1
      inc p.pos
    else:
      raw.add(ch)
      inc p.pos
      inc p.col
  raise (ref JsParseError)(msg: "unterminated template literal",
    ln: startLn, col: startCol)

proc parseRadixInt(digits: string, base: int): int64 =
  ## Integer literal in an explicit radix (wraps on overflow).
  result = 0
  for ch in digits:
    let d =
      if ch in '0'..'9': ord(ch) - ord('0')
      elif ch in 'a'..'f': ord(ch) - ord('a') + 10
      elif ch in 'A'..'F': ord(ch) - ord('A') + 10
      else: raise newException(ValueError, "bad digit in numeric literal")
    if d >= base:
      raise newException(ValueError, "bad digit in numeric literal")
    result = result * base.int64 + d.int64

proc isOctDigit(c: char): bool = c in {'0'..'7'}

proc readTok(p: var Parser): Tok =
  p.skipWsAndComments()
  result = Tok(kind: tkEof, ln: p.ln, col: p.col)
  if p.pos >= p.src.len:
    return
  let startLn = p.ln
  let startCol = p.col
  let c = p.src[p.pos]
  # strings ("...")
  if c in {'"', '\''}:
    let quote = c
    inc p.pos
    inc p.col
    var s = ""
    while p.pos < p.src.len:
      let ch = p.src[p.pos]
      if ch == '\\' and p.pos + 1 < p.src.len:
        let nx = p.src[p.pos+1]
        case nx
        of 'n': s.add('\n')
        of 't': s.add('\t')
        of 'r': s.add('\r')
        of '\\': s.add('\\')
        of '"': s.add('"')
        of '\'': s.add('\'')
        of '0': s.add('\0')
        else:
          s.add(nx)
        inc p.pos, 2
        inc p.col, 2
      elif ch == quote:
        inc p.pos
        inc p.col
        break
      elif ch == '\n':
        break
      else:
        s.add(ch)
        inc p.col
        inc p.pos
    return Tok(kind: tkString, s: s, ln: startLn, col: startCol)
  # template literals (`...${expr}...`): scan raw, split at parse time
  if c == '`':
    return p.readTemplate(startLn, startCol)
  # numbers (decimal, hex/binary/octal, separators, exponents)
  if c.isDigit() or (c == '.' and p.pos + 1 < p.src.len and p.src[p.pos+1].isDigit()):
    # radix prefixes: 0x 0b 0o (also 0X 0B 0O)
    if c == '0' and p.pos + 1 < p.src.len and p.src[p.pos+1] in {'x', 'X', 'b', 'B', 'o', 'O'}:
      let base = case p.src[p.pos+1]
        of 'x', 'X': 16
        of 'b', 'B': 2
        else: 8
      var j = p.pos + 2
      var digits = ""
      while j < p.src.len and (p.src[j] in {'0'..'9', 'a'..'f', 'A'..'F'} or p.src[j] == '_'):
        if p.src[j] != '_':
          digits.add(p.src[j])
        inc j
      if digits.len == 0:
        raise (ref JsParseError)(msg: "bad numeric literal", ln: startLn, col: startCol)
      if j < p.src.len and p.src[j] == 'n':
        raise (ref JsParseError)(msg: "BigInt literals are not yet supported " &
          "in the native engine (run without --native to use JavaScriptCore)",
          ln: startLn, col: startCol)
      try:
        let v = parseRadixInt(digits, base)
        inc p.col, j - p.pos
        p.pos = j
        return Tok(kind: tkInt, i: v, ln: startLn, col: startCol)
      except ValueError:
        raise (ref JsParseError)(msg: "bad numeric literal", ln: startLn, col: startCol)
    var j = p.pos
    var hasDot = false
    while j < p.src.len and (p.src[j].isDigit() or p.src[j] == '.' or p.src[j] == '_'):
      if p.src[j] == '.':
        if hasDot: break
        hasDot = true
      inc j
    # exponent?
    if j < p.src.len and p.src[j] in {'e', 'E'}:
      var k = j + 1
      if k < p.src.len and p.src[k] in {'+', '-'}: inc k
      var digits = 0
      while k < p.src.len and (p.src[k].isDigit() or p.src[k] == '_'):
        inc k
        inc digits
      if digits > 0:
        j = k
        hasDot = true
    if j < p.src.len and p.src[j] == 'n':
      raise (ref JsParseError)(msg: "BigInt literals are not yet supported " &
        "in the native engine (run without --native to use JavaScriptCore)",
        ln: startLn, col: startCol)
    var lex = p.src[p.pos ..< j]
    # numeric separators have no value
    lex = lex.replace("_", "")
    # legacy octal: leading 0 with all-octal digits (sloppy JS)
    if not hasDot and lex.len > 1 and lex[0] == '0':
      var allOct = true
      for ch in lex:
        if not ch.isOctDigit:
          allOct = false
          break
      if allOct:
        try:
          let v = parseRadixInt(lex, 8)
          let width = j - p.pos
          inc p.pos, width
          inc p.col, width
          return Tok(kind: tkInt, i: v, ln: startLn, col: startCol)
        except ValueError:
          discard
    let width = j - p.pos
    inc p.pos, width
    inc p.col, width
    if hasDot:
      try:
        return Tok(kind: tkFloat, f: parseFloat(lex), ln: startLn, col: startCol)
      except ValueError:
        raise (ref JsParseError)(msg: "bad float " & lex, ln: startLn, col: startCol)
    else:
      try:
        return Tok(kind: tkInt, i: parseBiggestInt(lex), ln: startLn, col: startCol)
      except ValueError:
        return Tok(kind: tkFloat, f: parseFloat(lex), ln: startLn, col: startCol)
  # idents / keywords
  if c.isIdentStart():
    var j = p.pos
    while j < p.src.len and p.src[j].isIdentChar(): inc j
    let w = p.src[p.pos ..< j]
    inc p.col, j - p.pos
    p.pos = j
    case w
    of "let": return Tok(kind: tkLet, s: w, ln: startLn, col: startCol)
    of "const": return Tok(kind: tkConst, s: w, ln: startLn, col: startCol)
    of "var": return Tok(kind: tkVar, s: w, ln: startLn, col: startCol)
    of "function": return Tok(kind: tkFunction, s: w, ln: startLn, col: startCol)
    of "return": return Tok(kind: tkReturn, s: w, ln: startLn, col: startCol)
    of "if": return Tok(kind: tkIf, s: w, ln: startLn, col: startCol)
    of "else": return Tok(kind: tkElse, s: w, ln: startLn, col: startCol)
    of "while": return Tok(kind: tkWhile, s: w, ln: startLn, col: startCol)
    of "do": return Tok(kind: tkDo, s: w, ln: startLn, col: startCol)
    of "for": return Tok(kind: tkFor, s: w, ln: startLn, col: startCol)
    of "break": return Tok(kind: tkBreak, s: w, ln: startLn, col: startCol)
    of "continue": return Tok(kind: tkContinue, s: w, ln: startLn, col: startCol)
    of "typeof": return Tok(kind: tkTypeof, s: w, ln: startLn, col: startCol)
    of "in": return Tok(kind: tkIn, s: w, ln: startLn, col: startCol)
    of "of": return Tok(kind: tkOf, s: w, ln: startLn, col: startCol)
    of "instanceof": return Tok(kind: tkInstanceof, s: w, ln: startLn, col: startCol)
    of "switch": return Tok(kind: tkSwitch, s: w, ln: startLn, col: startCol)
    of "case": return Tok(kind: tkCase, s: w, ln: startLn, col: startCol)
    of "default": return Tok(kind: tkDefault, s: w, ln: startLn, col: startCol)
    of "try": return Tok(kind: tkTry, s: w, ln: startLn, col: startCol)
    of "catch": return Tok(kind: tkCatch, s: w, ln: startLn, col: startCol)
    of "finally": return Tok(kind: tkFinally, s: w, ln: startLn, col: startCol)
    of "class": return Tok(kind: tkClass, s: w, ln: startLn, col: startCol)
    of "extends": return Tok(kind: tkExtends, s: w, ln: startLn, col: startCol)
    of "throw": return Tok(kind: tkThrow, s: w, ln: startLn, col: startCol)
    of "import": return Tok(kind: tkImport, s: w, ln: startLn, col: startCol)
    of "export": return Tok(kind: tkExport, s: w, ln: startLn, col: startCol)
    of "new": return Tok(kind: tkNew, s: w, ln: startLn, col: startCol)
    of "this": return Tok(kind: tkThis, s: w, ln: startLn, col: startCol)
    of "super": return Tok(kind: tkSuper, s: w, ln: startLn, col: startCol)
    of "debugger": return Tok(kind: tkDebugger, s: w, ln: startLn, col: startCol)
    of "with": return Tok(kind: tkWith, s: w, ln: startLn, col: startCol)
    of "true", "false":
      return Tok(kind: tkBool, b: w == "true", ln: startLn, col: startCol)
    of "null": return Tok(kind: tkNull, ln: startLn, col: startCol)
    of "undefined": return Tok(kind: tkUndef, ln: startLn, col: startCol)
    else: return Tok(kind: tkIdent, s: w, ln: startLn, col: startCol)
  # `?.` is optional chaining, but `? .5` (ternary with a float branch)
  # is not: only treat `?.` as one token when not followed by a digit.
  if c == '?' and p.pos + 1 < p.src.len and p.src[p.pos+1] == '.' and
      (p.pos + 2 >= p.src.len or not p.src[p.pos+2].isDigit()):
    inc p.pos, 2
    inc p.col, 2
    return Tok(kind: tkOp, s: "?.", ln: startLn, col: startCol)
  # `...` spread
  if c == '.' and p.pos + 2 < p.src.len and p.src[p.pos+1] == '.' and
      p.src[p.pos+2] == '.':
    inc p.pos, 3
    inc p.col, 3
    return Tok(kind: tkOp, s: "...", ln: startLn, col: startCol)
  # `>>>=` is four chars; check before the three-char ops
  let four = if p.pos + 3 < p.src.len: p.src[p.pos .. p.pos+3] else: ""
  if four == ">>>=":
    inc p.pos, 4
    inc p.col, 4
    return Tok(kind: tkOp, s: ">>>=", ln: startLn, col: startCol)
  # multi-char ops (=== !== >>> <<= >>= **= etc; unsupported ones error later)
  let three = if p.pos + 2 < p.src.len: p.src[p.pos .. p.pos+2] else: ""
  if three in ["===", "!==", ">>>", "<<=", ">>=", "**="]:
    inc p.pos, 3
    inc p.col, 3
    return Tok(kind: tkOp, s: three, ln: startLn, col: startCol)
  let two = if p.pos + 1 < p.src.len: p.src[p.pos .. p.pos+1] else: ""
  if two in ["==", "!=", "<=", ">=", "&&", "||", "+=", "-=", "*=", "/=",
      "++", "--", "**", "<<", ">>", "=>", "??", "&=", "|=", "^="]:
    inc p.pos, 2
    inc p.col, 2
    return Tok(kind: tkOp, s: two, ln: startLn, col: startCol)
  # single char
  inc p.pos
  inc p.col
  if c in {'(', ')', '{', '}', '[', ']', ';', ',', ':', '.', '?'}:
    return Tok(kind: tkPunct, s: $c, ln: startLn, col: startCol)
  # single-char op
  return Tok(kind: tkOp, s: $c, ln: startLn, col: startCol)

proc fill(p: var Parser, n: int) {.inline.} =
  while p.ahead.len < n:
    p.ahead.add(p.readTok())

proc peekAt(p: var Parser, i: int): Tok =
  p.fill(i + 1)
  p.ahead[i]

proc peek(p: var Parser): Tok {.inline.} =
  p.peekAt(0)

proc next(p: var Parser): Tok =
  p.fill(1)
  result = p.ahead[0]
  p.ahead = p.ahead[1 .. ^1]

proc expectPunct(p: var Parser, s: string) =
  let t = p.next()
  if t.kind != tkPunct or t.s != s:
    raise err(t, "expected '" & s & "'")

proc atPunct(p: var Parser, s: string): bool =
  let t = p.peek()
  t.kind == tkPunct and t.s == s

proc optSemi(p: var Parser) =
  if p.peek().kind == tkPunct and p.peek().s == ";":
    discard p.next()

# forward decls
proc parseProgram(p: var Parser): seq[Node]
proc parseStmt(p: var Parser): Node
proc parseExpr(p: var Parser, minPrec = 0): Node
proc parsePrimary(p: var Parser): Node
proc parsePostfix(p: var Parser, base: Node): Node
proc parseBlock(p: var Parser): Node
proc parseVarDecl(p: var Parser, kind: NodeKind): Node
proc parseArrow(p: var Parser, nameOpt: Node): Node
proc parseArrowValue(p: var Parser): Node
proc isArrowAhead(p: var Parser): bool
proc isArrowParenAheadFrom(p: var Parser): bool
proc flushHoists(p: var Parser): seq[Node]
proc toStrCall(a: Node): Node
proc desugarCall(callee: Node, args: seq[Node]): Node
proc fixContinues(n: Node, repl: Node): Node
proc assignDesugar(target, rhs: Node): Node

proc flushHoists(p: var Parser): seq[Node] =
  ## Take pending gensym arrow procs, clearing the list.
  result = p.hoists
  p.hoists = @[]

proc drainStmt(p: var Parser, blk: Node, s: Node) =
  ## Append a parsed statement plus its pending arrow hoists (hoists
  ## first) to a statement-list block. Rejects arrow values that never
  ## became an immediate call: first-class proc values cannot
  ## round-trip through the VM yet.
  for name, pos in p.bareArrows.pairs:
    raise err(Tok(kind: tkIdent, s: name, ln: pos.ln, col: pos.col),
      "arrow function used as a value is not yet supported " &
      "(assign it to a name with `let f = ... => ...` or call it immediately)")
  p.bareArrows.clear()
  for h in p.flushHoists():
    blk.add(h)
  blk.add(s)

proc freshTmp(p: var Parser, base: string): Node =
  ## Hygienic `__baseN` temporary (arrow hoists, for-of indices).
  inc p.tmpSeq
  ast.newIdent("__" & base & $p.tmpSeq)

proc toStrCall(a: Node): Node =
  ## `toStr(x)` coercion call, elided for string literals.
  if a.kind == nkString:
    a
  else:
    ast.newTree(nkCall, ast.newIdent("toStr"), a)

proc hostCall(name: string, recv: Node, callArgs: seq[Node], total: int): Node =
  ## `recv.name(...callArgs)` desugar to a host call with EXACT arity
  ## (vancode pops exactly `paramCount` slots): missing trailing args
  ## are padded with nil, extras are dropped (JS ignores them).
  result = ast.newTree(nkCall, ast.newIdent(name))
  result.add(recv)
  for i in 0 ..< total:
    if i < callArgs.len: result.add(callArgs[i])
    else: result.add(ast.newNil())

proc arrLit(items: seq[Node]): Node =
  ## Array literal node for packing variadic items into one argument.
  result = ast.newTree(nkArray)
  for i in items: result.add(i)

proc leftFold(name: string, recv: Node, args: seq[Node]): Node =
  ## Left-associative fold for associative variadics (`concat`).
  result = recv
  for a in args:
    result = ast.newTree(nkCall, ast.newIdent(name), result, a)
  return result

proc letDecl(name, val: Node): Node =
  ## `let name = val` declaration node.
  ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, name, ast.newEmpty(), val)))

proc fixSwitchStmt(n: Node, doneIdent: Node, inLoop: bool): Node =
  ## Rewrite switch-body `break` to `done = true` (the switch's own
  ## break). With an enclosing loop, `continue` becomes
  ## `{done = true; continue}` (the per-clause while would otherwise
  ## swallow it); without one it is a compile error, like JS.
  ## Does not descend into nested loops or function-likes: their
  ## `break`/`continue` statements belong to them.
  case n.kind
  of nkBreak:
    return ast.newTree(nkInfix, ast.newIdent("="), doneIdent,
      ast.newBoolLit(true))
  of nkContinue:
    if inLoop:
      let blk = ast.newTree(nkBlock)
      blk.add(ast.newTree(nkInfix, ast.newIdent("="), doneIdent,
        ast.newBoolLit(true)))
      blk.add(n)
      return blk
    raise err(Tok(kind: tkIdent, ln: n.ln, col: n.col),
      "'continue' outside of a loop")
  of nkWhile, nkFor, nkProc, nkIterator, nkCoroutine:
    return n
  of nkBlock, nkIf:
    for i in 0 ..< n.len:
      n[i] = fixSwitchStmt(n[i], doneIdent, inLoop)
    return n
  else:
    return n

proc findLabel(p: Parser, name: string): int =
  ## Innermost in-scope label index, or -1. Labels never cross
  ## functions: entries are cleared on function/arrow entry.
  for i in countdown(p.labels.high, 0):
    if p.labels[i].name == name:
      return i
  -1

proc checkLabelRef(p: var Parser, lt: Tok, node: Node,
    isContinue: bool): Node =
  ## Validate `break <label>` / `continue <label>`: the label must be
  ## in scope and on a loop (labels on blocks/switches/functions stay
  ## unsupported). Returns the node with its label child attached; the
  ## enclosing labeled statement consumes it during its transform.
  let idx = p.findLabel(lt.s)
  if idx < 0:
    raise err(lt, "undefined label '" & lt.s & "'")
  if not p.labels[idx].isLoop:
    raise err(lt, "'" & lt.s & "' labels a " &
      (if isContinue: "non-loop construct: 'continue <label>'" else: "non-loop construct: 'break <label>'") &
      " is not yet supported in the native engine (labels work on " &
      "loops; run without --native to use JavaScriptCore)")
  node

proc collectLabelRefs(n: Node, label: string, needBrk, needCont: var bool) =
  ## Whether `break label` / `continue label` occurs in this subtree.
  ## Does not descend into nested functions (their labels are separate).
  case n.kind
  of nkBreak:
    if n.len == 1 and n[0].kind == nkIdent and n[0].ident == label:
      needBrk = true
  of nkContinue:
    if n.len == 1 and n[0].kind == nkIdent and n[0].ident == label:
      needCont = true
  of nkProc, nkIterator, nkCoroutine:
    return
  of nkEmpty..nkIdent:
    # Leaf payloads (idents, literals): no children to scan.
    return
  else:
    for c in n.children:
      collectLabelRefs(c, label, needBrk, needCont)

proc labelChecks(brk, cont: Node, needBrk, needCont: bool, consume: bool,
    upd: Node): seq[Node] =
  ## Trailing checks appended after a loop strictly inside the labeled
  ## loop. At consume positions (directly in the target body) the flag
  ## is cleared and control transfers; deeper levels just abandon the
  ## intermediate loop and keep the flag set for the next level up.
  ## Continuing the target runs its desugar update first (if any),
  ## mirroring what `fixContinues` does for plain `continue`.
  if consume:
    if needBrk:
      let blk = ast.newTree(nkBlock)
      blk.add(ast.newTree(nkInfix, ast.newIdent("="), brk,
        ast.newBoolLit(false)))
      blk.add(ast.newTree(nkBreak))
      result.add(ast.newTree(nkIf, brk, blk))
    if needCont:
      let blk = ast.newTree(nkBlock)
      blk.add(ast.newTree(nkInfix, ast.newIdent("="), cont,
        ast.newBoolLit(false)))
      if upd != nil:
        blk.add(upd)
      blk.add(ast.newTree(nkContinue))
      result.add(ast.newTree(nkIf, cont, blk))
  else:
    if needBrk:
      result.add(ast.newTree(nkIf, brk, ast.newTree(nkBlock,
        ast.newTree(nkBreak))))
    if needCont:
      # Abandon, don't continue: the target loop is further out.
      result.add(ast.newTree(nkIf, cont, ast.newTree(nkBlock,
        ast.newTree(nkBreak))))

proc labelXf(p: var Parser, n: Node, label: string, brk, cont: Node,
    needBrk, needCont: bool, depth: int, tUpd: Node): Node =
  ## Rewrite labeled breaks/continues (depth = enclosing loops strictly
  ## inside the target, target excluded). A jump whose innermost loop
  ## is the target stays plain (running a desugar update first when the
  ## target has one); anything deeper sets its flag and the appended
  ## trailing checks cascade it outward level by level.
  case n.kind
  of nkBreak:
    if not (n.len == 1 and n[0].kind == nkIdent and n[0].ident == label):
      return n
    if depth == 0:
      let b = ast.newTree(nkBreak)
      b.ln = n.ln
      b.col = n.col
      return b
    let blk = ast.newTree(nkBlock)
    blk.add(ast.newTree(nkInfix, ast.newIdent("="), brk,
      ast.newBoolLit(true)))
    let b = ast.newTree(nkBreak)
    b.ln = n.ln
    b.col = n.col
    blk.add(b)
    return blk
  of nkContinue:
    if not (n.len == 1 and n[0].kind == nkIdent and n[0].ident == label):
      return n
    if depth == 0:
      if tUpd == nil:
        let c = ast.newTree(nkContinue)
        c.ln = n.ln
        c.col = n.col
        return c
      let blk = ast.newTree(nkBlock)
      blk.add(tUpd)
      let c = ast.newTree(nkContinue)
      c.ln = n.ln
      c.col = n.col
      blk.add(c)
      return blk
    let blk = ast.newTree(nkBlock)
    blk.add(ast.newTree(nkInfix, ast.newIdent("="), cont,
      ast.newBoolLit(true)))
    let b = ast.newTree(nkBreak)
    b.ln = n.ln
    b.col = n.col
    blk.add(b)
    return blk
  of nkProc, nkIterator, nkCoroutine:
    return n
  of nkEmpty..nkIdent:
    return n
  of nkWhile, nkFor:
    let bodyIdx = n.len - 1
    n.children[bodyIdx] = labelXf(p, n[bodyIdx], label, brk, cont,
      needBrk, needCont, depth + 1, tUpd)
    let checks = labelChecks(brk, cont, needBrk, needCont, depth == 0, tUpd)
    if checks.len == 0:
      return n
    let blk = ast.newTree(nkBlock)
    blk.add(n)
    for c in checks: blk.add(c)
    return blk
  else:
    for i in 0 ..< n.len:
      n.children[i] = labelXf(p, n.children[i], label, brk, cont,
        needBrk, needCont, depth, tUpd)
    return n

proc applyLabel(p: var Parser, lt: Tok, stmt: Node, isLoop: bool): Node =
  ## Transform `label: stmt`. Unreferenced labels vanish (the statement
  ## parses plainly). Referenced non-loop labels are a clear error;
  ## referenced loop labels get flag-based break/continue propagation
  ## (vancode `break`/`continue` only see the innermost loop).
  var needBrk = false
  var needCont = false
  collectLabelRefs(stmt, lt.s, needBrk, needCont)
  if not needBrk and not needCont:
    return stmt
  if not isLoop:
    raise err(lt, "label '" & lt.s & "' is on a non-loop statement: " &
      "labeled `break`/`continue` is only supported on loops in the " &
      "native engine (run without --native to use JavaScriptCore)")
  # Locate the target loop: the statement itself, or the trailing
  # `while` of a for-desugar wrapper block (init/let decls first).
  var target: Node = nil
  if stmt.kind == nkWhile:
    target = stmt
  elif stmt.kind == nkBlock and stmt.len > 0 and
      stmt[stmt.len - 1].kind == nkWhile:
    target = stmt[stmt.len - 1]
  else:
    raise err(lt, "label '" & lt.s & "' is on a non-loop statement: " &
      "labeled `break`/`continue` is only supported on loops in the " &
      "native engine (run without --native to use JavaScriptCore)")
  let brk = ast.newIdent("__brk" & lt.s & $p.tmpSeq)
  inc p.tmpSeq
  let cont = ast.newIdent("__cont" & lt.s & $p.tmpSeq)
  inc p.tmpSeq
  # Transform only the target body: checks appended after the target
  # itself would break/continue the enclosing context (which owns no
  # flag), and only the body can hold label references. Desugared loops
  # (C-style/for-of) carry their update in `loopUpdates` so generated
  # `continue`s run it, like `fixContinues` does for plain ones.
  let tUpd = p.loopUpdates.getOrDefault(cast[pointer](target))
  let bodyIdx = target.len - 1
  target.children[bodyIdx] = labelXf(p, target[bodyIdx], lt.s, brk, cont,
    needBrk, needCont, 0, tUpd)
  result = ast.newTree(nkBlock)
  if needBrk:
    result.add(letDecl(brk, ast.newBoolLit(false)))
  if needCont:
    result.add(letDecl(cont, ast.newBoolLit(false)))
  result.add(stmt)

proc parseSwitchBody(p: var Parser): Node =
  ## One case/default body: statements until `case`, `default`, or `}`.
  result = ast.newTree(nkBlock)
  while true:
    let k = p.peek()
    if k.kind in {tkCase, tkDefault}:
      break
    if k.kind == tkPunct and k.s == "}":
      break
    if k.kind == tkEof:
      raise err(k, "unexpected end of input in switch")
    result.add(p.parseStmt())

proc desugarCoalesce(a, b: Node): Node =
  ## `a ?? b` -> `if (a == nil) b else a`.
  ## `a` evaluates twice: exact for pure receivers (idents, literals),
  ## documented caveat otherwise (see header).
  ast.newTree(nkIf,
    ast.newTree(nkInfix, ast.newIdent("=="), a, ast.newNil()),
    ast.newTree(nkBlock, b),
    ast.newTree(nkBlock, a))

proc desugarOptCall(callee: Node, args: seq[Node]): Node =
  ## `f?.(args)` with ident callee -> `if (f == nil) nil else f(args)`.
  ast.newTree(nkIf,
    ast.newTree(nkInfix, ast.newIdent("=="), callee, ast.newNil()),
    ast.newTree(nkBlock, ast.newNil()),
    ast.newTree(nkBlock, desugarCall(callee, args)))

proc isOptIdxCall(n: Node): bool =
  ## Whether `n` is a desugared dynamic subscript (always safe to
  ## re-read through `arrCmp`/`arrSwap`: pure, single evaluation).
  n.kind == nkCall and n.len == 3 and n[0].kind == nkIdent and
    n[0].ident == "optIdx"

proc sameTree(a, b: Node): bool =
  ## Structural equality ignoring source positions (for peephole
  ## shapes: same base/index expressions). Leaves compare payloads;
  ## only composite kinds touch `len` (leaves have no `children`).
  if a.kind != b.kind:
    return false
  case a.kind
  of nkIdent:
    return a.ident == b.ident
  of nkInt:
    return a.intVal == b.intVal
  of nkFloat:
    return a.floatVal == b.floatVal
  of nkString:
    return a.stringVal == b.stringVal
  of nkBool:
    return a.boolVal == b.boolVal
  of nkNil, nkEmpty:
    return true
  else:
    if a.len != b.len:
      return false
    for i in 0 ..< a.len:
      if not sameTree(a[i], b[i]):
        return false
    return true

proc assignDesugar(target, rhs: Node): Node =
  ## Assignment with dynamic-subscript support: `a[i] = v` / `o[k] = v`
  ## parse to `optIdx` calls, which cannot be assigned to directly, so
  ## rewrite them to `optSet` host calls here. Everything else stays a
  ## plain `nkInfix(=)`.
  if target.kind == nkCall and target[0].kind == nkIdent and
      target[0].ident == "optIdx" and target.len == 3:
    return ast.newTree(nkCall, ast.newIdent("optSet"),
      target[1], target[2], rhs)
  ast.newTree(nkInfix, ast.newIdent("="), target, rhs)

proc recordTy(p: var Parser, name: string, ty: JsTy) =
  ## Record a local's static type. Conflicting re-records decay to
  ## `jtUnknown` (sound direction: unknown forces host dispatch).
  if name in p.tyEnv:
    if p.tyEnv[name] != ty:
      p.tyEnv[name] = jtUnknown
  else:
    p.tyEnv[name] = ty

proc lookupTy(p: Parser, name: string): JsTy =
  ## Static type of a local (`jtUnknown` for undeclared names, which
  ## degrade to `any` in gradual mode).
  p.tyEnv.getOrDefault(name, jtUnknown)

proc isPureHostCall(name: string): bool =
  ## Whether a call target is a total foreign host proc (safe inside a
  ## JIT trace: no user code runs, no object shapes escape). Anything
  ## else is a user proc (or unknown) and forces interpreter fallback.
  case name.toLowerAscii()
  of "echo", "echoerr", "tostr", "processargv", "processexit",
      "processenv", "jsadd", "jssub", "jsmul", "jsmod", "jsdiv",
      "jseq", "jsne", "jslt", "jsle", "jsgt", "jsge", "jsnot",
      "jsneg", "jspos", "jstypeof", "jsbitand", "jsbitor",
      "jsbitxor", "jsshl", "jsshr", "jsushr", "jsbitnot", "len",
      "arrpush", "arrpop", "arrswap", "arrcmp", "arrslice",
      "arrconcat", "arrjoin", "arrindexof", "arrlastindexof",
      "arrincludes", "arrreverse", "arrshift", "arrunshift", "arrat",
      "arrfill", "arrsplice", "arrsort", "strcharat", "strcharcodeat",
      "strslice", "strsubstring", "strsubstr", "strsplit", "strupper",
      "strlower", "strtrim", "strtrimstart", "strtrimend",
      "strstartswith", "strendswith", "strincludes", "strindexof",
      "strlastindexof", "strrepeat", "strpadstart", "strpadend",
      "strreplace", "strat", "strconcat", "jsslice", "jsindexof",
      "jslastindexof", "jsincludes", "jsat", "jsconcat", "jsdelete",
      "objassign", "math_floor",
      "math_ceil", "math_round", "math_trunc", "math_abs",
      "math_sqrt", "math_cbrt", "math_exp", "math_log",
      "math_log10", "math_log2", "math_sin", "math_cos",
      "math_tan", "math_max", "math_min", "math_pow",
      "math_random", "objkeys", "objvalues", "objentries",
      "jsonparse", "jsonstringify", "parseint", "parsefloat",
      "number", "boolean", "isnan", "isfinite", "jsisarray",
      "jslenof", "seq2", "optget", "optidx", "optset", "sysgetfield",
      "+", "-", "*", "/", "%", "**", "==", "!=", "<", "<=",
      ">", ">=", "and", "or":
    true
  else:
    false

proc jitUnsafe*(n: Node, inLoop: bool): bool =
  ## Whole-program JIT soundness gate: true when this subtree forces
  ## interpreter fallback. The three trace shapes that used to miscompile
  ## (per-iteration `let/const/var`, user-proc calls with used returns,
  ## object field access) are fixed and covered by vancode's repro suite.
  ## Early `return` inside a loop stays guarded: a trace can capture the
  ## return path, and the native trace frame has no interpreter return.
  ## Function bodies are separate contexts (calls to them are judged at
  ## the call site, not by descending).
  case n.kind
  of nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString, nkRegex,
     nkIdent, nkVarTy, nkDocComment, nkProc, nkIterator, nkCoroutine:
    return false
  else:
    let inL = inLoop or n.kind in {nkWhile, nkFor}
    if inL and n.kind == nkReturn:
      return true
    for c in n.children:
      if jitUnsafe(c, inL):
        return true
    return false

proc inferTy(p: Parser, n: Node): JsTy =
  ## Static type of an expression for int-fast-path gating. Only the
  ## int/float/string/bool lattice; everything dynamic is unknown.
  ## Call results classify by the known host surface (user calls are
  ## unknown); template parts are always strings.
  case n.kind
  of nkInt: jtInt
  of nkFloat: jtFloat
  of nkString: jtString
  of nkBool: jtBool
  of nkArray: jtArray
  of nkIdent: p.lookupTy(n.ident)
  of nkPrefix:
    if n[0].kind == nkIdent and n[0].ident == "not": jtBool
    else: jtUnknown
  of nkIf:
    if n.len >= 3 and n[1].kind == nkBlock and n[2].kind == nkBlock and
        n[1].len == 1 and n[2].len == 1:
      let t1 = p.inferTy(n[1][0])
      let t2 = p.inferTy(n[2][0])
      if t1 == t2: t1 else: jtUnknown
    else: jtUnknown
  of nkInfix:
    if n[0].kind != nkIdent or n.len < 3:
      return jtUnknown
    let op = n[0].ident
    if op == "=":
      return p.inferTy(n[2])
    let ta = p.inferTy(n[1])
    let tb = p.inferTy(n[2])
    if op in ["+", "-", "*", "/", "%", "**"]:
      if ta in {jtInt, jtFloat} and tb in {jtInt, jtFloat}:
        return if ta == jtFloat or tb == jtFloat: jtFloat else: jtInt
      if op == "+" and ta == jtString and tb == jtString:
        return jtString
      return jtUnknown
    if op in ["==", "!=", "<", "<=", ">", ">=", "and", "or"]:
      return jtBool
    jtUnknown
  of nkCall:
    if n.len == 0 or n[0].kind != nkIdent:
      return jtUnknown
    case n[0].ident.toLowerAscii()
    of "jsdiv", "jsneg", "jspos", "jssub", "jsmul", "jsmod",
        "math_floor", "math_ceil", "math_round", "math_trunc",
        "math_abs", "math_sqrt", "math_cbrt", "math_exp", "math_log",
        "math_log10", "math_log2", "math_sin", "math_cos", "math_tan",
        "math_max", "math_min", "math_pow", "parseint", "parsefloat",
        "number":
      jtFloat
    of "jsnot", "jseq", "jsne", "jslt", "jsle", "jsgt", "jsge",
        "boolean", "isnan", "isfinite", "jsisarray":
      jtBool
    of "tostr", "jstypeof", "jsonstringify":
      jtString
    of "len", "arrpush":
      jtInt
    of "arrcmp":
      jtBool
    of "arrswap":
      jtUnknown
    of "seq2":
      if n.len == 3: p.inferTy(n[2]) else: jtUnknown
    else:
      jtUnknown
  else:
    jtUnknown

proc dynOp(p: Parser, op: string, a, b: Node): Node =
  ## Arithmetic/comparison with int-fast-path gating: both sides known
  ## numeric (or both bool / both string for `==`/`!=`) stays infix
  ## (int/float opcodes, correct for actual numbers); anything
  ## statically-`any` goes through explicit host dispatch, dodging
  ## vancode's int-family substitution for `any` (loud FieldDefect on
  ## floats at runtime).
  let ta = p.inferTy(a)
  let tb = p.inferTy(b)
  let numA = ta in {jtInt, jtFloat}
  let numB = tb in {jtInt, jtFloat}
  case op
  of "+":
    if numA and numB:
      return ast.newTree(nkInfix, ast.newIdent("+"), a, b)
    return ast.newTree(nkCall, ast.newIdent("jsAdd"), a, b)
  of "-", "*", "%":
    if numA and numB:
      return ast.newTree(nkInfix, ast.newIdent(op), a, b)
    let hn = if op == "-": "jsSub" elif op == "*": "jsMul" else: "jsMod"
    return ast.newTree(nkCall, ast.newIdent(hn), a, b)
  of "==", "!=":
    let hn = if op == "==": "jsEq" else: "jsNe"
    if (numA and numB) or (ta == jtBool and tb == jtBool) or
        (ta == jtString and tb == jtString):
      return ast.newTree(nkInfix, ast.newIdent(op), a, b)
    return ast.newTree(nkCall, ast.newIdent(hn), a, b)
  else: # < <= > >=
    # Compare idiom `X[i] <op> X[j]` (same base): one `arrCmp` host
    # call instead of two `optIdx` reads plus a comparison. Same
    # evaluation count (each side evaluates once either way), so the
    # base may be any expression, not just idents.
    if isOptIdxCall(a) and isOptIdxCall(b) and sameTree(a[1], b[1]):
      let flag =
        if op == "<": 0'i64
        elif op == "<=": 1'i64
        elif op == ">": 2'i64
        else: 3'i64
      return ast.newTree(nkCall, ast.newIdent("arrCmp"),
        a[1], a[2], b[2], ast.newIntLit(flag))
    let hn =
      if op == "<": "jsLt"
      elif op == "<=": "jsLe"
      elif op == ">": "jsGt"
      else: "jsGe"
    if numA and numB:
      return ast.newTree(nkInfix, ast.newIdent(op), a, b)
    return ast.newTree(nkCall, ast.newIdent(hn), a, b)

proc cookTemplateChunk(s: string, ln, col: int): string =
  ## Process backslash escapes in a cooked template chunk.
  result = ""
  var i = 0
  template badEscape(msg: string) =
    raise err(Tok(kind: tkString, ln: ln, col: col), msg)
  while i < s.len:
    if s[i] != '\\':
      result.add(s[i])
      inc i
      continue
    inc i
    if i >= s.len:
      result.add('\\')
      break
    case s[i]
    of 'n': result.add('\n')
    of 't': result.add('\t')
    of 'r': result.add('\r')
    of 'b': result.add('\b')
    of 'f': result.add('\f')
    of 'v': result.add('\v')
    of '\\': result.add('\\')
    of '`': result.add('`')
    of '$': result.add('$')
    of '\'': result.add('\'')
    of '"': result.add('"')
    of '0': result.add('\0')
    of '\n': discard # line continuation
    of '\r':
      if i + 1 < s.len and s[i+1] == '\n': inc i
      discard
    of 'x':
      if i + 2 >= s.len or s[i+1] notin HexDigits or s[i+2] notin HexDigits:
        badEscape("bad hex escape in template literal")
      result.add(chr(fromHex[int](s[i+1 .. i+2])))
      inc i, 2
    of 'u':
      if i + 1 < s.len and s[i+1] == '{':
        var j = i + 2
        var hex = ""
        while j < s.len and s[j] != '}':
          hex.add(s[j])
          inc j
        if j >= s.len or hex.len == 0 or hex.len > 6:
          badEscape("bad unicode escape in template literal")
        for c in hex:
          if c notin HexDigits:
            badEscape("bad unicode escape in template literal")
        let cp = fromHex[int](hex)
        if cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF):
          badEscape("bad unicode escape in template literal")
        result.add(toUTF8(Rune(cp)))
        i = j
      else:
        if i + 4 >= s.len:
          badEscape("bad unicode escape in template literal")
        for k in 1..4:
          if s[i+k] notin HexDigits:
            badEscape("bad unicode escape in template literal")
        let cp = fromHex[int](s[i+1 .. i+4])
        if cp >= 0xD800 and cp <= 0xDFFF:
          badEscape("lone surrogate escape in template literal")
        result.add(toUTF8(Rune(cp)))
        inc i, 4
    else:
      result.add(s[i])
    inc i

proc scanTemplateExpr(raw: string, i: var int, ln, col: int): string =
  ## Called with `i` just past `${`; consumes to the matching `}` and
  ## returns the raw expression text. Handles escapes, quotes, nested
  ## templates, and comments. Braces inside regex literals are a
  ## documented limitation (the lexer has no regex mode).
  var depth = 1
  while i < raw.len and depth > 0:
    let c = raw[i]
    if c == '\\' and i + 1 < raw.len:
      result.add(c)
      result.add(raw[i+1])
      inc i, 2
    elif c == '\'' or c == '"':
      let q = c
      result.add(c)
      inc i
      var closed = false
      while i < raw.len:
        if raw[i] == '\\' and i + 1 < raw.len:
          result.add(raw[i])
          result.add(raw[i+1])
          inc i, 2
        elif raw[i] == q:
          result.add(raw[i])
          inc i
          closed = true
          break
        elif raw[i] == '\n':
          raise err(Tok(kind: tkString, ln: ln, col: col),
            "unterminated string in template substitution")
        else:
          result.add(raw[i])
          inc i
      if not closed:
        raise err(Tok(kind: tkString, ln: ln, col: col),
          "unterminated string in template substitution")
    elif c == '`':
      result.add(c)
      inc i
      var nest = 0
      var closed = false
      while i < raw.len:
        if raw[i] == '\\' and i + 1 < raw.len:
          result.add(raw[i])
          result.add(raw[i+1])
          inc i, 2
        elif raw[i] == '`' and nest == 0:
          result.add(raw[i])
          inc i
          closed = true
          break
        else:
          if raw[i] == '$' and i + 1 < raw.len and raw[i+1] == '{':
            inc nest
          elif raw[i] == '}' and nest > 0:
            dec nest
          result.add(raw[i])
          inc i
      if not closed:
        raise err(Tok(kind: tkString, ln: ln, col: col),
          "unterminated template literal in template substitution")
    elif c == '/' and i + 1 < raw.len and raw[i+1] == '/':
      while i < raw.len and raw[i] != '\n':
        result.add(raw[i])
        inc i
    elif c == '/' and i + 1 < raw.len and raw[i+1] == '*':
      result.add("/*")
      inc i, 2
      var closed = false
      while i + 1 < raw.len:
        if raw[i] == '*' and raw[i+1] == '/':
          result.add("*/")
          inc i, 2
          closed = true
          break
        result.add(raw[i])
        inc i
      if not closed:
        raise err(Tok(kind: tkString, ln: ln, col: col),
          "unterminated comment in template substitution")
    elif c == '{':
      inc depth
      result.add(c)
      inc i
    elif c == '}':
      dec depth
      if depth > 0:
        result.add(c)
      inc i
    else:
      result.add(c)
      inc i
  if depth > 0:
    raise err(Tok(kind: tkString, ln: ln, col: col),
      "unterminated substitution in template literal")

proc splitTemplate(raw: string, ln, col: int): seq[tuple[isExpr: bool, text: string]] =
  ## Split template raw source into literal chunks and `${...}` bodies.
  var i = 0
  var lit = ""
  while i < raw.len:
    if raw[i] == '\\' and i + 1 < raw.len:
      lit.add(raw[i])
      lit.add(raw[i+1])
      inc i, 2
    elif raw[i] == '$' and i + 1 < raw.len and raw[i+1] == '{':
      if lit.len > 0:
        result.add((false, lit))
        lit = ""
      inc i, 2
      result.add((true, scanTemplateExpr(raw, i, ln, col)))
    else:
      lit.add(raw[i])
      inc i
  if lit.len > 0:
    result.add((false, lit))

proc parseTemplateLit(p: var Parser, inner: string, ln, col: int): Node =
  ## Template literal to a `+` concatenation chain (string parts stay
  ## literals, interpolations go through `toStr`). Arrow hoists and
  ## bare-arrow marks from substitutions propagate to the outer parser
  ## so statement-level flushing still applies.
  let parts = splitTemplate(inner, ln, col)
  var nodes: seq[Node] = @[]
  for (isExpr, text) in parts:
    if isExpr:
      var sub = Parser(src: text, pos: 0, ln: ln, col: col)
      let e = sub.parseExpr()
      if sub.peek().kind != tkEof:
        raise err(sub.peek(),
          "unexpected token in template substitution")
      for h in sub.flushHoists():
        p.hoists.add(h)
      for name, pos in sub.bareArrows.pairs:
        p.bareArrows[name] = pos
      nodes.add(toStrCall(e))
    else:
      nodes.add(ast.newStringLit(cookTemplateChunk(text, ln, col)))
  if nodes.len == 0:
    return ast.newStringLit("")
  result = nodes[0]
  for n in nodes[1 ..^ 1]:
    result = ast.newTree(nkInfix, ast.newIdent("+"), result, n)

proc parseArrow(p: var Parser, nameOpt: Node): Node =
  ## Parse arrow params and body; the `=>` shape was validated with
  ## `isArrowAhead`. `async` markers desugar to sync (see header).
  let start = p.peek()
  var params: seq[Node] = @[]
  if p.peek().kind == tkIdent and p.peek().s == "async" and
      (p.peekAt(1).kind == tkIdent or
       (p.peekAt(1).kind == tkPunct and p.peekAt(1).s == "(")):
    discard p.next() # async marker
  if p.peek().kind == tkIdent:
    let nm = p.next()
    params.add(ast.newIdent(nm.s, nm.ln, nm.col))
    let ar = p.next()
    if ar.kind != tkOp or ar.s != "=>":
      raise err(ar, "expected '=>'")
  elif p.peek().kind == tkPunct and p.peek().s == "(":
    discard p.next()
    if not p.atPunct(")"):
      while true:
        let pt = p.next()
        if pt.kind != tkIdent:
          raise err(pt, "expected parameter name " &
            "(destructuring and rest parameters are not yet supported)")
        params.add(ast.newIdent(pt.s, pt.ln, pt.col))
        if p.atPunct(","):
          discard p.next()
        else: break
    p.expectPunct(")")
    let ar = p.next()
    if ar.kind != tkOp or ar.s != "=>":
      raise err(ar, "expected '=>'")
  else:
    raise err(p.peek(), "expected arrow parameters")
  var body = ast.newTree(nkBlock)
  let savedDepth = p.loopDepth
  let savedEnv = p.tyEnv
  let savedLabelsArr = p.labels
  p.loopDepth = 0
  p.labels = @[]
  for prm in params:
    p.tyEnv[prm.ident] = jtUnknown
  if p.atPunct("{"):
    for s in p.parseBlock(): body.add(s)
  else:
    body.add(ast.newTree(nkReturn, p.parseExpr()))
  p.loopDepth = savedDepth
  p.labels = savedLabelsArr
  p.tyEnv = savedEnv
  let name =
    if nameOpt != nil: nameOpt
    else: p.freshTmp("arrow")
  if name.ln == 0:
    name.ln = start.ln
    name.col = start.col
  var formal = ast.newTree(nkFormalParams, ast.newIdent("any"))
  for prm in params:
    formal.add(ast.newTree(nkIdentDefs, prm, ast.newIdent("any"), ast.newEmpty()))
  ast.newTree(nkProc, name, ast.newEmpty(), formal, body)

proc parseArrowValue(p: var Parser): Node =
  ## Arrow in value position: hoist a gensym proc and return its name.
  ## An immediate call consumes it (the postfix `(` removes the mark);
  ## any other use is rejected at the enclosing statement (drainStmt):
  ## first-class proc values cannot round-trip through the VM yet.
  let procNode = p.parseArrow(nil)
  p.hoists.add(procNode)
  let gname = procNode[0].ident
  p.bareArrows[gname] = (ln: procNode[0].ln, col: procNode[0].col)
  ast.newIdent(gname, procNode[0].ln, procNode[0].col)

proc isArrowParenAt(p: var Parser, start: int): bool =
  ## Pure-lookahead check (consumes nothing): `(ident, ...)` followed by
  ## `=>`, starting at lookahead index `start`. Buffer content is kept,
  ## so the real parse reuses the lexed tokens.
  if p.peekAt(start).kind != tkPunct or p.peekAt(start).s != "(":
    return false
  var i = start + 1
  if p.peekAt(i).kind == tkPunct and p.peekAt(i).s == ")":
    return p.peekAt(i+1).kind == tkOp and p.peekAt(i+1).s == "=>"
  while true:
    if p.peekAt(i).kind != tkIdent:
      return false
    inc i
    if p.peekAt(i).kind == tkPunct and p.peekAt(i).s == ",":
      inc i
      continue
    if p.peekAt(i).kind == tkPunct and p.peekAt(i).s == ")":
      return p.peekAt(i+1).kind == tkOp and p.peekAt(i+1).s == "=>"
    return false

proc isArrowParenAheadFrom(p: var Parser): bool =
  ## Whether `(ident, ...)` plus `=>` follows the current token.
  p.isArrowParenAt(0)

proc isArrowAhead(p: var Parser): bool =
  ## Whether an arrow function starts at the current token:
  ## `x =>`, `(...) =>`, `async x =>`, `async (...) =>`.
  ## Pure lookahead (consumes nothing); `async` alone followed by `=>`
  ## is the parameter name, not a marker.
  let t0 = p.peek()
  if t0.kind == tkIdent:
    if t0.s == "async":
      let t1 = p.peekAt(1)
      if t1.kind == tkIdent:
        return p.peekAt(2).kind == tkOp and p.peekAt(2).s == "=>"
      if t1.kind == tkPunct and t1.s == "(":
        return p.isArrowParenAt(1)
      return t1.kind == tkOp and t1.s == "=>"
    return p.peekAt(1).kind == tkOp and p.peekAt(1).s == "=>"
  if t0.kind == tkPunct and t0.s == "(":
    return p.isArrowParenAheadFrom()
  false

proc infixPrec(op: string): int =
  ## JS operator precedence (low to high). Assignment-family ops all sit
  ## at 1 and parse their RHS with minPrec 1 (right-associative).
  case op
  of "=", "+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=", "^=",
      "<<=", ">>=", ">>>=": 1
  of "||", "or": 2
  of "??": 2
  of "&&", "and": 3
  of "|": 4
  of "^": 5
  of "&": 6
  of "==", "!=", "===", "!==": 7
  of "<", "<=", ">", ">=": 8
  of "<<", ">>", ">>>": 9
  of "+", "-": 10
  of "*", "/", "%": 11
  of "**": 13
  else: -1

proc parsePrimary(p: var Parser): Node =
  # arrow in value position (hoisted gensym; immediate call consumes it,
  # anything else is rejected at the enclosing statement via drainStmt)
  if p.isArrowAhead():
    return p.parseArrowValue()
  let t = p.peek()
  case t.kind
  of tkInt:
    discard p.next()
    result = ast.newIntLit(t.i)
  of tkFloat:
    discard p.next()
    result = ast.newFloatLit(t.f)
  of tkString:
    discard p.next()
    result = ast.newStringLit(t.s)
  of tkTemplate:
    discard p.next()
    result = p.parseTemplateLit(t.s, t.ln, t.col)
  of tkBool:
    discard p.next()
    result = ast.newBoolLit(t.b)
  of tkNull, tkUndef:
    discard p.next()
    result = ast.newNil()
  of tkIdent:
    discard p.next()
    if t.s == "void":
      # `void e` evaluates e and yields undefined (`seq2` already does
      # exactly this: evaluate both, yield the second).
      return ast.newTree(nkCall, ast.newIdent("seq2"), p.parseExpr(13),
        ast.newNil())
    if t.s == "delete":
      # `delete obj.key` / `delete obj[k]` remove the member (arrays get
      # a nil hole, length unchanged); `delete x` on a plain name is
      # false; anything else evaluates once and yields true.
      let target = p.parseExpr(13)
      if target.kind == nkDot and target[1].kind == nkIdent:
        return ast.newTree(nkCall, ast.newIdent("jsDelete"), target[0],
          ast.newStringLit(target[1].ident))
      if target.kind == nkCall and target[0].kind == nkIdent and
          target[0].ident == "optIdx" and target.len == 3:
        return ast.newTree(nkCall, ast.newIdent("jsDelete"), target[1],
          target[2])
      if target.kind == nkIdent:
        return ast.newTree(nkCall, ast.newIdent("jsDelete"),
          ast.newNil(), ast.newStringLit(target.ident))
      return ast.newTree(nkCall, ast.newIdent("seq2"), target,
        ast.newBoolLit(true))
    if t.s in ["await", "yield"]:
      raise err(t, "'" & t.s & "' is not yet supported in the native " &
        "engine (run without --native to use JavaScriptCore)")
    result = ast.newIdent(t.s, t.ln, t.col)
  of tkTypeof:
    discard p.next()
    # vancode's `typeof` prefix evaluates and discards (pushes nothing),
    # so desugar to the runtime `jsTypeof` dispatch instead.
    result = ast.newTree(nkCall, ast.newIdent("jsTypeof"), p.parseExpr(13))
  of tkNew:
    # `new F(...)` / `new F` constructs by plain call: carne has no
    # `this`/prototypes, so constructors only make sense as factories.
    # Dotted targets stay unsupported (method construction would call
    # the wrong thing through dynamic dispatch).
    discard p.next()
    let nt = p.next()
    if nt.kind != tkIdent:
      raise err(nt, "only `new F()` on plain names is supported in " &
        "the native engine (run without --native to use JavaScriptCore)")
    let callee = ast.newIdent(nt.s, nt.ln, nt.col)
    if p.atPunct("("):
      discard p.next()
      var nargs: seq[Node] = @[]
      if not p.atPunct(")"):
        while true:
          nargs.add(p.parseExpr())
          if p.atPunct(","):
            discard p.next()
          else: break
      p.expectPunct(")")
      return desugarCall(callee, nargs)
    return desugarCall(callee, @[])
  of tkThis, tkSuper, tkInstanceof:
    raise err(t, "'" & t.s & "' is not yet supported in the native engine " &
      "(run without --native to use JavaScriptCore)")
  of tkPunct:
    if t.s == "(":
      if p.isArrowParenAheadFrom():
        return p.parseArrowValue()
      discard p.next()
      # parenthesized arrow: `(x => x)` (genuine IIFE needs the call outside)
      if p.isArrowAhead():
        result = p.parseArrowValue()
        p.expectPunct(")")
        return result
      result = p.parseExpr()
      # comma sequences live in paren groups only (`(a, b, c)` evaluates
      # left to right and yields the last). Desugared to nested `seq2`
      # host calls: vancode's native `,` infix drops the wrong stack slot
      # for non-void left sides (upstream quirk, see plans doc).
      while p.atPunct(","):
        discard p.next()
        let rhs = p.parseExpr()
        result = ast.newTree(nkCall, ast.newIdent("seq2"), result, rhs)
      p.expectPunct(")")
    elif t.s == "[":
      # array literal (holes are nil; spread needs concat: not yet)
      discard p.next()
      var elems: seq[Node] = @[]
      if not p.atPunct("]"):
        while true:
          if p.atPunct("]"):
            break
          if p.atPunct(","):
            elems.add(ast.newNil())
            discard p.next()
            continue
          if p.peek().kind == tkOp and p.peek().s == "...":
            raise err(p.peek(), "spread in array literals is not yet " &
              "supported in the native engine (run without --native to use JavaScriptCore)")
          elems.add(p.parseExpr())
          if p.atPunct(","):
            discard p.next()
            continue
          break
      p.expectPunct("]")
      result = ast.newTree(nkArray)
      for e in elems: result.add(e)
    elif t.s == "{":
      # object literal; keys: ident, "str", 123, or ["lit"] computed.
      # Shorthand `{a}` supported; spread, methods, getters/setters,
      # and dynamic computed keys are not yet supported.
      discard p.next()
      result = ast.newTree(nkObjectStorage)
      if not p.atPunct("}"):
        while true:
          if p.atPunct("}"):
            break
          if p.peek().kind == tkOp and p.peek().s == "...":
            raise err(p.peek(), "spread in object literals is not yet " &
              "supported in the native engine (run without --native to use JavaScriptCore)")
          let kt = p.next()
          var key: Node
          if kt.kind == tkIdent:
            if kt.s in ["get", "set", "async"] and p.peek().kind == tkIdent:
              raise err(kt, "object getters, setters, and async methods are " &
                "not yet supported in the native engine (run without --native to use JavaScriptCore)")
            if p.peek().kind == tkOp and p.peek().s == "*":
              raise err(p.peek(), "generator methods are not yet supported " &
                "in the native engine (run without --native to use JavaScriptCore)")
            if p.atPunct("("):
              raise err(kt, "object methods are not yet supported in the " &
                "native engine (no `this` model yet; run without --native to use JavaScriptCore)")
            if p.atPunct(",") or p.atPunct("}"):
              # shorthand `{a}` -> `{a: a}`
              key = ast.newIdent(kt.s, kt.ln, kt.col)
              result.add(ast.newTree(nkColon, key, ast.newIdent(kt.s, kt.ln, kt.col)))
              if p.atPunct(","):
                discard p.next()
                continue
              else: break
            key = ast.newIdent(kt.s, kt.ln, kt.col)
          elif kt.kind == tkString:
            key = ast.newStringLit(kt.s)
          elif kt.kind == tkInt:
            key = ast.newStringLit($kt.i)
          elif kt.kind == tkPunct and kt.s == "[":
            let ke = p.parseExpr()
            p.expectPunct("]")
            if ke.kind == nkString:
              key = ke
            elif ke.kind == nkInt:
              key = ast.newStringLit($ke.intVal)
            else:
              # composite keys carry no position; point at the bracket
              raise err(Tok(kind: tkPunct, ln: kt.ln, col: kt.col),
                "computed object keys must be string or int " &
                "literals in the native engine (run without --native to use JavaScriptCore)")
          else:
            raise err(kt, "expected object key")
          p.expectPunct(":")
          let val = p.parseExpr()
          result.add(ast.newTree(nkColon, key, val))
          if p.atPunct(","):
            discard p.next()
            continue
          else: break
      p.expectPunct("}")
    else:
      raise err(t, "unexpected '" & t.s & "'")
  of tkOp:
    discard p.next()
    if t.s == "!":
      # `!x` desugars to a `jsNot` runtime call: vancode's `not` prefix
      # only handles bools (anything else hits an early return that
      # emits nothing, leaving the operand un-negated on the stack).
      result = ast.newTree(nkCall, ast.newIdent("jsNot"),
        p.parseExpr(13))
    elif t.s == "~":
      # bitwise NOT is 32-bit (ToInt32); desugar like the other unaries.
      result = ast.newTree(nkCall, ast.newIdent("jsBitNot"), p.parseExpr(13))
    elif t.s == "-":
      # unary minus desugars to `jsNeg` (ToNumber, always float): the
      # prefix form is unreliable for dynamic/static-mixed operands.
      # Operand level 13: binds looser than `**` prec 13 only via the
      # strict `<` cutoff (`-2 ** 2` is `-(2 ** 2)`), tighter than `*`.
      result = ast.newTree(nkCall, ast.newIdent("jsNeg"), p.parseExpr(13))
    elif t.s == "+":
      # unary plus is ToNumber in JS (the prefix form is a noop stub).
      result = ast.newTree(nkCall, ast.newIdent("jsPos"), p.parseExpr(13))
    elif t.s in ["++", "--"]:
      # prefix inc/dec -> `x = x +/- 1` (void; valid as a statement only,
      # like the postfix form: misuse as a value is a compile error).
      # Full postfix target so `++a[i]` works (routes to optSet below).
      let target = p.parsePostfix(p.parsePrimary())
      let okTarget = target.kind in {nkIdent, nkDot} or
        (target.kind == nkCall and target[0].kind == nkIdent and
          target[0].ident == "optIdx")
      if not okTarget:
        raise err(t, "'" & t.s & "' needs an assignable target")
      let baseOp = if t.s == "++": "+" else: "-"
      let tTy = if target.kind == nkIdent: p.lookupTy(target.ident)
        else: jtUnknown
      let incVal =
        if tTy == jtInt:
          ast.newTree(nkInfix, ast.newIdent(baseOp), target, ast.newIntLit(1))
        else:
          let hn = if t.s == "++": "jsAdd" else: "jsSub"
          ast.newTree(nkCall, ast.newIdent(hn), target, ast.newIntLit(1))
      if target.kind == nkIdent:
        p.recordTy(target.ident, p.inferTy(incVal))
      result = assignDesugar(target, incVal)
    else:
      raise err(t, "unexpected operator '" & t.s & "'")
  of tkEof:
    raise err(t, "unexpected end of input")
  of tkIn:
    raise err(t, "'in' is not yet supported in the native engine " &
      "(no dynamic object model yet; run without --native to use JavaScriptCore)")
  else:
    raise err(t, "unexpected '" & t.s & "'")

proc desugarCall(callee: Node, args: seq[Node]): Node =
  # console.log/print/info/debug -> echo(toStr(a) + " " + ...);
  # console.warn/error -> echoErr(...). Single echo(string)/echoErr(string)
  # overloads keep the host surface tiny.
  # `String(x)` desugars to toStr (a `string` type shadows a same-named
  # proc, so a host binding would never be reached).
  proc consoleTarget(c: Node): char =
    if c.kind == nkDot and c[0].kind == nkIdent and
        c[0].ident == "console" and c[1].kind == nkIdent:
      case c[1].ident
      of "log", "info", "debug": return 'o'
      of "warn", "error": return 'e'
      else: return '\0'
    if c.kind == nkIdent and c.ident == "print":
      return 'o'
    '\0'
  if callee.kind == nkIdent and callee.ident == "String":
    if args.len == 0:
      return ast.newStringLit("")
    return toStrCall(args[0])
  if callee.kind == nkIdent and callee.ident in ["Array", "Object"]:
    raise err(Tok(kind: tkIdent, s: callee.ident,
        ln: callee.ln, col: callee.col),
      "`" & callee.ident & "` constructors are not " &
      "supported in the native engine (use array/object literals; " &
      "run without --native to use JavaScriptCore)")
  if callee.kind == nkIdent and callee.ident == "objAssign":
    # `Object.assign(target, ...sources)`: pack sources so the host
    # proc sees exact arity (target, sources array).
    if args.len == 0:
      raise err(Tok(kind: tkIdent, s: "assign",
          ln: callee.ln, col: callee.col),
        "`Object.assign` needs a target object in the native engine " &
        "(run without --native to use JavaScriptCore)")
    var sources: seq[Node] = @[]
    for i in 1 ..< args.len: sources.add(args[i])
    return ast.newTree(nkCall, callee, args[0], arrLit(sources))
  if callee.kind == nkIdent and callee.ident in ["Math_max", "Math_min"]:
    # variadic via left fold: max(a, b, c) -> max(max(a, b), c)
    if args.len == 0:
      # max() is -Infinity, min() is +Infinity
      let inf = ast.newTree(nkCall, ast.newIdent("jsDiv"),
        ast.newIntLit(1), ast.newIntLit(0))
      if callee.ident == "Math_max":
        return ast.newTree(nkCall, ast.newIdent("jsNeg"), inf)
      return inf
    if args.len == 1:
      return args[0]
    result = ast.newTree(nkCall, callee, args[0], args[1])
    for i in 2 ..< args.len:
      result = ast.newTree(nkCall, callee, result, args[i])
    return result
  let ct = consoleTarget(callee)
  if ct != '\0':
    let echoName = if ct == 'e': "echoErr" else: "echo"
    if args.len == 0:
      result = ast.newTree(nkCall, ast.newIdent(echoName), ast.newStringLit(""))
    else:
      var expr = toStrCall(args[0])
      for i in 1 ..< args.len:
        let withSep = ast.newTree(nkInfix, ast.newIdent("+"), expr,
          ast.newStringLit(" "))
        expr = ast.newTree(nkInfix, ast.newIdent("+"), withSep, toStrCall(args[i]))
      result = ast.newTree(nkCall, ast.newIdent(echoName), expr)
  elif callee.kind == nkDot and callee[1].kind == nkIdent:
    # Prototype methods desugar to host calls by name (the receiver
    # type is unknown statically, so array/string twins share a
    # combined host proc). Anything else stays a generic call and
    # fails loudly at compile time (no dynamic method model yet).
    #
    # NOTE: vancode itself can resolve `x.m(...)` nim-style (UFCS) when
    # a proc `m` taking the receiver first is in scope; that lookup
    # lives in vancode codegen and can be disabled per-build with
    # `-d:features.vancode.disableUFCS` (JS has no UFCS, so JS
    # frontends can opt out of nim-style method binding).
    let m = callee[1].ident
    if m == "push":
      if args.len == 0:
        # `a.push()` with no args returns the length unchanged.
        return ast.newTree(nkCall, ast.newIdent("jsLenOf"), callee[0])
      result = ast.newTree(nkCall, ast.newIdent("arrPush"),
        callee[0], args[0])
      for i in 1 ..< args.len:
        # multi-push appends in order; the call value is the final
        # length, like JS (receiver evaluated per element: documented).
        result = ast.newTree(nkCall, ast.newIdent("seq2"), result,
          ast.newTree(nkCall, ast.newIdent("arrPush"), callee[0], args[i]))
      return result
    elif m == "pop":
      return ast.newTree(nkCall, ast.newIdent("arrPop"), callee[0])
    case m
    of "slice": return hostCall("jsSlice", callee[0], args, 2)
    of "concat":
      if args.len == 0:
        # No items: copy for arrays, identity for strings.
        return hostCall("jsSlice", callee[0], @[], 2)
      return leftFold("jsConcat", callee[0], args)
    of "join": return hostCall("arrJoin", callee[0], args, 1)
    of "indexOf": return hostCall("jsIndexOf", callee[0], args, 2)
    of "lastIndexOf": return hostCall("jsLastIndexOf", callee[0], args, 2)
    of "includes": return hostCall("jsIncludes", callee[0], args, 2)
    of "reverse": return hostCall("arrReverse", callee[0], args, 0)
    of "shift": return hostCall("arrShift", callee[0], args, 0)
    of "unshift": return hostCall("arrUnshift", callee[0], @[arrLit(args)], 1)
    of "at": return hostCall("jsAt", callee[0], args, 1)
    of "fill": return hostCall("arrFill", callee[0], args, 3)
    of "splice":
      let start = if args.len >= 1: args[0] else: ast.newNil()
      let del = if args.len >= 2: args[1] else: ast.newNil()
      var items: seq[Node] = @[]
      for i in 2 ..< args.len: items.add(args[i])
      return hostCall("arrSplice", callee[0], @[start, del, arrLit(items)], 3)
    of "sort":
      if args.len > 0:
        let at = callee[1]
        raise err(Tok(kind: tkIdent, s: m, ln: at.ln, col: at.col),
          "`sort` with a comparator is not yet supported in the native " &
          "engine (use the default order or run without --native to use JavaScriptCore)")
      return hostCall("arrSort", callee[0], args, 0)
    of "charAt": return hostCall("strCharAt", callee[0], args, 1)
    of "charCodeAt": return hostCall("strCharCodeAt", callee[0], args, 1)
    of "substring": return hostCall("strSubstring", callee[0], args, 2)
    of "substr": return hostCall("strSubstr", callee[0], args, 2)
    of "split": return hostCall("strSplit", callee[0], args, 2)
    of "toUpperCase": return hostCall("strUpper", callee[0], args, 0)
    of "toLowerCase": return hostCall("strLower", callee[0], args, 0)
    of "trim": return hostCall("strTrim", callee[0], args, 0)
    of "trimStart", "trimLeft": return hostCall("strTrimStart", callee[0], args, 0)
    of "trimEnd", "trimRight": return hostCall("strTrimEnd", callee[0], args, 0)
    of "startsWith": return hostCall("strStartsWith", callee[0], args, 2)
    of "endsWith": return hostCall("strEndsWith", callee[0], args, 2)
    of "repeat": return hostCall("strRepeat", callee[0], args, 1)
    of "padStart": return hostCall("strPadStart", callee[0], args, 2)
    of "padEnd": return hostCall("strPadEnd", callee[0], args, 2)
    of "replace": return hostCall("strReplace", callee[0], args, 2)
    of "toString": return hostCall("toStr", callee[0], args, 0)
    of "map", "filter", "forEach", "find", "findIndex", "every", "some", "reduce", "reduceRight", "flatMap":
      let at = callee[1]
      raise err(Tok(kind: tkIdent, s: m, ln: at.ln, col: at.col),
        "`" & m & "` with a callback is not yet supported in the native " &
        "engine (callbacks cannot round-trip yet; use loops or run " &
        "without --native to use JavaScriptCore)")
    else:
      result = ast.newTree(nkCall, callee)
      for a in args: result.add(a)
  else:
    result = ast.newTree(nkCall, callee)
    for a in args: result.add(a)

proc parsePostfix(p: var Parser, base: Node): Node =
  result = base
  # Once `?.` appears, later links in the same chain stay dynamic too
  # (`a?.b.c` is `optGet(optGet(a, "b"), "c")`).
  var dyn = false
  while true:
    let t = p.peek()
    if t.kind == tkTemplate:
      raise err(t, "tagged templates are not yet supported in the " &
        "native engine (run without --native to use JavaScriptCore)")
    if t.kind == tkOp and t.s == "?.":
      discard p.next()
      dyn = true
      let f = p.next()
      if f.kind == tkIdent and f.s == "length":
        # `a?.length` still means length, not a field lookup
        result = ast.newTree(nkCall, ast.newIdent("jsLenOf"), result)
      elif f.kind == tkIdent:
        if p.atPunct("("):
          raise err(f, "optional method calls are not yet supported in " &
            "the native engine (only `f?.(args)` on plain names; run " &
            "without --native to use JavaScriptCore)")
        result = ast.newTree(nkCall, ast.newIdent("optGet"), result,
          ast.newStringLit(f.s))
      elif f.kind == tkString:
        result = ast.newTree(nkCall, ast.newIdent("optGet"), result,
          ast.newStringLit(f.s))
      elif f.kind == tkPunct and f.s == "[":
        let idx = p.parseExpr()
        p.expectPunct("]")
        result = ast.newTree(nkCall, ast.newIdent("optIdx"), result, idx)
      elif f.kind == tkPunct and f.s == "(":
        # optional direct call `f?.(args)`; the callee must be a plain
        # name (dynamic dispatch is unsupported)
        if result.kind != nkIdent:
          raise err(f, "optional call is only supported on plain names " &
            "like `f?.(args)` in the native engine (run without --native " &
            "to use JavaScriptCore)")
        if p.bareArrows.hasKey(result.ident):
          p.bareArrows.del(result.ident)
        var args: seq[Node] = @[]
        if not p.atPunct(")"):
          while true:
            args.add(p.parseExpr())
            if p.atPunct(","):
              discard p.next()
            else: break
        p.expectPunct(")")
        result = desugarOptCall(result, args)
      else:
        raise err(f, "expected field name, `[`, or `(` after '?.'")
    elif t.kind == tkPunct and t.s == ".":
      discard p.next()
      let f = p.next()
      if f.kind != tkIdent:
        raise err(f, "expected field name after '.'")
      if dyn:
        # `?.` chains stay dynamic; `.length` still means length
        if f.s == "length":
          result = ast.newTree(nkCall, ast.newIdent("jsLenOf"), result)
        else:
          result = ast.newTree(nkCall, ast.newIdent("optGet"), result,
            ast.newStringLit(f.s))
      elif result.kind == nkIdent and result.ident == "process":
        case f.s
        of "argv":
          result = ast.newTree(nkCall, ast.newIdent("processArgv"))
        of "exit":
          result = ast.newIdent("processExit")
        of "env":
          result = ast.newIdent("__process_env")
        else:
          raise err(f, "unknown `process." & f.s & "` " &
            "(supported: argv, exit, env; run without --native " &
            "to use JavaScriptCore)")
      elif result.kind == nkIdent and result.ident == "__process_env":
        # `process.env.NAME`
        result = ast.newTree(nkCall, ast.newIdent("processEnv"),
          ast.newStringLit(f.s))
      elif result.kind == nkIdent and result.ident == "Math":
        case f.s
        of "floor", "ceil", "round", "trunc", "abs", "sqrt", "cbrt",
            "exp", "log", "log10", "log2", "sin", "cos", "tan",
            "max", "min", "pow", "random":
          result = ast.newIdent("Math_" & f.s)
        of "PI":
          result = ast.newFloatLit(3.141592653589793)
        of "E":
          result = ast.newFloatLit(2.718281828459045)
        else:
          raise err(f, "`Math." & f.s & "` is not yet supported in the " &
            "native engine (run without --native to use JavaScriptCore)")
      elif result.kind == nkIdent and result.ident == "Array" and
          f.s == "isArray":
        result = ast.newIdent("jsIsArray")
      elif result.kind == nkIdent and result.ident == "Array":
        raise err(f, "only `Array.isArray` is supported in the native " &
          "engine (run without --native to use JavaScriptCore)")
      elif result.kind == nkIdent and result.ident == "Object" and
          f.s in ["keys", "values", "entries", "assign"]:
        result = ast.newIdent("obj" & f.s.capitalizeAscii())
      elif result.kind == nkIdent and result.ident == "Object":
        raise err(f, "only `Object.keys/values/entries/assign` are " &
          "supported in the native engine (run without --native to use JavaScriptCore)")
      elif result.kind == nkIdent and result.ident == "JSON" and
          f.s in ["parse", "stringify"]:
        result = ast.newIdent("json" & f.s.capitalizeAscii())
      elif result.kind == nkIdent and result.ident == "JSON":
        raise err(f, "only `JSON.parse`/`JSON.stringify` are supported " &
          "in the native engine (run without --native to use JavaScriptCore)")
      elif f.s == "length":
        # `.length` on arrays/strings (nil otherwise). Expando-object
        # `length` fields are shadowed by this desugar (documented).
        result = ast.newTree(nkCall, ast.newIdent("jsLenOf"), result)
      else:
        result = ast.newTree(nkDot, result, ast.newIdent(f.s, f.ln, f.col))
    elif t.kind == tkPunct and t.s == "[":
      discard p.next()
      let idx = p.parseExpr()
      p.expectPunct("]")
      # All parsed subscripts go through optIdx (dynamic runtime dispatch):
      # the static nkBracket path miscompiles object shapes (vancode
      # drops the wrong stack slot for const string keys) and crashes on
      # strings/out-of-range. Internal desugars (for-of) keep building
      # nkBracket directly for the typed fast path.
      dyn = true
      result = ast.newTree(nkCall, ast.newIdent("optIdx"), result, idx)
    elif t.kind == tkPunct and t.s == "(":
      discard p.next()
      var args: seq[Node] = @[]
      if not p.atPunct(")"):
        while true:
          args.add(p.parseExpr())
          if p.atPunct(","):
            discard p.next()
          else: break
      p.expectPunct(")")
      if result.kind in {nkInt, nkFloat, nkString, nkBool, nkNil}:
        raise err(t, "cannot call a literal value here (only plain named " &
          "functions can be called in the native engine)")
      if result.kind == nkCall and result[0].kind == nkIdent and
          result[0].ident in ["optGet", "optIdx"]:
        raise err(t, "cannot call an optional-chain result in the native " &
          "engine (run without --native to use JavaScriptCore)")
      # an immediately-called arrow is legal; anything else carrying a
      # bare-arrow mark is rejected at statement level (drainStmt)
      if result.kind == nkIdent and p.bareArrows.hasKey(result.ident):
        p.bareArrows.del(result.ident)
      result = desugarCall(result, args)
    elif t.kind == tkOp and t.s in ["++", "--"]:
      # postfix inc/dec desugars to assignment (`x = x + 1`): vancode's
      # native `nkPostfix` only handles int *locals* and assignment is
      # uniform (locals even fold back to incL/decL). Member targets and
      # dynamic subscripts route through the `=` desugar (optSet).
      # Void like the prefix form; misuse as a value is a compile error.
      discard p.next()
      let baseOp = if t.s == "++": "+" else: "-"
      let okTarget = result.kind in {nkIdent, nkDot} or
        (result.kind == nkCall and result[0].kind == nkIdent and
          result[0].ident == "optIdx")
      if not okTarget:
        raise err(t, "'" & t.s & "' needs an assignable target")
      let rTy = if result.kind == nkIdent: p.lookupTy(result.ident)
        else: jtUnknown
      let postVal =
        if rTy == jtInt:
          ast.newTree(nkInfix, ast.newIdent(baseOp), result, ast.newIntLit(1))
        else:
          let hn = if t.s == "++": "jsAdd" else: "jsSub"
          ast.newTree(nkCall, ast.newIdent(hn), result, ast.newIntLit(1))
      if result.kind == nkIdent:
        p.recordTy(result.ident, p.inferTy(postVal))
      result = assignDesugar(result, postVal)
    else:
      break

proc parseExpr(p: var Parser, minPrec = 0): Node =
  var lhs = p.parsePostfix(p.parsePrimary())
  while true:
    let t = p.peek()
    # ternary `c ? a : b` (between `=` and `||`; else-branch takes
    # assignments, so `c ? a : b = d` groups as `c ? a : (b = d)`)
    if t.kind == tkPunct and t.s == "?":
      if 2 < minPrec: break
      discard p.next()
      let a = p.parseExpr()
      p.expectPunct(":")
      let b = p.parseExpr(1)
      lhs = ast.newTree(nkIf, lhs, ast.newTree(nkBlock, a), ast.newTree(nkBlock, b))
      continue
    if t.kind != tkOp:
      break
    var op = t.s
    # normalize JS spellings to vancode ops
    if op == "===": op = "=="
    elif op == "!==": op = "!="
    elif op == "&&": op = "and"
    elif op == "||": op = "or"
    # nullish coalescing (own desugar; `??` may not mix with
    # `&&`/`||` in real JS — accepted here at `||` precedence)
    if op == "??":
      discard p.next()
      let rhs = p.parseExpr(3)
      lhs = desugarCoalesce(lhs, rhs)
      continue
    let prec = infixPrec(op)
    if prec < 0 or prec < minPrec:
      break
    discard p.next()
    let nextMin =
      if op in ["=", "+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=",
          "^=", "<<=", ">>=", ">>>=", "**"]: prec
      else: prec + 1
    let rhs = p.parseExpr(nextMin)
    if op == "=":
      if lhs.kind == nkIdent:
        p.recordTy(lhs.ident, p.inferTy(rhs))
      lhs = assignDesugar(lhs, rhs)
    elif op in ["+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=", "^=",
        "<<=", ">>=", ">>>="]:
      # x OP= e  ->  x = x OP e. Bitwise and `/` go through host calls
      # (JS 32-bit/float semantics the builtins do not provide).
      var val: Node
      case op
      of "/=":
        val = ast.newTree(nkCall, ast.newIdent("jsDiv"), lhs, rhs)
      of "&=":
        val = ast.newTree(nkCall, ast.newIdent("jsBitAnd"), lhs, rhs)
      of "|=":
        val = ast.newTree(nkCall, ast.newIdent("jsBitOr"), lhs, rhs)
      of "^=":
        val = ast.newTree(nkCall, ast.newIdent("jsBitXor"), lhs, rhs)
      of "<<=":
        val = ast.newTree(nkCall, ast.newIdent("jsShl"), lhs, rhs)
      of ">>=":
        val = ast.newTree(nkCall, ast.newIdent("jsShr"), lhs, rhs)
      of ">>>=":
        val = ast.newTree(nkCall, ast.newIdent("jsUShr"), lhs, rhs)
      else:
        let baseOp = if op == "**=": "**" else: $op[0]
        if baseOp in ["+", "-", "*", "%"]:
          val = p.dynOp(baseOp, lhs, rhs)
        else:
          val = ast.newTree(nkInfix, ast.newIdent(baseOp), lhs, rhs)
      if lhs.kind == nkIdent:
        p.recordTy(lhs.ident, p.inferTy(val))
      lhs = assignDesugar(lhs, val)
    else:
      # JS `/` is float division; route every `/` through `jsDiv`
      # (the int-division builtin would truncate). Bitwise ops route
      # through 32-bit host impls (also dodging the `&`-as-concat
      # special case for statically-string operands).
      case op
      of "/":
        lhs = ast.newTree(nkCall, ast.newIdent("jsDiv"), lhs, rhs)
      of "&":
        lhs = ast.newTree(nkCall, ast.newIdent("jsBitAnd"), lhs, rhs)
      of "|":
        lhs = ast.newTree(nkCall, ast.newIdent("jsBitOr"), lhs, rhs)
      of "^":
        lhs = ast.newTree(nkCall, ast.newIdent("jsBitXor"), lhs, rhs)
      of "<<":
        lhs = ast.newTree(nkCall, ast.newIdent("jsShl"), lhs, rhs)
      of ">>":
        lhs = ast.newTree(nkCall, ast.newIdent("jsShr"), lhs, rhs)
      of ">>>":
        lhs = ast.newTree(nkCall, ast.newIdent("jsUShr"), lhs, rhs)
      else:
        # `+ - * % == != < <= > >=` go through int-fast-path gating
        # (both sides known numeric stays infix; anything `any` forces
        # explicit host dispatch). `**` stays infix: no builtin
        # opcodes exist, so overload resolution (not the int-family
        # substitution) picks the host `**` impl.
        if op in ["+", "-", "*", "%", "==", "!=", "<", "<=", ">", ">="]:
          lhs = p.dynOp(op, lhs, rhs)
        else:
          lhs = ast.newTree(nkInfix, ast.newIdent(op), lhs, rhs)
  lhs

proc parseFunctionDecl(p: var Parser, nameOpt: Node = nil): Node =
  ## `function name(params) body`; params and return are `any` (dynamic).
  ## With `nameOpt` (from `let f = function...`), the name is supplied
  ## by the declaration site.
  let name =
    if nameOpt != nil: nameOpt
    else:
      let nt = p.next()
      if nt.kind != tkIdent:
        raise err(nt, "expected function name")
      ast.newIdent(nt.s, nt.ln, nt.col)
  p.expectPunct("(")
  var formal = ast.newTree(nkFormalParams, ast.newIdent("any"))
  var params: seq[string] = @[]
  if not p.atPunct(")"):
    while true:
      let pt = p.next()
      if pt.kind != tkIdent:
        raise err(pt, "expected parameter name")
      params.add(pt.s)
      formal.add(ast.newTree(nkIdentDefs, ast.newIdent(pt.s, pt.ln, pt.col),
        ast.newIdent("any"), ast.newEmpty()))
      if p.atPunct(","):
        discard p.next()
      else: break
  p.expectPunct(")")
  let body =
    block:
      let saved = p.loopDepth
      let savedEnv = p.tyEnv
      let savedLabels = p.labels
      p.loopDepth = 0
      p.labels = @[]
      # locals from an enclosing scope keep their types (reassignment
      # tracking stays sound); params are always `any`.
      for prm in params:
        p.tyEnv[prm] = jtUnknown
      let b = p.parseBlock()
      p.loopDepth = saved
      p.labels = savedLabels
      p.tyEnv = savedEnv
      b
  # nkProc(name, genericParams=empty, formal, body)
  ast.newTree(nkProc, name, ast.newEmpty(), formal, body)

proc forHeaderKind(p: var Parser): char =
  ## Peek the for-header shape without consuming: 'o' (`of`), 'i'
  ## (`in`), 'c' (C-style `;`), '?' (malformed). Restores lexer state;
  ## the buffer snapshot is a copy (fill() appends in place, so a bare
  ## reference would be polluted by the scan).
  let savePos = p.pos
  let saveLn = p.ln
  let saveCol = p.col
  let saveAhead = @(p.ahead)
  var depth = 0
  var r = '?'
  while true:
    let t = p.next()
    if t.kind == tkEof:
      break
    if t.kind == tkPunct and t.s in ["(", "[", "{"]:
      inc depth
    elif t.kind == tkPunct and t.s in [")", "]", "}"]:
      if depth == 0:
        break
      dec depth
    elif depth == 0:
      if t.kind == tkOf:
        r = 'o'
        break
      if t.kind == tkIn:
        r = 'i'
        break
      if t.kind == tkPunct and t.s == ";":
        r = 'c'
        break
  p.pos = savePos
  p.ln = saveLn
  p.col = saveCol
  p.ahead = saveAhead
  r

proc desugarForOf(p: var Parser, targetKind: NodeKind, target: Node,
    iterable, body: Node): Node =
  ## `for ([var|let|const] x of arr) body` (and bare `for (x of arr)`)
  ## desugared to an indexed `while` over `len(arr)`. Arrays only;
  ## `for-in` and destructuring targets are rejected by the caller.
  let arrTmp = p.freshTmp("arr")
  let idxTmp = p.freshTmp("i")
  let idxAccess = ast.newTree(nkBracket, arrTmp, idxTmp)
  let idxInc = ast.newTree(nkInfix, ast.newIdent("="), idxTmp,
    ast.newTree(nkInfix, ast.newIdent("+"), idxTmp, ast.newIntLit(1)))
  # `continue` runs the index increment first (else the loop hangs).
  let contRepl = ast.newTree(nkBlock)
  contRepl.add(idxInc)
  contRepl.add(ast.newTree(nkContinue))
  var loopBody = ast.newTree(nkBlock)
  if targetKind == nkEmpty:
    # bare identifier: assignment (undeclared names implicitly declare
    # an `any` variable in gradual mode, matching sloppy JS)
    loopBody.add(ast.newTree(nkInfix, ast.newIdent("="), target, idxAccess))
  else:
    loopBody.add(ast.newTree(targetKind, ast.newTree(nkBlock,
      ast.newTree(nkIdentDefs, target, ast.newEmpty(), idxAccess))))
  for s in body:
    loopBody.add(fixContinues(s, contRepl))
  loopBody.add(idxInc)
  let cond = ast.newTree(nkInfix, ast.newIdent("<"), idxTmp,
    ast.newTree(nkCall, ast.newIdent("len"), arrTmp))
  let whileN = ast.newTree(nkWhile, cond, loopBody)
  # Shared update node for the label transform (see C-style above).
  p.loopUpdates[cast[pointer](whileN)] = idxInc
  result = ast.newTree(nkBlock)
  result.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, arrTmp, ast.newEmpty(), iterable))))
  result.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, idxTmp, ast.newEmpty(), ast.newIntLit(0)))))
  result.add(whileN)

proc fixContinues(n: Node, repl: Node): Node =
  ## Replace loop-targeting `continue` nodes with `repl`. Used by the
  ## C-style `for`, for-of, and do-while desugars so `continue` runs the
  ## update/condition instead of hanging the loop.
  ## Replace `continue` nodes targeting the desugared loop with `repl`.
  ## Labeled continues are left alone: the label transform owns them
  ## (it runs the update itself, looked up per target loop).
  ## Does not descend into nested loops or function-likes: their
  ## `continue` statements (or compile errors, for procs) are their own.
  case n.kind
  of nkContinue:
    if n.len == 1 and n[0].kind == nkIdent:
      return n
    return repl
  of nkWhile, nkFor, nkProc, nkIterator, nkCoroutine:
    return n
  of nkBlock, nkIf:
    for i in 0 ..< n.len:
      n[i] = fixContinues(n[i], repl)
    return n
  else:
    return n

proc unsupportedMsg(what: string): string =
  what & " is not yet supported in the native engine " &
    "(run without --native to use JavaScriptCore)"

proc parseBlock(p: var Parser): Node =
  p.expectPunct("{")
  result = ast.newTree(nkBlock)
  while not p.atPunct("}"):
    if p.peek().kind == tkEof:
      raise err(p.peek(), "unexpected EOF in block")
    p.drainStmt(result, p.parseStmt())
  p.expectPunct("}")

proc parseVarDecl(p: var Parser, kind: NodeKind): Node =
  ## `let|const|var a [= init] [, ...]`. An arrow or `function`
  ## initializer makes the name a proc declaration instead of a variable
  ## (`let f = () => ...` becomes `function f() ...`; the name cannot be
  ## reassigned afterwards).
  var letBlk = ast.newTree(nkBlock)
  var hasLet = false
  var outStmts: seq[Node] = @[]
  proc flushLet() =
    if hasLet:
      outStmts.add(ast.newTree(kind, letBlk))
      letBlk = ast.newTree(nkBlock)
      hasLet = false
  while true:
    let t = p.next()
    if t.kind != tkIdent:
      raise err(t, "expected identifier in variable declaration")
    let nameNode = ast.newIdent(t.s, t.ln, t.col)
    if p.peek().kind == tkOp and p.peek().s == "=":
      discard p.next()
      if p.peek().kind == tkFunction:
        # `let f = function...` names the proc directly (same shape as
        # the arrow path; the name cannot be reassigned afterwards)
        discard p.next()
        flushLet()
        outStmts.add(p.parseFunctionDecl(nameNode))
      elif p.isArrowAhead():
        flushLet()
        outStmts.add(p.parseArrow(nameNode))
      else:
        let init = p.parseExpr()
        p.recordTy(t.s, p.inferTy(init))
        letBlk.add(ast.newTree(nkIdentDefs, nameNode, ast.newEmpty(),
          init))
        hasLet = true
    else:
      # bare `let x;` is `any` (JS undefined) in gradual mode.
      p.recordTy(t.s, jtUnknown)
      letBlk.add(ast.newTree(nkIdentDefs, nameNode, ast.newEmpty(),
        ast.newEmpty()))
      hasLet = true
    if p.peek().kind == tkPunct and p.peek().s == ",":
      discard p.next()
    else: break
  p.optSemi()
  flushLet()
  if outStmts.len == 1:
    return outStmts[0]
  result = ast.newTree(nkBlock)
  for s in outStmts: result.add(s)

proc parseStmt(p: var Parser): Node =
  # `async function` desugars to sync (no suspension yet)
  if p.peek().kind == tkIdent and p.peek().s == "async" and
      p.peekAt(1).kind == tkFunction:
    discard p.next() # async marker
    discard p.next() # function keyword
    return p.parseFunctionDecl()
  # Labels (`name: stmt`): only loop labels are supported as jump
  # targets. Anything else parses plainly and is rejected at the
  # `break`/`continue <label>` site if referenced.
  if p.peek().kind == tkIdent and p.peekAt(1).kind == tkPunct and
      p.peekAt(1).s == ":":
    let lt = p.next()
    discard p.next() # colon
    let isLoopish = p.peek().kind in {tkWhile, tkDo, tkFor}
    p.labels.add((name: lt.s, isLoop: isLoopish, ln: lt.ln, col: lt.col))
    let stmt = p.parseStmt()
    discard p.labels.pop()
    return p.applyLabel(lt, stmt, isLoopish)
  let t = p.peek()
  case t.kind
  of tkLet:
    discard p.next()
    return p.parseVarDecl(nkLet)
  of tkConst:
    discard p.next()
    return p.parseVarDecl(nkConst)
  of tkVar:
    discard p.next()
    return p.parseVarDecl(nkVar)
  of tkFunction:
    discard p.next()
    return p.parseFunctionDecl()
  of tkReturn:
    discard p.next()
    if p.atPunct(";") or p.atPunct("}") or p.peek().kind == tkEof:
      p.optSemi()
      return ast.newTree(nkReturn, ast.newEmpty())
    let e = p.parseExpr()
    p.optSemi()
    return ast.newTree(nkReturn, e)
  of tkBreak:
    let bt = p.next()
    if p.peek().kind == tkIdent and p.peek().ln == bt.ln:
      let lt = p.next()
      p.optSemi()
      let bb = ast.newTree(nkBreak, ast.newIdent(lt.s, lt.ln, lt.col))
      bb.ln = bt.ln
      bb.col = bt.col
      return p.checkLabelRef(lt, bb, isContinue = false)
    p.optSemi()
    let bb = ast.newTree(nkBreak)
    bb.ln = bt.ln
    bb.col = bt.col
    return bb
  of tkContinue:
    let ct = p.next()
    if p.peek().kind == tkIdent and p.peek().ln == ct.ln:
      let lt = p.next()
      p.optSemi()
      let cc = ast.newTree(nkContinue, ast.newIdent(lt.s, lt.ln, lt.col))
      cc.ln = ct.ln
      cc.col = ct.col
      return p.checkLabelRef(lt, cc, isContinue = true)
    p.optSemi()
    let cc = ast.newTree(nkContinue)
    cc.ln = ct.ln
    cc.col = ct.col
    return cc
  of tkIf:
    discard p.next()
    p.expectPunct("(")
    let cond = p.parseExpr()
    p.expectPunct(")")
    let thenB =
      if p.atPunct("{"): p.parseBlock()
      else: ast.newTree(nkBlock, p.parseStmt())
    if p.peek().kind == tkElse:
      discard p.next()
      let elseB =
        if p.peek().kind == tkIf: ast.newTree(nkBlock, p.parseStmt())
        elif p.atPunct("{"): p.parseBlock()
        else: ast.newTree(nkBlock, p.parseStmt())
      return ast.newTree(nkIf, cond, thenB, elseB)
    return ast.newTree(nkIf, cond, thenB)
  of tkWhile:
    discard p.next()
    p.expectPunct("(")
    let cond = p.parseExpr()
    p.expectPunct(")")
    inc p.loopDepth
    let body =
      if p.atPunct("{"): p.parseBlock()
      else: ast.newTree(nkBlock, p.parseStmt())
    dec p.loopDepth
    return ast.newTree(nkWhile, cond, body)
  of tkDo:
    discard p.next()
    inc p.loopDepth
    let body =
      if p.atPunct("{"): p.parseBlock()
      else: ast.newTree(nkBlock, p.parseStmt())
    dec p.loopDepth
    let w = p.next()
    if w.kind != tkWhile:
      raise err(w, "expected 'while' after 'do' block")
    p.expectPunct("(")
    let cond = p.parseExpr()
    p.expectPunct(")")
    p.optSemi()
    # `do s while (c)` -> `while (true) { s...; if (c) {} else break; }`
    # with `continue` -> `if (c) continue; else break`.
    var inner = ast.newTree(nkBlock)
    let contRepl = ast.newTree(nkIf, cond,
      ast.newTree(nkBlock, ast.newTree(nkContinue)),
      ast.newTree(nkBlock, ast.newTree(nkBreak)))
    for s in body: inner.add(fixContinues(s, contRepl))
    inner.add(ast.newTree(nkIf, cond,
      ast.newTree(nkBlock),
      ast.newTree(nkBlock, ast.newTree(nkBreak))))
    return ast.newTree(nkWhile, ast.newBoolLit(true), inner)
  of tkFor:
    discard p.next()
    var isAwait = false
    if p.peek().kind == tkIdent and p.peek().s == "await":
      discard p.next()
      isAwait = true
    p.expectPunct("(")
    case p.forHeaderKind()
    of 'o':
      # `for ([var|let|const] x of iter) body` (arrays only)
      var declKind = nkEmpty
      if p.peek().kind in {tkLet, tkVar, tkConst}:
        let dk = p.next()
        declKind = case dk.kind
          of tkLet: nkLet
          of tkConst: nkConst
          else: nkVar
      let tt = p.next()
      if tt.kind != tkIdent:
        raise err(tt, "for-of loop variables must be plain identifiers " &
          "(destructuring is not yet supported in the native engine)")
      let oft = p.next()
      if oft.kind != tkOf:
        raise err(oft, "expected 'of' in for-of loop")
      let iter = p.parseExpr()
      p.expectPunct(")")
      # element type is statically unknown (arrays are untyped);
      # record before the body so uses inside see it.
      p.recordTy(tt.s, jtUnknown)
      inc p.loopDepth
      let body =
        if p.atPunct("{"): p.parseBlock()
        else: ast.newTree(nkBlock, p.parseStmt())
      dec p.loopDepth
      return p.desugarForOf(declKind, ast.newIdent(tt.s, tt.ln, tt.col),
        iter, body)
    of 'i':
      # `for ([var|let|const] x in obj) body`: iterate the object's keys
      # (or array indices) via `objKeys`, then reuse the for-of desugar.
      var declKind = nkEmpty
      if p.peek().kind in {tkLet, tkVar, tkConst}:
        let dk = p.next()
        declKind = case dk.kind
          of tkLet: nkLet
          of tkConst: nkConst
          else: nkVar
      let tt = p.next()
      if tt.kind != tkIdent:
        raise err(tt, "for-in loop variables must be plain identifiers " &
          "(destructuring is not yet supported in the native engine)")
      let intok = p.next()
      if intok.kind != tkIn:
        raise err(intok, "expected 'in' in for-in loop")
      if isAwait:
        raise err(t, "'for await' is only valid with 'of' in the native engine")
      let recv = p.parseExpr()
      p.expectPunct(")")
      # for-in yields keys (strings); a reused numeric loop var decays
      # to unknown through the conflicting re-record. Record before
      # the body so uses inside see it.
      p.recordTy(tt.s, jtString)
      inc p.loopDepth
      let ibody =
        if p.atPunct("{"): p.parseBlock()
        else: ast.newTree(nkBlock, p.parseStmt())
      dec p.loopDepth
      return p.desugarForOf(declKind, ast.newIdent(tt.s, tt.ln, tt.col),
        ast.newTree(nkCall, ast.newIdent("objKeys"), recv), ibody)
    of 'c':
      if isAwait:
        raise err(t, "'for await' is only valid with 'of' in the native engine")
      var initN = ast.newEmpty()
      if not p.atPunct(";"):
        # init may be var decl or expr
        let it = p.peek()
        if it.kind in {tkLet, tkVar, tkConst}:
          discard p.next()
          let k =
            case it.kind
            of tkLet: nkLet
            of tkConst: nkConst
            else: nkVar
          initN = p.parseVarDecl(k)
          # parseVarDecl's optSemi eats the header `;`, so continue
          # directly to the condition.
        else:
          let e = p.parseExpr()
          # bare `for (;;)` has empty init: handled above via atPunct(";")
          initN = e
          p.expectPunct(";")
      else:
        discard p.next() # consume `;`
      var condN = ast.newEmpty()
      if not p.atPunct(";"):
        condN = p.parseExpr()
      p.expectPunct(";")
      var updN = ast.newEmpty()
      if not p.atPunct(")"):
        updN = p.parseExpr()
      p.expectPunct(")")
      inc p.loopDepth
      let body =
        if p.atPunct("{"): p.parseBlock()
        else: ast.newTree(nkBlock, p.parseStmt())
      dec p.loopDepth
      if initN.kind == nkEmpty and condN.kind == nkEmpty and updN.kind == nkEmpty:
        # `for (;;)` -> `while true`
        return ast.newTree(nkWhile, ast.newBoolLit(true), body)
      # VanCode `nkFor` is `for x in iter` (iterator loops), not C-style.
      # Desugar C-style `for (init; cond; upd) body` into
      # `block { init; while (condOrTrue) { body; upd; } }`.
      # A `continue` in the body runs the update first
      # (`{upd; continue}`), so counting loops terminate.
      let condOrTrue =
        if condN.kind == nkEmpty: ast.newBoolLit(true)
        else: condN
      var loopBody = ast.newTree(nkBlock)
      if updN.kind != nkEmpty:
        let contRepl = ast.newTree(nkBlock)
        contRepl.add(updN)
        contRepl.add(ast.newTree(nkContinue))
        for s in body:
          loopBody.add(fixContinues(s, contRepl))
        loopBody.add(updN)
      else:
        for s in body:
          loopBody.add(s)
      let whileN = ast.newTree(nkWhile, condOrTrue, loopBody)
      if updN.kind != nkEmpty:
        # Record the update for the label transform: generated
        # `continue`s targeting this loop must run it (shared node,
        # like for-of's shared idxInc below — codegen only reads).
        p.loopUpdates[cast[pointer](whileN)] = updN
      if initN.kind == nkEmpty:
        return whileN
      var outer = ast.newTree(nkBlock)
      outer.add(initN)
      outer.add(whileN)
      return outer
    else:
      raise err(t, "expected ';', 'in', or 'of' in for header")
  of tkPunct:
    if t.s == "{":
      return p.parseBlock()
    elif t.s == ";":
      discard p.next()
      return ast.newTree(nkDiscard, ast.newEmpty())
    else:
      let e = p.parseExpr()
      p.optSemi()
      return e
  of tkSwitch:
    discard p.next()
    p.expectPunct("(")
    let disc = p.parseExpr()
    p.expectPunct(")")
    p.expectPunct("{")
    type CaseClause = tuple[isDefault: bool, test: Node, body: Node]
    var clauses: seq[CaseClause] = @[]
    var hasDefault = false
    while not p.atPunct("}"):
      if p.peek().kind == tkEof:
        raise err(p.peek(), "unexpected end of input in switch")
      let k = p.next()
      if k.kind == tkCase:
        let test = p.parseExpr()
        p.expectPunct(":")
        clauses.add((false, test, p.parseSwitchBody()))
      elif k.kind == tkDefault:
        if hasDefault:
          raise err(k, "duplicate default clause in switch")
        hasDefault = true
        p.expectPunct(":")
        clauses.add((true, ast.newEmpty(), p.parseSwitchBody()))
      else:
        raise err(k, "expected 'case' or 'default' in switch")
    p.expectPunct("}")
    # Desugar to per-clause guarded loops over a shared done flag:
    #   __d = disc
    #   __any = (__d===V1) || (__d===V2) ...
    #   __m = false; __done = false
    #   while (!__done && (__m || __d===Vi)) { __m = true; Si'; break; }
    #   while (!__done && (__m || !__any)) { __m = true; Sd'; break; }
    # Fallthrough works via __m; `break` becomes `__done = true`.
    let inLoop = p.loopDepth > 0
    let dTmp = p.freshTmp("sw")
    let mTmp = p.freshTmp("swm")
    let doneTmp = p.freshTmp("swd")
    let anyTmp = p.freshTmp("swa")
    var outer = ast.newTree(nkBlock)
    outer.add(letDecl(dTmp, disc))
    # Dynamic discriminant (`any`-typed, e.g. a function param holding
    # a float) would hit the int-family substitution gap through infix
    # `==`; compare through the `jsEq` host proc instead.
    let dynDisc = p.inferTy(disc) == jtUnknown
    proc discEq(a, b: Node): Node =
      if dynDisc:
        ast.newTree(nkCall, ast.newIdent("jsEq"), a, b)
      else:
        ast.newTree(nkInfix, ast.newIdent("=="), a, b)
    var anyExpr: Node = ast.newBoolLit(false)
    for c in clauses:
      if not c.isDefault:
        anyExpr = ast.newTree(nkInfix, ast.newIdent("or"), anyExpr,
          discEq(dTmp, c.test))
    outer.add(letDecl(anyTmp, anyExpr))
    outer.add(letDecl(mTmp, ast.newBoolLit(false)))
    outer.add(letDecl(doneTmp, ast.newBoolLit(false)))
    for c in clauses:
      let testExpr =
        if c.isDefault:
          ast.newTree(nkPrefix, ast.newIdent("not"), anyTmp)
        else:
          discEq(dTmp, c.test)
      let cond = ast.newTree(nkInfix, ast.newIdent("and"),
        ast.newTree(nkPrefix, ast.newIdent("not"), doneTmp),
        ast.newTree(nkInfix, ast.newIdent("or"), mTmp, testExpr))
      var cbody = ast.newTree(nkBlock)
      cbody.add(ast.newTree(nkInfix, ast.newIdent("="), mTmp,
        ast.newBoolLit(true)))
      for s in c.body:
        cbody.add(fixSwitchStmt(s, doneTmp, inLoop))
      cbody.add(ast.newTree(nkBreak))
      outer.add(ast.newTree(nkWhile, cond, cbody))
    return outer
  of tkCase, tkDefault, tkTry, tkCatch, tkFinally, tkClass,
      tkExtends, tkThrow, tkImport, tkExport, tkDebugger, tkWith:
    let kt = p.next()
    if t.kind in {tkCase, tkDefault}:
      raise err(kt, "'" & kt.s & "' outside switch " &
        "(switch statements are not yet supported in the native engine)")
    raise err(kt, unsupportedMsg("'" & kt.s & "'"))
  else:
    let e = p.parseExpr()
    p.optSemi()
    return e

proc parseProgram(p: var Parser): seq[Node] =
  let blk = ast.newTree(nkBlock)
  while true:
    let t = p.peek()
    if t.kind == tkEof:
      break
    p.drainStmt(blk, p.parseStmt())
  blk.children

proc parseJsToVanCode*(code: string, sourcePath = "script.js"): Ast =
  ## Parse JS subset into a VanCode `Ast`. Raises `JsParseError`.
  var p = Parser(src: code, pos: 0, ln: 1, col: 1)
  try:
    let nodes = p.parseProgram()
    result = Ast(sourcePath: sourcePath, nodes: nodes)
  except ref JsParseError as e:
    raise e
  except CatchableError as e:
    raise (ref JsParseError)(msg: e.msg, ln: p.ln, col: p.col)
