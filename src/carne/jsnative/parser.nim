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
#   `for (x of arr)` / `for await (x of arr)`, `{ stmts }`
# - arrows: `x => e`, `(a, b) => e`, `(a, b) => { ... }`, IIFE
#   `(() => e)()`; statement `let f = (...) => ...` and
#   `let f = function ...` become named procs
# - template literals `` `a${b}c` `` (nested supported, no tagged templates)
# - `cond ? a : b`, `a ?? b`, `a?.b` / `a?.[i]` / `f?.(args)`
# - expressions: full JS precedence (`=`, `?:`, `||`, `??`, `&&`, `|`,
#   `^`, `&`, `== != === !==`, `< <= > >=`, `<< >> >>>`, `+ -`, `* / %`,
#   `**`), assignment/compound forms, unary `- + ! ~ typeof`,
#   calls, `a.b`, `a[i]`, paren-group comma sequences (via `seq2`)
# - literals: ints (decimal, `0x`/`0b`/`0o`, separators, legacy sloppy
#   octal), floats incl. exponents, "str", 'str', true/false, null,
#   undefined (-> nil). No BigInt literals (clear error).
# - comments `//` and `/* */`, semicolons optional (newline-tolerant;
#   ASI hazards like `)\\n(` split into two statements instead of
#   continuing the call — standard style unaffected)
#
# Explicitly rejected with a clear error (JSC fallback: drop `--native`):
# classes, `try/catch/finally`, `switch`, `throw`, `import/export`,
# `new`, `this`/`super`, generators/`yield`, `await`, `instanceof`,
# object spread and methods, `for-in`, `delete`/`void`, labels, tagged
# templates, regex literals (a `/` starts division). First-class proc
# values (callbacks as arguments, methods, `a?.b()` optional method
# calls) are unsupported: indirect calls do not round-trip through
# the VM yet.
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
  if p.atPunct("{"):
    for s in p.parseBlock(): body.add(s)
  else:
    body.add(ast.newTree(nkReturn, p.parseExpr()))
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
    if t.s in ["await", "yield", "void", "delete"]:
      raise err(t, "'" & t.s & "' is not yet supported in the native " &
        "engine (run without --native to use JavaScriptCore)")
    result = ast.newIdent(t.s, t.ln, t.col)
  of tkTypeof:
    discard p.next()
    # vancode's `typeof` prefix evaluates and discards (pushes nothing),
    # so desugar to the runtime `jsTypeof` dispatch instead.
    result = ast.newTree(nkCall, ast.newIdent("jsTypeof"), p.parseExpr(13))
  of tkNew, tkThis, tkSuper, tkInstanceof:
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
      # like the postfix form: misuse as a value is a compile error)
      let tg = p.next()
      if tg.kind != tkIdent:
        raise err(tg, "expected identifier after '" & t.s & "'")
      let baseOp = if t.s == "++": "+" else: "-"
      result = ast.newTree(nkInfix, ast.newIdent("="), ast.newIdent(tg.s, tg.ln, tg.col),
        ast.newTree(nkInfix, ast.newIdent(baseOp), ast.newIdent(tg.s, tg.ln, tg.col), ast.newIntLit(1)))
    else:
      raise err(t, "unexpected operator '" & t.s & "'")
  of tkEof:
    raise err(t, "unexpected end of input")
  else:
    raise err(t, "unexpected '" & t.s & "'")

proc desugarCall(callee: Node, args: seq[Node]): Node =
  # console.log / print -> echo(toStr(a) + " " + toStr(b) ...)
  # Single echo(string) overload keeps the host surface tiny.
  proc isConsoleLog(c: Node): bool =
    (c.kind == nkDot and c[0].kind == nkIdent and
      c[0].ident == "console" and c[1].kind == nkIdent and
      c[1].ident == "log") or
    (c.kind == nkIdent and c.ident == "print")
  if isConsoleLog(callee):
    if args.len == 0:
      result = ast.newTree(nkCall, ast.newIdent("echo"), ast.newStringLit(""))
    else:
      var expr = toStrCall(args[0])
      for i in 1 ..< args.len:
        let withSep = ast.newTree(nkInfix, ast.newIdent("+"), expr,
          ast.newStringLit(" "))
        expr = ast.newTree(nkInfix, ast.newIdent("+"), withSep, toStrCall(args[i]))
      result = ast.newTree(nkCall, ast.newIdent("echo"), expr)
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
      if f.kind == tkIdent:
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
        result = ast.newTree(nkCall, ast.newIdent("optGet"), result,
          ast.newStringLit(f.s))
      else:
        result = ast.newTree(nkDot, result, ast.newIdent(f.s))
    elif t.kind == tkPunct and t.s == "[":
      discard p.next()
      let idx = p.parseExpr()
      p.expectPunct("]")
      if dyn:
        result = ast.newTree(nkCall, ast.newIdent("optIdx"), result, idx)
      else:
        result = ast.newTree(nkBracket, result, idx)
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
      # native `nkPostfix` only increments int *locals* (globals and
      # any-typed counters silently do nothing), while the assignment
      # form works everywhere (locals even fold back to incL/decL).
      # Void like the prefix form; misuse as a value is a compile error.
      # Member receivers evaluate twice (documented caveat).
      discard p.next()
      let baseOp = if t.s == "++": "+" else: "-"
      if result.kind in [nkIdent, nkDot, nkBracket]:
        result = ast.newTree(nkInfix, ast.newIdent("="), result,
          ast.newTree(nkInfix, ast.newIdent(baseOp), result, ast.newIntLit(1)))
      else:
        raise err(t, "'" & t.s & "' needs an assignable target")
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
      lhs = ast.newTree(nkInfix, ast.newIdent("="), lhs, rhs)
    elif op in ["+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=", "^=",
        "<<=", ">>=", ">>>="]:
      # x OP= e  ->  x = x OP e. Bitwise and `/` go through host calls
      # (JS 32-bit/float semantics the builtins do not provide).
      case op
      of "/=":
        lhs = ast.newTree(nkInfix, ast.newIdent("="), lhs,
          ast.newTree(nkCall, ast.newIdent("jsDiv"), lhs, rhs))
      of "&=":
        lhs = ast.newTree(nkInfix, ast.newIdent("="), lhs,
          ast.newTree(nkCall, ast.newIdent("jsBitAnd"), lhs, rhs))
      of "|=":
        lhs = ast.newTree(nkInfix, ast.newIdent("="), lhs,
          ast.newTree(nkCall, ast.newIdent("jsBitOr"), lhs, rhs))
      of "^=":
        lhs = ast.newTree(nkInfix, ast.newIdent("="), lhs,
          ast.newTree(nkCall, ast.newIdent("jsBitXor"), lhs, rhs))
      of "<<=":
        lhs = ast.newTree(nkInfix, ast.newIdent("="), lhs,
          ast.newTree(nkCall, ast.newIdent("jsShl"), lhs, rhs))
      of ">>=":
        lhs = ast.newTree(nkInfix, ast.newIdent("="), lhs,
          ast.newTree(nkCall, ast.newIdent("jsShr"), lhs, rhs))
      of ">>>=":
        lhs = ast.newTree(nkInfix, ast.newIdent("="), lhs,
          ast.newTree(nkCall, ast.newIdent("jsUShr"), lhs, rhs))
      else:
        let baseOp = if op == "**=": "**" else: $op[0]
        lhs = ast.newTree(nkInfix, ast.newIdent("="), lhs,
          ast.newTree(nkInfix, ast.newIdent(baseOp), lhs, rhs))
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
  if not p.atPunct(")"):
    while true:
      let pt = p.next()
      if pt.kind != tkIdent:
        raise err(pt, "expected parameter name")
      formal.add(ast.newTree(nkIdentDefs, ast.newIdent(pt.s, pt.ln, pt.col),
        ast.newIdent("any"), ast.newEmpty()))
      if p.atPunct(","):
        discard p.next()
      else: break
  p.expectPunct(")")
  let body = p.parseBlock()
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
  result = ast.newTree(nkBlock)
  result.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, arrTmp, ast.newEmpty(), iterable))))
  result.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, idxTmp, ast.newEmpty(), ast.newIntLit(0)))))
  result.add(whileN)

proc fixContinues(n: Node, repl: Node): Node =
  ## Replace `continue` nodes targeting the desugared loop with `repl`.
  ## Does not descend into nested loops or function-likes: their
  ## `continue` statements (or compile errors, for procs) are their own.
  case n.kind
  of nkContinue:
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
        letBlk.add(ast.newTree(nkIdentDefs, nameNode, ast.newEmpty(),
          p.parseExpr()))
        hasLet = true
    else:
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
      raise err(p.peek(), unsupportedMsg("labeled break"))
    p.optSemi()
    return ast.newTree(nkBreak)
  of tkContinue:
    let ct = p.next()
    if p.peek().kind == tkIdent and p.peek().ln == ct.ln:
      raise err(p.peek(), unsupportedMsg("labeled continue"))
    p.optSemi()
    return ast.newTree(nkContinue)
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
    let body =
      if p.atPunct("{"): p.parseBlock()
      else: ast.newTree(nkBlock, p.parseStmt())
    return ast.newTree(nkWhile, cond, body)
  of tkDo:
    discard p.next()
    let body =
      if p.atPunct("{"): p.parseBlock()
      else: ast.newTree(nkBlock, p.parseStmt())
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
      let body =
        if p.atPunct("{"): p.parseBlock()
        else: ast.newTree(nkBlock, p.parseStmt())
      return p.desugarForOf(declKind, ast.newIdent(tt.s, tt.ln, tt.col),
        iter, body)
    of 'i':
      raise err(t, unsupportedMsg("`for-in`") &
        " (object key order needs the dynamic object model; use for-of " &
        "over arrays or a C-style loop)")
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
      let body =
        if p.atPunct("{"): p.parseBlock()
        else: ast.newTree(nkBlock, p.parseStmt())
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
  of tkSwitch, tkCase, tkDefault, tkTry, tkCatch, tkFinally, tkClass,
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
