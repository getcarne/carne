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
# Supported (async supported, no static import/export; runtime `require` is handled
# by the native module loader):
# - `let|const|var x = expr [, ...]`, `function f(a, b) { ... }`,
#   `return expr?;`, `break`, `continue`, `do s while (c);`
#   destructuring declarations `let|const|var {a, ...} = init` /
#   `let|const|var [a, ...] = init` (initializer required; patterns
#   share the catch-pattern machinery, defaults/nesting/rest included)
#   and assignment destructuring `([a, b] = rhs)` / `({a} = rhs)`
#   (statement and C-init position; completes undefined, unlike JS)
# - `if (c) s [else s]`, `while (c) s`, `for (init; cond; upd) s`,
#   `for (x of arr)` / `for await (x of arr)` / `for (k in obj)`,
#   with `var`/`let`/`const` plain or destructured targets
#   (`for (const [k, v] of ...)` works, incl. `Object.entries` loops;
#   bare targets assign), `switch (d)` (fallthrough, stacked cases,
#   mid-switch default), `{ stmts }`
# - arrows: `x => e`, `(a, b) => e`, `(a, b) => { ... }`, IIFE
#   `(() => e)()`; statement `let f = (...) => ...` and
#   `let f = function ...` become named procs
# - template literals `` `a${b}c` `` (nested supported, tagged templates
#   included via the `__sysTaggedParts` host mint; parts carry `raw`)
# - parameters everywhere (functions, arrows, methods, accessors):
#   defaults (fire only on `undefined`), one trailing `...rest`, and
#   destructuring patterns, all via a body-prologue desugar so plain
#   lists generate the old shape; trailing commas allowed
# - `cond ? a : b`, `a ?? b`, `a instanceof B` (RHS is any expression:
#   builtin constructors pass their name, everything else passes the
#   value, whose prototype chain `jsInstanceof` walks; String/Number/
#   Boolean stay false, no boxed values; `Error` matches the whole
#   family), `a?.b` / `a?.[i]` / `f?.(args)`
# - expressions: full JS precedence (`=`, `?:`, `||`, `??`, `&&`, `|`,
#   `^`, `&`, `== != === !==`, `< <= > >=`, `<< >> >>>`, `+ -`, `* / %`,
#   `**`), assignment/compound forms incl. logical `||=`/`&&=`/`??=`
#   (LHS re-evaluated, the compound caveat), unary `- + ! ~ typeof`,
#   calls, `a.b`, `a[i]`, paren-group comma sequences (one flat `nkTuple`),
#   spread calls `f(...a)` / `new C(...a)` / `super(...a)` (segments packed
#   via the apply/constructor host paths)
# - `Array.push(v[, ...])` / `Array.pop()`, `slice`, `concat`, `join`,
#   `indexOf` / `lastIndexOf` / `includes`, `reverse`, `shift`,
#   `unshift`, `at`, `fill`, `splice`, default `sort`, and the `String`
#   method twins below (all resolved through the `classlib` builtin
#   class table — `Object`/`Array`/`String`/`Math`/`JSON` statics plus
#   prototype members; callback methods (`map`/`filter`/`forEach`/
#   `find`/`findIndex`/`every`/`some`/`reduce`/`reduceRight`/`flatMap`)
#   and `sort(cmp)` desugar to loops invoking the callback value).
#   `[...a, b]` array spread folds through the core `arrConcat`
#   shape op with `arrSpread` sources (arrays spread one level,
#   strings by rune, protocol iterables materialize; anything else
#   raises TypeError, like JS)
# - `String` methods: `charAt`, `charCodeAt`, `slice`, `substring`,
#   `substr`, `split`, `toUpperCase`, `toLowerCase`, `trim` (+Start/End,
#   Left/Right aliases), `startsWith`, `endsWith`, `includes`,
#   `indexOf`, `lastIndexOf`, `repeat`, `padStart`, `padEnd`,
#   `replace` (string pattern, literal), `at`, `concat`, `toString`
#   (all rune-based, matching `s[i]` indexing). `slice` / `indexOf` /
#   `lastIndexOf` / `includes` / `at` / `concat` dispatch on the
#   runtime receiver type, so they work on arrays and strings alike.
# - `Object.assign` (string sources spread indices, like JS),
#   `Object.hasOwn`, `Object.fromEntries`, `Object.keys/values/entries`,
#   `void e` (yields undefined), `delete o.k` / `delete o[k]` (nil holes for
#   arrays), `new F(...)`/`new ns.C()` via `__jsNew`/class makers,
#   `{...a, b}` object spread
#   (via core `objSpread`, nil-safe) and `{[k]: v}` computed keys (via
#   core stores, receiver threaded through a tmp tuple), both folding
#   left in evaluation order; methods
#   `m() {}` (also `"m"()`, `[k]()`, `async m()`, `async [k]()`) hoist a
#   named proc stored as the value, readable, `typeof`-able, and callable
#   through the dynamic method dispatch,
# - `try { ... } catch (e)? { ... } finally? { ... }` (at least one
#   of catch/finally; `catch {}` without a binding allowed, destructured
#   object/array catch params with defaults, nesting, and trailing
#   `...rest`) and `throw expr;` (same-line expression).
#   `return`/`break`/`continue` that would leave a try region are
#   rewritten to pop the handler (plus a copy of the finally body)
#   first, so handlers never go stale. Explicit `throw` plus engine
#   defects (host `CatchableError`s as `Error`, `FieldDefect`s as
#   `TypeError` via the defect hook) convert to handler values;
#   control flow (`process.exit`, JIT retries) never converts.
# - `Error`/`TypeError`/`RangeError`/`SyntaxError`/`ReferenceError`/
#   `URIError`/`EvalError` construct `{message, name}` objects (plain
#   call or `new`); without the dynGetField flag (tests) dot reads see
#   field 0, so tests use `e["message"]`/`e["name"]`. With
#   `--stack-trace`, caught Errors also grow a `stack` property
#   (`Name: message` plus `at` frames; rethrows keep the first site).
# - labels with `break <label>` on loops, blocks, and switches and
#   `continue <label>` on loops (flag-desugared)
# - int fast path with dynamic fallback: both sides statically numeric
#   stays on int/float opcodes; anything statically-`any` (params,
#   calls, subscripts) routes through the core dynamic operator
#   (`opcDynOp` via `nkDynOp`; vancode substitutes the int family for
#   `any` and miscompiles floats otherwise)
# - literals: ints (decimal, `0x`/`0b`/`0o`, separators, legacy sloppy
#   octal), floats incl. exponents, "str", 'str', true/false, null,
#   undefined (-> nil). BigInt literals desugar to the host `__sysBigInt`
#   (see libsystem; the Nim `bigints` package backs the arithmetic).
# - comments `//` and `/* */`, a leading BOM and `#!` hashbang line are
#   skipped, semicolons optional (newline-tolerant; restricted
#   productions guarded: `return`, postfix `++`/`--`, and `=>` may not
#   cross a line terminator; a call/member chain may, like JS)
#
# - `class C [extends B] { constructor/methods/statics/fields/#priv }`
#   and class expressions, with `new C(...)` (member callees like
#   `new ns.C()` included), `this`, `super(...)`/`super.m(...)` plus
#   dynamic `super.m`/`super[k]` reads and calls, field initializers
#   (base-first), constructor object returns, static inheritance,
#   computed members, static blocks, accessors (incl. private),
#   async/generator/async-generator methods, and brand-checked
#   private fields/methods (`#x in obj` included; missing members
#   throw catchable TypeErrors). `extends` takes any expression
#   (plain names keep the compile-time super path). Unknown
#   `.m(...)` calls dispatch dynamically through the runtime method
#   lookup (same for object-literal methods)
# Explicitly rejected with a clear error:
# static `import`/`export` (deliberate: Carne is CommonJS-first) and
# `with` (illegal in strict mode anyway). (`debugger;` parses as a
# no-op.) Object-literal
# getters/setters are supported
# (accessor cells in the core, invoked on property access). Regex literals are supported (openparser/regex
# engine behind a code-unit adapter in libsystem) and lex by the
# previous-token heuristic, so a `/` after `}` or `)` is division
# while a `/` starting an operand is a literal.
# - dynamic `import(spec)` (loads through the sync CommonJS loader and
#   resolves with a namespace object: `default` plus named own keys)
# Async functions/arrows/methods and top-level await (entry scripts
# only; the program wraps in an async function at parse time) are
# supported: `await` suspends the VM context on the operand promise
# (see promises.nim). Generators (sync and async, declarations,
# expressions, object/class methods) are supported too: `yield`
# suspends via `jsOpYield` into the libsystem generator driver and
# `yield*` delegates through a desugared loop; for-of drives
# generators lazily and closes them on abrupt exit, while other
# protocol iterables materialize upfront. `Promise`, `Math`, `JSON`, `Object`, `Array`,
# `String`, `Number`, `Boolean`, `console`, `process`, and `print`
# identifiers desugar to libsystem singletons (`__sysXxx()` accessor
# calls; user bindings with those names are shadowed at use sites,
# like the timer globals); `new F(...)` on plain constructor
# functions goes through the host `__jsNew` with prototype-shaped
# instances and real `this` binding. Extracted builtin methods
# (array/string prototypes) stay BOUND to their receiver when
# extracted (deviation from JS, where they would lose `this` and
# usually throw; plain `this` in unbound calls reads undefined).
# First-class proc values (function expressions and arrows) round-trip
# through storage and dynamic dispatch. Callback methods
# desugar to loops for all receiver shapes except `require` namespaces
# (own exports win there); optional chains temp-bind the base at the
# first `?.` (evaluated once; whole-chain short-circuit), with
# per-link receiver re-reads only on optional calls (`a?.b?.c()`).
# Known desugar caveats (documented in plans/js-native-vancode.md):
# `??` evaluates
# a side-effectful LHS twice, `??` may not mix with `&&`/`||` in real JS (accepted
# here), bare assignment
# destructuring completes undefined (JS: the right-hand value), bare
# patterns only assign to existing bindings (undeclared names stay
# block-local, like all bare block-level assignments), `yield*` does
# not forward outer throw/return into the inner iterator, class
# generator-method defaults evaluate at wrapper call time (function
# generators keep JS first-`next()` timing), `++`/`--` on BigInt throw TypeError via
# the numeric fallback conversion (any BigInt-aware fallback variant
# measured ~259ms -> ~355ms on fizzbuzz_count from opt layout loss),
# `arguments` in arrows reads the arrow's
# own frame (JS inherits lexically) and in class methods includes
# the hidden `__this` slot (rest params compensate). Dynamic
# method calls bind the receiver
# to a temp (evaluated once); builtin desugars may re-evaluate it
# per step (multi-push/fold shapes), as does `super`; `new` on an
# undeclared name degrades silently
# (gradual `any`, like any undeclared call). Known backend issue:
# `arguments` inside JIT-compiled wrapper closures (console and
# bound-method wrappers) can materialize empty after tier-up, so
# hot loops over those calls blank or runError; single-shot calls
# are unaffected.

import std/[math, strutils, tables, unicode]
import ./vancode_wires
import ./classlib
import vancode/frontend/ast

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
    tkThis, tkSuper, tkDebugger, tkWith, tkPunct, tkOp, tkRegexp, tkBigInt

  Tok = object
    kind: TokKind
    s: string
    flags: string ## Regexp flags (tkRegexp tokens only).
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
    jtRequire
      ## Bound directly from a `require(...)` call: method calls on it
      ## dispatch dynamically so own fields win over builtin namesakes
      ## (`ns.parse(...)` is not JSON.parse).

  TryRegion = tuple
    ## One enclosing `try` for abrupt-exit wrapping: the region node
    ## (finally template is `node[3]`), whether its handler is still
    ## active on this path (catch bodies run with theirs popped), and
    ## the loop depth at the region boundary (a jump past a loop stays
    ## inside every region beyond it).
    node: Node
    active: bool
    depth: int

  Parser = object
    src: string
    pos: int
    ln, col: int
    ahead: seq[Tok]
      ## Token lookahead buffer (supports peekAt for arrow detection).
      ## Sliced (never mutated in place) so save/restore copies stay
      ## independent for backtracking.
    hoists: seq[Node]
      ## Gensym arrow/function-expression procs pending flush at the
      ## current statement list. Arrow values are first-class: the
      ## hoisted proc name is the value (assignments, object fields,
      ## call arguments, returns all round-trip like function
      ## expressions do).
    tmpSeq: int
      ## Counter for hygienic `__baseN` temporaries.
    patElemCount: int
      ## Element count of the most recently completed array-pattern
      ## parse (set at parseArrPat exit; callers snapshot it into
      ## locals immediately, before any further parsing).
    patHasRest: bool
      ## Whether that pattern had a trailing rest element.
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
    tryDefer: int
      ## Open `try` statements whose abrupt-exit wrapping is deferred to
      ## the outermost enclosing `try` (so nested cleanups order
      ## innermost-first). Reset to 0 inside function and arrow bodies:
      ## their `return`s never target an outer region.
    asyncDepth: int
      ## 1 inside an async function/arrow/method body (await allowed),
      ## 0 elsewhere. Reset at every function boundary like loopDepth.
    allowTopAwait: bool
      ## Entry scripts may use top-level await: the whole program is
      ## wrapped in an async function at parse end (required modules
      ## keep the loud error, matching JSC's entry-only wrap).
    hasTopAwait: bool
      ## Set when a top-level (depth 0) await was parsed.
    regexAllowed: bool
      ## Lexer heuristic state: a `/` starts a regex literal when
      ## the previously lexed token could not end an expression
      ## (updated in `fill` from the token stream).
    lastLn: int
      ## Line of the last consumed token (ASI restricted-production
      ## guards: postfix `++`/`--` must stay on the target's line).
    funcDepth: int
      ## Function-like nesting (decls, arrows, methods, static blocks):
      ## top-level await is only legal at depth 0 in entry scripts.
    ctorDepth: int
      ## 1 inside a constructor body (`new.target` parses to the
      ## hidden `__newTarget` ident there); reset at nested plain
      ## function boundaries, inherited by arrows (like JS).
    superCtx: int
      ## >0 where `super.prop` is grammatical (class member bodies,
      ## static blocks, field initializers, object-literal methods);
      ## reset at nested plain function boundaries, inherited by
      ## arrows. `super()` calls additionally require ctorDepth > 0.
    classBaseIsExpr: bool
      ## Innermost enclosing class has a non-identifier `extends`
      ## expression (super calls route to the dynamic host kinds).
    genDepth: int
      ## 1 inside a generator function/method body (`yield` allowed),
      ## 0 elsewhere. Reset at every function boundary like asyncDepth.
      ## Set when a top-level (depth 0) await was parsed.
    arrowDepth: int
      ## >0 inside arrow bodies (arguments reads rewrite to the
      ## enclosing function's captured temp, like JS lexical scope).
    argTemp: string
      ## Temp ident holding the innermost non-arrow function's
      ## `arguments` array (materialized by body prologue on demand).
    argTempUsed: bool
      ## An arrow in the current function referenced `argTemp`.
    argOffset: int
      ## Hidden leading slots in the innermost function's frame
      ## (0 plain, 1 method `__this`, 2 ctor `__this`+`__newTarget`)
      ## that `arguments` reads must skip.

type
  LitSaveState = object
    ## Lexer/parser snapshot for literal-vs-pattern rollback in
    ## parseExpr (see tryParsePatAssign reuse there).
    pos, ln, col, lastLn, tmpSeq: int
    ahead: seq[Tok]
    regexAllowed, hasTopAwait, argTempUsed: bool
    hoists: seq[Node]

proc snapshotLit(p: Parser): LitSaveState =
  LitSaveState(pos: p.pos, ln: p.ln, col: p.col, lastLn: p.lastLn,
    tmpSeq: p.tmpSeq, ahead: @(p.ahead), regexAllowed: p.regexAllowed,
    hasTopAwait: p.hasTopAwait, argTempUsed: p.argTempUsed,
    hoists: @(p.hoists))

proc restoreLit(p: var Parser, s: LitSaveState) =
  p.pos = s.pos
  p.ln = s.ln
  p.col = s.col
  p.lastLn = s.lastLn
  p.tmpSeq = s.tmpSeq
  p.ahead = s.ahead
  p.regexAllowed = s.regexAllowed
  p.hasTopAwait = s.hasTopAwait
  p.argTempUsed = s.argTempUsed
  p.hoists = s.hoists

proc lineContext*(src: string, ln, col: int, maxContext = 80): string =
  ## `<ln> | ` prefixed source window around (`ln`, `col`) with a
  ## `^` caret marker aligned under the error column.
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
  let numPrefix = $ln & " | "
  numPrefix & prefix & snippet & suffix & "\n" &
    " ".repeat(numPrefix.len + prefix.len +
      (min(relCol, line.len) - windowStart)) & "^"

proc err(t: Tok, msg: string): ref JsParseError =
  result = (ref JsParseError)(msg: msg, ln: t.ln, col: t.col)

proc isSpace(c: char): bool = c in {' ', '\t', '\r', '\n'}
proc isDigit(c: char): bool = c in {'0'..'9'}
proc isIdentStart(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '_', '$'}
proc isIdentChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '$'}

proc isWordTok(t: Tok): bool {.inline.} =
  ## A token usable as a property/member name (JS IdentifierName:
  ## reserved words are legal keys like `default`, `new`, `class`).
  t.s.len > 0 and t.kind notin {tkEof, tkPunct, tkOp, tkInt, tkFloat,
    tkString, tkTemplate, tkBigInt}

proc wordNameTok(t: Tok): Tok =
  ## Any keyword/word token as an identifier token carrying its
  ## IdentifierName text (member names may be reserved words,
  ## including escape-decoded ones like `break`).
  result = Tok(kind: tkIdent, ln: t.ln, col: t.col)
  result.s = case t.kind
    of tkBool: (if t.b: "true" else: "false")
    of tkNull: "null"
    of tkUndef: "undefined"
    else: t.s

proc jsNumKey(d: float64): string =
  ## Canonical JS Number-to-string for a numeric literal used as a
  ## property/member name (`1E+9` -> "1000000000", `0.0000001` ->
  ## "1e-7"). Nim's `$float` is already a shortest round-trip
  ## rendering; re-render its digits under the ECMA rules.
  if d != d:
    return "NaN"
  if d == Inf:
    return "Infinity"
  if d == -Inf:
    return "-Infinity"
  if d == 0.0:
    return "0"
  var s = $d
  var neg = false
  if s.startsWith("-"):
    neg = true
    s = s[1 ..< s.len]
  var expPart = 0
  let epos = s.find('e')
  if epos >= 0:
    expPart = parseInt(s[epos + 1 ..< s.len])
    s = s[0 ..< epos]
  let dot = s.find('.')
  var digits = if dot >= 0: s[0 ..< dot] & s[dot + 1 ..< s.len] else: s
  var e10 = expPart - (if dot >= 0: s.len - dot - 1 else: 0)
  while digits.len > 1 and digits[0] == '0':
    digits = digits[1 ..< digits.len]
  while digits.len > 1 and digits[^1] == '0':
    digits = digits[0 ..< digits.len - 1]
    inc e10
  let k = digits.len
  let n = k + e10
  var body: string
  if k <= n and n <= 21:
    body = digits & "0".repeat(n - k)
  elif 0 < n and n <= 21:
    body = digits[0 ..< n] & "." & digits[n ..< k]
  elif -6 < n and n <= 0:
    body = "0." & "0".repeat(-n) & digits
  else:
    body = digits[0] &
      (if k > 1: "." & digits[1 ..< k] else: "") & "e" &
      (if n - 1 >= 0: "+" else: "-") & $abs(n - 1)
  if neg: "-" & body else: body

proc isMemberNameTok(t: Tok): bool {.inline.} =
  ## A token usable after `.`: an IdentifierName or a literal-name
  ## keyword (`obj.false`, `super.null` are legal JS).
  t.kind == tkIdent or isWordTok(t) or t.kind in {tkBool, tkNull, tkUndef}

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

proc radixDigit(ch: char): int =
  if ch in '0'..'9': ord(ch) - ord('0')
  elif ch in 'a'..'f': ord(ch) - ord('a') + 10
  elif ch in 'A'..'F': ord(ch) - ord('A') + 10
  else: raise newException(ValueError, "bad digit in numeric literal")

proc parseRadixInt(digits: string, base: int): int64 =
  ## Integer literal in an explicit radix. Raises OverflowDefect
  ## past int64 range (callers fall back to float/BigInt text).
  result = 0
  for ch in digits:
    let d = radixDigit(ch)
    if d >= base:
      raise newException(ValueError, "bad digit in numeric literal")
    result = result * base.int64 + d.int64

proc radixToFloat(digits: string, base: int): float64 =
  ## Overflow fallback for huge radix literals: fold as double
  ## (matches JS Number rounding for all but pathological ties).
  result = 0
  for ch in digits:
    result = result * base.float64 + radixDigit(ch).float64

proc isOctDigit(c: char): bool = c in {'0'..'7'}

proc decodeRuneAt(s: string, pos: int): tuple[r: Rune, nextPos: int] =
  ## Decode one UTF-8 rune at byte offset `pos`; malformed bytes
  ## decode as themselves (single byte), matching byte tolerance.
  let b0 = ord(s[pos])
  if b0 < 0x80:
    return (Rune(b0), pos + 1)
  let extra = if b0 >= 0xF0: 3 elif b0 >= 0xE0: 2 elif b0 >= 0xC0: 1
    else: 0
  if extra == 0 or pos + extra >= s.len:
    return (Rune(b0), pos + 1)
  var cp = b0 and (if extra == 3: 0x07 elif extra == 2: 0x0F else: 0x1F)
  for i in 1 .. extra:
    let bx = ord(s[pos + i])
    if bx < 0x80 or bx > 0xBF:
      return (Rune(b0), pos + 1)
    cp = (cp shl 6) or (bx and 0x3F)
  (Rune(cp), pos + extra + 1)

proc isIdentStartRune(r: Rune): bool =
  ## Approximation of ID_Start: ASCII letters/`_`/`$`, plus non-ASCII
  ## runes outside the punctuation/symbol/emoji blocks.
  let cp = int32(r)
  if cp < 0x80:
    return chr(cp) in {'a'..'z', 'A'..'Z', '_', '$'}
  if cp in {0x2118'i32, 0x212E'i32, 0x309B'i32, 0x309C'i32}:
    # Other_ID_Start codepoints inside otherwise-excluded blocks.
    return true
  if cp in 0x2000'i32..0x2FFF'i32:
    return false
  if cp in 0x3000'i32..0x303F'i32:
    return false
  if cp in 0x1F000'i32..0x1FAFF'i32:
    return false
  if cp in 0xFE00'i32..0xFE0F'i32:
    return false
  true

proc isIdentContinueRune(r: Rune): bool =
  ## Approximation of ID_Continue: start runes plus ASCII digits,
  ## ZWNJ/ZWJ, and combining marks.
  let cp = int32(r)
  if cp < 0x80:
    return chr(cp) in {'a'..'z', 'A'..'Z', '0'..'9', '_', '$'}
  if isIdentStartRune(r):
    return true
  cp == 0x200C'i32 or cp == 0x200D'i32 or
    (cp >= 0x300'i32 and cp <= 0x36F'i32) or
    # ID_Continue marks inside the start-excluded blocks above
    # (Mn/Mc ranges from the Unicode 14 tables, plus the
    # Other_ID_Continue underties).
    (cp >= 0x20D0'i32 and cp <= 0x20F0'i32) or
    (cp >= 0x2CEF'i32 and cp <= 0x2CF1'i32) or
    cp == 0x2D7F'i32 or
    (cp >= 0x2DE0'i32 and cp <= 0x2DFF'i32) or
    (cp >= 0x302A'i32 and cp <= 0x302F'i32) or
    cp in {0x203F'i32, 0x2040'i32, 0x2054'i32}

proc decodeIdentEscape(s: string, pos: int, ln, col: int):
    tuple[r: Rune, nextPos: int] =
  ## Decode a `\uXXXX`/`\u{...}` identifier escape at byte `pos`
  ## (the caller verified the `\u` prefix).
  proc bad(): ref JsParseError =
    err(Tok(kind: tkIdent, ln: ln, col: col),
      "bad unicode escape in identifier")
  var j = pos + 2
  if j < s.len and s[j] == '{':
    inc j
    var hex = ""
    while j < s.len and s[j] != '}':
      hex.add(s[j])
      inc j
    if j >= s.len or hex.len == 0 or hex.len > 6:
      raise bad()
    for ch in hex:
      if ch notin HexDigits:
        raise bad()
    let cp = fromHex[int](hex)
    if cp > 0x10FFFF:
      raise bad()
    (Rune(cp), j + 1)
  else:
    if pos + 5 >= s.len:
      raise bad()
    for k in 2 .. 5:
      if s[pos + k] notin HexDigits:
        raise bad()
    (Rune(fromHex[int](s[pos + 2 .. pos + 5])), pos + 6)

proc scanIdent(p: Parser): tuple[word: string, after: int] =
  ## Scan an identifier at the lexer position: ASCII fast path plus
  ## Unicode runes and `\uXXXX`/`\u{...}` escapes (decoded into the
  ## word, like JS IdentifierName). Returns an empty word without
  ## consuming when the next char cannot start an identifier.
  let s = p.src
  if p.pos >= s.len:
    return ("", p.pos)
  var j = p.pos
  var w = ""
  var first = true
  while j < s.len:
    if s[j] == '\\' and j + 1 < s.len and s[j + 1] == 'u':
      let (r, after) = decodeIdentEscape(s, j, p.ln, p.col)
      let ok = if first: isIdentStartRune(r) else: isIdentContinueRune(r)
      if not ok:
        raise err(Tok(kind: tkIdent, ln: p.ln, col: p.col),
          "invalid unicode escape in identifier")
      w.add(toUTF8(r))
      j = after
      first = false
      continue
    let (r, after) = decodeRuneAt(s, j)
    let ok = if first: isIdentStartRune(r) else: isIdentContinueRune(r)
    if not ok:
      break
    w.add(s[j ..< after])
    j = after
    first = false
  if w.len == 0:
    ("", p.pos)
  else:
    (w, j)

proc readTok(p: var Parser): Tok =
  p.skipWsAndComments()
  result = Tok(kind: tkEof, ln: p.ln, col: p.col)
  if p.pos >= p.src.len:
    return
  let startLn = p.ln
  let startCol = p.col
  let c = p.src[p.pos]
  # regex literals (only where an operand can start; tracked by
  # `regexAllowed` from the previously lexed token)
  if c == '/' and p.regexAllowed and p.pos + 1 < p.src.len and
      p.src[p.pos + 1] notin {'/', '*'}:
    var i = p.pos + 1
    var inClass = false
    var classFresh = false
    var closed = false
    while i < p.src.len:
      let ch = p.src[i]
      if ch == '\n':
        break
      if ch == '\\':
        inc i, 2
        classFresh = false
        continue
      if inClass:
        if ch == ']' and not classFresh:
          inClass = false
        elif ch != '^':
          classFresh = false
        inc i
        continue
      if ch == '[':
        inClass = true
        classFresh = true
      elif ch == '/':
        closed = true
        break
      inc i
    if not closed:
      raise (ref JsParseError)(msg: "unterminated regular expression " &
        "literal", ln: startLn, col: startCol)
    let pattern = p.src[p.pos + 1 ..< i]
    inc p.col, (i + 1) - p.pos
    p.pos = i + 1
    var flags = ""
    while p.pos < p.src.len and p.src[p.pos] in {'a'..'z', 'A'..'Z'}:
      flags.add(p.src[p.pos])
      inc p.pos
      inc p.col
    return Tok(kind: tkRegexp, s: pattern, flags: flags,
      ln: startLn, col: startCol)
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
        of 'b': s.add('\b')
        of 'f': s.add('\f')
        of 'v': s.add('\v')
        of '\\': s.add('\\')
        of '"': s.add('"')
        of '\'': s.add('\'')
        of '0'..'7':
          # Sloppy octal escape (Annex B): `\0` alone is NUL when not
          # followed by an octal digit; up to 3 digits when the first
          # is 0-3, else 2. `\8`/`\9` stay literal via the else arm.
          var oval = ord(nx) - ord('0')
          let maxDig = if nx <= '3': 3 else: 2
          var ndig = 1
          while ndig < maxDig and p.pos + 1 + ndig < p.src.len and
              p.src[p.pos + 1 + ndig] in '0'..'7':
            oval = oval * 8 + (ord(p.src[p.pos + 1 + ndig]) - ord('0'))
            inc ndig
          s.add(chr(oval))
          inc p.pos, ndig - 1
          inc p.col, ndig - 1
        of '\n': discard # line continuation
        of '\r':
          if p.pos + 2 < p.src.len and p.src[p.pos+2] == '\n':
            inc p.pos
            inc p.col
        of 'x':
          if p.pos + 3 >= p.src.len or p.src[p.pos+2] notin HexDigits or
              p.src[p.pos+3] notin HexDigits:
            raise err(Tok(kind: tkString, ln: startLn, col: startCol),
              "bad hex escape in string literal")
          s.add(chr(fromHex[int](p.src[p.pos+2 .. p.pos+3])))
          inc p.pos, 2
          inc p.col, 2
        of 'u':
          if p.pos + 2 < p.src.len and p.src[p.pos+2] == '{':
            var j = p.pos + 3
            var hex = ""
            while j < p.src.len and p.src[j] != '}':
              hex.add(p.src[j])
              inc j
            if j >= p.src.len or hex.len == 0 or hex.len > 6:
              raise err(Tok(kind: tkString, ln: startLn, col: startCol),
                "bad unicode escape in string literal")
            for c in hex:
              if c notin HexDigits:
                raise err(Tok(kind: tkString, ln: startLn, col: startCol),
                  "bad unicode escape in string literal")
            let cp = fromHex[int](hex)
            if cp > 0x10FFFF:
              raise err(Tok(kind: tkString, ln: startLn, col: startCol),
                "bad unicode escape in string literal")
            s.add(toUTF8(Rune(cp)))
            let adv = (j + 1) - p.pos - 2
            inc p.pos, adv
            inc p.col, adv
          else:
            if p.pos + 5 >= p.src.len:
              raise err(Tok(kind: tkString, ln: startLn, col: startCol),
                "bad unicode escape in string literal")
            for k in 2..5:
              if p.src[p.pos+k] notin HexDigits:
                raise err(Tok(kind: tkString, ln: startLn, col: startCol),
                  "bad unicode escape in string literal")
            let cp = fromHex[int](p.src[p.pos+2 .. p.pos+5])
            s.add(toUTF8(Rune(cp)))
            inc p.pos, 4
            inc p.col, 4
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
        # BigInt literal: validate digit ranges only (values may
        # exceed int64; the package canonicalizes at evaluation),
        # then hand the text to __sysBigInt.
        for ch in digits:
          var d = -1
          try:
            d = radixDigit(ch)
          except ValueError:
            discard
          if d < 0 or d >= base:
            raise (ref JsParseError)(msg: "bad numeric literal",
              ln: startLn, col: startCol)
        let text = p.src[p.pos .. p.pos + 1] & digits
        inc p.col, (j + 1) - p.pos
        p.pos = j + 1
        return Tok(kind: tkBigInt, s: text, ln: startLn, col: startCol)
      try:
        let v = parseRadixInt(digits, base)
        inc p.col, j - p.pos
        p.pos = j
        return Tok(kind: tkInt, i: v, ln: startLn, col: startCol)
      except OverflowDefect:
        inc p.col, j - p.pos
        p.pos = j
        return Tok(kind: tkFloat, f: radixToFloat(digits, base),
          ln: startLn, col: startCol)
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
      if hasDot:
        raise (ref JsParseError)(msg: "bad numeric literal",
          ln: startLn, col: startCol)
      let text = p.src[p.pos ..< j].replace("_", "")
      inc p.col, (j + 1) - p.pos
      p.pos = j + 1
      return Tok(kind: tkBigInt, s: text, ln: startLn, col: startCol)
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
        except OverflowDefect:
          let width = j - p.pos
          inc p.pos, width
          inc p.col, width
          return Tok(kind: tkFloat, f: radixToFloat(lex, 8),
            ln: startLn, col: startCol)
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
  let (identWord, identAfter) = p.scanIdent()
  if identWord.len > 0:
    let w = identWord
    inc p.col, identAfter - p.pos
    p.pos = identAfter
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
  if three in ["===", "!==", ">>>", "<<=", ">>=", "**=", "||=", "&&=", "??="]:
    inc p.pos, 3
    inc p.col, 3
    return Tok(kind: tkOp, s: three, ln: startLn, col: startCol)
  let two = if p.pos + 1 < p.src.len: p.src[p.pos .. p.pos+1] else: ""
  if two in ["==", "!=", "<=", ">=", "&&", "||", "+=", "-=", "*=", "/=",
      "%=", "++", "--", "**", "<<", ">>", "=>", "??", "&=", "|=", "^="]:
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

proc regexAllowedAfter(t: Tok): bool {.inline.} =
  ## Whether a `/` right after `t` can start a regex literal: true
  ## unless `t` could end an expression (then `/` is division).
  ## `}` counts as expression-start (statement position wins over
  ## object-literal division, which is vanishingly rare).
  case t.kind
  of tkIdent, tkInt, tkFloat, tkString, tkTemplate, tkBool, tkNull,
      tkUndef, tkThis, tkSuper, tkRegexp, tkBigInt:
    false
  of tkPunct:
    t.s notin [")", "]", "."]
  of tkOp:
    t.s notin ["++", "--"]
  else:
    true

proc fill(p: var Parser, n: int) {.inline.} =
  while p.ahead.len < n:
    let t = p.readTok()
    p.ahead.add(t)
    p.regexAllowed = regexAllowedAfter(t)
    if t.kind == tkIdent and t.s == "yield" and p.genDepth > 0:
      # `yield /re/` in a generator: the slash starts the operand.
      p.regexAllowed = true
    elif t.kind == tkIdent and t.s == "await" and
        (p.asyncDepth > 0 or (p.allowTopAwait and p.funcDepth == 0)):
      p.regexAllowed = true

proc peekAt(p: var Parser, i: int): Tok =
  p.fill(i + 1)
  p.ahead[i]

proc peek(p: var Parser): Tok {.inline.} =
  p.peekAt(0)

proc next(p: var Parser): Tok =
  p.fill(1)
  result = p.ahead[0]
  p.lastLn = result.ln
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
proc desugarYieldStar(p: var Parser, operand: Node): Node
proc wrapExits(p: var Parser, n: Node, regions: seq[TryRegion],
  relDepth: int): Node
proc parsePrimary(p: var Parser): Node
proc parsePostfix(p: var Parser, base: Node): Node
proc parseBlock(p: var Parser): Node
proc parseVarDecl(p: var Parser, kind: NodeKind): Node
proc parseFunctionDecl(p: var Parser, nameOpt: Node = nil,
    isAsync: bool = false, accessorKind: string = "",
    isGen: bool = false, superAllowed: bool = false): Node
proc parseClassDecl(p: var Parser, allowAnonymous: bool = false,
    asExpr: bool = false): Node
proc parseArrow(p: var Parser, nameOpt: Node): Node
proc parseArrowValue(p: var Parser): Node
proc parseFunctionExpr(p: var Parser, isAsync: bool = false): Node
proc isArrowAhead(p: var Parser): bool
proc isArrowParenAheadFrom(p: var Parser): bool
proc flushHoists(p: var Parser): seq[Node]
proc toStrCall(a: Node): Node
proc desugarCall(callee: Node, args: seq[Node]): Node
proc fixContinues(n: Node, repl: Node): Node
proc assignDesugar(target, rhs: Node): Node
proc copyTree(n: Node): Node
proc parseCallArgs(p: var Parser,
  openConsumed = false): seq[tuple[node: Node, spread: bool]]
proc foldSpreadArgs(segs: seq[tuple[node: Node, spread: bool]]): Node
proc segsHasSpread(segs: seq[tuple[node: Node, spread: bool]]): bool
proc plainArgNodes(segs: seq[tuple[node: Node, spread: bool]]): seq[Node]
proc spreadPlainCall(p: var Parser, callee: Node,
  segs: seq[tuple[node: Node, spread: bool]]): Node
proc spreadMethodCall(p: var Parser, recv, keyNode: Node,
  segs: seq[tuple[node: Node, spread: bool]]): Node
proc privSpreadCall(p: var Parser, recv, nameLit: Node,
  segs: seq[tuple[node: Node, spread: bool]]): Node
proc spreadFirstArgCall(p: var Parser,
  segs: seq[tuple[node: Node, spread: bool]], emptyVal: Node,
  callOf: proc (first: Node): Node {.closure.}): Node
proc parseCommaExpr(p: var Parser): Node

proc flushHoists(p: var Parser): seq[Node] =
  ## Take pending gensym arrow procs, clearing the list.
  result = p.hoists
  p.hoists = @[]

proc drainStmt(p: var Parser, blk: Node, s: Node) =
  ## Append a parsed statement plus its pending hoists (hoists
  ## first) to a statement-list block.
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

proc patOpNode(op: string, operands: varargs[Node]): Node =
  ## Core pattern/spread shape operation (`nkPatOp` -> `opcPatOp`):
  ## destructuring roots, spread sources, array tails, object rest,
  ## single-source object spread, is-array.
  result = ast.newTree(nkPatOp, ast.newIdent(op))
  for o in operands:
    result.add(o)

proc objMergeFlush(pending: var seq[Node], acc: var Node) =
  ## Fold one static colon-run of an object literal into the merge chain
  ## (`objSpread(acc, lit)`), or start it when this is the first run.
  if pending.len == 0:
    return
  let lit = ast.newTree(nkObjectStorage)
  for c in pending: lit.add(c)
  pending = @[]
  if acc == nil:
    acc = lit
  else:
    acc = patOpNode("objSpread", acc, lit)

proc objMergeSpread(acc: var Node, pending: var seq[Node], se: Node) =
  ## Fold one `...s` spread (`objSpread(acc, s)`, nil-safe like JS).
  objMergeFlush(pending, acc)
  if acc == nil:
    acc = ast.newTree(nkObjectStorage)
  acc = patOpNode("objSpread", acc, se)

proc objMergeAcc(p: var Parser, acc: var Node, pending: var seq[Node],
    entry: Node) =
  ## Fold one computed-key accessor entry via a define-accessor step,
  ## mirroring `objMergeDyn`: `((t = acc), defineAcc(t, k, get, set),
  ## t)`. `entry` is an `nkObjAccessor` whose key child is an
  ## `nkBracket` wrapping the key expression.
  objMergeFlush(pending, acc)
  var base = acc
  if base == nil:
    base = ast.newTree(nkObjectStorage)
  let t = p.freshTmp("obj")
  let tId = ast.newIdent(t.ident)
  let bindStep = ast.newTree(nkInfix, ast.newIdent("="), tId, base)
  let keyExpr = entry[0]
  let defStep = ast.newTree(nkObjDefineAccessor, ast.newIdent(t.ident),
    if keyExpr.kind == nkBracket and keyExpr.len >= 1:
      keyExpr[0]
    else:
      keyExpr,
    entry[1], entry[2])
  var step = ast.newTree(nkTuple)
  step.add(bindStep)
  step.add(defStep)
  step.add(ast.newIdent(t.ident))
  acc = step

proc objMergeDyn(p: var Parser, acc: var Node, pending: var seq[Node],
    k, v: Node) =
  ## Fold one dynamic part (`{[k]: v}` key or computed method) via a
  ## core store. `SetDyn` completes with the stored value (not the
  ## receiver), so thread it explicitly: `((t = acc), t[k] = v, t)`.
  ## The tuple evaluates left to right exactly once and yields the
  ## receiver, keeping source order for interleaved spreads/statics.
  objMergeFlush(pending, acc)
  var base = acc
  if base == nil:
    base = ast.newTree(nkObjectStorage)
  let t = p.freshTmp("obj")
  let tId = ast.newIdent(t.ident)
  let bindStep = ast.newTree(nkInfix, ast.newIdent("="), tId, base)
  let store = ast.newTree(nkInfix, ast.newIdent("="),
    ast.newTree(nkBracket, ast.newIdent(t.ident), k), v)
  var step = ast.newTree(nkTuple)
  step.add(bindStep)
  step.add(store)
  step.add(ast.newIdent(t.ident))
  acc = step

proc letDecl(name, val: Node): Node =
  ## `let name = val` declaration node.
  ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, name, ast.newEmpty(), val)))

type PatBind = enum
  pbLet, pbConst, pbVar, pbAssign
  ## How pattern-bound names materialize: a declaration of the given
  ## kind, or a plain assignment in assign mode (bare for-targets and
  ## assignment patterns reuse the enclosing scope; nested temps are
  ## still declared).

proc bindNode(mode: PatBind, name, val: Node): Node =
  ## One bound name as a statement: declaration or assignment.
  if mode == pbAssign:
    return ast.newTree(nkInfix, ast.newIdent("="), name, val)
  let kind = case mode
    of pbConst: nkConst
    of pbVar: nkVar
    else: nkLet
  ast.newTree(kind, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, name, ast.newIdent("any"), val)))

# forward decls (patterns are parsed by for/var/assign sites above
# the definitions below)
proc parseObjPat(p: var Parser, src: Node, stmts: var seq[Node],
  pos: Tok, mode: PatBind)
proc parseArrPat(p: var Parser, src: Node, stmts: var seq[Node],
  pos: Tok, mode: PatBind)
proc patNilGuard(src: Node, pos: Tok): Node
proc patArrGuard(src: Node, pos: Tok): Node
proc recordPatNames(p: var Parser, stmts: seq[Node])

proc fixSwitchStmt(n: Node, doneIdent: Node, inLoop: bool): Node =
  ## Rewrite switch-body `break` to `done = true` (the switch's own
  ## break). With an enclosing loop, `continue` becomes
  ## `{done = true; continue}` (the per-clause while would otherwise
  ## swallow it); without one it is a compile error, like JS.
  ## Does not descend into nested loops or function-likes: their
  ## `break`/`continue` statements belong to them.
  case n.kind
  of nkBreak:
    # Only bare breaks claim the switch; labelled breaks (loop and
    # block/switch labels) pass through for the label transform.
    if n.len > 0:
      return n
    return ast.newTree(nkInfix, ast.newIdent("="), doneIdent,
      ast.newBoolLit(true))
  of nkContinue:
    if n.len > 0:
      return n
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
  of nkTry:
    # A `break` that leaves a try region was wrapped at parse time
    # (`block(TryEnd, [finally,] break)`); the switch dispatch still has
    # to observe it, so descend (the wrapper block below is transparent
    # to the `nkBlock` arm, keeping the pop/cleanup siblings in place).
    for i in [0, 2, 3]:
      n[i] = fixSwitchStmt(n[i], doneIdent, inLoop)
    return n
  of nkBlock, nkIf:
    # A try-exit wrapper (`block(TryEnd, [finally,] jump)`) whose jump
    # is claimed by this switch. A claimed `break` becomes a plain
    # `done = true` with no transfer, so control falls through to the
    # try's own normal epilogue (which pops the handler and runs the
    # finally inline): drop the whole wrapper. A claimed `continue`
    # still transfers out of the clause loop, skipping that epilogue,
    # so keep the pop and the finally copy around the converted jump.
    if n.kind == nkBlock and n.len >= 2 and n[0].kind == nkTryEnd and
        n[^1].kind in {nkBreak, nkContinue} and n[^1].len == 0:
      if n[^1].kind == nkBreak:
        return ast.newTree(nkInfix, ast.newIdent("="), doneIdent,
          ast.newBoolLit(true))
      if not inLoop:
        raise err(Tok(kind: tkIdent, ln: n[^1].ln, col: n[^1].col),
          "'continue' outside of a loop")
      var unb = ast.newTree(nkBlock)
      for i in 0 ..< n.len-1:
        unb.add(n[i])
      unb.add(ast.newTree(nkInfix, ast.newIdent("="), doneIdent,
        ast.newBoolLit(true)))
      unb.add(n[^1])
      return unb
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
  ## in scope; `continue` additionally needs a loop label (`break`
  ## to block/switch labels desugars in `applyLabel`). Returns the
  ## node with its label child attached; the enclosing labeled
  ## statement consumes it during its transform.
  let idx = p.findLabel(lt.s)
  if idx < 0:
    raise err(lt, "undefined label '" & lt.s & "'")
  if isContinue and not p.labels[idx].isLoop:
    raise err(lt, "'continue " & lt.s & "' needs a loop label in the " &
      "Carne engine")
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
  of nkEmpty..nkNil:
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
  of nkEmpty..nkNil:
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

proc collectTrailingWhiles(n: Node, acc: var seq[Node]) =
  ## Trailing loop(s) of a desugared loop statement: the indexed and
  ## iterator branches of for-of both end in their `while`.
  if n == nil:
    return
  if n.kind == nkWhile:
    acc.add(n)
    return
  if n.kind == nkBlock and n.len > 0:
    collectTrailingWhiles(n[^1], acc)
    return
  if n.kind == nkIf and n.len >= 3:
    collectTrailingWhiles(n[1], acc)
    collectTrailingWhiles(n[2], acc)

proc applyLabel(p: var Parser, lt: Tok, stmt: Node, isLoop: bool): Node =
  ## Transform `label: stmt`. Unreferenced labels vanish (the statement
  ## parses plainly). Referenced loop labels get flag-based
  ## break/continue propagation (vancode `break`/`continue` only see
  ## the innermost loop); referenced block/switch labels wrap the
  ## body in a done-flag loop so `break <label>` exits it.
  var needBrk = false
  var needCont = false
  collectLabelRefs(stmt, lt.s, needBrk, needCont)
  if not needBrk and not needCont:
    return stmt
  if not isLoop:
    # Block/switch label: `break <label>` only (`continue` needs a
    # loop and already errors at the continue site). Wrap the body
    # in `while (!done) { ... }`: labelXf turns a target-level break
    # into a plain break (exiting the wrapper) and deeper breaks
    # into flag+break cascades consumed by the appended checks.
    if needCont:
      raise err(lt, "'continue " & lt.s & "' needs a loop label in the " &
        "Carne engine")
    let brk = ast.newIdent("__brk" & lt.s & $p.tmpSeq)
    inc p.tmpSeq
    let body2 = labelXf(p, stmt, lt.s, brk, brk, needBrk = true,
      needCont = false, depth = 0, tUpd = nil)
    var whBody = ast.newTree(nkBlock)
    whBody.add(body2)
    result = ast.newTree(nkBlock)
    result.add(letDecl(brk, ast.newBoolLit(false)))
    result.add(ast.newTree(nkWhile,
      ast.newTree(nkPrefix, ast.newIdent("not"), brk), whBody))
    return result
  # Locate the target loop(s): the statement itself, or the trailing
  # `while`(s) of a for-desugar wrapper block (init/let decls first;
  # for-of has indexed and iterator branches, each ending in one).
  var targets: seq[Node] = @[]
  collectTrailingWhiles(stmt, targets)
  if targets.len == 0:
    raise err(lt, "label '" & lt.s & "' is on a non-loop statement: " &
      "labeled jumps need a loop or block target in the Carne engine")
  let brk = ast.newIdent("__brk" & lt.s & $p.tmpSeq)
  inc p.tmpSeq
  let cont = ast.newIdent("__cont" & lt.s & $p.tmpSeq)
  inc p.tmpSeq
  # Transform only the target body: checks appended after the target
  # itself would break/continue the enclosing context (which owns no
  # flag), and only the body can hold label references. Desugared loops
  # (C-style/for-of) carry their update in `loopUpdates` so generated
  # `continue`s run it, like `fixContinues` does for plain ones.
  for target in targets:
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

proc desugarInstanceof(lhs, rhs: Node, t: Tok): Node =
  ## `a instanceof B`. Builtin constructors (the class table plus
  ## primitives/Function and the value-kind ctors below) pass their
  ## name (runtime checks the value kind); anything else passes the
  ## RHS value itself (user classes evaluate to their runtime class
  ## object, whose brand chain `jsInstanceof` walks; Promise
  ## likewise passes its constructor object). Relational precedence
  ## (binds like `<`), left-associative via the caller loop.
  if rhs.kind != nkIdent:
    # Arbitrary RHS expression (`x instanceof ns.C`, `x instanceof f()`):
    # the value itself rides to `jsInstanceof`, which handles class-meta
    # cells, plain constructor functions, and the Promise constructor.
    return ast.newTree(nkCall, ast.newIdent("jsInstanceof"), lhs, rhs)
  if rhs.ident in ["Date", "Uint8Array", "Uint8ClampedArray",
      "ArrayBuffer", "RegExp", "DataView"]:
    return ast.newTree(nkCall, ast.newIdent("jsInstanceof"), lhs,
      ast.newStringLit(rhs.ident))
  if not classlib.isBuiltinCtor(rhs.ident):
    return ast.newTree(nkCall, ast.newIdent("jsInstanceof"), lhs, rhs)
  ast.newTree(nkCall, ast.newIdent("jsInstanceof"), lhs,
    ast.newStringLit(rhs.ident))

proc desugarOptCall(callee: Node, args: seq[Node]): Node =
  ## `f?.(args)` with ident callee -> `if (f == nil) nil else f(args)`.
  ast.newTree(nkIf,
    ast.newTree(nkInfix, ast.newIdent("=="), callee, ast.newNil()),
    ast.newTree(nkBlock, ast.newNil()),
    ast.newTree(nkBlock, desugarCall(callee, args)))

proc isDynSubscript(n: Node): bool =
  ## Whether `n` is a dynamic subscript read (`a[i]`). The compare
  ## peephole threads a shared base through a tmp, so re-reading the
  ## base is never needed: pure, single evaluation either way.
  n.kind == nkBracket and n.len == 2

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
  ## Assignment: `a[i] = v` and `o.k = v` stay a plain core `=`
  ## (lowered to the nil-throwing `opcSetDyn` store under `dynSetField`,
  ## which completes with the assigned value, like JS); `this.#x = v`
  ## parses to a host read call, rewritten to `jsPrivSet` here.
  if target.kind == nkCall and target[0].kind == nkIdent and
      target[0].ident == "jsPrivGet" and target.len == 4:
    return ast.newTree(nkCall, ast.newIdent("jsPrivSet"),
      target[1], target[2], target[3], rhs)
  ast.newTree(nkInfix, ast.newIdent("="), target, rhs)

proc isPrivTarget(n: Node): bool =
  ## Whether `n` is a private-field read call (`jsPrivGet` shape from
  ## the `.#x` parse), the target shape of `++`/`--` desugaring.
  n.kind == nkCall and n.len == 4 and n[0].kind == nkIdent and
    n[0].ident == "jsPrivGet"

proc incDesugar(p: var Parser, target: Node, op: string,
    prefix: bool): Node =
  ## `++`/`--` on a private field: read old value, write +/-1
  ## through `jsPrivSet`. Postfix completes with the old value via
  ## a temp tuple. The receiver subtree evaluates twice (in the
  ## read and the write), a documented deviation like `?.`.
  let readNode = ast.newTree(nkCall, ast.newIdent("jsPrivGet"),
    target[1], target[2], target[3])
  let newVal = ast.newTree(nkInfix,
    ast.newIdent($op[0]), readNode, ast.newIntLit(1))
  let writeNode = assignDesugar(target, newVal)
  if prefix:
    writeNode
  else:
    let tmp = p.freshTmp("old")
    var tup = ast.newTree(nkTuple)
    tup.add(ast.newTree(nkInfix, ast.newIdent("="),
      ast.newIdent(tmp.ident), readNode))
    tup.add(writeNode)
    tup.add(ast.newIdent(tmp.ident))
    tup

proc isPureMemberPart(n: Node): bool =
  ## Receiver/key subtrees with no evaluation side effects.
  n.kind in {nkIdent, nkInt, nkFloat, nkString, nkBool, nkNil}

proc tempBindCompoundTarget(p: var Parser,
    lhs: Node): tuple[binds: seq[Node], target: Node] =
  ## Bind a compound-assignment target's receiver/key to temps so
  ## they evaluate exactly once (JS evaluates the reference once,
  ## then the RHS, then reads). Pure parts stay inline.
  result.target = lhs
  if lhs.kind == nkDot and lhs.len == 2:
    if not isPureMemberPart(lhs[0]):
      let tmp = p.freshTmp("rcv")
      let tmpId = ast.newIdent(tmp.ident, lhs[0].ln, lhs[0].col)
      result.binds.add(ast.newTree(nkInfix, ast.newIdent("="), tmpId, lhs[0]))
      result.target = ast.newTree(nkDot, tmpId, copyTree(lhs[1]))
  elif lhs.kind == nkBracket and lhs.len == 2:
    var recv = lhs[0]
    var key = lhs[1]
    if not isPureMemberPart(recv):
      let tmp = p.freshTmp("rcv")
      let tmpId = ast.newIdent(tmp.ident, recv.ln, recv.col)
      result.binds.add(ast.newTree(nkInfix, ast.newIdent("="), tmpId, recv))
      recv = tmpId
    if not isPureMemberPart(key):
      let tmp = p.freshTmp("key")
      let tmpId = ast.newIdent(tmp.ident, key.ln, key.col)
      result.binds.add(ast.newTree(nkInfix, ast.newIdent("="), tmpId, key))
      key = tmpId
    if result.binds.len > 0:
      result.target = ast.newTree(nkBracket, recv, key)
  elif isPrivTarget(lhs):
    if not isPureMemberPart(lhs[1]):
      let tmp = p.freshTmp("rcv")
      let tmpId = ast.newIdent(tmp.ident, lhs[1].ln, lhs[1].col)
      result.binds.add(ast.newTree(nkInfix, ast.newIdent("="), tmpId, lhs[1]))
      result.target = ast.newTree(nkCall, ast.newIdent("jsPrivGet"),
        tmpId, copyTree(lhs[2]), copyTree(lhs[3]))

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

proc isRequireCall(n: Node): bool =
  ## `require(...)` plain-name call shape (initializer/assignment RHS).
  n.kind == nkCall and n.len >= 1 and n[0].kind == nkIdent and
    n[0].ident == "require"

# Loop-carried type decay: a condition is parsed (and its static
# int/float infix choices baked) before the body assigns anything,
# but it re-executes after those assignments. If the body decays a
# variable the condition read as int/float (conflicting re-record),
# the baked choices are unsound, so the condition is re-parsed
# under the decayed environment (fresh throwaway parser there).
proc tyEnvSnapshot(p: Parser): Table[string, JsTy]

proc reparseCond(p: var Parser, pos, ln, col: int, ahead: seq[Tok],
    term: string): tuple[node: Node, ok: bool] =
  ## Re-parse a loop condition from a saved lexer position on a
  ## throwaway parser seeded with the current (decayed) type env.
  ## The main parser is untouched, so no lexer-state restore is
  ## needed; `ok` requires the terminator token after the expr.
  var q = Parser(src: p.src, pos: pos, ln: ln, col: col,
    regexAllowed: p.regexAllowed)
  q.ahead = ahead
  q.tyEnv = p.tyEnvSnapshot()
  q.loopDepth = p.loopDepth
  q.labels = p.labels
  q.tryDefer = p.tryDefer
  q.tmpSeq = p.tmpSeq
  try:
    let n = q.parseCommaExpr()
    let t = q.next()
    if t.kind == tkPunct and t.s == term:
      p.tmpSeq = q.tmpSeq
      return (n, true)
  except Exception:
    discard
  (nil, false)

proc tyEnvSnapshot(p: Parser): Table[string, JsTy] =
  result = initTable[string, JsTy]()
  for k, v in p.tyEnv:
    result[k] = v

proc decayedVars(p: Parser, snap: Table[string, JsTy]): seq[string] =
  ## Names recorded int/float in `snap` whose type has since decayed
  ## (conflicting re-record during a loop body or update).
  for k, v in snap:
    if v in {jtInt, jtFloat} and p.tyEnv.getOrDefault(k, jtUnknown) != v:
      result.add(k)

proc astReadsAny(n: Node, names: seq[string]): bool =
  if n == nil:
    return false
  if n.kind == nkIdent:
    return n.ident in names
  if n.kind in {nkInt, nkFloat, nkString, nkBool, nkNil, nkEmpty}:
    return false
  for c in n:
    if astReadsAny(c, names):
      return true
  false

proc prescanLoopDecay(p: var Parser, startDepth: int) =
  ## Decay int/float-typed variables that the upcoming loop body
  ## assigns, BEFORE the header condition and body are parsed.
  ## Loop-carried type changes otherwise bake unsound static
  ## int ops into both the condition (re-executed after the body)
  ## and early body statements (executed again next lap after a
  ## float assignment). Token scan from the current position:
  ## locate the body (after the header's closing paren), collect
  ## assignment targets in the body extent, decay those names.
  ## Assignments that provably preserve the recorded kind at
  ## runtime (`++`/`--`, kind-matching `+=`/`-=`/bitwise compounds)
  ## do not decay: decaying them would only lose the static fast
  ## paths (and, via unknown-kind dynop results, trace hoisting).
  ## Conservative over-approximation is sound (unknown only loses
  ## fast paths); the cond reparse at the loop sites covers any
  ## assignment the scan's extent heuristic misses. The scan is
  ## non-consuming (peekAt lookahead only).
  var all: seq[Tok] = @[]
  var pd = startDepth
  var seenParen = startDepth > 0
  var bodyIdx = -1
  var braceDepth = 0
  var totalDepth = 0
  var overflow = false
  var peekIdx = 0
  while true:
    let t = p.peekAt(peekIdx)
    inc peekIdx
    if t.kind == tkEof:
      break
    all.add(t)
    if all.len > 8192:
      overflow = true
      break
    if bodyIdx < 0:
      if t.kind == tkPunct and t.s == "(":
        inc pd
        seenParen = true
      elif t.kind == tkPunct and t.s == ")":
        dec pd
        if seenParen and pd == 0:
          bodyIdx = all.len
      continue
    # In the body: find its extent.
    if t.kind == tkPunct and t.s in ["{", "[", "("]:
      inc totalDepth
      if t.s == "{": inc braceDepth
    elif t.kind == tkPunct and t.s in ["}", "]", ")"]:
      dec totalDepth
      if t.s == "}": dec braceDepth
    if all[bodyIdx].kind == tkPunct and all[bodyIdx].s == "{":
      if braceDepth == 0:
        break
    elif totalDepth == 0 and t.kind == tkPunct and t.s == ";":
      break
  if overflow:
    for k, v in p.tyEnv:
      if v in {jtInt, jtFloat}:
        p.tyEnv[k] = jtUnknown
    return
  if bodyIdx < 0 or bodyIdx >= all.len:
    return
  let body = all[bodyIdx .. ^1]
  const assignOps = ["=", "+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=",
    "^=", "<<=", ">>=", ">>>="]
  # Header/body declaration kinds harvested from literal inits, for
  # compound-assignment preservation checks below (for-init vars are
  # not in tyEnv yet when the prescan runs).
  var initKinds = initTable[string, JsTy]()
  for j in 0 ..< all.len - 3:
    if all[j].kind in {tkLet, tkVar, tkConst} and
        all[j + 1].kind == tkIdent and all[j + 2].kind == tkOp and
        all[j + 2].s == "=":
      if all[j + 3].kind == tkInt:
        initKinds[all[j + 1].s] = jtInt
      elif all[j + 3].kind == tkFloat:
        initKinds[all[j + 1].s] = jtFloat
  var targets: seq[string] = @[]
  var preserveOk = initTable[string, bool]()
    ## Per-target: every assignment seen so far preserves the
    ## recorded numeric kind at runtime (++/--, or kind-matching
    ## compound assigns). Plain assigns and kind-flipping compounds
    ## clear it.
  proc addTarget(name: string, preserve: bool) =
    if name notin targets:
      targets.add(name)
      preserveOk[name] = preserve
    elif not preserve:
      preserveOk[name] = false
  proc rhsKindAt(opIdx: int, env: Table[string, JsTy]): JsTy =
    ## Kind of a compound-assign RHS from its first body token.
    if opIdx + 1 >= body.len:
      return jtUnknown
    let rt = body[opIdx + 1]
    case rt.kind
    of tkInt: jtInt
    of tkFloat: jtFloat
    of tkIdent: initKinds.getOrDefault(rt.s,
      env.getOrDefault(rt.s, jtUnknown))
    else: jtUnknown
  for j, t in body:
    if t.kind == tkIdent:
      if j + 1 < body.len and body[j + 1].kind == tkOp and
          body[j + 1].s in ["++", "--"]:
        addTarget(t.s, true)
      elif j > 0 and body[j - 1].kind == tkOp and
          body[j - 1].s in ["++", "--"]:
        addTarget(t.s, true)
      elif j + 1 < body.len and body[j + 1].kind == tkOp and
          body[j + 1].s in assignOps:
        let op = body[j + 1].s
        var preserving = false
        if op != "=":
          let cur = p.tyEnv.getOrDefault(t.s, jtUnknown)
          let rk = rhsKindAt(j + 1, p.tyEnv)
          case op
          of "+=", "-=":
            preserving = (cur == jtInt and rk == jtInt) or
              (cur == jtFloat and rk in {jtInt, jtFloat})
          of "&=", "|=", "^=", "<<=", ">>=", ">>>=":
            preserving = cur == jtInt and rk == jtInt
          else: discard
        addTarget(t.s, preserving)
    elif t.kind == tkPunct and t.s in ["[", "{"]:
      # Destructuring target group: idents inside a bracket group
      # whose close is followed by `=`.
      var depth = 0
      var k = j
      while k < body.len:
        if body[k].kind == tkPunct and body[k].s in ["[", "{", "("]:
          inc depth
        elif body[k].kind == tkPunct and body[k].s in ["]", "}", ")"]:
          dec depth
          if depth == 0:
            break
        inc k
      if k + 1 < body.len and body[k + 1].kind == tkOp and
          body[k + 1].s == "=":
        for m in 0 ..< k:
          if body[m].kind == tkIdent:
            addTarget(body[m].s, false)
  for name in targets:
    if preserveOk.getOrDefault(name, false):
      continue
    if p.tyEnv.getOrDefault(name, jtUnknown) in {jtInt, jtFloat}:
      p.tyEnv[name] = jtUnknown

proc isPureHostCall*(name: string): bool =
  ## Whether a call target is a total foreign host proc (safe inside a
  ## JIT trace: no user code runs, no object shapes escape). Anything
  ## else is a user proc (or unknown) and forces interpreter fallback.
  ## Class-table impls are covered by the table itself (single source
  ## of truth); the residual list covers operators, globals, and
  ## pattern/dispatch helpers that live outside any class.
  let lowered = name.toLowerAscii()
  if classlib.isTableHostImpl(lowered):
    return true
  case lowered
  of "echo", "echoerr", "processargv", "processexit",
      "processenv", "len",
      "jsinstanceof", "jsgetmethod", "jsallocclass", "jsgetstatic",
      "jsprivget", "jsprivset", "parseint", "parsefloat",
      "number", "boolean", "isnan", "isfinite",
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
  of nkTuple:
    # sequence yields its last child (named slots yield the value side).
    if n.len == 0:
      return jtUnknown
    let last = n[^1]
    if last.kind == nkColon and last.len >= 2:
      return p.inferTy(last[1])
    return p.inferTy(last)
  of nkIdent: p.lookupTy(n.ident)
  of nkDot:
    # `.length` on an array/string receiver is always an int
    # (synthesized by the core read); other receivers stay unknown
    # (expando `length` fields can hold anything). Loop-carried
    # poisoning is handled by prescanLoopDecay at loop sites.
    if n.len == 2 and n[1].kind == nkIdent and n[1].ident == "length":
      let tr = p.inferTy(n[0])
      if tr in {jtArray, jtString}:
        return jtInt
    jtUnknown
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
    if op == ",":
      # core `,` yields its right side (Carne emits `nkTuple` now,
      # this covers hand-built infix commas).
      if n.len == 3:
        return p.inferTy(n[2])
      return jtUnknown
    let ta = p.inferTy(n[1])
    let tb = p.inferTy(n[2])
    if op in ["+", "-", "*", "/", "%", "**"]:
      if ta in {jtInt, jtFloat} and tb in {jtInt, jtFloat}:
        return if ta == jtFloat or tb == jtFloat: jtFloat else: jtInt
      if op == "+" and ta == jtString and tb == jtString:
        return jtString
      return jtUnknown
    if op in ["==", "!=", "===", "!==", "<", "<=", ">", ">=", "and", "or"]:
      return jtBool
    jtUnknown
  of nkDynOp:
    # Mirrors the old host-call classifications: arithmetic results
    # are float (`+` stays unknown: string concat is possible),
    # comparisons bool, `typeof` string; bitwise stays unknown.
    if n.len == 3:
      case n[0].ident
      of "+", "&", "|", "^", "<<", ">>", ">>>": jtUnknown
      of "-", "*", "/", "%", "**": jtFloat
      of "==", "!=", "===", "!==", "<", "<=", ">", ">=": jtBool
      else: jtUnknown
    elif n.len == 2:
      case n[0].ident
      of "-", "+": jtFloat
      of "!", "not": jtBool
      of "typeof": jtString
      else: jtUnknown
    else:
      jtUnknown
  of nkPatOp:
    # roots pass the source through (unknown here); isArray is bool;
    # shape copies are unknown (matches the old host declarations).
    if n.len > 0 and n[0].kind == nkIdent and n[0].ident == "isArray":
      return jtBool
    return jtUnknown
  of nkCall:
    if n.len == 0 or n[0].kind != nkIdent:
      return jtUnknown
    if n[0].ident == "require":
      return jtRequire
    let lowered = n[0].ident.toLowerAscii()
    # Class-table impls first (single source of truth for their static
    # result types); the residual list below covers operators, globals,
    # and pattern helpers that live outside any class.
    case classlib.inferRet(lowered)
    of classlib.retFloat: return jtFloat
    of classlib.retBool: return jtBool
    of classlib.retString: return jtString
    of classlib.retInt: return jtInt
    else: discard
    case lowered
    of "parseint", "parsefloat", "number":
      jtFloat
    of "boolean", "isnan", "isfinite":
      jtBool
    of "tostr":
      jtString
    of "len":
      jtInt
    else:
      jtUnknown
  else:
    jtUnknown

proc dynOpNode(op: string, a, b: Node): Node =
  ## Core dynamic binary operator (`nkDynOp` -> `opcDynOp`): JS-shaped
  ## semantics for statically-`any` operands, replacing the old
  ## `jsAdd`/`jsSub`/... host calls.
  ast.newTree(nkDynOp, ast.newIdent(op), a, b)

proc desugarPatDefault(read, dflt: Node): Node =
  ## Destructuring defaults fire only on `undefined` (strict), like
  ## parameter defaults — not on `null` (the `??` desugar).
  ast.newTree(nkIf,
    dynOpNode("===", read,
      ast.newTree(nkCall, ast.newIdent("__sysUndefined"))),
    ast.newTree(nkBlock, dflt),
    ast.newTree(nkBlock, read))

proc dynUnNode(op: string, a: Node): Node =
  ## Core dynamic unary operator (`nkDynOp` with one operand).
  ast.newTree(nkDynOp, ast.newIdent(op), a)

proc dynOp(p: var Parser, op: string, a, b: Node): Node =
  ## Arithmetic/comparison with int-fast-path gating: both sides known
  ## numeric (or both bool / both string for `==`/`!=`) stays infix
  ## (int/float opcodes, correct for actual numbers); anything
  ## statically-`any` goes through the core dynamic operator, dodging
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
    return dynOpNode("+", a, b)
  of "-":
    if numA and numB:
      return ast.newTree(nkInfix, ast.newIdent(op), a, b)
    return dynOpNode(op, a, b)
  of "*":
    # Always dynamic: the int64 fast path is exact where JS `*`
    # rounds the product to a double beyond 2^53 (the LCG rand
    # chain in quicksort diverged at the second value), and the
    # dynop float lane covers the hot int loops bit-identically.
    return dynOpNode(op, a, b)
  of "%":
    if numA and numB:
      return ast.newTree(nkInfix, ast.newIdent(op), a, b)
    return dynOpNode(op, a, b)
  of "**":
    # no builtin exponent opcodes exist; always dynamic (float pow)
    return dynOpNode("**", a, b)
  of "==", "!=", "===", "!==":
    if (numA and numB) or (ta == jtBool and tb == jtBool) or
        (ta == jtString and tb == jtString):
      return ast.newTree(nkInfix, ast.newIdent(op), a, b)
    return dynOpNode(op, a, b)
  else: # < <= > >=
    # Compare idiom `X[i] <op> X[j]` (same base): thread the base
    # through a tmp tuple so it still evaluates exactly once (the old
    # `arrCmp` host call evaluated it once as an argument), then two
    # dynamic reads and the core comparison. Indices evaluate once
    # each, in order, after the base.
    if isDynSubscript(a) and isDynSubscript(b) and sameTree(a[0], b[0]):
      let t = p.freshTmp("cmp")
      let tId = ast.newIdent(t.ident)
      let bindStep = ast.newTree(nkInfix, ast.newIdent("="), tId, a[0])
      let cmp = dynOpNode(op,
        ast.newTree(nkBracket, ast.newIdent(t.ident), a[1]),
        ast.newTree(nkBracket, ast.newIdent(t.ident), b[1]))
      var step = ast.newTree(nkTuple)
      step.add(bindStep)
      step.add(cmp)
      return step
    if numA and numB:
      return ast.newTree(nkInfix, ast.newIdent(op), a, b)
    return dynOpNode(op, a, b)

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

proc parseTaggedTemplate(p: var Parser, tok: Tok):
    tuple[parts: Node, values: seq[Node]] =
  ## Tagged template parts: cooked strings array (invalid escapes
  ## cook to undefined, like JS) plus substitution values in order.
  ## The strings array gains its `raw` property in __sysTaggedParts.
  let chunks = splitTemplate(tok.s, tok.ln, tok.col)
  var cookedTexts: seq[string] = @[""]
  var rawTexts: seq[string] = @[""]
  var values: seq[Node] = @[]
  for (isExpr, text) in chunks:
    if isExpr:
      var sub = Parser(src: text, pos: 0, ln: tok.ln, col: tok.col,
        regexAllowed: true, asyncDepth: p.asyncDepth,
        genDepth: p.genDepth,
        allowTopAwait: p.allowTopAwait, tyEnv: p.tyEnv,
        arrowDepth: p.arrowDepth, argTemp: p.argTemp,
        argOffset: p.argOffset)
      let e = sub.parseExpr()
      if sub.hasTopAwait:
        p.hasTopAwait = true
      if sub.peek().kind != tkEof:
        raise err(sub.peek(),
          "unexpected token in template substitution")
      for h in sub.flushHoists():
        p.hoists.add(h)
      values.add(e)
      cookedTexts.add("")
      rawTexts.add("")
    else:
      let rawText = text.replace("\r\n", "\n").replace("\r", "\n")
      var cooked = ""
      var cookOk = true
      try:
        cooked = cookTemplateChunk(text, tok.ln, tok.col)
      except CatchableError:
        cookOk = false
      cookedTexts[^1] = if cookOk: cooked else: "\x01undefined"
      rawTexts[^1] = rawText
  var cookedNodes: seq[Node] = @[]
  for ct in cookedTexts:
    if ct == "\x01undefined":
      cookedNodes.add(ast.newTree(nkCall,
        ast.newIdent("__sysUndefined")))
    else:
      cookedNodes.add(ast.newStringLit(ct))
  var rawNodes: seq[Node] = @[]
  for rt in rawTexts:
    rawNodes.add(ast.newStringLit(rt))
  let parts = ast.newTree(nkCall, ast.newIdent("__sysTaggedParts"),
    arrLit(cookedNodes), arrLit(rawNodes))
  (parts, values)

proc parseTemplateLit(p: var Parser, inner: string, ln, col: int): Node =
  ## Template literal to a `+` concatenation chain (string parts stay
  ## literals, interpolations go through `toStr`). Arrow hoists from
  ## substitutions propagate to the outer parser so statement-level
  ## flushing still applies.
  let parts = splitTemplate(inner, ln, col)
  var nodes: seq[Node] = @[]
  for (isExpr, text) in parts:
    if isExpr:
      var sub = Parser(src: text, pos: 0, ln: ln, col: col,
        regexAllowed: true, asyncDepth: p.asyncDepth,
        genDepth: p.genDepth,
        allowTopAwait: p.allowTopAwait, tyEnv: p.tyEnv,
        arrowDepth: p.arrowDepth, argTemp: p.argTemp,
        argOffset: p.argOffset)
      let e = sub.parseExpr()
      if sub.hasTopAwait:
        p.hasTopAwait = true
      if sub.peek().kind != tkEof:
        raise err(sub.peek(),
          "unexpected token in template substitution")
      for h in sub.flushHoists():
        p.hoists.add(h)
      nodes.add(toStrCall(e))
    else:
      nodes.add(ast.newStringLit(cookTemplateChunk(text, ln, col)))
  if nodes.len == 0:
    return ast.newStringLit("")
  result = nodes[0]
  for n in nodes[1 ..^ 1]:
    result = ast.newTree(nkInfix, ast.newIdent("+"), result, n)

type
  ParamKind = enum
    pkPlain, pkRest, pkPattern

  ParamSpec = object
    ## One formal parameter as parsed by the shared list parser.
    ## Plain/rest params bind `name` directly; pattern params bind
    ## `nameNode` (a temp) and project `patStmts` from it in the
    ## body prologue (defaults, rest, and destructuring all lower
    ## there, so plain params generate exactly the old shape).
    kind: ParamKind
    name: string
      ## Binding name (plain/rest); temp source name (pattern).
    nameNode: Node
      ## Formal ident node (the temp ident for patterns).
    defaultExpr: Node
      ## Default expression, or nil (trailing for patterns; never rest).
    patStmts: seq[Node]
      ## Pattern binding statements against `nameNode` (pattern only).
    patIsObj: bool
    isRest: bool
      ## Pattern is a rest pattern (`...[a]` / `...{a}`): prologues
      ## bind the temp from the packed trailing arguments.
    patPulls: int
      ## Array-pattern pull limit for `patRootArr` (-1 = drain all):
      ## element count when the pattern has no rest element.

proc parsePatternTemp(p: var Parser, isObj: bool,
    popen: Tok): tuple[nameNode: Node, stmts: seq[Node], pulls: int] =
  ## Fresh temp plus binding statements for an array/object pattern
  ## whose opening bracket has just been consumed.
  let tmp = p.freshTmp("prm")
  let tmpId = ast.newIdent(tmp.ident, popen.ln, popen.col)
  var stmts: seq[Node] = @[]
  var pulls = -1
  if isObj:
    p.parseObjPat(tmpId, stmts, popen, pbLet)
    p.expectPunct("}")
  else:
    p.parseArrPat(tmpId, stmts, popen, pbLet)
    pulls = if p.patHasRest: -1 else: p.patElemCount
    p.expectPunct("]")
  (tmpId, stmts, pulls)

proc patBoundNames(stmts: seq[Node]): seq[string] =
  ## Bound names in pattern binding statements (declaration
  ## IdentDefs and bare assignments), mirroring recordPatNames.
  for s in stmts:
    if s.kind in {nkLet, nkConst, nkVar} and s.len > 0 and
        s[0].kind == nkBlock:
      for d in s[0]:
        if d.kind == nkIdentDefs and d.len > 0 and
            d[0].kind == nkIdent:
          result.add(d[0].ident)
    elif s.kind == nkInfix and s.len >= 3 and
        s[0].kind == nkIdent and s[0].ident == "=" and
        s[1].kind == nkIdent:
      result.add(s[1].ident)

proc parseParamList(p: var Parser): tuple[formal: Node,
    specs: seq[ParamSpec], hoists: seq[Node]] =
  ## Shared formal-parameter list (`(` already consumed, `)` not):
  ## plain idents, `= defaults`, one trailing `...rest`, and object/
  ## array patterns with their own defaults/nesting (the declaration
  ## pattern machinery). Gensym proc hoists produced by defaults are
  ## spliced out of the pending list for the caller to place at the
  ## body front (they must precede the prologue that references them).
  let hoistStart = p.hoists.len
  var formal = ast.newTree(nkFormalParams, ast.newIdent("any"))
  var specs: seq[ParamSpec] = @[]
  var seenRest = false
  if not p.atPunct(")"):
    while true:
      if seenRest:
        raise err(p.peek(), "rest parameter must be last")
      var spec: ParamSpec
      if p.peek().kind == tkOp and p.peek().s == "...":
        discard p.next()
        seenRest = true
        if p.atPunct("{") or p.atPunct("["):
          let isObj = p.atPunct("{")
          let popen = p.next()
          let (tmpId, stmts, pulls) = p.parsePatternTemp(isObj, popen)
          spec = ParamSpec(kind: pkPattern, name: tmpId.ident,
            nameNode: tmpId, patStmts: stmts, patIsObj: isObj,
            isRest: true, patPulls: pulls)
        else:
          let nt = p.next()
          if nt.kind != tkIdent:
            raise err(nt, "expected parameter name after '...'")
          spec = ParamSpec(kind: pkRest, name: nt.s,
            nameNode: ast.newIdent(nt.s, nt.ln, nt.col))
      elif p.atPunct("{") or p.atPunct("["):
        let isObj = p.atPunct("{")
        let popen = p.next()
        let (tmpId, stmts, pulls) = p.parsePatternTemp(isObj, popen)
        spec = ParamSpec(kind: pkPattern, name: tmpId.ident,
          nameNode: tmpId, patStmts: stmts, patIsObj: isObj,
          patPulls: pulls)
      else:
        let pt = p.next()
        if pt.kind != tkIdent:
          raise err(pt, "expected parameter name")
        spec = ParamSpec(kind: pkPlain, name: pt.s,
          nameNode: ast.newIdent(pt.s, pt.ln, pt.col))
      if p.peek().kind == tkOp and p.peek().s == "=":
        if spec.kind == pkRest or spec.isRest:
          raise err(p.peek(), "rest parameter cannot have a default")
        discard p.next()
        spec.defaultExpr = p.parseExpr()
      formal.add(ast.newTree(nkIdentDefs, spec.nameNode,
        ast.newIdent("any"), ast.newEmpty()))
      specs.add(spec)
      if p.atPunct(","):
        discard p.next()
        if p.atPunct(")"):
          break
      else:
        break
  # Early error: a rest pattern makes the list non-simple, so any
  # duplicate bound name across the formals is a SyntaxError.
  var hasRestPattern = false
  for spec in specs:
    if spec.isRest:
      hasRestPattern = true
  if hasRestPattern:
    var seenNames: seq[string] = @[]
    for spec in specs:
      var names: seq[string] = @[]
      case spec.kind
      of pkPlain, pkRest:
        names.add(spec.name)
      of pkPattern:
        names.add(patBoundNames(spec.patStmts))
      for nm in names:
        if nm in seenNames:
          raise err(p.peek(), "duplicate parameter name '" & nm & "'")
        seenNames.add(nm)
  let hoists = p.hoists[hoistStart ..< p.hoists.len]
  p.hoists = p.hoists[0 ..< hoistStart]
  (formal, specs, hoists)

proc paramPrologue(specs: seq[ParamSpec], argBase: int = 0): seq[Node] =
  ## Body-leading statements implementing defaults, rest, and
  ## destructuring in parameter order. Plain params without defaults
  ## emit nothing (identical code to plain-only lists). Defaults fire
  ## only on `undefined` (checked with strict equality, so `null`
  ## does not trigger them, unlike the pattern-default desugar).
  ## `argBase` skips hidden leading formals in the `arguments` array
  ## (class members prepend `__this` at codegen lowering).
  proc undefCall: Node =
    ast.newTree(nkCall, ast.newIdent("__sysUndefined"))
  for i, spec in specs:
    case spec.kind
    of pkPlain:
      if spec.defaultExpr != nil:
        let ident = ast.newIdent(spec.name, spec.nameNode.ln,
          spec.nameNode.col)
        let cond = dynOpNode("===", ident, undefCall())
        let assign = ast.newTree(nkInfix, ast.newIdent("="),
          ast.newIdent(spec.name, spec.nameNode.ln, spec.nameNode.col),
          spec.defaultExpr)
        result.add(ast.newTree(nkIf, cond, ast.newTree(nkBlock, assign)))
    of pkRest:
      # Trailing arguments packed by value (the `arguments` array the
      # wires materialize from the frame and its past-frame extras).
      let pack = ast.newTree(nkCall, ast.newIdent("__sysPackRest"),
        ast.newIdent("arguments"), ast.newIntLit(int64(i + argBase)))
      result.add(ast.newTree(nkInfix, ast.newIdent("="),
        ast.newIdent(spec.name, spec.nameNode.ln, spec.nameNode.col),
        pack))
    of pkPattern:
      if spec.isRest:
        let pack = ast.newTree(nkCall, ast.newIdent("__sysPackRest"),
          ast.newIdent("arguments"), ast.newIntLit(int64(i + argBase)))
        result.add(ast.newTree(nkInfix, ast.newIdent("="),
          spec.nameNode, pack))
      elif spec.defaultExpr != nil:
        let cond = dynOpNode("===", spec.nameNode, undefCall())
        let assign = ast.newTree(nkInfix, ast.newIdent("="),
          spec.nameNode, spec.defaultExpr)
        result.add(ast.newTree(nkIf, cond, ast.newTree(nkBlock, assign)))
      if spec.patIsObj:
        result.add(patOpNode("patRoot", spec.nameNode))
      else:
        # Assign back: protocol sources materialize/pull into a
        # fresh array (arrays/strings pass through by identity).
        result.add(ast.newTree(nkInfix, ast.newIdent("="),
          spec.nameNode,
          patOpNode("patRootArr", spec.nameNode,
            ast.newIntLit(spec.patPulls.int64))))
      for s in spec.patStmts:
        result.add(s)

proc genParamPrologue(specs: seq[ParamSpec], argsId, thisId: Node):
    seq[Node] =
  ## Parameter binding prologue for generator bodies: the body proc
  ## receives the raw argument array (plus `this`), so defaults and
  ## destructuring evaluate at first `next()`, like JS, not at
  ## generator creation. Params are var-like bindings (assignable).
  proc argExpr(i: int): Node =
    ast.newTree(nkBracket, argsId, ast.newIntLit(int64(i)))
  proc undefGuard(target: Node, dflt: Node): Node =
    # `if (target === undefined) target = dflt;`
    ast.newTree(nkIf,
      dynOpNode("===", target,
        ast.newTree(nkCall, ast.newIdent("__sysUndefined"))),
      ast.newTree(nkBlock, ast.newTree(nkInfix, ast.newIdent("="),
        target, dflt)))
  result.add(ast.newTree(nkConst, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, ast.newIdent("this"),
      ast.newIdent("any"), thisId))))
  for i, spec in specs:
    case spec.kind
    of pkPlain:
      let idNode = ast.newIdent(spec.name, spec.nameNode.ln,
        spec.nameNode.col)
      result.add(bindNode(pbVar, idNode, argExpr(i)))
      if spec.defaultExpr != nil:
        result.add(undefGuard(
          ast.newIdent(spec.name, spec.nameNode.ln, spec.nameNode.col),
          spec.defaultExpr))
    of pkRest:
      result.add(bindNode(pbVar,
        ast.newIdent(spec.name, spec.nameNode.ln, spec.nameNode.col),
        ast.newTree(nkCall, ast.newIdent("__sysPackRest"), argsId,
          ast.newIntLit(int64(i)))))
    of pkPattern:
      let patSrc = if spec.isRest:
        ast.newTree(nkCall, ast.newIdent("__sysPackRest"), argsId,
          ast.newIntLit(int64(i)))
      else:
        argExpr(i)
      result.add(bindNode(pbLet, spec.nameNode, patSrc))
      if spec.defaultExpr != nil:
        result.add(undefGuard(spec.nameNode, spec.defaultExpr))
      if spec.patIsObj:
        result.add(patOpNode("patRoot", spec.nameNode))
      else:
        # Assign back: protocol sources materialize/pull into a
        # fresh array (arrays/strings pass through by identity).
        result.add(ast.newTree(nkInfix, ast.newIdent("="),
          spec.nameNode,
          patOpNode("patRootArr", spec.nameNode,
            ast.newIntLit(spec.patPulls.int64))))
      for s in spec.patStmts:
        result.add(s)

proc prependStmts(blk: Node, stmts: seq[Node]) =
  ## Insert statements at the front of a block, order preserved.
  for i in countdown(stmts.len - 1, 0):
    blk.children.insert(stmts[i], 0)

proc parseArrow(p: var Parser, nameOpt: Node): Node =
  ## Parse arrow params and body; the `=>` shape was validated with
  ## `isArrowAhead`. An `async` marker makes the arrow async
  ## (`nkCoroutine` node; await allowed in the body).
  let start = p.peek()
  var specs: seq[ParamSpec] = @[]
  var paramHoists: seq[Node] = @[]
  var formal: Node = nil
  var isAsync = false
  if p.peek().kind == tkIdent and p.peek().s == "async" and
      (p.peekAt(1).kind == tkIdent or
       (p.peekAt(1).kind == tkPunct and p.peekAt(1).s == "(")):
    discard p.next() # async marker
    isAsync = true
  if p.peek().kind == tkIdent:
    let nm = p.next()
    let idNode = ast.newIdent(nm.s, nm.ln, nm.col)
    specs = @[ParamSpec(kind: pkPlain, name: nm.s, nameNode: idNode)]
    formal = ast.newTree(nkFormalParams, ast.newIdent("any"),
      ast.newTree(nkIdentDefs, idNode, ast.newIdent("any"),
        ast.newEmpty()))
    let ar = p.next()
    if ar.kind != tkOp or ar.s != "=>":
      raise err(ar, "expected '=>'")
  elif p.peek().kind == tkPunct and p.peek().s == "(":
    discard p.next()
    let (f2, s2, h2) = p.parseParamList()
    formal = f2
    specs = s2
    paramHoists = h2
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
  let savedDefer = p.tryDefer
  let savedAsync = p.asyncDepth
  let savedArrowFunc = p.funcDepth
  let savedGenArrow = p.genDepth
  let savedArrowDepth = p.arrowDepth
  inc p.funcDepth
  inc p.arrowDepth
  p.asyncDepth = if isAsync: 1 else: 0
  p.genDepth = 0
  # Hoists produced while parsing the body belong to the body (nested
  # values close over this arrow's params/locals); hoists pending from
  # the enclosing statement stay pending outside.
  let savedHoists = p.hoists
  p.hoists = @[]
  p.loopDepth = 0
  p.labels = @[]
  p.tryDefer = 0
  for spec in specs:
    if spec.kind == pkPattern:
      p.recordPatNames(spec.patStmts)
    else:
      p.tyEnv[spec.name] = jtUnknown
  if p.atPunct("{"):
    for s in p.parseBlock(): body.add(s)
  else:
    let e = p.parseExpr()
    for h in p.flushHoists(): body.add(h)
    body.add(ast.newTree(nkReturn, e))
  # Leftovers (contexts the block drain did not flush) still belong
  # to the body and must precede its statements.
  let leftovers = p.flushHoists()
  for i in countdown(leftovers.len - 1, 0):
    body.children.insert(leftovers[i], 0)
  prependStmts(body, paramHoists & paramPrologue(specs))
  p.hoists = savedHoists
  p.loopDepth = savedDepth
  p.labels = savedLabelsArr
  p.tryDefer = savedDefer
  p.asyncDepth = savedAsync
  p.funcDepth = savedArrowFunc
  p.genDepth = savedGenArrow
  p.arrowDepth = savedArrowDepth
  p.tyEnv = savedEnv
  let name =
    if nameOpt != nil: nameOpt
    else: p.freshTmp("arrow")
  if name.ln == 0:
    name.ln = start.ln
    name.col = start.col
  ast.newTree(if isAsync: nkCoroutine else: nkProc, name,
    ast.newEmpty(), formal, body)

proc parseArrowValue(p: var Parser): Node =
  ## Arrow in value position: hoist a gensym proc and return its name
  ## as the value (stored, returned, passed and called like a
  ## function-expression value).
  let procNode = p.parseArrow(nil)
  p.hoists.add(procNode)
  let gname = procNode[0].ident
  ast.newIdent(gname, procNode[0].ln, procNode[0].col)

proc isArrowParenAt(p: var Parser, start: int): bool =
  ## Pure-lookahead check (consumes nothing): a balanced `(...)` list
  ## (any contents; parseArrow validates via the shared parameter
  ## parser) followed by `=>` starting at lookahead index `start`, the
  ## arrow on the closing paren's line (ASI restricted production).
  ## Buffer content is kept, so the real parse reuses the lexed tokens.
  if p.peekAt(start).kind != tkPunct or p.peekAt(start).s != "(":
    return false
  var depth = 0
  var i = start
  while true:
    let t = p.peekAt(i)
    if t.kind == tkEof:
      return false
    if t.kind == tkPunct and t.s in ["(", "[", "{"]:
      inc depth
    elif t.kind == tkPunct and t.s in [")", "]", "}"]:
      dec depth
      if depth == 0:
        let n = p.peekAt(i + 1)
        return n.kind == tkOp and n.s == "=>" and n.ln == t.ln
    inc i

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
    return p.peekAt(1).kind == tkOp and p.peekAt(1).s == "=>" and
      p.peekAt(1).ln == t0.ln
  if t0.kind == tkPunct and t0.s == "(":
    return p.isArrowParenAheadFrom()
  false

proc infixPrec(op: string): int =
  ## JS operator precedence (low to high). Assignment-family ops all sit
  ## at 1 and parse their RHS with minPrec 1 (right-associative).
  case op
  of "=", "+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=", "^=",
      "<<=", ">>=", ">>>=", "||=", "&&=", "??=": 1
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

proc objAccessorAhead(p: var Parser): bool =
  ## Whether the tokens ahead form an object-literal accessor key:
  ## an identifier/string/int/float/reserved key or a computed `[expr]`
  ## key immediately followed by `(`. Used after a `get`/`set` key
  ## candidate so plain `{get: 1}` and method `{get() {}}` keep
  ## their ordinary meanings.
  let pk = p.peek()
  if pk.kind == tkPunct and pk.s == "[":
    var depth = 0
    var j = 0
    while j < 64:
      let t = p.peekAt(j)
      if t.kind == tkEof:
        return false
      if t.kind == tkPunct and t.s == "[":
        inc depth
      elif t.kind == tkPunct and t.s == "]":
        dec depth
        if depth == 0:
          let n = p.peekAt(j + 1)
          return n.kind == tkPunct and n.s == "("
      inc j
    return false
  if pk.kind in {tkIdent, tkString, tkInt, tkFloat} or isWordTok(pk):
    let n = p.peekAt(1)
    return n.kind == tkPunct and n.s == "("
  false

proc parseCallArgs(p: var Parser,
    openConsumed = false): seq[tuple[node: Node, spread: bool]] =
  ## `(arg, ...)` argument list with trailing commas and spread
  ## segments (`...expr`); the caller has verified `(` is next, and
  ## it is consumed here through `)` unless openConsumed (the `?.`
  ## dispatch already ate it). Spread segments are packed by
  ## `foldSpreadArgs` at desugar time (see `spreadPlainCall`).
  if not openConsumed:
    discard p.next()
  if not p.atPunct(")"):
    while true:
      if p.peek().kind == tkOp and p.peek().s == "...":
        discard p.next()
        result.add((p.parseExpr(), true))
      else:
        result.add((p.parseExpr(), false))
      if p.atPunct(","):
        discard p.next()
        if p.atPunct(")"): break
      else:
        break
  p.expectPunct(")")

proc segsHasSpread(segs: seq[tuple[node: Node, spread: bool]]): bool =
  for s in segs:
    if s.spread:
      return true

proc plainArgNodes(segs: seq[tuple[node: Node, spread: bool]]): seq[Node] =
  for s in segs:
    result.add(s.node)

proc parsePrimary(p: var Parser): Node =
  # arrow in value position (hoisted gensym proc; the name is the
  # first-class value)
  if p.isArrowAhead():
    return p.parseArrowValue()
  # `await expr` (unary precedence): only inside async functions, or
  # at the top level of an entry script (wrapped async there).
  if p.peek().kind == tkIdent and p.peek().s == "await" and
      (p.asyncDepth > 0 or (p.allowTopAwait and p.funcDepth == 0)):
    discard p.next()
    if p.peek().ln > p.lastLn:
      raise err(p.peek(), "'await' needs its operand on the same line")
    if p.asyncDepth == 0:
      p.hasTopAwait = true
    let operand = p.parsePostfix(p.parsePrimary())
    return ast.newTree(nkAwait, operand)
  if p.peek().kind == tkIdent and p.peek().s == "await" and
      p.asyncDepth == 0 and p.funcDepth == 0 and not p.allowTopAwait and
      not p.tyEnv.hasKey("await"):
    # Top-level `await <operand>` juxtaposition: in required modules
    # (allowTLA off) this is a loud parse error, not sloppy
    # identifier `await` followed by a second expression. Sloppy
    # identifier uses (assignment, call, member, binary) keep the
    # contextual reading below.
    let nxt = p.peekAt(1)
    if nxt.ln == p.peek().ln and nxt.kind in {tkIdent, tkInt, tkFloat,
        tkString, tkBigInt, tkRegexp, tkTemplate, tkFunction, tkClass,
        tkNew, tkThis, tkSuper}:
      raise err(p.peek(), "'await' is only allowed in async functions " &
        "(top-level await is only supported in entry scripts)")
  # `async function` in expression position.
  if p.peek().kind == tkIdent and p.peek().s == "async" and
      p.peekAt(1).kind == tkFunction:
    discard p.next() # async marker; parseFunctionExpr eats `function`
    return p.parseFunctionExpr(true)
  let t = p.peek()
  case t.kind
  of tkInt:
    discard p.next()
    result = ast.newIntLit(t.i)
  of tkFloat:
    discard p.next()
    result = ast.newFloatLit(t.f)
  of tkBigInt:
    discard p.next()
    result = ast.newTree(nkCall, ast.newIdent("__sysBigInt", t.ln, t.col),
      ast.newStringLit(t.s))
  of tkString:
    discard p.next()
    result = ast.newStringLit(t.s)
  of tkRegexp:
    discard p.next()
    # Validation is deferred to evaluation (__sysRegExpLit throws
    # SyntaxError there, via buildRegExp): parse-time validation
    # would reject whole modules for patterns the subset engine
    # cannot compile even when the literal sits in an uncalled
    # function. Flags are validated the same way at runtime.
    result = ast.newTree(nkCall,
      ast.newIdent("__sysRegExpLit", t.ln, t.col),
      ast.newStringLit(t.s), ast.newStringLit(t.flags))
  of tkTemplate:
    discard p.next()
    result = p.parseTemplateLit(t.s, t.ln, t.col)
  of tkBool:
    discard p.next()
    result = ast.newBoolLit(t.b)
  of tkNull:
    discard p.next()
    result = ast.newNil()
  of tkUndef:
    discard p.next()
    # Distinct from null: the undefined value via its own global
    # (nkNil alone cannot express it), so `null === undefined`
    # and `missingProp === undefined` both match JS.
    result = ast.newTree(nkCall,
      ast.newIdent("__sysUndefined", t.ln, t.col))
  of tkIdent:
    discard p.next()
    if t.s == "void":
      # `void e` evaluates e and yields undefined (flat `nkTuple`
      # keeps the left for effects and yields the right).
      return ast.newTree(nkTuple, p.parseExpr(13),
        ast.newNil())
    if t.s == "delete":
      # `delete obj.key` / `delete obj[k]` remove the member (arrays get
      # a nil hole, length unchanged); `delete x` on a plain name is
      # false; anything else evaluates once and yields true.
      let target = p.parseExpr(13)
      if target.kind == nkDot and target.len == 2 and
          target[1].kind == nkIdent:
        return patOpNode("deleteProp", target[0],
          ast.newStringLit(target[1].ident))
      if target.kind == nkBracket and target.len == 2:
        return patOpNode("deleteProp", target[0], target[1])
      if target.kind == nkIdent:
        return patOpNode("deleteProp",
          ast.newNil(), ast.newStringLit(target.ident))
      return ast.newTree(nkTuple, target,
        ast.newBoolLit(true))
    # `await` reaching primary position is not in an async context
    # (the precheck above handles those), so it is a plain sloppy-mode
    # identifier reference (`var await = 1; await`).
    if t.s == "yield" and p.genDepth > 0:
      var star = false
      if p.peek().kind == tkOp and p.peek().s == "*":
        discard p.next()
        star = true
      let nx = p.peek()
      let noOperand = nx.ln > t.ln or nx.kind == tkEof or
        (nx.kind == tkPunct and nx.s in [";", ")", "]", "}", ",", ":"])
      let operand = if noOperand:
          ast.newTree(nkCall, ast.newIdent("__sysUndefined"))
        else:
          p.parseExpr(2)
      return if star: p.desugarYieldStar(operand)
        else: ast.newTree(nkYield, operand)
    # `yield` outside a generator is a plain sloppy-mode identifier
    # reference (generator context handled above).
    if t.s == "NaN" and t.s notin p.tyEnv:
      return ast.newFloatLit(NaN)
    if t.s == "Infinity" and t.s notin p.tyEnv:
      return ast.newFloatLit(Inf)
    if t.s in classlib.JsErrorCtors and t.s notin p.tyEnv:
      # Bare Error-family ctor reads resolve to the singleton cell
      # (host-proc global slots are never materialized, so a plain
      # ident would read undefined; calls keep working via the
      # cell). Assignment targets keep the plain ident.
      let nx = p.peek()
      let isTarget = nx.kind == tkOp and nx.s in
        ["=", "+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=", "^=",
         "<<=", ">>=", ">>>=", "||=", "&&=", "??=", "++", "--"]
      if not isTarget:
        return ast.newTree(nkCall, ast.newIdent("__sysErrorCtor"),
          ast.newStringLit(t.s))
    if t.s == "arguments":
      # `arguments` reads: in arrows, the enclosing non-arrow
      # function's captured temp (lexical scope); in methods/ctors,
      # the frame's arguments minus hidden leading slots. Writes
      # (assignment/update targets) keep the plain ident.
      let nx = p.peek()
      let isTarget = nx.kind == tkOp and nx.s in
        ["=", "+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=", "^=",
         "<<=", ">>=", ">>>=", "||=", "&&=", "??=", "++", "--"]
      if not isTarget and p.arrowDepth > 0 and p.argTemp.len > 0:
        p.argTempUsed = true
        result = ast.newIdent(p.argTemp, t.ln, t.col)
      elif not isTarget and p.argOffset > 0:
        result = ast.newTree(nkCall, ast.newIdent("__sysPackRest"),
          ast.newIdent("arguments", t.ln, t.col),
          ast.newIntLit(int64(p.argOffset)))
    if result == nil:
      # Libsystem singletons (Math, JSON, Object, Date, console, ...)
      # and the Promise constructor are ordinary module globals
      # initialized by the loader (declareSystemGlobals); plain ident
      # resolution finds them, user bindings shadow per JS rules.
      result = ast.newIdent(t.s, t.ln, t.col)
  of tkTypeof:
    discard p.next()
    # vancode's `typeof` prefix evaluates and discards (pushes nothing),
    # so route through the core dynamic operator instead.
    result = dynUnNode("typeof", p.parseExpr(13))
  of tkNew:
    # `new F(...)`: declaration AST only. Codegen resolves user classes
    # to their lowered constructor (`__cls<cid>_new`); anything else
    # keeps the factory-call semantics.
    discard p.next()
    if p.atPunct(".") and p.peekAt(1).kind == tkIdent and
        p.peekAt(1).s == "target":
      # `new.target` (punctuator, not a `new` call): inside a ctor
      # body it is the hidden `__newTarget` formal (identity through
      # maker/super); elsewhere the `ckEntryCallee` entry load
      # (populated only for `new` invocations, undefined otherwise).
      if p.funcDepth == 0 and p.ctorDepth == 0:
        raise err(t, "'new.target' is only valid inside a function")
      discard p.next() # .
      discard p.next() # target
      return ast.newIdent(
        if p.ctorDepth > 0: "__newTarget" else: "new.target",
        t.ln, t.col)
    var calleeNode: Node = nil
    var nt: Tok
    if p.atPunct("("):
      # `new (expr)(...)`: arbitrary constructor expression, lowered
      # through the same `__jsNew` host path as plain names.
      discard p.next()
      calleeNode = p.parseExpr()
      p.expectPunct(")")
      nt = Tok(kind: tkIdent, s: "", ln: calleeNode.ln, col: calleeNode.col)
    elif p.peek().kind == tkIdent:
      nt = p.next()
      # Member callee (`new ns.C()`, `new a[b]()`): dot/bracket chain on the
      # plain name, lowered through the same nkJsNew path as `new (expr)`.
      # A lone identifier keeps the plain-name special cases below.
      var chain = ast.newIdent(nt.s, nt.ln, nt.col)
      while p.atPunct(".") or p.atPunct("["):
        if p.atPunct("."):
          discard p.next()
          let f = p.next()
          if not isMemberNameTok(f):
            raise err(f, "expected field name after '.'")
          chain = ast.newTree(nkDot, chain,
            ast.newIdent(wordNameTok(f).s, f.ln, f.col))
        else:
          discard p.next()
          let idx = p.parseExpr()
          p.expectPunct("]")
          chain = ast.newTree(nkBracket, chain, idx)
      if chain.kind != nkIdent:
        calleeNode = chain
    else:
      # Literal/function/class callee (`new true`, `new function(){}`,
      # `new class {}`): delegate to primary parsing; the shared
      # nkJsNew path throws TypeError at runtime for non-constructors.
      calleeNode = p.parsePrimary()
      nt = Tok(kind: tkIdent, s: "", ln: calleeNode.ln, col: calleeNode.col)
    var segs: seq[tuple[node: Node, spread: bool]] = @[]
    if p.atPunct("("):
      segs = p.parseCallArgs()
    let hasSpread = segsHasSpread(segs)
    let args = plainArgNodes(segs)
    if calleeNode != nil:
      result = ast.newTree(nkJsNew, calleeNode)
      if hasSpread:
        result.add(patOpNode("argsSpread", foldSpreadArgs(segs)))
      else:
        for a in args: result.add(a)
      return result
    if nt.s == "Promise":
      if hasSpread:
        return spreadFirstArgCall(p, segs,
          ast.newTree(nkCall,
            ast.newIdent("__promiseNew", nt.ln, nt.col), ast.newNil()),
          proc (first: Node): Node =
            result = ast.newTree(nkCall,
              ast.newIdent("__promiseNew", nt.ln, nt.col))
            result.add(first))
      # `new Promise(executor)` -> host deferred factory call.
      result = ast.newTree(nkCall,
        ast.newIdent("__promiseNew", nt.ln, nt.col))
      result.add(if args.len > 0: args[0] else: ast.newNil())
      return result
    if nt.s in ["Uint8Array", "Uint8ClampedArray", "ArrayBuffer",
        "RegExp", "DataView", "Array"]:
      # Typed array constructors: call the libsystem wrapper
      # directly (it returns the view/buffer value; the plain-call
      # form constructs too, a documented deviation from JSC which
      # throws there).
      let acc = case nt.s
        of "Uint8Array": "__sysUint8Array"
        of "Uint8ClampedArray": "__sysUint8ClampedArray"
        of "RegExp": "__sysRegExp"
        of "DataView": "__sysDataView"
        of "Array": "__sysArray"
        else: "__sysArrayBuffer"
      let ctorCall = ast.newTree(nkCall, ast.newIdent(acc, nt.ln, nt.col))
      if hasSpread:
        return spreadPlainCall(p, ctorCall, segs)
      result = ast.newTree(nkCall, ctorCall)
      for a in args: result.add(a)
      return result
    if nt.s in classlib.JsErrorCtors:
      # `new Error(...)` is the factory call (constructors build
      # `{message, name}` objects; user classes stay nkJsNew). The
      # callee is the singleton ctor cell (identity: error
      # instances point back at it via `constructor`).
      let ctorFn = ast.newTree(nkCall,
        ast.newIdent("__sysErrorCtor", nt.ln, nt.col),
        ast.newStringLit(nt.s))
      if hasSpread:
        return spreadFirstArgCall(p, segs,
          ast.newTree(nkCall, copyTree(ctorFn), ast.newNil()),
          proc (first: Node): Node =
            result = ast.newTree(nkCall, copyTree(ctorFn))
            result.add(first))
      result = ast.newTree(nkCall, copyTree(ctorFn))
      result.add(if args.len > 0: args[0] else: ast.newNil())
      return result
    result = ast.newTree(nkJsNew, ast.newIdent(nt.s, nt.ln, nt.col))
    if hasSpread:
      result.add(patOpNode("argsSpread", foldSpreadArgs(segs)))
    else:
      for a in args: result.add(a)
  of tkThis:
    discard p.next()
    # `this` is the special const declared by the class lowering; the
    # parser only emits the identifier, normal scoping resolves it.
    result = ast.newIdent("this", t.ln, t.col)
  of tkSuper:
    # Context-free placeholders: the class-body post-pass (`jsBindRefs`
    # in the wires) fills the base and validates positions; outside any
    # class the empty base reaches codegen, which rejects it loudly.
    # Plain-name bases with static names keep the direct-call kinds;
    # computed keys and expression bases route to the dynamic kinds
    # (host lookup through the class meta at runtime).
    discard p.next()
    if p.atPunct("("):
      if p.ctorDepth == 0:
        raise err(t, "'super' call is only allowed in a derived " &
          "class constructor")
      let segs = p.parseCallArgs()
      if segsHasSpread(segs):
        # Spread always takes the dynamic path (packed arguments);
        # the direct path needs a static child count.
        result = ast.newTree(nkJsSuperCtorDyn, ast.newEmpty(),
          patOpNode("argsSpread", foldSpreadArgs(segs)))
      else:
        result = ast.newTree(
          if p.classBaseIsExpr: nkJsSuperCtorDyn else: nkJsSuperCtor,
          ast.newEmpty())
        for s in segs: result.add(s.node)
    elif p.atPunct(".") or p.atPunct("["):
      if p.superCtx == 0:
        raise err(t, "'super' property access is only allowed " &
          "inside class or object methods")
      var keyNode: Node = nil
      var isComputed = false
      if p.atPunct("."):
        discard p.next()
        let mt = p.next()
        if not isMemberNameTok(mt):
          raise err(mt, "expected field name after 'super.'")
        keyNode = ast.newIdent(wordNameTok(mt).s, mt.ln, mt.col)
      else:
        discard p.next()
        keyNode = ast.newTree(nkBracket, p.parseExpr())
        p.expectPunct("]")
        isComputed = true
      if p.atPunct("("):
        let segs = p.parseCallArgs()
        if segsHasSpread(segs):
          result = ast.newTree(nkJsSuperMethodDyn,
            ast.newEmpty(), keyNode,
            patOpNode("argsSpread", foldSpreadArgs(segs)))
        else:
          result = ast.newTree(
            if isComputed or p.classBaseIsExpr: nkJsSuperMethodDyn
            else: nkJsSuperMethod,
            ast.newEmpty(), keyNode)
          for s in segs: result.add(s.node)
      else:
        result = ast.newTree(nkJsSuperGet, ast.newEmpty(), keyNode)
    else:
      raise err(t, "expected `(` or `.method` after 'super'")
  of tkImport:
    discard p.next()
    if not p.atPunct("("):
      raise err(t, "static `import` and `import.meta` are not supported " &
        "in the Carne engine (CommonJS only)")
    let segs = p.parseCallArgs()
    if segs.len < 1 or segs.len > 2 or segs[0].spread or
        (segs.len == 2 and segs[1].spread):
      raise err(t, "dynamic `import()` takes one argument (plus an " &
        "optional options argument) in the Carne engine")
    result = ast.newTree(nkCall,
      ast.newIdent("__sysDynamicImport", t.ln, t.col), segs[0].node)
    if segs.len == 2:
      # Options argument: parsed and evaluated; the CJS loader
      # ignores it (no import attributes in CommonJS).
      result.add(segs[1].node)
  of tkInstanceof:
    raise err(t, "'instanceof' needs a left-hand value " &
      "(like `x instanceof Array`) in the Carne engine")
  of tkFunction:
    result = p.parseFunctionExpr()
  of tkClass:
    # Class expression: hoisted maker proc runs the declaration
    # lowering and returns the meta object.
    let decl = p.parseClassDecl(allowAnonymous = true, asExpr = true)
    let gname = p.freshTmp("clsExpr")
    let retIdent = if decl[0].kind == nkIdent: decl[0]
      else: ast.newIdent("__clsAnon" & $decl[2].intVal & "_" &
        $decl[3].intVal)
    let procNode = ast.newTree(nkProc, ast.newIdent(gname.ident),
      ast.newEmpty(),
      ast.newTree(nkFormalParams, ast.newIdent("any")),
      ast.newTree(nkBlock, decl, ast.newTree(nkReturn, retIdent)))
    p.hoists.add(procNode)
    # Computed names containing `yield` (class defined in a
    # generator) must evaluate in the ENCLOSING proc: the maker
    # proc boundary would lose the suspension. Extract those key
    # expressions into temps assigned before the maker call, in
    # member order (heritage/order deviations confined to this
    # exotic shape; R1b).
    proc containsYield(n: Node): bool =
      if n == nil:
        return false
      case n.kind
      of nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString, nkRegex,
          nkIdent, nkVarTy, nkDocComment:
        return false
      of nkClassDef, nkProc, nkCoroutine, nkIterator:
        return false
      of nkYield:
        return true
      else:
        for i in 0 ..< n.len:
          if containsYield(n[i]): return true
        return false
    var cpnTmpTree: Node = nil
    for i in 4 ..< decl.len:
      let m = decl[i]
      if m.len >= 1 and m[0].kind == nkBracket and m[0].len >= 1 and
          containsYield(m[0][0]):
        let tmp = p.freshTmp("cpn")
        if cpnTmpTree == nil:
          cpnTmpTree = ast.newTree(nkTuple)
        cpnTmpTree.add(ast.newTree(nkInfix, ast.newIdent("="),
          ast.newIdent(tmp.ident, tmp.ln, tmp.col), m[0][0]))
        m[0][0] = ast.newIdent(tmp.ident, tmp.ln, tmp.col)
    if cpnTmpTree != nil:
      cpnTmpTree.add(ast.newTree(nkCall,
        ast.newIdent(gname.ident, t.ln, t.col)))
      result = cpnTmpTree
    else:
      result = ast.newTree(nkCall, ast.newIdent(gname.ident, t.ln, t.col))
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
      # left to right and yields the last) as one flat `nkTuple`
      # (any-left discard fixed upstream in vancode 0.3.7).
      var items: seq[Node] = @[result]
      while p.atPunct(","):
        discard p.next()
        items.add(p.parseExpr())
      if items.len > 1:
        result = ast.newTree(nkTuple)
        for it in items: result.add(it)
      p.expectPunct(")")
    elif t.s == "[":
      # array literal (holes are nil); `...s` spreads fold through
      # the core `arrConcat` with `arrSpread` sources (arrays spread
      # one level,
      # strings by rune, anything else raises — not iterable, like
      # JS). Spread-free literals stay plain `nkArray`.
      discard p.next()
      var run: seq[Node] = @[]
      var parts: seq[Node] = @[]
      var hasSpread = false
      if not p.atPunct("]"):
        while true:
          if p.atPunct("]"):
            break
          if p.atPunct(","):
            run.add(ast.newNil())
            discard p.next()
            continue
          if p.peek().kind == tkOp and p.peek().s == "...":
            discard p.next()
            hasSpread = true
            if run.len > 0:
              let lit = ast.newTree(nkArray)
              for e in run: lit.add(e)
              parts.add(lit)
              run = @[]
            parts.add(patOpNode("arrSpread", p.parseExpr()))
            if p.atPunct(","):
              discard p.next()
              continue
            break
          run.add(p.parseExpr())
          if p.atPunct(","):
            discard p.next()
            continue
          break
      p.expectPunct("]")
      if not hasSpread:
        result = ast.newTree(nkArray)
        for e in run: result.add(e)
      else:
        if run.len > 0:
          let lit = ast.newTree(nkArray)
          for e in run: lit.add(e)
          parts.add(lit)
        result = parts[0]
        for i in 1 ..< parts.len:
          result = patOpNode("arrConcat", result, parts[i])
    elif t.s == "{":
      # object literal; keys: ident, "str", 123, or [expr] computed.
      # Shorthand `{a}`; spread `...s` merges via `objAssign` (nil
      # sources skipped, like JS); dynamic computed keys store through
      # the core (receiver threaded, keeping evaluation order). Purely
      # static literals stay plain `nkObjectStorage` (fast path).
      # Methods `m() {}` (and `"m"()`, `[k]()`, `async m()`) hoist a
      # named proc stored as the value — readable and `typeof`-able,
      # but calling it needs indirect calls (loud error at the call
      # site). Getters/setters (`get x() {}`, `set x(v) {}` and the
      # string/numeric/computed forms) lower to `nkObjAccessor`
      # entries (static keys, kept in the pending run) or
      # `nkObjDefineAccessor` steps (computed keys, folded through
      # `objMergeAcc`); generator methods stay rejected.
      discard p.next()
      var pending: seq[Node] = @[]
      var acc: Node = nil
      var protoVal: Node = nil
        ## Plain `__proto__:` entry value (Annex B): installs the
        ## literal's [[Prototype]] instead of an own property.
      var litProcs: seq[Node] = @[]
        ## Method/accessor proc nodes hoisted by this literal, for
        ## object-literal `super` home-object binding below.
      proc containsSuper(n: Node): bool =
        ## Any unbound super placeholder under `n` (nested class
        ## bodies excluded: they bind their own homes).
        if n == nil:
          return false
        case n.kind
        of nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString, nkRegex,
            nkIdent, nkVarTy, nkDocComment:
          return false
        of nkClassDef:
          return false
        of nkJsSuperMethod, nkJsSuperMethodDyn, nkJsSuperGet:
          if n.len >= 1 and n[0].kind == nkEmpty:
            return true
          for i in 1 ..< n.len:
            if containsSuper(n[i]): return true
          return false
        else:
          for i in 0 ..< n.len:
            if containsSuper(n[i]): return true
          return false
      proc bindSuperHome(n: Node, homeName: string) =
        ## Rewrite unbound super placeholders in a method body to
        ## the object-literal home kinds bound to `homeName`.
        if n == nil:
          return
        case n.kind
        of nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString, nkRegex,
            nkIdent, nkVarTy, nkDocComment:
          return
        of nkClassDef:
          return
        of nkJsSuperMethod, nkJsSuperMethodDyn:
          if n.len >= 1 and n[0].kind == nkEmpty:
            n.kind = nkJsSuperHomeMethod
            n[0] = ast.newIdent(homeName)
          for i in 1 ..< n.len:
            bindSuperHome(n[i], homeName)
        of nkJsSuperGet:
          if n.len >= 1 and n[0].kind == nkEmpty:
            n.kind = nkJsSuperHomeGet
            n[0] = ast.newIdent(homeName)
          for i in 1 ..< n.len:
            bindSuperHome(n[i], homeName)
        else:
          for i in 0 ..< n.len:
            bindSuperHome(n[i], homeName)
      if not p.atPunct("}"):
        while true:
          if p.atPunct("}"):
            break
          if p.peek().kind == tkOp and p.peek().s == "...":
            discard p.next()
            objMergeSpread(acc, pending, p.parseExpr())
            if p.atPunct(","):
              discard p.next()
              continue
            else: break
          var genM = false
          if p.peek().kind == tkOp and p.peek().s == "*":
            discard p.next()
            genM = true
          var kt = p.next()
          # `async m() {}`: async marker + ident + `(` is an async
          # method; otherwise `async` is a plain key.
          var asyncM = false
          if kt.kind == tkIdent and kt.s == "async":
            if p.peek().kind == tkOp and p.peek().s == "*":
              asyncM = true
              genM = true
              discard p.next() # generator marker
            elif p.peek().kind == tkIdent and p.peekAt(1).kind == tkPunct and
                p.peekAt(1).s == "(":
              asyncM = true
            elif p.peek().kind == tkPunct and p.peek().s == "[":
              # Computed key: `async [k]() {}` (scan to the matching `]`).
              var depth = 0
              var j = 0
              while j < 64:
                let tk2 = p.peekAt(j)
                if tk2.kind == tkEof:
                  break
                if tk2.kind == tkPunct and tk2.s == "[":
                  inc depth
                elif tk2.kind == tkPunct and tk2.s == "]":
                  dec depth
                  if depth == 0:
                    let after = p.peekAt(j + 1)
                    if after.kind == tkPunct and after.s == "(":
                      asyncM = true
                    break
                inc j
            if asyncM:
              kt = p.next()
          var accKind = ""
          if not asyncM and kt.kind == tkIdent and
              kt.s in ["get", "set"] and p.objAccessorAhead():
            accKind = kt.s
            kt = p.next()
          # method shorthand: `m() {}`, `"m"() {}`, `0() {}`, `[k]() {}`.
          # A `(` after the key name can only be a method (properties
          # need `:`), so there is no ambiguity with plain keys.
          var mKey: Node = nil
          var mDynKey: Node = nil
          var mBase = "m"
          if kt.kind == tkIdent:
            mKey = ast.newIdent(kt.s, kt.ln, kt.col)
            mBase = kt.s
          elif kt.kind == tkString:
            mKey = ast.newStringLit(kt.s)
            mBase = kt.s
          elif kt.kind == tkInt:
            mKey = ast.newStringLit($kt.i)
            mBase = $kt.i
          elif kt.kind == tkFloat:
            mKey = ast.newStringLit(jsNumKey(kt.f))
            mBase = jsNumKey(kt.f)
          elif kt.kind == tkPunct and kt.s == "[":
            mDynKey = p.parseExpr()
            p.expectPunct("]")
          elif isWordTok(kt):
            # reserved-word key (`{default: 1}`, `{new: 2}` are legal)
            mKey = ast.newIdent(kt.s, kt.ln, kt.col)
            mBase = kt.s
          else:
            raise err(kt, "expected object key")
          if p.atPunct("("):
            # hoist the method body as a named proc (gensym keeps the
            # method name for stack traces); the property holds the
            # proc value, like `{m: f}` does for named functions.
            # The body parses with a clean hoist list: otherwise an
            # earlier pending hoist would be flushed *into* this body
            # by its statement drains, leaving the property dangling.
            var clean = ""
            for ch in mBase:
              if ch.isAlphaNumeric() or ch == '_':
                clean.add(ch)
              if clean.len >= 24: break
            let gtmp = p.freshTmp(if clean.len > 0: clean else: "m")
            let savedHoists = p.hoists
            p.hoists = @[]
            if genM and accKind.len > 0:
              raise err(kt, "generator methods cannot be accessors")
            let procNode = p.parseFunctionDecl(
              ast.newIdent(gtmp.ident, kt.ln, kt.col), isAsync = asyncM,
              accessorKind = accKind, isGen = genM, superAllowed = true)
            let innerHoists = p.hoists
            p.hoists = savedHoists
            for h in innerHoists:
              p.hoists.add(h)
            p.hoists.add(procNode)
            litProcs.add(procNode)
            # Generator/async methods split into a wrapper proc
            # plus an inner coroutine hoisted by parseFunctionDecl;
            # the super placeholders live in the inner body.
            for h in innerHoists:
              litProcs.add(h)
            if accKind.len > 0 and procNode.len >= 3:
              # nkProc(name, genericParams, formal, body); formal
              # children after the return-type ident are the params.
              let nParams = procNode[2].len - 1
              if accKind == "get" and nParams != 0:
                raise err(kt, "getter must not have parameters")
              if accKind == "set" and nParams != 1:
                raise err(kt, "setter must have exactly one parameter")
            let mVal = ast.newIdent(gtmp.ident, kt.ln, kt.col)
            if accKind.len > 0:
              let accNode = ast.newTree(nkObjAccessor,
                if mDynKey != nil:
                  ast.newTree(nkBracket, mDynKey)
                else:
                  mKey,
                if accKind == "get": mVal else: ast.newEmpty(),
                if accKind == "set": mVal else: ast.newEmpty())
              if mDynKey != nil:
                objMergeAcc(p, acc, pending, accNode)
              else:
                pending.add(accNode)
            elif mDynKey != nil:
              objMergeDyn(p, acc, pending, mDynKey, mVal)
            else:
              pending.add(ast.newTree(nkColon, mKey, mVal))
            if p.atPunct(","):
              discard p.next()
              continue
            else: break
          if mDynKey != nil:
            # dynamic computed key: `{[k]: v}` stores through the core
            # (receiver threaded by `objMergeDyn`).
            p.expectPunct(":")
            objMergeDyn(p, acc, pending, mDynKey, p.parseExpr())
            if p.atPunct(","):
              discard p.next()
              continue
            else: break
          if mKey.kind == nkIdent and (p.atPunct(",") or p.atPunct("}")):
            # shorthand `{a}` -> `{a: a}`
            pending.add(ast.newTree(nkColon, mKey,
              ast.newIdent(mKey.ident, mKey.ln, mKey.col)))
            if p.atPunct(","):
              discard p.next()
              continue
            else: break
          p.expectPunct(":")
          let valNode = p.parseExpr()
          if (mKey.kind == nkIdent and mKey.ident == "__proto__") or
              (mKey.kind == nkString and mKey.stringVal == "__proto__"):
            # Annex B `__proto__:` (plain-name or string-literal
            # key only; computed/shorthand/method forms stay
            # ordinary properties): diverted to the wrap below.
            protoVal = valNode
          else:
            pending.add(ast.newTree(nkColon, mKey, valNode))
          if p.atPunct(","):
            discard p.next()
            continue
          else: break
      p.expectPunct("}")
      objMergeFlush(pending, acc)
      if acc != nil:
        result = acc
      else:
        result = ast.newTree(nkObjectStorage)
      var homeNeeded = false
      for pr in litProcs:
        if containsSuper(pr):
          homeNeeded = true
          break
      if protoVal != nil or homeNeeded:
        # Evaluate the literal into a home temp first (methods
        # cannot run before the literal completes), bind any
        # `super` placeholders to it, then install an explicit
        # `__proto__` prototype. The proto value evaluates after
        # the other properties (documented order deviation).
        # The temp is one slot per literal site: re-entrant
        # evaluation of the same literal overwrites it (same
        # caveat as dynamic class bindings).
        let homeTmp = p.freshTmp("home")
        var tup = ast.newTree(nkTuple)
        tup.add(ast.newTree(nkInfix, ast.newIdent("="),
          ast.newIdent(homeTmp.ident, homeTmp.ln, homeTmp.col), result))
        if homeNeeded:
          for pr in litProcs:
            bindSuperHome(pr, homeTmp.ident)
        if protoVal != nil:
          tup.add(ast.newTree(nkCall, ast.newIdent("__sysObjSetProto"),
            ast.newIdent(homeTmp.ident, homeTmp.ln, homeTmp.col),
            protoVal))
        tup.add(ast.newIdent(homeTmp.ident, homeTmp.ln, homeTmp.col))
        result = tup
    else:
      raise err(t, "unexpected '" & t.s & "'")
  of tkOp:
    discard p.next()
    if t.s == "!":
      # `!x`: vancode's `not` prefix only handles bools; statically-bool
      # operands stay on it, everything else takes the core dynamic
      # operator (truthiness dispatch).
      let operand = p.parseExpr(13)
      result =
        if p.inferTy(operand) == jtBool:
          ast.newTree(nkPrefix, ast.newIdent("not"), operand)
        else:
          dynUnNode("!", operand)
    elif t.s == "~":
      # bitwise NOT is 32-bit (ToInt32); always dynamic.
      result = dynUnNode("~", p.parseExpr(13))
    elif t.s == "-":
      # unary minus: ToNumber, always float. Statically-numeric
      # operands stay on the prefix form (NegI/NegF); anything else
      # takes the core dynamic operator.
      # Operand level 13: binds looser than `**` prec 13 only via the
      # strict `<` cutoff (`-2 ** 2` is `-(2 ** 2)`), tighter than `*`.
      let operand = p.parseExpr(13)
      result =
        if p.inferTy(operand) in {jtInt, jtFloat}:
          ast.newTree(nkPrefix, ast.newIdent("-"), operand)
        else:
          dynUnNode("-", operand)
    elif t.s == "+":
      # unary plus is ToNumber in JS (the prefix form is a noop stub
      # for statics, exact only for known numerics).
      let operand = p.parseExpr(13)
      result =
        if p.inferTy(operand) in {jtInt, jtFloat}:
          ast.newTree(nkPrefix, ast.newIdent("+"), operand)
        else:
          dynUnNode("+", operand)
    elif t.s in ["++", "--"]:
      # Prefix inc/dec is a real nkPrefix node (op identifier plus
      # the target parsed once); codegen resolves it through the
      # unary guard, which compiles the target address once.
      let target = p.parsePostfix(p.parsePrimary())
      if isPrivTarget(target):
        result = p.incDesugar(target, t.s, true)
      else:
        let okTarget = target.kind in {nkIdent, nkDot, nkBracket}
        if not okTarget:
          raise err(t, "'" & t.s & "' needs an assignable target")
        if target.kind == nkIdent and p.inferTy(target) == jtInt:
          p.recordTy(target.ident, jtInt)
        result = ast.newTree(nkPrefix, ast.newIdent(t.s), target)
    elif t.s == "#":
      # Private-in: `#x in obj` (brand check; class bodies only, the
      # post-pass fills the class binding).
      let nt = p.next()
      if nt.kind != tkIdent:
        raise err(nt, "expected private name after '#'")
      let intok = p.next()
      if intok.kind != tkIn:
        raise err(intok, "expected 'in' after '#" & nt.s & "'")
      let rhs = p.parseExpr(9)
      result = ast.newTree(nkCall, ast.newIdent("jsPrivIn"),
        ast.newEmpty(), ast.newStringLit(nt.s), rhs)
    else:
      raise err(t, "unexpected operator '" & t.s & "'")
  of tkEof:
    raise err(t, "unexpected end of input")
  of tkIn:
    raise err(t, "'in' needs a left-hand value (like `k in obj`) " &
      "in the Carne engine")
  else:
    raise err(t, "unexpected '" & t.s & "'")

var dispatchSeq = 0
  ## Monotonic temp suffix for jsDispatch receiver bindings.
  ## Parsing is single-threaded per run, so a module counter is
  ## hygienic enough (names only need uniqueness within one script).

proc privDispatch(recv, nameLit: Node, args: seq[Node]): Node =
  ## `recv.#m(args)`: brand-checked read through `jsPrivGet`, then a
  ## this-bound indirect call (same temp-tuple shape as jsDispatch,
  ## so the receiver evaluates exactly once).
  inc dispatchSeq
  let tmp = "__recv" & $dispatchSeq
  var tup = ast.newTree(nkTuple)
  tup.add(ast.newTree(nkInfix, ast.newIdent("="),
    ast.newIdent(tmp), recv))
  var call = ast.newTree(nkJsCallIndPriv,
    ast.newTree(nkCall, ast.newIdent("jsPrivGet"),
      ast.newIdent(tmp), ast.newEmpty(), nameLit))
  call.add(ast.newIdent(tmp))
  for a in args: call.add(a)
  tup.add(call)
  tup

proc jsDispatch(recv, key: Node, args: seq[Node],
    ownOnly = false): Node =
  ## Dynamic method call: indirect through the runtime method lookup
  ## (own proc-valued fields, class chain, class statics, builtin
  ## prototype fallback). The receiver binds to a temp first (the
  ## cmp-idiom tuple shape), so it evaluates exactly once even for
  ## side-effectful receivers (`a.splice(1, 2).join(...)`). CommonJS
  ## namespace receivers (`jtRequire`) use `ownOnly` so builtin names
  ## like `join` resolve the module's own export.
  inc dispatchSeq
  let tmp = "__recv" & $dispatchSeq
  var tup = ast.newTree(nkTuple)
  tup.add(ast.newTree(nkInfix, ast.newIdent("="),
    ast.newIdent(tmp), recv))
  let kind = if ownOnly: nkJsCallIndOwn else: nkJsCallInd
  var call = ast.newTree(kind,
    ast.newTree(nkCall, ast.newIdent("jsGetMethod"),
      ast.newIdent(tmp), key))
  call.add(ast.newIdent(tmp))
  for a in args: call.add(a)
  tup.add(call)
  result = tup

proc foldSpreadArgs(segs: seq[tuple[node: Node, spread: bool]]): Node =
  ## Pack spread-call segments into one argument-array expression,
  ## folding plain runs (array literals) and `arrSpread` sources
  ## through `arrConcat` exactly like array-literal spread.
  var run: seq[Node] = @[]
  var parts: seq[Node] = @[]
  for s in segs:
    if s.spread:
      if run.len > 0:
        let lit = ast.newTree(nkArray)
        for e in run: lit.add(e)
        parts.add(lit)
        run = @[]
      parts.add(patOpNode("arrSpread", s.node))
    else:
      run.add(s.node)
  if run.len > 0:
    let lit = ast.newTree(nkArray)
    for e in run: lit.add(e)
    parts.add(lit)
  if parts.len == 0:
    return ast.newTree(nkArray)
  result = parts[0]
  for i in 1 ..< parts.len:
    result = patOpNode("arrConcat", result, parts[i])

proc applyCallNode(fnExpr, thisExpr, arrNode: Node): Node =
  ## `(jsGetMethod(fnExpr, "apply"))(thisExpr, arrNode)`: the
  ## Function.prototype.apply wrapper the host mints for function
  ## values unfolds arrNode into the call arguments.
  let wrap = ast.newTree(nkCall, ast.newIdent("jsGetMethod"), fnExpr,
    ast.newStringLit("apply"))
  result = ast.newTree(nkCall, wrap, thisExpr, arrNode)

proc spreadFirstArgCall(p: var Parser,
    segs: seq[tuple[node: Node, spread: bool]], emptyVal: Node,
    callOf: proc (first: Node): Node {.closure.}): Node =
  ## Spread call for single-argument callees (`String`, error
  ## factories, `Promise`): bind the packed arguments once, then
  ## call with element 0 (or emptyVal when the pack is empty,
  ## matching the fixed-arity paths).
  let tmp = p.freshTmp("sargs")
  proc idOf: Node = ast.newIdent(tmp.ident, tmp.ln, tmp.col)
  var tup = ast.newTree(nkTuple)
  tup.add(ast.newTree(nkInfix, ast.newIdent("="), tmp,
    foldSpreadArgs(segs)))
  let lenNode = ast.newTree(nkDot, idOf(), ast.newIdent("length"))
  let isEmpty = dynOpNode("==", lenNode, ast.newIntLit(0))
  var thenB = ast.newTree(nkBlock)
  thenB.add(emptyVal)
  var elseB = ast.newTree(nkBlock)
  elseB.add(callOf(ast.newTree(nkBracket, idOf(), ast.newIntLit(0))))
  tup.add(ast.newTree(nkIf, isEmpty, thenB, elseB))
  tup

proc spreadPlainCall(p: var Parser, callee: Node,
    segs: seq[tuple[node: Node, spread: bool]]): Node =
  ## `callee(...segs)` on a plain callee expression: evaluate the
  ## callee, pack the arguments, and invoke through the apply
  ## wrapper. Single-argument factory callees keep their
  ## fixed-arity desugars (their ident values are not callable).
  if callee.kind == nkIdent:
    if callee.ident == "String":
      return spreadFirstArgCall(p, segs, ast.newStringLit(""),
        proc (first: Node): Node = toStrCall(first))
    if callee.ident in classlib.JsErrorCtors:
      let idc = copyTree(callee)
      return spreadFirstArgCall(p, segs,
        ast.newTree(nkCall, copyTree(callee), ast.newNil()),
        proc (first: Node): Node =
          result = ast.newTree(nkCall, idc)
          result.add(first))
    if callee.ident == "Promise":
      return spreadFirstArgCall(p, segs,
        ast.newTree(nkCall, ast.newIdent("__promiseNew"), ast.newNil()),
        proc (first: Node): Node =
          result = ast.newTree(nkCall, ast.newIdent("__promiseNew"))
          result.add(first))
  result = applyCallNode(callee, ast.newIdent("undefined"),
    foldSpreadArgs(segs))

proc spreadMethodCall(p: var Parser, recv, keyNode: Node,
    segs: seq[tuple[node: Node, spread: bool]]): Node =
  ## `recv[key](...segs)`: temp-bind the receiver (evaluated once),
  ## resolve through the runtime method lookup, and invoke through
  ## the apply wrapper with the receiver as `this`. Builtin fast
  ## desugars decline for spread calls (argument counts are only
  ## known at runtime); jsGetMethod's own-first lookup keeps
  ## namespace own fields winning over builtin namesakes.
  inc dispatchSeq
  let tmp = "__recv" & $dispatchSeq
  var tup = ast.newTree(nkTuple)
  tup.add(ast.newTree(nkInfix, ast.newIdent("="),
    ast.newIdent(tmp), recv))
  let fnExpr = ast.newTree(nkCall, ast.newIdent("jsGetMethod"),
    ast.newIdent(tmp), keyNode)
  tup.add(applyCallNode(fnExpr, ast.newIdent(tmp), foldSpreadArgs(segs)))
  tup

proc privSpreadCall(p: var Parser, recv, nameLit: Node,
    segs: seq[tuple[node: Node, spread: bool]]): Node =
  ## `recv.#m(...segs)`: privDispatch with packed arguments through
  ## the apply wrapper (`jsPrivGet` resolves the bound method).
  inc dispatchSeq
  let tmp = "__recv" & $dispatchSeq
  var tup = ast.newTree(nkTuple)
  tup.add(ast.newTree(nkInfix, ast.newIdent("="),
    ast.newIdent(tmp), recv))
  let fnExpr = ast.newTree(nkCall, ast.newIdent("jsPrivGet"),
    ast.newIdent(tmp), ast.newEmpty(), nameLit)
  tup.add(applyCallNode(fnExpr, ast.newIdent(tmp), foldSpreadArgs(segs)))
  tup

var callbackSeq = 0
  ## Monotonic temp suffix for callback-method desugars (same
  ## single-threaded hygienic counter idea as `dispatchSeq`).

proc desugarYieldStar(p: var Parser, operand: Node): Node =
  ## `yield* operand`: delegation state machine over the operand's
  ## iterator (`__sysIteratorOf` resolves it). Modes: 0 = sent
  ## value (inner `next`), 1 = outer throw (forwarded through
  ## `__sysYieldStarThrow` from the yield's catch), 2 = outer
  ## return (the yield's finally reads the drive's resume info via
  ## `__sysGenResumeInfo` and `continue`s the loop, swallowing the
  ## return completion so `__sysYieldStarReturn` can forward it).
  ## A done inner result completes the expression with its value,
  ## except mode 2 which returns from the outer generator with it.
  ## Async generators share this shape (their inner results are
  ## promises, so delegation there stays a documented deviation).
  let itT = p.freshTmp("it")
  let sentT = p.freshTmp("sent")
  let stepT = p.freshTmp("step")
  let resT = p.freshTmp("yres")
  let modeT = p.freshTmp("ymode")
  let kindT = p.freshTmp("ykind")
  let yvT = p.freshTmp("yval")
  let infoT = p.freshTmp("yinfo")
  let errT = p.freshTmp("yerr")
  proc idOf(t: Node): Node =
    ast.newIdent(t.ident, t.ln, t.col)
  proc undefCall: Node =
    ast.newTree(nkCall, ast.newIdent("__sysUndefined"))
  proc assignTo(t: Node, v: Node): Node =
    ast.newTree(nkInfix, ast.newIdent("="), idOf(t), v)
  proc hostCall2(name: string, a: Node, b: Node): Node =
    ast.newTree(nkCall, ast.newIdent(name), a, b)
  var tup = ast.newTree(nkTuple)
  tup.add(assignTo(itT,
    ast.newTree(nkCall, ast.newIdent("__sysIteratorOf"), operand)))
  tup.add(assignTo(sentT, undefCall()))
  tup.add(assignTo(stepT, undefCall()))
  tup.add(assignTo(resT, undefCall()))
  tup.add(assignTo(modeT, ast.newIntLit(0)))
  # --- obtain the next inner result by mode ---
  proc modeIs(m: int64): Node =
    ast.newTree(nkInfix, ast.newIdent("=="), idOf(modeT),
      ast.newIntLit(m))
  var blkNext = ast.newTree(nkBlock)
  blkNext.add(assignTo(stepT, jsDispatch(idOf(itT),
    ast.newStringLit("next"), @[idOf(sentT)])))
  var blkThrow = ast.newTree(nkBlock)
  blkThrow.add(assignTo(stepT, hostCall2("__sysYieldStarThrow",
    idOf(itT), idOf(sentT))))
  var blkReturn = ast.newTree(nkBlock)
  blkReturn.add(assignTo(stepT, hostCall2("__sysYieldStarReturn",
    idOf(itT), idOf(sentT))))
  var ifReturn = ast.newTree(nkIf, modeIs(2), blkReturn)
  ifReturn.add(ast.newTree(nkBlock, blkNext))
  var ifThrow = ast.newTree(nkIf, modeIs(1), blkThrow, ifReturn)
  var dispatch = ast.newTree(nkIf, modeIs(0), blkNext, ifThrow)
  # --- completion handling ---
  var doneBlk = ast.newTree(nkBlock)
  var retIf = ast.newTree(nkIf, modeIs(2), ast.newTree(nkBlock,
    ast.newTree(nkReturn,
      ast.newTree(nkDot, idOf(stepT), ast.newIdent("value")))))
  doneBlk.add(retIf)
  doneBlk.add(assignTo(resT,
    ast.newTree(nkDot, idOf(stepT), ast.newIdent("value"))))
  doneBlk.add(ast.newTree(nkBreak))
  let doneCond = ast.newTree(nkDot, idOf(stepT), ast.newIdent("done"))
  # --- suspend at the inner value, capturing throw/return ---
  var tryBody = ast.newTree(nkBlock)
  tryBody.add(assignTo(sentT, ast.newTree(nkYield, idOf(yvT))))
  tryBody.add(assignTo(modeT, ast.newIntLit(0)))
  tryBody.add(assignTo(kindT, ast.newIntLit(1)))
  var catchBody = ast.newTree(nkBlock)
  catchBody.add(assignTo(sentT, idOf(errT)))
  catchBody.add(assignTo(modeT, ast.newIntLit(1)))
  catchBody.add(assignTo(kindT, ast.newIntLit(2)))
  var finBody = ast.newTree(nkBlock)
  var finInner = ast.newTree(nkBlock)
  finInner.add(assignTo(infoT,
    ast.newTree(nkCall, ast.newIdent("__sysGenResumeInfo"))))
  var finRetBlk = ast.newTree(nkBlock)
  finRetBlk.add(assignTo(sentT,
    ast.newTree(nkBracket, idOf(infoT), ast.newIntLit(1))))
  finRetBlk.add(assignTo(modeT, ast.newIntLit(2)))
  finRetBlk.add(ast.newTree(nkContinue))
  finInner.add(ast.newTree(nkIf,
    ast.newTree(nkInfix, ast.newIdent("=="),
      ast.newTree(nkBracket, idOf(infoT), ast.newIntLit(0)),
      ast.newIntLit(2)),
    finRetBlk))
  finInner.add(assignTo(modeT, ast.newIntLit(0)))
  finInner.add(assignTo(sentT, undefCall()))
  finBody.add(ast.newTree(nkIf,
    ast.newTree(nkInfix, ast.newIdent("=="), idOf(kindT),
      ast.newIntLit(0)), finInner))
  let tryNode = ast.newTree(nkTry, tryBody, idOf(errT), catchBody,
    finBody)
  var loopBody = ast.newTree(nkBlock)
  loopBody.add(dispatch)
  loopBody.add(ast.newTree(nkIf, doneCond, doneBlk))
  loopBody.add(assignTo(yvT,
    ast.newTree(nkDot, idOf(stepT), ast.newIdent("value"))))
  loopBody.add(assignTo(kindT, ast.newIntLit(0)))
  loopBody.add(tryNode)
  tup.add(ast.newTree(nkWhile, ast.newBoolLit(true), loopBody))
  tup.add(idOf(resT))
  tup

proc cbTmpName(base: string): string =
  inc callbackSeq
  "__cb" & base & $callbackSeq

proc cbLenOf(recv: string): Node =
  ast.newTree(nkDot, ast.newIdent(recv), ast.newIdent("length"))

proc cbElemOf(recv, idx: string): Node =
  ast.newTree(nkBracket, ast.newIdent(recv), ast.newIdent(idx))

proc cbCall(fn: string, callArgs: seq[Node]): Node =
  result = ast.newTree(nkCall, ast.newIdent(fn))
  for a in callArgs: result.add(a)

proc cbInvoke(fn, recv, idx: string): Node =
  ## `fn(recv[idx], idx, recv)` (JS callback argument shape).
  cbCall(fn, @[cbElemOf(recv, idx), ast.newIdent(idx),
    ast.newIdent(recv)])

proc cbAssign(target, val: Node): Node =
  ast.newTree(nkInfix, ast.newIdent("="), target, val)

proc cbPush(outTmp: string, v: Node): Node =
  hostCall("arrPush", ast.newIdent(outTmp), @[v], 1)

proc desugarCallbackMethod(obj: Node, m: string, args: seq[Node],
    at: Tok): Node =
  ## `arr.map(cb)` and friends as an `nkIf`-expression block: the
  ## receiver and callback bind to temps once, an indexed `while`
  ## loop invokes the (first-class) callback value, and the final
  ## expression statement yields the result. A `thisArg` second
  ## argument is ignored (documented caveat).
  ##
  ## Runtime guard: plain objects with own methods named like array
  ## callback methods (db models' `find`, a `filter` export, ...)
  ## must dispatch dynamically, so the loop desugar only applies
  ## when the receiver really is an array at runtime. The receiver
  ## binds to a temp first, so it still evaluates exactly once.
  let recvBind = cbTmpName("recv")
  let recv = cbTmpName("r")
  let fn = cbTmpName("f")
  let outTmp = cbTmpName("o")
  let idx = cbTmpName("i")
  let done = cbTmpName("d")
  let isReduce = m in ["reduce", "reduceRight"]
  let backwards = m == "reduceRight"
  let hasInit = args.len >= 2
  let cbArg = if args.len > 0: args[0] else: ast.newNil()
  var blk = ast.newTree(nkBlock)
  blk.add(letDecl(ast.newIdent(recv), ast.newIdent(recvBind)))
  blk.add(letDecl(ast.newIdent(fn), cbArg))
  proc idxInit(): Node =
    if backwards:
      let fromIdx = if isReduce and not hasInit: 2 else: 1
      ast.newTree(nkInfix, ast.newIdent("-"), cbLenOf(recv),
        ast.newIntLit(fromIdx.int64))
    elif isReduce and not hasInit:
      ast.newIntLit(1)
    else:
      ast.newIntLit(0)
  if isReduce and not hasInit:
    blk.add(letDecl(ast.newIdent(outTmp), ast.newNil()))
    let throwNode = ast.newTree(nkThrow, ast.newTree(nkCall,
      ast.newIdent("TypeError"),
      ast.newStringLit("Reduce of empty array with no initial value")))
    throwNode.ln = at.ln
    throwNode.col = at.col
    blk.add(ast.newTree(nkIf,
      ast.newTree(nkInfix, ast.newIdent("=="), cbLenOf(recv),
        ast.newIntLit(0)),
      ast.newTree(nkBlock, throwNode)))
    let startIdx =
      if backwards:
        ast.newTree(nkInfix, ast.newIdent("-"), cbLenOf(recv),
          ast.newIntLit(1))
      else:
        ast.newIntLit(0)
    blk.add(cbAssign(ast.newIdent(outTmp),
      ast.newTree(nkBracket, ast.newIdent(recv), startIdx)))
  else:
    var outInit: Node
    case m
    of "find": outInit = ast.newNil()
    of "findIndex": outInit = ast.newIntLit(-1)
    of "every": outInit = ast.newBoolLit(true)
    of "some": outInit = ast.newBoolLit(false)
    of "forEach": outInit = ast.newNil()
    else:
      if isReduce: outInit = args[1]
      else: outInit = ast.newTree(nkArray)
    blk.add(letDecl(ast.newIdent(outTmp), outInit))
  blk.add(letDecl(ast.newIdent(idx), idxInit()))
  if m in ["find", "findIndex", "every", "some"]:
    blk.add(letDecl(ast.newIdent(done), ast.newBoolLit(false)))
  var body = ast.newTree(nkBlock)
  case m
  of "map":
    body.add(cbPush(outTmp, cbInvoke(fn, recv, idx)))
  of "forEach":
    body.add(cbInvoke(fn, recv, idx))
  of "filter":
    body.add(ast.newTree(nkIf, cbInvoke(fn, recv, idx),
      ast.newTree(nkBlock, cbPush(outTmp, cbElemOf(recv, idx)))))
  of "flatMap":
    let rTmp = cbTmpName("v")
    body.add(letDecl(ast.newIdent(rTmp), cbInvoke(fn, recv, idx)))
    let j = cbTmpName("j")
    var inner = ast.newTree(nkBlock)
    inner.add(letDecl(ast.newIdent(j), ast.newIntLit(0)))
    var jbody = ast.newTree(nkBlock)
    jbody.add(cbPush(outTmp,
      ast.newTree(nkBracket, ast.newIdent(rTmp), ast.newIdent(j))))
    jbody.add(cbAssign(ast.newIdent(j),
      ast.newTree(nkInfix, ast.newIdent("+"), ast.newIdent(j),
        ast.newIntLit(1))))
    inner.add(ast.newTree(nkWhile,
      ast.newTree(nkInfix, ast.newIdent("<"), ast.newIdent(j),
        ast.newTree(nkDot, ast.newIdent(rTmp),
          ast.newIdent("length"))),
      jbody))
    body.add(ast.newTree(nkIf,
      patOpNode("isArray", ast.newIdent(rTmp)), inner,
      ast.newTree(nkBlock, cbPush(outTmp, ast.newIdent(rTmp)))))
  of "find", "findIndex":
    var inner = ast.newTree(nkBlock)
    inner.add(cbAssign(ast.newIdent(outTmp),
      if m == "find": cbElemOf(recv, idx) else: ast.newIdent(idx)))
    inner.add(cbAssign(ast.newIdent(done), ast.newBoolLit(true)))
    body.add(ast.newTree(nkIf,
      ast.newTree(nkInfix, ast.newIdent("and"),
        ast.newTree(nkPrefix, ast.newIdent("not"),
          ast.newIdent(done)),
        cbInvoke(fn, recv, idx)),
      inner))
  of "every":
    var inner = ast.newTree(nkBlock)
    inner.add(cbAssign(ast.newIdent(outTmp), ast.newBoolLit(false)))
    inner.add(cbAssign(ast.newIdent(done), ast.newBoolLit(true)))
    body.add(ast.newTree(nkIf,
      dynUnNode("!", cbInvoke(fn, recv, idx)), inner))
  of "some":
    var inner = ast.newTree(nkBlock)
    inner.add(cbAssign(ast.newIdent(outTmp), ast.newBoolLit(true)))
    inner.add(cbAssign(ast.newIdent(done), ast.newBoolLit(true)))
    body.add(ast.newTree(nkIf, cbInvoke(fn, recv, idx), inner))
  of "reduce", "reduceRight":
    body.add(cbAssign(ast.newIdent(outTmp),
      cbCall(fn, @[ast.newIdent(outTmp), cbElemOf(recv, idx),
        ast.newIdent(idx), ast.newIdent(recv)])))
  else:
    discard
  let stepOp = if backwards: "-" else: "+"
  body.add(cbAssign(ast.newIdent(idx),
    ast.newTree(nkInfix, ast.newIdent(stepOp), ast.newIdent(idx),
      ast.newIntLit(1))))
  var cond: Node
  if backwards:
    cond = ast.newTree(nkInfix, ast.newIdent(">="), ast.newIdent(idx),
      ast.newIntLit(0))
  else:
    cond = ast.newTree(nkInfix, ast.newIdent("<"), ast.newIdent(idx),
      cbLenOf(recv))
  if m in ["find", "findIndex", "every", "some"]:
    cond = ast.newTree(nkInfix, ast.newIdent("and"), cond,
      ast.newTree(nkPrefix, ast.newIdent("not"), ast.newIdent(done)))
  blk.add(ast.newTree(nkWhile, cond, body))
  blk.add(if m == "forEach": ast.newNil() else: ast.newIdent(outTmp))
  let tup = ast.newTree(nkTuple)
  tup.add(ast.newTree(nkInfix, ast.newIdent("="),
    ast.newIdent(recvBind), obj))
  tup.add(ast.newTree(nkIf, patOpNode("isArray", ast.newIdent(recvBind)),
    blk,
    ast.newTree(nkBlock,
      jsDispatch(ast.newIdent(recvBind), ast.newStringLit(m), args, false))))
  result = tup

proc desugarSortCmp(obj, cmp: Node): Node =
  ## `arr.sort(cmp)` as an insertion-sort `nkIf`-expression block
  ## (stable; the comparator returns a number, like JS). The array
  ## sorts in place and the receiver is the result, like JS.
  let recv = cbTmpName("r")
  let fn = cbTmpName("f")
  let i = cbTmpName("i")
  let j = cbTmpName("j")
  let k = cbTmpName("k")
  var blk = ast.newTree(nkBlock)
  blk.add(letDecl(ast.newIdent(recv), obj))
  blk.add(letDecl(ast.newIdent(fn), cmp))
  blk.add(letDecl(ast.newIdent(i), ast.newIntLit(1)))
  var body = ast.newTree(nkBlock)
  body.add(letDecl(ast.newIdent(k), cbElemOf(recv, i)))
  body.add(letDecl(ast.newIdent(j),
    ast.newTree(nkInfix, ast.newIdent("-"), ast.newIdent(i),
      ast.newIntLit(1))))
  var jbody = ast.newTree(nkBlock)
  proc shiftedIdx(): Node =
    ast.newTree(nkInfix, ast.newIdent("+"), ast.newIdent(j),
      ast.newIntLit(1))
  jbody.add(cbAssign(
    ast.newTree(nkBracket, ast.newIdent(recv), shiftedIdx()),
    ast.newTree(nkBracket, ast.newIdent(recv), ast.newIdent(j))))
  jbody.add(cbAssign(ast.newIdent(j),
    ast.newTree(nkInfix, ast.newIdent("-"), ast.newIdent(j),
      ast.newIntLit(1))))
  let cmpCond = ast.newTree(nkInfix, ast.newIdent(">"),
    cbCall(fn, @[ast.newTree(nkBracket, ast.newIdent(recv),
      ast.newIdent(j)), ast.newIdent(k)]),
    ast.newIntLit(0))
  body.add(ast.newTree(nkWhile,
    ast.newTree(nkInfix, ast.newIdent("and"),
      ast.newTree(nkInfix, ast.newIdent(">="), ast.newIdent(j),
        ast.newIntLit(0)),
      cmpCond),
    jbody))
  body.add(cbAssign(
    ast.newTree(nkBracket, ast.newIdent(recv), shiftedIdx()),
    ast.newIdent(k)))
  body.add(cbAssign(ast.newIdent(i),
    ast.newTree(nkInfix, ast.newIdent("+"), ast.newIdent(i),
      ast.newIntLit(1))))
  blk.add(ast.newTree(nkWhile,
    ast.newTree(nkInfix, ast.newIdent("<"), ast.newIdent(i),
      cbLenOf(recv)),
    body))
  blk.add(ast.newIdent(recv))
  result = ast.newTree(nkIf, ast.newBoolLit(true), blk,
    ast.newTree(nkBlock, ast.newNil()))

proc desugarBuiltinMethod(obj: Node, m: string, args: seq[Node],
    at: Tok): tuple[found: bool, node: Node] =
  ## One prototype-method call through the class table: `findProtoMember`
  ## selects the row, `kind` selects the desugar shape (same shapes the
  ## old per-name case list had). Callback-taking methods desugar to
  ## loops invoking the callback value; unknown names return
  ## `found = false` so the caller dispatches dynamically instead.
  if m in classlib.JsCallbackMethods:
    return (true, desugarCallbackMethod(obj, m, args, at))
  let hit = classlib.findProtoMember(m)
  if not hit.found:
    return (false, nil)
  let row = hit.m
  case row.kind
  of dkPush:
    if args.len == 0:
      # `a.push()` with no args returns the length unchanged.
      return (true, ast.newTree(nkDot, obj, ast.newIdent("length")))
    var steps: seq[Node] = @[
      ast.newTree(nkCall, ast.newIdent(row.impl), obj, args[0])]
    for i in 1 ..< args.len:
      # multi-push appends in order; the call value is the final
      # length, like JS (receiver evaluated per element: documented).
      # One flat `nkTuple` chains the steps.
      steps.add(ast.newTree(nkCall, ast.newIdent(row.impl), obj, args[i]))
    var pushN = ast.newTree(nkTuple)
    for s in steps: pushN.add(s)
    return (true, pushN)
  of dkPop:
    return (true, ast.newTree(nkCall, ast.newIdent(row.impl), obj))
  of dkPackRest:
    return (true, hostCall(row.impl, obj, @[arrLit(args)],
      row.arity - 1))
  of dkSplice:
    let start = if args.len >= 1: args[0] else: ast.newNil()
    let del = if args.len >= 2: args[1] else: ast.newNil()
    var items: seq[Node] = @[]
    for i in 2 ..< args.len: items.add(args[i])
    return (true, hostCall(row.impl, obj,
      @[start, del, arrLit(items)], row.arity - 1))
  of dkFold:
    if args.len == 0:
      # Only `concat` uses the fold shape with no items: copy for
      # arrays, identity for strings.
      return (true, hostCall("jsSlice", obj, @[], 2))
    var res = ast.newTree(nkCall, ast.newIdent(row.impl), obj, args[0])
    for i in 1 ..< args.len:
      res = ast.newTree(nkCall, ast.newIdent(row.impl), res, args[i])
    return (true, res)
  of dkSort:
    if args.len > 0:
      return (true, desugarSortCmp(obj, args[0]))
    return (true, hostCall(row.impl, obj, args, row.arity - 1))
  of dkCallbackReject, dkAssignPack:
    # Not prototype shapes (unreachable through member lookup).
    return (false, nil)
  else:
    return (true, hostCall(row.impl, obj, args, row.arity - 1))

proc desugarCall(callee: Node, args: seq[Node]): Node =
  # `String(x)` desugars to toStr (a `string` type shadows a same-named
  # proc, so a host binding would never be reached). console/process
  # are libsystem singletons reached through accessor calls.
  if callee.kind == nkIdent and callee.ident == "String":
    if args.len == 0:
      return ast.newStringLit("")
    return toStrCall(args[0])
  if callee.kind == nkIdent and callee.ident in classlib.JsErrorCtors:
    # Error-family factory call: exactly one argument (host proc
    # arity must match for the codegen host-call path).
    result = ast.newTree(nkCall, callee)
    result.add(if args.len > 0: args[0] else: ast.newNil())
    return result
  if callee.kind == nkIdent and callee.ident == "objAssign":
    # `Object.assign(target, ...sources)`: pack sources so the host
    # proc sees exact arity (target, sources array).
    if args.len == 0:
      raise err(Tok(kind: tkIdent, s: "assign",
          ln: callee.ln, col: callee.col),
        "`Object.assign` needs a target object in the Carne engine")
    var sources: seq[Node] = @[]
    for i in 1 ..< args.len: sources.add(args[i])
    return ast.newTree(nkCall, callee, args[0], arrLit(sources))
  if callee.kind == nkIdent and callee.ident == "strFromCharCode":
    # `String.fromCharCode(...codes)`: pack the variadic codes
    # into one array argument (skPack static).
    return ast.newTree(nkCall, callee, arrLit(args))
  if callee.kind == nkIdent and callee.ident in ["Math_max", "Math_min"]:
    # variadic via left fold: max(a, b, c) -> max(max(a, b), c)
    if args.len == 0:
      # max() is -Infinity, min() is +Infinity
      let inf = dynOpNode("/", ast.newIntLit(1), ast.newIntLit(0))
      if callee.ident == "Math_max":
        return dynUnNode("-", inf)
      return inf
    if args.len == 1:
      return args[0]
    result = ast.newTree(nkCall, callee, args[0], args[1])
    for i in 2 ..< args.len:
      result = ast.newTree(nkCall, callee, result, args[i])
    return result
  if callee.kind == nkDot and callee[1].kind == nkIdent:
    # Prototype methods resolve through the class table (the receiver
    # type is unknown statically, so array/string twins share a
    # combined host proc). Anything else dispatches dynamically (see
    # the `(` site, which rebuilds dotted calls into this branch for
    # builtins only).
    #
    # NOTE: the new vancode core codegen has no UFCS-style method
    # resolution (dot calls lower to dynamic property dispatch), so
    # this desugar is the only method binding JS gets.
    let m = callee[1].ident
    let at = Tok(kind: tkIdent, s: m, ln: callee[1].ln, col: callee[1].col)
    let (found, bm) = desugarBuiltinMethod(callee[0], m, args, at)
    if found:
      return bm
    # Dynamic method dispatch through the runtime method lookup.
    return jsDispatch(callee[0], ast.newStringLit(m), args)
  else:
    result = ast.newTree(nkCall, callee)
    for a in args: result.add(a)

proc optCallWrap(recv, callNode: Node): Node =
  ## `recv == nil ? undefined : callNode` for `recv?.m(args)` and
  ## `recv?.[k](args)` (the receiver evaluates twice, the usual `?.`
  ## double-eval caveat; the call arguments run only on the non-nil
  ## path, like JS).
  ast.newTree(nkIf, dynOpNode("==", copyTree(recv), ast.newNil()),
    ast.newTree(nkBlock, ast.newIdent("undefined")),
    ast.newTree(nkBlock, callNode))

proc parsePostfix(p: var Parser, base: Node): Node =
  result = base
  # Optional chains temp-bind the base at the first `?.` and rewrite
  # the rest of the chain onto the temp inside a nil check (see the
  # epilogue wrap): `a?.b.c(args)` evaluates `a` once, and a nullish
  # base short-circuits every remaining link and argument. `dyn`
  # still marks private-member chains, whose calls stay rejected
  # below; `lastLinkOptional` tracks whether the previous link was
  # `?.` (only those links short-circuit calls on nil receivers).
  var dyn = false
  var optChain = false
  var optTmpName = ""
  var optTmpLn = 0
  var optTmpCol = 0
  var optBind: Node = nil
  var lastLinkOptional = false
  while true:
    let t = p.peek()
    if t.kind == tkTemplate:
      discard p.next()
      let (partsNode, valueNodes) = p.parseTaggedTemplate(t)
      result = desugarCall(result, @[partsNode] & valueNodes)
      lastLinkOptional = false
      continue
    if t.kind == tkOp and t.s == "?.":
      discard p.next()
      dyn = true
      if not optChain:
        # First optional link: temp-bind the base (evaluated once);
        # the epilogue wrap nil-checks the temp around the whole
        # remaining chain.
        optChain = true
        let tmpNode = p.freshTmp("opt")
        optTmpName = tmpNode.ident
        optTmpLn = tmpNode.ln
        optTmpCol = tmpNode.col
        optBind = ast.newTree(nkInfix, ast.newIdent("="),
          ast.newIdent(optTmpName, optTmpLn, optTmpCol), result)
        result = ast.newIdent(optTmpName, optTmpLn, optTmpCol)
      lastLinkOptional = true
      let f = p.next()
      if isMemberNameTok(f):
        result = ast.newTree(nkDot, result,
          ast.newIdent(wordNameTok(f).s, f.ln, f.col))
      elif f.kind == tkString:
        result = ast.newTree(nkDot, result,
          ast.newIdent(f.s, f.ln, f.col))
      elif f.kind == tkPunct and f.s == "[":
        let idx = p.parseExpr()
        p.expectPunct("]")
        result = ast.newTree(nkBracket, result, idx)
      elif f.kind == tkPunct and f.s == "(":
        # Optional direct call on the current chain value. The first
        # link's callee is the temp itself (the epilogue nil-check
        # covers it); later links wrap on their receiver.
        let callee = result
        let segs = p.parseCallArgs(openConsumed = true)
        let callNode =
          if segsHasSpread(segs):
            if callee.kind == nkDot and callee.len == 2 and
                callee[1].kind == nkIdent:
              spreadMethodCall(p, callee[0],
                ast.newStringLit(callee[1].ident), segs)
            elif callee.kind == nkBracket and callee.len == 2:
              spreadMethodCall(p, callee[0], toStrCall(callee[1]), segs)
            else:
              spreadPlainCall(p, callee, segs)
          else:
            desugarCall(callee, plainArgNodes(segs))
        result = if callee.kind == nkIdent and
            callee.ident == optTmpName:
          callNode
        else:
          optCallWrap(copyTree(callee), callNode)
      else:
        raise err(f, "expected field name, `[`, or `(` after '?.'")
    elif t.kind == tkPunct and t.s == ".":
      discard p.next()
      let f = p.next()
      if f.kind == tkOp and f.s == "#":
        # Private member (v1: fields only, on any receiver position).
        # The class-body post-pass fills the class binding and
        # validates the `this` receiver; the host mangles the key with
        # the runtime `cid`, so the raw name travels here.
        let pf = p.next()
        if pf.kind != tkIdent:
          raise err(pf, "expected private name after '#'")
        if p.atPunct("("):
          let segs = p.parseCallArgs()
          if segsHasSpread(segs):
            result = privSpreadCall(p, result,
              ast.newStringLit(pf.s), segs)
          else:
            result = privDispatch(result, ast.newStringLit(pf.s),
              plainArgNodes(segs))
          dyn = true
          continue
        result = ast.newTree(nkCall, ast.newIdent("jsPrivGet"),
          result, ast.newEmpty(), ast.newStringLit(pf.s))
        dyn = true
        continue
      if not isMemberNameTok(f):
        raise err(f, "expected field name after '.'")
      let fname = wordNameTok(f).s
      var handledStatic = false
      if result.kind == nkIdent and
          classlib.findClass(result.ident).found:
        # Builtin class statics: compile-time constants fold here;
        # callable statics read through the singleton object (the
        # direct-host-proc desugar is a call-site shape handled in
        # the call path, and impl idents have no loadable value).
        let (sok, st) = classlib.findStatic(result.ident, fname)
        if sok and st.kind == classlib.skConst:
          result = ast.newFloatLit(st.constVal)
          handledStatic = true
      if not handledStatic:
        # JS property semantics: core dynamic read by name. Works
        # uniformly for object literals, class instances, and class
        # statics (the runtime class object), nil-safe to undefined.
        # `.length` needs no special case: the core read synthesizes
        # it for arrays/strings (stored expando fields win, like JS).
        # Well-known symbols alias to legacy string protocol keys
        # (the engine has no Symbol global; iterator machinery
        # consults "@@iterator").
        if result.kind == nkIdent and result.ident == "Symbol" and
            fname in ["iterator", "asyncIterator"]:
          result = ast.newStringLit(
            if fname == "iterator": "@@iterator"
            else: "@@asyncIterator")
        else:
          result = ast.newTree(nkDot, result,
            ast.newIdent(fname, f.ln, f.col))
        lastLinkOptional = false
    elif t.kind == tkPunct and t.s == "[":
      discard p.next()
      let idx = p.parseExpr()
      p.expectPunct("]")
      # All parsed subscripts lower to `nkBracket` (core dynamic
      # dispatch: nil on miss/out-of-range, no crashes on strings).
      result = ast.newTree(nkBracket, result, idx)
      lastLinkOptional = false
    elif t.kind == tkPunct and t.s == "(":
      let segs = p.parseCallArgs()
      let args = plainArgNodes(segs)
      # Optional-chain call on a `?.` link short-circuits on a nil
      # receiver (arguments unevaluated); the temp itself is covered
      # by the epilogue wrap.
      var wrapRecv: Node = nil
      if optChain and lastLinkOptional and
          result.kind in {nkDot, nkBracket}:
        if not (result[0].kind == nkIdent and
            result[0].ident == optTmpName):
          wrapRecv = result[0]
      if result.kind in {nkInt, nkFloat, nkString, nkBool, nkNil}:
        raise err(t, "cannot call a literal value here (only plain named " &
          "functions can be called in the Carne engine)")
      if segsHasSpread(segs):
        # Spread calls bypass the fixed-arity desugar ladder below
        # (argument counts are runtime-known): pack the segments,
        # then invoke through the apply wrapper (spreadPlainCall /
        # spreadMethodCall). The receiver temp-bind/single-eval and
        # optional-chain wrap below still apply.
        if result.kind == nkDot and result.len == 2 and
            result[1].kind == nkIdent:
          if dyn and not optChain:
            raise err(t, "cannot call an optional-chain result in the " &
              "Carne engine")
          result = spreadMethodCall(p, result[0],
            ast.newStringLit(result[1].ident), segs)
        elif result.kind == nkBracket and result.len == 2:
          if dyn and not optChain:
            raise err(t, "cannot call an optional-chain result in the " &
              "Carne engine")
          result = spreadMethodCall(p, result[0],
            toStrCall(result[1]), segs)
        else:
          result = spreadPlainCall(p, result, segs)
      elif result.kind == nkDot and result.len == 2 and
          result[1].kind == nkIdent:
        if dyn and not optChain:
          raise err(t, "cannot call an optional-chain result in the " &
            "Carne engine")
        # Method call on a dynamic read: builtins keep their desugars
        # (rebuilt as a dotted call so `desugarCall` handles arities
        # and callback rejections); everything else dispatches through
        # the runtime method lookup (own proc-valued fields, class
        # chain, class statics). Receiver evaluates twice (documented
        # caveat, same class as `??`).
        let recv = result[0]
        let mname = result[1].ident
        if recv.kind == nkIdent and recv.ident == "console":
          # `console.log/...` keeps its echo desugar (never evaluated
          # as a value).
          var dot = ast.newTree(nkDot, recv,
            ast.newIdent(mname, t.ln, t.col))
          result = desugarCall(dot, args)
        else:
          # Builtin methods keep their desugars (resolved through the
          # class table); builtin statics via an alias (`let A = Array`)
          # take no receiver, like the literal path; everything else
          # dispatches dynamically through the runtime method lookup.
          let at = Tok(kind: tkIdent, s: mname, ln: t.ln,
            col: t.col)
          let skey = ast.newStringLit(mname)
          # Builtin desugars (exact arg packing, JIT intrinsic lanes)
          # for statically-known array/string receivers and for
          # plain ident/bracket receivers not bound from require();
          # require results and call/dot receivers dispatch
          # dynamically so own fields win over builtin namesakes
          # (`ns.parse(...)` is not JSON.parse). Unknown-typed
          # array/string receivers still reach builtin rows through
          # jsGetMethod's runtime fallback on the dispatch path.
          let rty = p.inferTy(recv)
          var staticCls = ""
          if recv.kind == nkIdent and recv.ident in
              ["Math", "JSON", "Object", "Array", "String", "Number"]:
            staticCls = recv.ident
          let (staticHost, packMode, staticArity) = if staticCls.len > 0:
            classlib.staticHostCall(staticCls, mname)
          else:
            ("", 0, 0)
          if staticHost.len > 0:
            # `Math.floor(x)`, `JSON.stringify(x)`, etc. desugar to
            # the direct host proc (the optimizing tier classifies
            # the pure Math ones as intrinsics); the singletons must
            # not be user-shadowed.
            result = ast.newTree(nkCall,
              ast.newIdent(staticHost, t.ln, t.col))
            case packMode
            of 1:
              result.add(arrLit(args))
            of 2:
              if args.len > 0:
                result.add(args[0])
              else:
                result.add(ast.newNil())
              var rest: seq[Node] = @[]
              for i in 1 ..< args.len:
                rest.add(args[i])
              result.add(arrLit(rest))
            else:
              # Exact declared arity (the host-call path pops a
              # fixed slot count): pad missing with nil, drop extras.
              for i in 0 ..< staticArity:
                if i < args.len:
                  result.add(args[i])
                else:
                  result.add(ast.newNil())
          elif rty != jtRequire and (mname in classlib.JsCallbackMethods or
              (mname == "sort" and args.len > 0)):
            # Callback methods desugar to loops for every receiver
            # shape (call/dot receivers are usually array-valued);
            # require namespaces keep dynamic dispatch so an own
            # `map` export wins. Own `map` fields on plain objects
            # are hijacked like other builtin namesakes (documented).
            result = desugarBuiltinMethod(recv, mname, args, at).node
          elif rty in {jtArray, jtString, jtInt, jtFloat} or
              (recv.kind in {nkIdent, nkBracket} and rty != jtRequire):
            let (found, bm) = desugarBuiltinMethod(recv, mname,
              args, at)
            if found:
              result = bm
            else:
              # Statics via an alias (`let M = Math; M.max(..)`)
              # dispatch dynamically: M holds the libsystem singleton
              # object, so the wrapper property answers.
              result = jsDispatch(recv, skey, args, rty == jtRequire)
          else:
            result = jsDispatch(recv, skey, args, rty == jtRequire)
      elif result.kind == nkBracket and result.len == 2:
        if dyn and not optChain:
          raise err(t, "cannot call an optional-chain result in the " &
            "Carne engine")
        # Method call on a dynamic subscript: the key is dynamic, so
        # stringify it first, then follow the builtin/static/
        # dynamic-dispatch ladder above.
        let recv = result[0]
        let name = toStrCall(result[1])
        if recv.kind == nkIdent and recv.ident == "console" and
            name.kind == nkString:
          var dot = ast.newTree(nkDot, recv,
            ast.newIdent(name.stringVal, t.ln, t.col))
          result = desugarCall(dot, args)
        elif name.kind == nkString:
          let at = Tok(kind: tkIdent, s: name.stringVal, ln: t.ln,
            col: t.col)
          let rty = p.inferTy(recv)
          if rty != jtRequire and
              (name.stringVal in classlib.JsCallbackMethods or
               (name.stringVal == "sort" and args.len > 0)):
            result = desugarBuiltinMethod(recv, name.stringVal,
              args, at).node
          elif rty in {jtArray, jtString, jtInt, jtFloat} or
              (recv.kind in {nkIdent, nkBracket} and rty != jtRequire):
            let (found, bm) = desugarBuiltinMethod(recv,
              name.stringVal, args, at)
            if found:
              result = bm
            else:
              result = jsDispatch(recv, name, args, rty == jtRequire)
          else:
            result = jsDispatch(recv, name, args, rty == jtRequire)
        else:
          result = jsDispatch(recv, name, args)
      else:
        result = desugarCall(result, args)
      if wrapRecv != nil:
        result = optCallWrap(copyTree(wrapRecv), result)
      lastLinkOptional = false
    elif t.kind == tkOp and t.s in ["++", "--"]:
      # ASI restricted production: a line terminator before postfix
      # `++`/`--` ends the statement (`a\n++b` is `a; ++b;`).
      if t.ln != p.lastLn:
        break
      # Postfix inc/dec completes with the OLD value. Emitted as a
      # real nkPostfix node (op identifier plus the target parsed
      # once); codegen resolves it through the postfix guard,
      # which compiles the target address exactly once. (The old
      # plain-assignment desugar wrongly completed with the new
      # value when used as a value: `queue[idx++]` read slot 1.)
      discard p.next()
      if isPrivTarget(result):
        result = p.incDesugar(result, t.s, false)
      else:
        let okTarget = result.kind in {nkIdent, nkDot, nkBracket}
        if not okTarget:
          raise err(t, "'" & t.s & "' needs an assignable target")
        if result.kind == nkIdent and p.inferTy(result) == jtInt:
          p.recordTy(result.ident, jtInt)
        result = ast.newTree(nkPostfix, ast.newIdent(t.s), result)
    else:
      break
  if optChain:
    # `((__optN = base), __optN == nil ? undefined : chain-on-__optN)`:
    # the base evaluates once into the temp; a nullish base skips the
    # whole chain (member reads, calls, and argument expressions).
    let cond = dynOpNode("==",
      ast.newIdent(optTmpName, optTmpLn, optTmpCol), ast.newNil())
    let ifNode = ast.newTree(nkIf, cond,
      ast.newTree(nkBlock, ast.newIdent("undefined")),
      ast.newTree(nkBlock, result))
    result = ast.newTree(nkTuple, optBind, ifNode)

proc tryParsePatAssign(p: var Parser): Node

proc patBlockToExpr(blk: Node): Node =
  ## Reshape a tryParsePatAssign statement block for expression
  ## position: `(tmp = checkedRhs, binding..., tmp)` as a flat
  ## tuple (completion is the RHS value, like JS). Binding
  ## statements are already assignment expressions; only the
  ## leading let-decl temp becomes a plain assignment.
  if blk.kind != nkBlock or blk.len == 0:
    return blk
  var tup = ast.newTree(nkTuple)
  var tmpId: Node = nil
  for i, s in blk:
    if i == 0 and s.kind in {nkLet, nkVar, nkConst} and s.len > 0 and
        s[0].kind == nkBlock and s[0].len > 0 and
        s[0][0].kind == nkIdentDefs and s[0][0].len > 2:
      let defs = s[0][0]
      tmpId = defs[0]
      tup.add(ast.newTree(nkInfix, ast.newIdent("="), copyTree(tmpId),
        defs[2]))
    else:
      tup.add(s)
  if tmpId != nil:
    tup.add(copyTree(tmpId))
  tup

proc parseExpr(p: var Parser, minPrec = 0): Node =
  # Pattern-assignment fallback: a `{`/`[` primary may be a
  # destructuring assignment target rather than a literal
  # (`({a = 1} = obj)`, `y = [a] = arr`). Snapshot lexer state at
  # entry; if the literal parse fails, or succeeds but is followed
  # by `=`, restore and reparse via tryParsePatAssign.
  let save = p.snapshotLit()
  var lhs: Node
  try:
    lhs = p.parsePostfix(p.parsePrimary())
  except JsParseError as e:
    p.restoreLit(save)
    let patIdle = p.tryParsePatAssign()
    if patIdle == nil:
      p.restoreLit(save)
      raise e
    lhs = patBlockToExpr(patIdle)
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
      if t.kind == tkInstanceof:
        # `a instanceof B`: relational precedence (like `<`), parsed
        # with the next level up so chains fold left, like JS.
        if 8 < minPrec: break
        discard p.next()
        let rhs = p.parseExpr(9)
        lhs = desugarInstanceof(lhs, rhs, t)
        continue
      if t.kind == tkIn:
        # `k in obj`: relational precedence, host `jsIn` shape op
        # (own properties; arrays/strings by index/length).
        if 8 < minPrec: break
        discard p.next()
        let rhs = p.parseExpr(9)
        lhs = patOpNode("jsIn", lhs, rhs)
        continue
      break
    var op = t.s
    # normalize JS spellings to backend ops (`===`/`!==` stay distinct:
    # they are strict equality, unlike loose `==`/`!=`)
    if op == "&&": op = "and"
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
    if op == "=" and lhs.kind in {nkObjectStorage, nkArray}:
      # Literal followed by `=`: pattern assignment in expression
      # position. Restore to entry and reparse as a pattern; on
      # failure regenerate the literal and fall through.
      p.restoreLit(save)
      let pat = p.tryParsePatAssign()
      if pat != nil:
        lhs = patBlockToExpr(pat)
        continue
      lhs = p.parsePostfix(p.parsePrimary())
      discard p.next() # the `=` again (regen left cursor before it)
    let nextMin =
      if op in ["=", "+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=",
          "^=", "<<=", ">>=", ">>>=", "||=", "&&=", "??=", "**"]: prec
      else: prec + 1
    let rhs = p.parseExpr(nextMin)
    if op == "=":
      if lhs.kind == nkIdent:
        p.recordTy(lhs.ident, p.inferTy(rhs))
        if isRequireCall(rhs):
          p.tyEnv[lhs.ident] = jtRequire
      lhs = assignDesugar(lhs, rhs)
    elif op in ["||=", "&&=", "??="] and lhs.kind == nkIdent:
      # Ident target: keep the logical-assignment op node so codegen
      # can skip the store (and the const-assignment throw) when the
      # assignment is short-circuited, instead of desugaring to `=`.
      p.recordTy(lhs.ident, p.inferTy(rhs))
      lhs = ast.newTree(nkInfix, ast.newIdent(op), lhs, rhs)
    elif op in ["||=", "&&=", "??="]:
      # Logical assignment: `x ||= e` is `x = x || e` (likewise `&&`/`??`).
      # Member receivers/keys bind to temps first so they evaluate
      # exactly once (tempBindCompoundTarget).
      let (binds, target) = p.tempBindCompoundTarget(lhs)
      var val: Node
      case op
      of "||=": val = ast.newTree(nkInfix, ast.newIdent("or"), target, rhs)
      of "&&=": val = ast.newTree(nkInfix, ast.newIdent("and"), target, rhs)
      else: val = desugarCoalesce(target, rhs)
      if lhs.kind == nkIdent:
        p.recordTy(lhs.ident, p.inferTy(val))
      let store = assignDesugar(target, val)
      if binds.len > 0:
        var tup = ast.newTree(nkTuple)
        for b in binds: tup.add(b)
        tup.add(store)
        lhs = tup
      else:
        lhs = store
    elif op in ["+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=", "^=",
        "<<=", ">>=", ">>>="]:
      # x OP= e  ->  x = x OP e. Bitwise and `/` go through the core
      # dynamic operator (JS 32-bit/float semantics the builtins do
      # not provide). Member receivers/keys bind to temps first so
      # they evaluate exactly once; with binds present the RHS is
      # also temp-bound so it evaluates before the read (spec order).
      let (binds, target) = p.tempBindCompoundTarget(lhs)
      # RHS temp-bind unconditionally: spec evaluates the RHS
      # before reading the target (`o.x += (o.x = 10)` reads 10).
      let rt = p.freshTmp("rhs")
      let rhsBind = ast.newTree(nkInfix, ast.newIdent("="),
        ast.newIdent(rt.ident, rhs.ln, rhs.col), rhs)
      let rhsNode = ast.newIdent(rt.ident, rhs.ln, rhs.col)
      var val: Node
      case op
      of "/=":
        val = dynOpNode("/", target, rhsNode)
      of "&=":
        val = dynOpNode("&", target, rhsNode)
      of "|=":
        val = dynOpNode("|", target, rhsNode)
      of "^=":
        val = dynOpNode("^", target, rhsNode)
      of "<<=":
        val = dynOpNode("<<", target, rhsNode)
      of ">>=":
        val = dynOpNode(">>", target, rhsNode)
      of ">>>=":
        val = dynOpNode(">>>", target, rhsNode)
      else:
        let baseOp = if op == "**=": "**" else: $op[0]
        if baseOp in ["+", "-", "*", "%", "**"]:
          val = p.dynOp(baseOp, target, rhsNode)
        else:
          val = ast.newTree(nkInfix, ast.newIdent(baseOp), target, rhsNode)
      if lhs.kind == nkIdent:
        p.recordTy(lhs.ident, p.inferTy(val))
      let store = assignDesugar(target, val)
      var tup = ast.newTree(nkTuple)
      for b in binds: tup.add(b)
      tup.add(rhsBind)
      tup.add(store)
      lhs = tup
    else:
      # JS `/` is float division; route every `/` through the core
      # dynamic operator (the int-division builtin would truncate).
      # Bitwise ops route through the same (32-bit semantics, also
      # dodging the `&`-as-concat special case for statically-string
      # operands).
      case op
      of "/":
        lhs = dynOpNode("/", lhs, rhs)
      of "&":
        lhs = dynOpNode("&", lhs, rhs)
      of "|":
        lhs = dynOpNode("|", lhs, rhs)
      of "^":
        lhs = dynOpNode("^", lhs, rhs)
      of "<<":
        lhs = dynOpNode("<<", lhs, rhs)
      of ">>":
        lhs = dynOpNode(">>", lhs, rhs)
      of ">>>":
        lhs = dynOpNode(">>>", lhs, rhs)
      else:
        # `+ - * % ** == != < <= > >=` go through int-fast-path gating
        # (both sides known numeric stays infix; anything `any` takes
        # the core dynamic operator).
        if op in ["+", "-", "*", "%", "**", "==", "!=", "===", "!==", "<", "<=", ">", ">="]:
          lhs = p.dynOp(op, lhs, rhs)
        else:
          lhs = ast.newTree(nkInfix, ast.newIdent(op), lhs, rhs)
  lhs

proc parseFunctionDecl(p: var Parser, nameOpt: Node = nil,
    isAsync: bool = false, accessorKind: string = "",
    isGen: bool = false, superAllowed: bool = false): Node =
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
  # Param defaults evaluate in the method context too (`super` in
  # a method's formal defaults is grammatical), so the super
  # context is installed before the parameter list.
  let savedSuperCtxOuter = p.superCtx
  p.superCtx = if superAllowed: 1 else: 0
  p.expectPunct("(")
  let (formal, specs, paramHoists) = p.parseParamList()
  p.expectPunct(")")
  if accessorKind == "get" and specs.len != 0:
    raise err(p.peek(), "getter must not have parameters")
  if accessorKind == "set" and
      (specs.len != 1 or specs[0].kind == pkRest or specs[0].isRest):
    # A default on the single setter parameter is grammatical
    # (and fires when the setter is called with undefined).
    raise err(p.peek(), "setter must have exactly one parameter")
  let body =
    block:
      let saved = p.loopDepth
      let savedEnv = p.tyEnv
      let savedLabels = p.labels
      let savedDefer = p.tryDefer
      let savedAsync = p.asyncDepth
      let savedFunc = p.funcDepth
      let savedGen = p.genDepth
      let savedCtorDepth = p.ctorDepth
      let savedSuperCtx = p.superCtx
      let savedArgTemp = p.argTemp
      let savedArgUsed = p.argTempUsed
      let savedArgOffset = p.argOffset
      let savedArrowDepth = p.arrowDepth
      inc p.funcDepth
      p.ctorDepth = 0
      p.superCtx = if superAllowed: 1 else: 0
      p.asyncDepth = if isAsync: 1 else: 0
      p.genDepth = if isGen: 1 else: 0
      # Fresh arguments capture context for arrows nested in this
      # body (generator bodies keep the plain ident: their frame
      # shape differs and arrow capture is not modelled there).
      p.argTemp = if isGen: "" else: p.freshTmp("aargs").ident
      p.argTempUsed = false
      p.argOffset = 0
      p.arrowDepth = 0
      # As in parseArrow: body-local hoists stay in the body;
      # enclosing-statement hoists stay pending outside.
      let savedHoists = p.hoists
      p.hoists = @[]
      p.loopDepth = 0
      p.labels = @[]
      p.tryDefer = 0
      # locals from an enclosing scope keep their types (reassignment
      # tracking stays sound); params are always `any`.
      for spec in specs:
        if spec.kind == pkPattern:
          p.recordPatNames(spec.patStmts)
        else:
          p.tyEnv[spec.name] = jtUnknown
      let b = p.parseBlock()
      let leftovers = p.flushHoists()
      for i in countdown(leftovers.len - 1, 0):
        b.children.insert(leftovers[i], 0)
      if not isGen:
        var prologue = paramHoists & paramPrologue(specs)
        if p.argTempUsed:
          # An inner arrow captured `arguments`: materialize it
          # once here (lexical capture reads this temp).
          prologue.insert(ast.newTree(nkLet, ast.newTree(nkBlock,
            ast.newTree(nkIdentDefs,
              ast.newIdent(p.argTemp), ast.newEmpty(),
              ast.newIdent("arguments")))), 0)
        prependStmts(b, prologue)
      p.hoists = savedHoists
      p.loopDepth = saved
      p.labels = savedLabels
      p.tryDefer = savedDefer
      p.asyncDepth = savedAsync
      p.funcDepth = savedFunc
      p.genDepth = savedGen
      p.ctorDepth = savedCtorDepth
      p.superCtx = savedSuperCtx
      p.argTemp = savedArgTemp
      p.argTempUsed = savedArgUsed
      p.argOffset = savedArgOffset
      p.arrowDepth = savedArrowDepth
      p.tyEnv = savedEnv
      b
  p.superCtx = savedSuperCtxOuter
  if isGen:
    # Generator function: the declaration binds a factory proc that
    # mints the generator object around the hoisted body proc
    # (plain proc whose yields suspend via jsOpYield). Raw args ride
    # along so defaults/destructuring evaluate at first `next()`
    # (genParamPrologue inside the body proc).
    let thisTmp = p.freshTmp("gthis")
    let argsTmp = p.freshTmp("gargs")
    let thisId = ast.newIdent(thisTmp.ident, name.ln, name.col)
    let argsId = ast.newIdent(argsTmp.ident, name.ln, name.col)
    var bodyBlock = ast.newTree(nkBlock)
    for h in paramHoists:
      bodyBlock.add(h)
    for s in genParamPrologue(specs, argsId, thisId):
      bodyBlock.add(s)
    for s in body:
      bodyBlock.add(s)
    let bodyName = p.freshTmp("gen")
    let bodyFormal = ast.newTree(nkFormalParams, ast.newIdent("any"),
      ast.newTree(nkIdentDefs, thisId, ast.newIdent("any"),
        ast.newEmpty()),
      ast.newTree(nkIdentDefs, argsId, ast.newIdent("any"),
        ast.newEmpty()))
    let bodyProc = ast.newTree(nkCoroutine,
      ast.newIdent(bodyName.ident, name.ln, name.col),
      ast.newEmpty(), bodyFormal, bodyBlock)
    p.hoists.add(bodyProc)
    var argNodes: seq[Node] = @[]
    for spec in specs:
      argNodes.add(ast.newIdent(spec.name, spec.nameNode.ln,
        spec.nameNode.col))
    # With a rest parameter the trailing actuals live past the
    # declared formals, so forward the full argument list (the
    # same shape generator-method wrappers use in the wires).
    let hasRest = specs.len > 0 and
      (specs[^1].kind == pkRest or specs[^1].isRest)
    let argsForward = if hasRest:
      ast.newTree(nkCall, ast.newIdent("__sysPackRest"),
        ast.newIdent("arguments"), ast.newIntLit(0))
    else:
      arrLit(argNodes)
    let call = ast.newTree(nkCall,
      ast.newIdent(if isAsync: "__sysGenCreateA" else: "__sysGenCreate"),
      ast.newIdent(bodyName.ident, name.ln, name.col),
      ast.newIdent("this"), argsForward)
    let factoryBody = ast.newTree(nkBlock,
      ast.newTree(nkReturn, call))
    return ast.newTree(nkProc, name, ast.newEmpty(), formal,
      factoryBody)
  # nkProc/nkCoroutine(name, genericParams=empty, formal, body)
  ast.newTree(if isAsync: nkCoroutine else: nkProc, name,
    ast.newEmpty(), formal, body)

proc parseFunctionExpr(p: var Parser, isAsync: bool = false): Node =
  ## `function [name](params) body` in expression position: hoist a
  ## named proc and yield its name as the value (the same shape
  ## method shorthand uses, so the value round-trips through object
  ## fields, assignments, arrays and returns; calls go through the
  ## dynamic dispatch an ident/member call already uses). Anonymous
  ## expressions get a gensym; a given name registers module-wide
  ## (named-expression name scoping is not modelled: the name leaks
  ## to the enclosing module, like a declaration). Unlike arrows
  ## (parseArrowValue), no bare-value rejection: function
  ## expressions are the CommonJS export shape
  ## (`module.exports = function ...`, `{f: function ...}`).
  let t = p.next()
  var isGenExpr = false
  if p.peek().kind == tkOp and p.peek().s == "*":
    discard p.next()
    isGenExpr = true
  var nameNode: Node
  if p.peek().kind == tkIdent:
    let nt = p.next()
    nameNode = ast.newIdent(nt.s, nt.ln, nt.col)
  else:
    nameNode = p.freshTmp("func")
    nameNode.ln = t.ln
    nameNode.col = t.col
  let procNode = p.parseFunctionDecl(nameNode, isAsync = isAsync,
    isGen = isGenExpr)
  p.hoists.add(procNode)
  result = ast.newIdent(nameNode.ident, nameNode.ln, nameNode.col)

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

proc forOfLoop(p: var Parser, arrTmp, idxTmp, stepTmp, iterable: Node,
    prefixIdx, prefixIter: seq[Node], body: Node,
    hoists: seq[Node] = @[], awaitEach: bool = false): Node =
  ## Shared for-of/for-in loop shell. Arrays pass through and
  ## strings snapshot via `__sysIterableToArray`; generator values
  ## and other protocol iterables drive the iterator branch live
  ## (`next()` per iteration in try/finally so break/return/throw
  ## close the iterator exactly once; materializing an infinite
  ## protocol iterator would hang). Everything else takes the
  ## indexed branch: `while (idx < arr.length) { prefix; body;
  ## idx++ }` with `continue` running the increment first. Prefixes
  ## run per iteration before the body (target store for plain
  ## idents, pattern bindings for patterns); `hoists` (arrow procs
  ## from pattern defaults and the iterable) lead the block.
  let matTmp = p.freshTmp("mat")
  let matArrTmp = p.freshTmp("matarr")
  let iterTmp = p.freshTmp("iter")
  proc idOf(t: Node): Node =
    ast.newIdent(t.ident, t.ln, t.col)
  let idxInc = ast.newTree(nkInfix, ast.newIdent("="), idxTmp,
    ast.newTree(nkInfix, ast.newIdent("+"), idxTmp, ast.newIntLit(1)))
  # `continue` runs the index increment first (else the loop hangs).
  let contRepl = ast.newTree(nkBlock)
  contRepl.add(idxInc)
  contRepl.add(ast.newTree(nkContinue))
  var loopBody = ast.newTree(nkBlock)
  for s in prefixIdx:
    loopBody.add(s)
  for s in body:
    loopBody.add(fixContinues(s, contRepl))
  loopBody.add(idxInc)
  let cond = ast.newTree(nkInfix, ast.newIdent("<"), idxTmp,
    ast.newTree(nkDot, arrTmp, ast.newIdent("length")))
  let whileN = ast.newTree(nkWhile, cond, loopBody)
  # Shared update node for the label transform (see C-style above).
  p.loopUpdates[cast[pointer](whileN)] = idxInc
  var elseBlock = ast.newTree(nkBlock)
  elseBlock.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, matArrTmp, ast.newIdent("any"),
      ast.newTree(nkCall, ast.newIdent("__sysIterableToArray"),
        matTmp)))))
  elseBlock.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, arrTmp, ast.newIdent("any"),
      idOf(matArrTmp)))))
  elseBlock.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, idxTmp, ast.newIdent("any"),
      ast.newIntLit(0)))))
  # One-time shape guard: the core array root throws loudly on
  # non-iterables (the `.length` bound below would only go nil and
  # skip silently).
  elseBlock.add(patOpNode("patRootArr", arrTmp))
  elseBlock.add(whileN)
  # Iterator branch (generators and protocol iterables):
  # step-driven while in try/finally.
  # Body statements are copied so fixContinues mutations for the
  # indexed branch cannot leak in (plain `continue` here correctly
  # advances to the next step at the loop top).
  var iterBody = ast.newTree(nkBlock)
  let nextCall = jsDispatch(idOf(iterTmp), ast.newStringLit("next"), @[])
  iterBody.add(ast.newTree(nkInfix, ast.newIdent("="), idOf(stepTmp),
    if awaitEach: ast.newTree(nkAwait, nextCall) else: nextCall))
  var doneBlk = ast.newTree(nkBlock)
  doneBlk.add(ast.newTree(nkBreak))
  iterBody.add(ast.newTree(nkIf,
    ast.newTree(nkDot, idOf(stepTmp), ast.newIdent("done")), doneBlk))
  for s in prefixIter:
    iterBody.add(s)
  for s in body:
    iterBody.add(copyTree(s))
  var iterBlock = ast.newTree(nkBlock)
  iterBlock.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, stepTmp, ast.newIdent("any"),
      ast.newTree(nkCall, ast.newIdent("__sysUndefined"))))))
  iterBlock.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, iterTmp, ast.newIdent("any"),
      ast.newTree(nkCall, ast.newIdent("__sysGetIterator"),
        idOf(matTmp))))))
  var tryBody = ast.newTree(nkBlock)
  tryBody.add(ast.newTree(nkWhile, ast.newBoolLit(true), iterBody))
  var finBody = ast.newTree(nkBlock)
  let closeCond = ast.newTree(nkPrefix, ast.newIdent("not"),
    ast.newTree(nkDot, idOf(stepTmp), ast.newIdent("done")))
  finBody.add(ast.newTree(nkIf, closeCond, ast.newTree(nkBlock,
    ast.newTree(nkCall, ast.newIdent("__sysIteratorClose"),
      idOf(iterTmp)))))
  var tryNode = ast.newTree(nkTry, tryBody, ast.newEmpty(),
    ast.newEmpty(), finBody)
  if p.tryDefer == 0:
    tryNode = p.wrapExits(tryNode, @[], 0)
  iterBlock.add(tryNode)
  result = ast.newTree(nkBlock)
  for h in hoists:
    result.add(h)
  result.add(ast.newTree(nkLet, ast.newTree(nkBlock,
    ast.newTree(nkIdentDefs, matTmp, ast.newIdent("any"), iterable))))
  let protoCond = ast.newTree(nkCall,
    ast.newIdent("__sysIsProtocolIterable"), matTmp)
  let genCond: Node = if awaitEach:
      ast.newTree(nkInfix, ast.newIdent("or"),
        ast.newTree(nkInfix, ast.newIdent("or"),
          ast.newTree(nkCall, ast.newIdent("__sysIsGenerator"), matTmp),
          ast.newTree(nkCall, ast.newIdent("__sysIsAsyncGenerator"),
            matTmp)),
        protoCond)
    else:
      ast.newTree(nkInfix, ast.newIdent("or"),
        ast.newTree(nkCall, ast.newIdent("__sysIsGenerator"), matTmp),
        protoCond)
  result.add(ast.newTree(nkIf, genCond, iterBlock, elseBlock))

proc astContainsIdent(n: Node, name: string): bool =
  ## Whether the subtree references identifier `name` (leaf-safe).
  case n.kind
  of nkEmpty..nkNil:
    result = n.kind == nkIdent and n.ident == name
  else:
    for c in n.children:
      if astContainsIdent(c, name):
        return true
    result = false

proc bodyCapturesName(n: Node, name: string): bool =
  ## Whether a nested proc/coroutine in the subtree references `name`
  ## without shadowing it as a parameter (a shadowed reference in a
  ## nested block would only cost an unneeded iteration wrap).
  case n.kind
  of nkProc, nkCoroutine, nkIterator:
    if n.len >= 3 and n[2].kind == nkFormalParams:
      for i in 1 ..< n[2].len:
        let d = n[2][i]
        if d.len > 0 and d[0].kind == nkIdent and d[0].ident == name:
          return false
    astContainsIdent(n, name)
  of nkEmpty..nkNil:
    false
  else:
    for c in n.children:
      if bodyCapturesName(c, name):
        return true
    false

proc bodyHasAbruptExit(n: Node, loopDepth: int = 0): bool =
  ## Whether a return/break/continue in the subtree (outside nested
  ## procs; loops own their break/continue) would escape an iteration
  ## wrapper proc.
  case n.kind
  of nkReturn:
    true
  of nkBreak, nkContinue:
    loopDepth == 0
  of nkProc, nkCoroutine, nkIterator:
    false
  of nkWhile, nkFor:
    for c in n.children:
      if bodyHasAbruptExit(c, loopDepth + 1):
        return true
    false
  of nkEmpty..nkNil:
    false
  else:
    for c in n.children:
      if bodyHasAbruptExit(c, loopDepth):
        return true
    false

proc desugarForOf(p: var Parser, targetKind: NodeKind, target: Node,
    iterable, body: Node, hoists: seq[Node] = @[],
    awaitEach: bool = false): Node =
  ## `for ([var|let|const] x of arr) body` (and bare `for (x of arr)`)
  ## desugared to an indexed `while` over the materialized iterable
  ## (see `__sysIterableToArray` in forOfLoop); patterns go through
  ## `forOfLoop` with a binding prefix instead (see the for-statement
  ## cases below). `for await` awaits each element into the target
  ## after binding. `let`/`const` targets captured by closures in
  ## the body get a per-iteration binding via a hoisted iteration
  ## proc (only when the body cannot abruptly exit: its
  ## return/break/continue would otherwise target the wrong
  ## activation).
  let arrTmp = p.freshTmp("arr")
  let idxTmp = p.freshTmp("i")
  let stepTmp = p.freshTmp("step")
  let idxAccess = ast.newTree(nkBracket, arrTmp, idxTmp)
  let iterAccess = ast.newTree(nkDot,
    ast.newIdent(stepTmp.ident, stepTmp.ln, stepTmp.col),
    ast.newIdent("value"))
  if targetKind in {nkLet, nkConst} and target.kind == nkIdent and
      bodyCapturesName(body, target.ident) and
      not bodyHasAbruptExit(body):
    let mode = if targetKind == nkConst: pbConst else: pbLet
    let elemTmp = p.freshTmp("elem")
    let elemId = ast.newIdent(elemTmp.ident, target.ln, target.col)
    var procBody = ast.newTree(nkBlock)
    procBody.add(bindNode(mode,
      ast.newIdent(target.ident, target.ln, target.col), elemId))
    for s in body:
      procBody.add(s)
    let procName = p.freshTmp("iter")
    let formal = ast.newTree(nkFormalParams, ast.newIdent("any"),
      ast.newTree(nkIdentDefs, elemId, ast.newIdent("any"),
        ast.newEmpty()))
    let procNode = ast.newTree(nkProc, ast.newIdent(procName.ident,
      target.ln, target.col), ast.newEmpty(), formal, procBody)
    let elemArgIdx: Node = if awaitEach:
        ast.newTree(nkAwait, idxAccess)
      else:
        idxAccess
    let elemArgIter: Node = if awaitEach:
        ast.newTree(nkAwait, iterAccess)
      else:
        iterAccess
    let callPrefixIdx: seq[Node] = @[ast.newTree(nkCall,
      ast.newIdent(procName.ident, target.ln, target.col), elemArgIdx)]
    let callPrefixIter: seq[Node] = @[ast.newTree(nkCall,
      ast.newIdent(procName.ident, target.ln, target.col), elemArgIter)]
    return p.forOfLoop(arrTmp, idxTmp, stepTmp, iterable, callPrefixIdx,
      callPrefixIter, ast.newTree(nkBlock), hoists & @[procNode],
      awaitEach)
  var prefixIdx: seq[Node] = @[]
  var prefixIter: seq[Node] = @[]
  if targetKind == nkEmpty:
    # bare identifier: assignment (undeclared names implicitly declare
    # an `any` variable in gradual mode, matching sloppy JS)
    if awaitEach:
      prefixIdx.add(ast.newTree(nkInfix, ast.newIdent("="), target,
        ast.newTree(nkAwait, idxAccess)))
      prefixIter.add(ast.newTree(nkInfix, ast.newIdent("="),
        ast.newIdent(target.ident, target.ln, target.col),
        ast.newTree(nkAwait, iterAccess)))
    else:
      prefixIdx.add(ast.newTree(nkInfix, ast.newIdent("="), target, idxAccess))
      prefixIter.add(ast.newTree(nkInfix, ast.newIdent("="),
        ast.newIdent(target.ident, target.ln, target.col), iterAccess))
  else:
    # `for await` awaits the element in the initializer itself (never
    # a post-declaration assignment: a `const` target must not be
    # assigned to) — spec: bind the awaited value to the target.
    let initIdx = if awaitEach: ast.newTree(nkAwait, idxAccess)
      else: idxAccess
    let initIter = if awaitEach: ast.newTree(nkAwait, iterAccess)
      else: iterAccess
    prefixIdx.add(ast.newTree(targetKind, ast.newTree(nkBlock,
      ast.newTree(nkIdentDefs, target, ast.newIdent("any"), initIdx))))
    prefixIter.add(ast.newTree(targetKind, ast.newTree(nkBlock,
      ast.newTree(nkIdentDefs,
        ast.newIdent(target.ident, target.ln, target.col),
        ast.newIdent("any"), initIter))))
  p.forOfLoop(arrTmp, idxTmp, stepTmp, iterable, prefixIdx, prefixIter,
    body, hoists, awaitEach)

proc forPatPrefix(p: var Parser, declKind: NodeKind,
    awaitEach: bool = false):
    tuple[arrTmp, idxTmp, stepTmp: Node, prefixIdx, prefixIter: seq[Node]] =
  ## Parse a destructuring for-target (`{..}`/`[..]` after the optional
  ## declaration keyword; opener not yet consumed) into per-iteration
  ## binding statements over the current element (read once into an
  ## element temp), in indexed (`arr[idx]`) and iterator
  ## (`step.value`) source variants sharing one pattern parse. The
  ## declaration kind selects the binding mode (bare targets assign);
  ## the element check (core `patRoot`/`patRootArr`) throws on
  ## null/undefined (and non-iterables for arrays), like JS.
  ## `for await` awaits the element temp before the check and
  ## bindings. Callers then parse the `of`/`in` keyword, the
  ## iterable, and the body.
  let isObj = p.atPunct("{")
  let popen = p.next()
  let arrTmp = p.freshTmp("arr")
  let idxTmp = p.freshTmp("i")
  let stepTmp = p.freshTmp("step")
  let srcIdx = ast.newTree(nkBracket, arrTmp, idxTmp)
  let srcIter = ast.newTree(nkDot,
    ast.newIdent(stepTmp.ident, stepTmp.ln, stepTmp.col),
    ast.newIdent("value"))
  let elemTmp = p.freshTmp("elt")
  let elemId = ast.newIdent(elemTmp.ident, popen.ln, popen.col)
  var bindings: seq[Node] = @[]
  let mode = case declKind
    of nkConst: pbConst
    of nkVar: pbVar
    of nkEmpty: pbAssign
    else: pbLet
  if isObj:
    p.parseObjPat(elemId, bindings, popen, mode)
    p.expectPunct("}")
  else:
    p.parseArrPat(elemId, bindings, popen, mode)
    p.expectPunct("]")
  let patPulls = if isObj or p.patHasRest: -1 else: p.patElemCount
  proc buildPrefix(src: Node): seq[Node] =
    proc rootNode(srcN: Node): Node =
      if isObj: patOpNode("patRoot", srcN)
      else: patOpNode("patRootArr", srcN,
        ast.newIntLit(patPulls.int64))
    if awaitEach:
      result.add(bindNode(pbLet, elemId, src))
      result.add(ast.newTree(nkInfix, ast.newIdent("="), elemId,
        ast.newTree(nkAwait,
          ast.newIdent(elemTmp.ident, popen.ln, popen.col))))
      result.add(rootNode(elemId))
    else:
      result.add(bindNode(pbLet, elemId, rootNode(src)))
    for b in bindings:
      result.add(b)
  let prefixIdx = buildPrefix(srcIdx)
  let prefixIter = buildPrefix(srcIter)
  if declKind != nkEmpty:
    p.recordPatNames(prefixIdx)
  (arrTmp, idxTmp, stepTmp, prefixIdx, prefixIter)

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
  of nkTry:
    # A `continue` that leaves a try region was wrapped at parse time
    # (`block(TryEnd, [finally,] continue)`); the update still has to
    # run, so descend and rewrite the jump inside the wrapper.
    for i in [0, 2, 3]:
      n[i] = fixContinues(n[i], repl)
    return n
  of nkBlock, nkIf:
    for i in 0 ..< n.len:
      n[i] = fixContinues(n[i], repl)
    return n
  else:
    return n

proc copyTree(n: Node): Node =
  ## Deep copy of a subtree (used to duplicate finally bodies onto
  ## abrupt paths out of a try region; each copy lives in its own block
  ## scope, so duplicated `let`s never redeclare).
  case n.kind
  of nkIdent:
    result = ast.newIdent(n.ident, n.ln, n.col)
  of nkInt:
    result = ast.newIntLit(n.intVal)
  of nkFloat:
    result = ast.newFloatLit(n.floatVal)
  of nkString:
    result = ast.newStringLit(n.stringVal)
  of nkBool:
    result = ast.newBoolLit(n.boolVal)
  of nkNil:
    result = ast.newNil()
  of nkEmpty:
    result = ast.newEmpty()
  of nkRegex:
    result = ast.newNode(nkRegex)
    result.regexVal = n.regexVal
  of nkVarTy:
    result = ast.newNode(nkVarTy)
    result.varType = copyTree(n.varType)
  of nkDocComment:
    result = ast.newNode(nkDocComment)
    result.comment = n.comment
  else:
    result = ast.newTree(n.kind)
    result.ln = n.ln
    result.col = n.col
    for c in n.children:
      result.add(copyTree(c))

proc wrapJump(p: var Parser, regions: seq[TryRegion], jump: Node): Node =
  ## Build the abrupt-exit sequence for `jump`, innermost region first:
  ## pop each enclosing handler (only where still active — catch bodies
  ## run with theirs already popped), run each finally copy, then jump.
  ## With no cleanups, `jump` as-is (no useless block).
  result = ast.newTree(nkBlock)
  result.ln = jump.ln
  result.col = jump.col
  var cleanups = 0
  for r in regions:
    if r.active:
      let te = ast.newTree(nkTryEnd)
      te.ln = jump.ln
      te.col = jump.col
      result.add(te)
      inc cleanups
    if r.node[3].kind != nkEmpty:
      result.add(copyTree(r.node[3]))
      inc cleanups
  if cleanups == 0:
    return jump
  result.add(jump)
  return result

proc wrapExits(p: var Parser, n: Node, regions: seq[TryRegion],
    relDepth: int): Node =
  ## Post-pass over a parsed subtree: wrap abrupt completions (`return`,
  ## `break`, `continue`) with the cleanups of every enclosing try
  ## region, innermost first. `relDepth` counts loops enclosing the node
  ## relative to the subtree root; each region applies only when no loop
  ## sits between the jump and it (tracked per region). `return` and
  ## labeled jumps always exit every region (inner labels were already
  ## consumed by `applyLabel`, so survivors target outside). Skips nested
  ## procs (own abrupt domain). `nkTry` children process as new regions:
  ## bodies with the handler active, catches inactive (popped by the
  ## opcode on entry), finally bodies fresh (nested trys standalone,
  ## direct jumps need nothing there).
  case n.kind
  of nkProc, nkIterator, nkCoroutine, nkTryEnd, nkThrow:
    return n
  of nkTry:
    var inner = regions
    inner.insert((node: n, active: true, depth: relDepth), 0)
    n[0] = p.wrapExits(n[0], inner, relDepth)
    var caught = regions
    caught.insert((node: n, active: false, depth: relDepth), 0)
    n[2] = p.wrapExits(n[2], caught, relDepth)
    n[3] = p.wrapExits(n[3], @[], relDepth)
    return n
  of nkWhile, nkFor:
    for i in 0 ..< n.len-1:
      n[i] = p.wrapExits(n[i], regions, relDepth)
    n[n.len-1] = p.wrapExits(n[n.len-1], regions, relDepth+1)
    return n
  of nkReturn:
    if regions.len == 0:
      return n
    if n.len == 0:
      # Bare `return;`: no value to save.
      return p.wrapJump(regions, n)
    # `return expr`: the value evaluates first, with handlers still
    # active (so a `throw` inside it still lands here), then cleanups
    # run, then the saved value returns. Without the temp, cleanups
    # would run before the value even evaluates.
    let val = n[0]
    let tmpName = p.freshTmp("ret")
    p.recordTy(tmpName.ident, jtUnknown)
    var pre = ast.newTree(nkBlock)
    pre.ln = n.ln
    pre.col = n.col
    pre.add(letDecl(ast.newIdent(tmpName.ident, val.ln, val.col), val))
    pre.add(p.wrapJump(regions,
      ast.newTree(nkReturn, ast.newIdent(tmpName.ident, n.ln, n.col))))
    return pre
  of nkBreak, nkContinue:
    if n.len == 1:
      return p.wrapJump(regions, n)
    var apply: seq[TryRegion] = @[]
    for r in regions:
      if r.depth == relDepth:
        apply.add(r)
      else:
        break
    return p.wrapJump(apply, n)
  of nkBlock, nkIf, nkTuple:
    # nkTuple recurses too: parser desugars (yield* delegation)
    # park statement loops with abrupt nodes inside tuple
    # expressions, and those exits still cross enclosing regions.
    for i in 0 ..< n.len:
      n[i] = p.wrapExits(n[i], regions, relDepth)
    return n
  else:
    # Other expressions never hold abrupt nodes (`return`/`break`/
    # `continue` are statements; `throw` needs no wrap: the opcode
    # pops the handler itself before jumping).
    return n

proc unsupportedMsg(what: string): string =
  what & " is not supported in the Carne engine"

proc parseBlock(p: var Parser): Node =
  p.expectPunct("{")
  result = ast.newTree(nkBlock)
  while not p.atPunct("}"):
    if p.peek().kind == tkEof:
      raise err(p.peek(), "unexpected EOF in block")
    p.drainStmt(result, p.parseStmt())
  p.expectPunct("}")

proc recordPatNames(p: var Parser, stmts: seq[Node]) =
  ## Mark pattern-bound names statically-unknown (safe direction:
  ## forces host dispatch instead of borrowing a stale precise type).
  ## Covers declarations (IdentDefs) and assignments (bare `=`); guard
  ## `if`s hold no bindings and are skipped.
  for s in stmts:
    if s.kind in {nkLet, nkConst, nkVar} and s.len > 0 and
        s[0].kind == nkBlock:
      for d in s[0]:
        if d.kind == nkIdentDefs and d.len > 0 and
            d[0].kind == nkIdent:
          p.recordTy(d[0].ident, jtUnknown)
    elif s.kind == nkInfix and s.len >= 3 and
        s[0].kind == nkIdent and s[0].ident == "=" and
        s[1].kind == nkIdent:
      p.recordTy(s[1].ident, jtUnknown)

proc functionInitInvoked(p: var Parser): bool =
  ## Whether the `function`/`async function` at the cursor is
  ## immediately invoked (`var x = function() {...}()`). Token-scan
  ## (state restored afterwards): skip header, balance the body
  ## block, then check for `(`. Immediate invocation must take the
  ## generic expression path in parseVarDecl: the special named-proc
  ## path would bind the function itself, leaving the call behind.
  let savePos = p.pos
  let saveLn = p.ln
  let saveCol = p.col
  let saveAhead = @(p.ahead)
  let saveRegex = p.regexAllowed
  defer:
    p.pos = savePos
    p.ln = saveLn
    p.col = saveCol
    p.ahead = saveAhead
    p.regexAllowed = saveRegex
  if p.peek().kind == tkIdent and p.peek().s == "async":
    discard p.next()
  if p.peek().kind != tkFunction:
    return false
  discard p.next()
  if p.peek().kind == tkOp and p.peek().s == "*":
    discard p.next()
  if p.peek().kind == tkIdent:
    discard p.next()
  if not p.atPunct("("):
    return false
  var depth = 0
  var sawBodyBrace = false
  while true:
    let t = p.next()
    if t.kind == tkEof:
      return false
    if t.kind == tkPunct and t.s == "(":
      inc depth
    elif t.kind == tkPunct and t.s == ")":
      dec depth
    elif depth == 0 and t.kind == tkPunct and t.s == "{":
      sawBodyBrace = true
      break
  if not sawBodyBrace:
    return false
  depth = 1
  while depth > 0:
    let t = p.next()
    if t.kind == tkEof:
      return false
    if t.kind == tkPunct and t.s == "{":
      inc depth
    elif t.kind == tkPunct and t.s == "}":
      dec depth
  result = p.atPunct("(")

proc parseVarDecl(p: var Parser, kind: NodeKind): Node =
  ## `let|const|var a [= init] [, ...]`, destructuring
  ## `let|const|var {a, ...} = init` / `let|const|var [a, ...] = init`
  ## (initializer required, like JS), or a mix. An arrow or `function`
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
  let mode = case kind
    of nkConst: pbConst
    of nkVar: pbVar
    else: pbLet
  while true:
    if p.atPunct("{") or p.atPunct("["):
      # destructuring declaration: bind the init value to a temp
      # (checked by core patRoot/patRootArr, which throw on
      # null/undefined like JS), then unwrap the pattern bindings
      # into this declarator list. Everything merges into one
      # `let|const|var` statement, so bound names stay visible in
      # the enclosing scope (no wrapper block to hide them).
      let isObj = p.atPunct("{")
      let popen = p.next()
      let tmp = p.freshTmp("dst")
      let tmpId = ast.newIdent(tmp.ident, popen.ln, popen.col)
      var bindings: seq[Node] = @[]
      if isObj:
        p.parseObjPat(tmpId, bindings, popen, mode)
        p.expectPunct("}")
      else:
        p.parseArrPat(tmpId, bindings, popen, mode)
        p.expectPunct("]")
      let patPulls = if isObj or p.patHasRest: -1 else: p.patElemCount
      if p.peek().kind != tkOp or p.peek().s != "=":
        raise err(p.peek(), "expected '=' after destructuring pattern " &
          "(patterns need an initializer in the vancode engine)")
      discard p.next()
      let init = p.parseExpr()
      let rootInit = if isObj: patOpNode("patRoot", init)
        else: patOpNode("patRootArr", init,
          ast.newIntLit(patPulls.int64))
      letBlk.add(ast.newTree(nkIdentDefs, tmpId, ast.newEmpty(),
        rootInit))
      p.recordPatNames(bindings)
      for b in bindings:
        for d in b[0]:
          letBlk.add(d)
      hasLet = true
    else:
      let t = p.next()
      if t.kind != tkIdent:
        raise err(t, "expected identifier in variable declaration")
      let nameNode = ast.newIdent(t.s, t.ln, t.col)
      if p.peek().kind == tkOp and p.peek().s == "=":
        discard p.next()
        if (p.peek().kind == tkFunction or
            (p.peek().kind == tkIdent and p.peek().s == "async" and
             p.peekAt(1).kind == tkFunction)) and
            not p.functionInitInvoked():
          # `let f = [async] function...` names the proc directly
          # (same shape as the arrow path; the name cannot be
          # reassigned afterwards)
          var isAsyncDecl = false
          if p.peek().kind == tkIdent:
            discard p.next() # async marker
            isAsyncDecl = true
          discard p.next() # function keyword
          var isGenInit = false
          if p.peek().kind == tkOp and p.peek().s == "*":
            discard p.next()
            isGenInit = true
          var innerName: Node = nil
          if p.peek().kind == tkIdent:
            # Named function expression (`let f = function g() {...}`):
            # keep the proc named by the declaration (like the
            # anonymous path); the inner name becomes a body-local
            # binding initialized from it below (JS scopes the name
            # to the function body, where recursion references it).
            # Known deviation: `.name` reads the declaration name.
            let nt = p.next()
            innerName = ast.newIdent(nt.s, nt.ln, nt.col)
          flushLet()
          let procNode = p.parseFunctionDecl(nameNode,
            isAsync = isAsyncDecl, isGen = isGenInit)
          outStmts.add(procNode)
          if innerName != nil and innerName.ident != nameNode.ident:
            var shadowed = false
            try:
              for c in procNode[2]:
                if c.kind == nkIdentDefs and c.len > 0 and
                    c[0].kind == nkIdent and c[0].ident == innerName.ident:
                  shadowed = true
            except Defect:
              discard
            if not shadowed:
              let innerBind = ast.newTree(nkLet, ast.newTree(nkBlock,
                ast.newTree(nkIdentDefs, innerName, ast.newEmpty(),
                  copyTree(nameNode))))
              if isGenInit:
                # Generator body proc was just hoisted by
                # parseFunctionDecl; bind there (runs at first next()).
                p.hoists[^1][^1].children.insert(innerBind, 0)
              else:
                procNode[^1].children.insert(innerBind, 0)
        elif p.isArrowAhead():
          flushLet()
          outStmts.add(p.parseArrow(nameNode))
        else:
          let init = p.parseExpr()
          p.recordTy(t.s, p.inferTy(init))
          if isRequireCall(init):
            p.tyEnv[t.s] = jtRequire
          letBlk.add(ast.newTree(nkIdentDefs, nameNode, ast.newEmpty(),
            init))
          hasLet = true
      else:
        if kind == nkConst:
          raise err(t, "const declarations must have an initializer")
        # bare `let x;` is `any` (JS undefined) in gradual mode.
        p.recordTy(t.s, jtUnknown)
        letBlk.add(ast.newTree(nkIdentDefs, nameNode, ast.newEmpty()))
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

proc patRead(src, key: Node): Node =
  ## Dynamic property read for catch bindings (`nkBracket`: nil-safe
  ## and correct for any shape — plain dots see stale slots when the
  ## static shape was declared without the key).
  ast.newTree(nkBracket, src, key)

proc patThrow(msg: string, pos: Tok): Node =
  ## `throw new TypeError(msg)` statement for binding guards.
  let te = ast.newTree(nkThrow, ast.newTree(nkCall,
    ast.newIdent("TypeError"), ast.newStringLit(msg)))
  te.ln = pos.ln
  te.col = pos.col
  te

proc patNilGuard(src: Node, pos: Tok): Node =
  ## `if (src == nil) throw`: destructuring null/undefined throws, like JS.
  ## Core dynamic `==`, like the parser's own `dynOp` emits for
  ## statically-unknown operands (raw `==` risks the int-family
  ## substitution gap).
  ast.newTree(nkIf,
    dynOpNode("==", src, ast.newNil()),
    ast.newTree(nkBlock, patThrow(
      "cannot destructure null or undefined", pos)))

proc patArrGuard(src: Node, pos: Tok): Node =
  ## Array patterns only bind arrays and strings (strings iterate by
  ## rune); anything else throws, like JS. `or` over two total calls.
  ast.newTree(nkIf,
    ast.newTree(nkInfix, ast.newIdent("or"),
      patOpNode("isArray", src),
      ast.newTree(nkInfix, ast.newIdent("=="),
        dynUnNode("typeof", src),
        ast.newStringLit("string"))),
    ast.newTree(nkBlock),
    ast.newTree(nkBlock, patThrow(
      "array pattern is not iterable", pos)))

proc patDefault(p: var Parser): Node =
  ## Optional `= expr` default after a pattern element (exact `=`;
  ## `==`/`+=` belong to the enclosing expression).
  if p.peek().kind == tkOp and p.peek().s == "=":
    discard p.next()
    return p.parseExpr()
  nil

proc patBindName(p: var Parser, mode: PatBind, stmts: var seq[Node],
    name: Tok, read, dflt: Node) =
  ## `let name = read` (or `read ?? dflt`; assignment in assign mode).
  ## Reads are pure dynamic lookups, so the coalesce double-evaluation
  ## is safe.
  let nm = ast.newIdent(name.s, name.ln, name.col)
  if dflt == nil:
    stmts.add(bindNode(mode, nm, read))
  else:
    stmts.add(bindNode(mode, nm, desugarPatDefault(read, dflt)))

proc parseObjPat(p: var Parser, src: Node, stmts: var seq[Node],
    pos: Tok, mode: PatBind) =
  ## `{...}` pattern body (opener consumed): `a`, `b: c`,
  ## `b: <nested>`, `"s": v`, `[k]: v`, `= dflt` defaults, and one
  ## trailing `...rest`. Dynamic key exprs evaluate twice when rest is
  ## present (read + skip list; documented caveat, same class as `??`).
  var keys: seq[Node] = @[]
  var restSeen = false
  while true:
    if p.atPunct("}"):
      break
    if restSeen:
      raise err(p.peek(), "rest element must be last in a pattern")
    if p.peek().kind == tkOp and p.peek().s == "...":
      discard p.next()
      let kl = ast.newTree(nkArray)
      for k in keys: kl.add(k)
      let restNode = patOpNode("objRest", src, kl)
      if mode == pbAssign:
        # Rest target may be a member reference (`{...o.x} = obj`).
        let tgt = p.parsePostfix(p.parsePrimary())
        if tgt.kind == nkIdent:
          stmts.add(bindNode(mode, tgt, restNode))
        elif tgt.kind in {nkDot, nkBracket}:
          stmts.add(bindNode(pbAssign, tgt, restNode))
        else:
          raise err(p.peek(), "invalid assignment target in pattern")
      else:
        let rt = p.next()
        if rt.kind != tkIdent:
          raise err(rt, "expected identifier after '...' in pattern")
        stmts.add(bindNode(mode, ast.newIdent(rt.s, rt.ln, rt.col),
          restNode))
      restSeen = true
      if p.atPunct(","):
        discard p.next()
      continue
    let kt = p.next()
    var keyNode: Node = nil
    if kt.kind == tkIdent:
      keyNode = ast.newStringLit(kt.s)
    elif kt.kind == tkString:
      keyNode = ast.newStringLit(kt.s)
    elif kt.kind == tkInt:
      keyNode = ast.newStringLit($kt.i)
    elif kt.kind == tkFloat:
      keyNode = ast.newStringLit(jsNumKey(kt.f))
    elif kt.kind == tkPunct and kt.s == "[":
      keyNode = p.parseExpr()
      p.expectPunct("]")
    elif isWordTok(kt):
      keyNode = ast.newStringLit(kt.s)
    else:
      raise err(kt, "expected property name in pattern")
    keys.add(keyNode)
    if p.atPunct(":"):
      discard p.next()
      if p.atPunct("{"):
        discard p.next()
        let nt = p.freshTmp("dst")
        let ntId = ast.newIdent(nt.ident, kt.ln, kt.col)
        var sub: seq[Node] = @[]
        p.parseObjPat(ntId, sub, kt, mode)
        p.expectPunct("}")
        let dflt = p.patDefault()
        let bound = patRead(src, keyNode)
        if dflt == nil:
          stmts.add(bindNode(pbLet, ntId, bound))
        else:
          stmts.add(bindNode(pbLet, ntId, desugarPatDefault(bound, dflt)))
        for s in sub: stmts.add(s)
      elif p.atPunct("["):
        discard p.next()
        let nt = p.freshTmp("dst")
        let ntId = ast.newIdent(nt.ident, kt.ln, kt.col)
        var sub: seq[Node] = @[]
        p.parseArrPat(ntId, sub, kt, mode)
        p.expectPunct("]")
        let dflt = p.patDefault()
        let bound = patRead(src, keyNode)
        if dflt == nil:
          stmts.add(bindNode(pbLet, ntId, bound))
        else:
          stmts.add(bindNode(pbLet, ntId, desugarPatDefault(bound, dflt)))
        for s in sub: stmts.add(s)
      else:
        if mode == pbAssign:
          # Assignment value target: identifier or member reference.
          let tgt = p.parsePostfix(p.parsePrimary())
          let read = patRead(src, keyNode)
          if tgt.kind == nkIdent:
            let vt = Tok(kind: tkIdent, s: tgt.ident, ln: tgt.ln,
              col: tgt.col)
            p.patBindName(mode, stmts, vt, read, p.patDefault())
          elif tgt.kind in {nkDot, nkBracket}:
            let dflt = p.patDefault()
            let val = if dflt == nil: read
              else: desugarPatDefault(read, dflt)
            stmts.add(bindNode(pbAssign, tgt, val))
          else:
            raise err(p.peek(), "invalid assignment target in pattern")
        else:
          let vt = p.next()
          if vt.kind != tkIdent:
            raise err(vt, "expected identifier or pattern after ':' " &
              "in pattern")
          p.patBindName(mode, stmts, vt, patRead(src, keyNode),
            p.patDefault())
    else:
      # shorthand `{a}` or `{a = dflt}` (idents only, like JS)
      if kt.kind != tkIdent:
        raise err(kt, "shorthand properties must be identifiers " &
          "in patterns")
      p.patBindName(mode, stmts, kt, patRead(src, keyNode),
        p.patDefault())
    if p.atPunct(","):
      discard p.next()
      continue
    break

proc parseArrPat(p: var Parser, src: Node, stmts: var seq[Node],
    pos: Tok, mode: PatBind) =
  ## `[...]` pattern body (opener consumed): idents, nested
  ## patterns, defaults, elisions, and one trailing `...rest`.
  var idx = 0
  var restSeen = false
  while true:
    if p.atPunct("]"):
      break
    if restSeen:
      raise err(p.peek(), "rest element must be last in a pattern")
    if p.atPunct(","):
      # elision: skip one slot
      discard p.next()
      inc idx
      continue
    if p.peek().kind == tkOp and p.peek().s == "...":
      discard p.next()
      let tail = patOpNode("arrTail", src, ast.newIntLit(idx.int64))
      if p.atPunct("{") or p.atPunct("["):
        # Rest target is a nested pattern (`[...[x, y]]`, `[...{a}]`):
        # bind the rest array to a temp, then unwrap the pattern.
        let isObj = p.atPunct("{")
        discard p.next()
        let nt = p.freshTmp("dst")
        let ntId = ast.newIdent(nt.ident, pos.ln, pos.col)
        var sub: seq[Node] = @[]
        if isObj:
          p.parseObjPat(ntId, sub, pos, mode)
          p.expectPunct("}")
        else:
          p.parseArrPat(ntId, sub, pos, mode)
          p.expectPunct("]")
        stmts.add(bindNode(pbLet, ntId, tail))
        for s in sub: stmts.add(s)
      else:
        if mode == pbAssign:
          # Rest target may be a member reference (`[...o.x] = arr`).
          let tgt = p.parsePostfix(p.parsePrimary())
          if tgt.kind == nkIdent:
            stmts.add(bindNode(mode, tgt, tail))
          elif tgt.kind in {nkDot, nkBracket}:
            stmts.add(bindNode(pbAssign, tgt, tail))
          else:
            raise err(p.peek(), "invalid assignment target in pattern")
        else:
          let rt = p.next()
          if rt.kind != tkIdent:
            raise err(rt, "expected identifier after '...' in pattern")
          stmts.add(bindNode(mode, ast.newIdent(rt.s, rt.ln, rt.col), tail))
      restSeen = true
      if p.atPunct(","):
        discard p.next()
      continue
    let read = patRead(src, ast.newIntLit(idx.int64))
    if p.atPunct("{"):
      discard p.next()
      let nt = p.freshTmp("dst")
      let ntId = ast.newIdent(nt.ident, pos.ln, pos.col)
      var sub: seq[Node] = @[]
      p.parseObjPat(ntId, sub, pos, mode)
      p.expectPunct("}")
      let dflt = p.patDefault()
      if dflt == nil:
        stmts.add(bindNode(pbLet, ntId, read))
      else:
        stmts.add(bindNode(pbLet, ntId, desugarPatDefault(read, dflt)))
      for s in sub: stmts.add(s)
    elif p.atPunct("["):
      discard p.next()
      let nt = p.freshTmp("dst")
      let ntId = ast.newIdent(nt.ident, pos.ln, pos.col)
      var sub: seq[Node] = @[]
      p.parseArrPat(ntId, sub, pos, mode)
      p.expectPunct("]")
      let dflt = p.patDefault()
      if dflt == nil:
        stmts.add(bindNode(pbLet, ntId, read))
      else:
        stmts.add(bindNode(pbLet, ntId, desugarPatDefault(read, dflt)))
      for s in sub: stmts.add(s)
    else:
      if mode == pbAssign:
        # Assignment element: identifier or member target
        # (`o.x`, `target().q`, `a[i]`).
        let tgt = p.parsePostfix(p.parsePrimary())
        if tgt.kind == nkIdent:
          let et = Tok(kind: tkIdent, s: tgt.ident, ln: tgt.ln,
            col: tgt.col)
          p.patBindName(mode, stmts, et, read, p.patDefault())
        elif tgt.kind in {nkDot, nkBracket}:
          let dflt = p.patDefault()
          let val = if dflt == nil: read
            else: desugarPatDefault(read, dflt)
          stmts.add(bindNode(pbAssign, tgt, val))
        else:
          raise err(p.peek(), "invalid assignment target in pattern")
      else:
        let et = p.next()
        if et.kind != tkIdent:
          raise err(et, "expected identifier or pattern in array pattern")
        p.patBindName(mode, stmts, et, read, p.patDefault())
    inc idx
    if p.atPunct(","):
      discard p.next()
      continue
    break
  p.patElemCount = idx
  p.patHasRest = restSeen

proc tryParsePatAssign(p: var Parser): Node =
  ## Attempt `PATTERN = rhs` (optionally paren-wrapped) as an assignment
  ## destructuring statement. Returns nil with the parser state restored
  ## when the input is not a pattern assignment, so statement position
  ## keeps literal readings (`([a, b])` stays an array). The assigned
  ## value is the (checked) rhs, like JS.
  let savePos = p.pos
  let saveLn = p.ln
  let saveCol = p.col
  let saveAhead = @(p.ahead)
  let saveTy = p.tyEnv
  let saveTmp = p.tmpSeq
  let saveHoists = p.hoists
  template fail(): Node =
    p.pos = savePos
    p.ln = saveLn
    p.col = saveCol
    p.ahead = saveAhead
    p.tyEnv = saveTy
    p.tmpSeq = saveTmp
    p.hoists = saveHoists
    nil
  try:
    var paren = false
    if p.atPunct("("):
      paren = true
      discard p.next()
    if not (p.atPunct("{") or p.atPunct("[")):
      return fail()
    let isObj = p.atPunct("{")
    let popen = p.next()
    let tmp = p.freshTmp("dst")
    let tmpId = proc(ln, col: int): Node = ast.newIdent(tmp.ident, ln, col)
    var bindings: seq[Node] = @[]
    if isObj:
      p.parseObjPat(tmpId(popen.ln, popen.col), bindings, popen, pbAssign)
    else:
      p.parseArrPat(tmpId(popen.ln, popen.col), bindings, popen, pbAssign)
    let patPulls = if isObj or p.patHasRest: -1 else: p.patElemCount
    p.expectPunct(if isObj: "}" else: "]")
    if p.peek().kind != tkOp or p.peek().s != "=":
      return fail()
    discard p.next()
    let rhs = p.parseExpr()
    if paren:
      p.expectPunct(")")
    p.recordPatNames(bindings)
    var blk = ast.newTree(nkBlock)
    let rootRhs = if isObj: patOpNode("patRoot", rhs)
      else: patOpNode("patRootArr", rhs,
        ast.newIntLit(patPulls.int64))
    blk.add(bindNode(pbLet, tmpId(popen.ln, popen.col), rootRhs))
    for b in bindings: blk.add(b)
    # NOTE: no trailing tmp read — a trailing ident read of a
    # call-initialized temp skips the file-mode discard upstream
    # (pre-existing quirk, verified with hand-written equivalents),
    # leaking the value as the run's completion. The block completes
    # with the last binding instead.
    return blk
  except JsParseError:
    return fail()

proc parseClassMethodParams(p: var Parser): tuple[formal: Node,
    specs: seq[ParamSpec], hoists: seq[Node]] =
  ## Parameter list for constructors and methods (`(` consumed by the
  ## caller, `)` consumed here). Shared machinery: defaults, rest, and
  ## destructuring become body prologue (see paramPrologue).
  result = p.parseParamList()
  p.expectPunct(")")

proc parseClassMethodBody(p: var Parser, specs: seq[ParamSpec],
    isAsyncM: bool = false, isGenM: bool = false): Node =
  ## Member bodies are function bodies (loop/label/async state resets:
  ## `await` is only legal where the member itself is async) but keep
  ## the class context: `this` and `super` stay in scope.
  let savedDepth = p.loopDepth
  let savedLabels = p.labels
  let savedDefer = p.tryDefer
  let savedEnv = p.tyEnv
  let savedAsync = p.asyncDepth
  let savedFunc = p.funcDepth
  let savedGen = p.genDepth
  let savedArgTemp = p.argTemp
  let savedArgUsed = p.argTempUsed
  let savedArgOffset = p.argOffset
  let savedArrowDepth = p.arrowDepth
  inc p.funcDepth
  p.loopDepth = 0
  p.labels = @[]
  p.tryDefer = 0
  p.asyncDepth = if isAsyncM: 1 else: 0
  p.genDepth = if isGenM: 1 else: 0
  # Arguments capture context: hidden slots are `__this` (and
  # `__newTarget` in ctors); generator methods keep the plain
  # ident (their body-proc frame shape differs).
  p.argTemp = if isGenM: "" else: p.freshTmp("aargs").ident
  p.argTempUsed = false
  p.argOffset = if isGenM: 0 else: (if p.ctorDepth > 0: 2 else: 1)
  p.arrowDepth = 0
  for spec in specs:
    if spec.kind == pkPattern:
      p.recordPatNames(spec.patStmts)
    else:
      p.tyEnv[spec.name] = jtUnknown
  let b = p.parseBlock()
  if p.argTempUsed:
    prependStmts(b, @[ast.newTree(nkLet, ast.newTree(nkBlock,
      ast.newTree(nkIdentDefs, ast.newIdent(p.argTemp),
        ast.newEmpty(),
        ast.newTree(nkCall, ast.newIdent("__sysPackRest"),
          ast.newIdent("arguments"), ast.newIntLit(int64(p.argOffset))))))])
  p.loopDepth = savedDepth
  p.labels = savedLabels
  p.tryDefer = savedDefer
  p.tyEnv = savedEnv
  p.asyncDepth = savedAsync
  p.funcDepth = savedFunc
  p.genDepth = savedGen
  p.argTemp = savedArgTemp
  p.argTempUsed = savedArgUsed
  p.argOffset = savedArgOffset
  p.arrowDepth = savedArrowDepth
  b

proc parseClassMember(p: var Parser): Node =
  ## One class body member: constructor, (static) method/accessor, or
  ## (static, optional private) field; names may be computed
  ## (`[expr]` bracket nodes). Generators are rejected. Accessors
  ## (including private ones) lower via `nkClassAccessor`; static
  ## blocks via `nkClassStaticBlock`.
  var isStatic = false
  if p.peek().kind == tkIdent and p.peek().s == "static":
    let nx = p.peekAt(1)
    if nx.kind in {tkIdent, tkString, tkInt, tkFloat} or
        (nx.kind == tkOp and nx.s in ["#", "*"]) or
        (nx.kind == tkPunct and nx.s == "["):
      discard p.next()
      isStatic = true
    elif nx.kind == tkPunct and nx.s == "{":
      discard p.next() # static
      let savedStaticFunc = p.funcDepth
      let savedStaticAsync = p.asyncDepth
      let savedCtorDepth = p.ctorDepth
      let savedSuperCtx = p.superCtx
      inc p.funcDepth
      p.asyncDepth = 0
      p.ctorDepth = 0
      p.superCtx = 1
      let blk = p.parseBlock()
      p.funcDepth = savedStaticFunc
      p.asyncDepth = savedStaticAsync
      p.ctorDepth = savedCtorDepth
      p.superCtx = savedSuperCtx
      return ast.newTree(nkClassStaticBlock, blk)
  # `async` method marker: `async m()`, `async #m()`, `async [k]()`
  # (a method or field actually named `async` keeps the plain path).
  var isAsyncM = false
  if p.peek().kind == tkIdent and p.peek().s == "async":
    let n1 = p.peekAt(1)
    var asyncOk = false
    if n1.kind == tkIdent or isWordTok(n1):
      let n2 = p.peekAt(2)
      asyncOk = n2.kind == tkPunct and n2.s == "("
    elif n1.kind == tkOp and n1.s == "#":
      let n2 = p.peekAt(2)
      if n2.kind == tkOp and n2.s == "*":
        # `async #*m() {}`: async private generator method.
        let n3 = p.peekAt(3)
        let n4 = p.peekAt(4)
        asyncOk = n3.kind == tkIdent and n4.kind == tkPunct and
          n4.s == "("
      else:
        let n3 = p.peekAt(3)
        asyncOk = n2.kind == tkIdent and n3.kind == tkPunct and
          n3.s == "("
    elif n1.kind == tkPunct and n1.s == "[":
      var depth = 0
      var j = 1
      while j < 80:
        let tk2 = p.peekAt(j)
        if tk2.kind == tkEof:
          break
        if tk2.kind == tkPunct and tk2.s == "[":
          inc depth
        elif tk2.kind == tkPunct and tk2.s == "]":
          dec depth
          if depth == 0:
            let after = p.peekAt(j + 1)
            asyncOk = after.kind == tkPunct and after.s == "("
            break
        inc j
    elif n1.kind == tkOp and n1.s == "*":
      # `async *m() {}` / `async *[k]() {}` / `async *#m() {}`:
      # async generator methods.
      let n2 = p.peekAt(2)
      if n2.kind == tkOp and n2.s == "#":
        let n3 = p.peekAt(3)
        let n4 = p.peekAt(4)
        asyncOk = n3.kind == tkIdent and n4.kind == tkPunct and
          n4.s == "("
      elif n2.kind == tkIdent or isWordTok(n2):
        let n3 = p.peekAt(3)
        asyncOk = n3.kind == tkPunct and n3.s == "("
      elif n2.kind == tkPunct and n2.s == "[":
        var depth = 0
        var j = 2
        while j < 80:
          let tk2 = p.peekAt(j)
          if tk2.kind == tkEof:
            break
          if tk2.kind == tkPunct and tk2.s == "[":
            inc depth
          elif tk2.kind == tkPunct and tk2.s == "]":
            dec depth
            if depth == 0:
              let after = p.peekAt(j + 1)
              asyncOk = after.kind == tkPunct and after.s == "("
              break
          inc j
    if asyncOk:
      discard p.next() # async marker
      isAsyncM = true
  var nt = p.next()
  var isGenM = false
  if nt.kind == tkOp and nt.s == "*":
    isGenM = true
    nt = p.next()
  # `async` + generator combinations are async generator methods.
  var nameNode: Node = nil
  if nt.kind == tkPunct and nt.s == "[":
    # Computed member name: `[expr] m() {}` / `[expr] = init;`
    let kexpr = p.parseExpr()
    p.expectPunct("]")
    nameNode = ast.newTree(nkBracket, kexpr)
  var isPriv = false
  var nameTok: Tok
  var accKind = ""
  if nt.kind == tkIdent and nt.s in ["get", "set"]:
    # Accessor lookahead: `get x()`, `set "s"(v)`, `get 0()`. A key
    # token followed by `(` is an accessor; otherwise `get`/`set`
    # stay plain member names (fields, or methods named get/set).
    var keyTok: Tok
    var keyOk = false
    var privAhead = false
    if p.peek().kind == tkOp and p.peek().s == "#":
      privAhead = true
      keyTok = p.peekAt(1)
      keyOk = keyTok.kind == tkIdent and
        p.peekAt(2).kind == tkPunct and p.peekAt(2).s == "("
    elif p.peek().kind in {tkIdent, tkString, tkInt, tkFloat} or
        isWordTok(p.peek()):
      keyTok = p.peek()
      keyOk = p.peekAt(1).kind == tkPunct and p.peekAt(1).s == "("
    elif p.peek().kind == tkPunct and p.peek().s == "[":
      # Computed accessor key: `get [expr]()` — scan to the matching
      # `]` (depth-counted) and require `(` after it.
      var depth = 0
      var j = 0
      var closeIdx = -1
      while j < 64:
        let tk = p.peekAt(j)
        if tk.kind == tkEof:
          break
        if tk.kind == tkPunct and tk.s == "[":
          inc depth
        elif tk.kind == tkPunct and tk.s == "]":
          dec depth
          if depth == 0:
            closeIdx = j
            break
        inc j
      if closeIdx >= 0:
        let after = p.peekAt(closeIdx + 1)
        keyOk = after.kind == tkPunct and after.s == "("
    if keyOk:
      if privAhead:
        discard p.next() # '#'
        isPriv = true
      if nameNode != nil:
        discard
      elif p.peek().kind == tkPunct and p.peek().s == "[":
        discard p.next() # '['
        let kexpr = p.parseExpr()
        p.expectPunct("]")
        nameNode = ast.newTree(nkBracket, kexpr)
      else:
        discard p.next() # the key token; `(` stays for the method branch
        # Numeric tokens carry no `s` text: canonicalize to the
        # JS property key (`42`, `1E+9` -> "1000000000").
        nameTok = if keyTok.kind == tkInt:
          Tok(kind: tkIdent, s: $keyTok.i, ln: keyTok.ln, col: keyTok.col)
        elif keyTok.kind == tkFloat:
          Tok(kind: tkIdent, s: jsNumKey(keyTok.f),
            ln: keyTok.ln, col: keyTok.col)
        else:
          keyTok
      accKind = nt.s
  if accKind.len == 0 and nameNode == nil:
    if nt.kind == tkOp and nt.s == "#":
      var pt = p.next()
      if pt.kind == tkOp and pt.s == "*":
        # Private generator method `#*m() {}`.
        isGenM = true
        pt = p.next()
      if pt.kind != tkIdent and not isWordTok(pt):
        raise err(pt, "expected private member name after '#'")
      isPriv = true
      nameTok = wordNameTok(pt)
    elif nt.kind == tkIdent or nt.kind == tkString:
      nameTok = nt
    elif isWordTok(nt):
      nameTok = wordNameTok(nt)
    elif nt.kind == tkInt:
      nameTok = Tok(kind: tkIdent, s: $nt.i, ln: nt.ln, col: nt.col)
    elif nt.kind == tkFloat:
      nameTok = Tok(kind: tkIdent, s: jsNumKey(nt.f), ln: nt.ln, col: nt.col)
    else:
      raise err(nt, "expected class member name")
  let memberName: Node = if nameNode != nil: nameNode
    else: ast.newIdent(nameTok.s, nameTok.ln, nameTok.col)
  if p.peek().kind == tkPunct and p.peek().s == "(":
    discard p.next()
    let isCtorMem = accKind.len == 0 and not isStatic and
      nameNode == nil and not isGenM and nameTok.s == "constructor"
    let savedCtorDepth = p.ctorDepth
    let savedSuperCtx = p.superCtx
    p.ctorDepth = if isCtorMem: 1 else: 0
    p.superCtx = 1
    let (formal, specs, paramHoists) = p.parseClassMethodParams()
    if not p.atPunct("{"):
      raise err(p.peek(), "expected '{' for class method body")
    let body = p.parseClassMethodBody(specs, isAsyncM, isGenM)
    p.ctorDepth = savedCtorDepth
    p.superCtx = savedSuperCtx
    # Ctor formals carry a hidden `__newTarget` slot after `__this`
    # (see wires `jsClassMemberProc`), so rest packing skips both.
    prependStmts(body, paramHoists & paramPrologue(specs,
      if isCtorMem: 2 else: 1))
    if isAsyncM and not isStatic and nameNode == nil and
        nameTok.s == "constructor":
      raise err(nameTok, "constructor must not be async")
    if accKind.len > 0:
      if accKind == "get" and specs.len != 0:
        raise err(nameTok, "getter must not have parameters")
      if accKind == "set" and (specs.len != 1 or
          specs[0].kind == pkRest or specs[0].isRest):
        raise err(nameTok, "setter must have exactly one parameter")
      return ast.newTree(nkClassAccessor, memberName,
        ast.newBoolLit(isStatic), ast.newBoolLit(isPriv),
        ast.newBoolLit(accKind == "get"), formal, body)
    if isCtorMem:
      return ast.newTree(nkClassCtor, formal, body)
    return ast.newTree(nkClassMethod, memberName,
      ast.newBoolLit(isStatic), formal, body,
      ast.newBoolLit(isPriv), ast.newBoolLit(isAsyncM),
      ast.newBoolLit(isGenM))
  # field (with optional initializer; `x;` means undefined)
  var initN = ast.newEmpty()
  if p.peek().kind == tkOp and p.peek().s == "=":
    discard p.next()
    let savedFieldSuper = p.superCtx
    p.superCtx = 1
    initN = p.parseExpr()
    p.superCtx = savedFieldSuper
  else:
    # ASI between class elements: a field name followed by a token
    # on a later line ends the field (`a\nb = 42` is two fields).
    let nameLn = if nameTok.s.len > 0: nameTok.ln else: nt.ln
    if not (p.atPunct(";") or p.atPunct("}") or p.peek().ln > nameLn):
      raise err(p.peek(), "expected '=', ';', or '}' after class field")
  p.optSemi()
  ast.newTree(nkClassField, memberName,
    ast.newBoolLit(isStatic), ast.newBoolLit(isPriv), initN)

proc parseClassDecl(p: var Parser, allowAnonymous: bool = false,
    asExpr: bool = false): Node =
  ## `class Name [extends Base] { ... }` as a declaration node: the
  ## whole class body is AST (`nkClassCtor`/`nkClassMethod`/
  ## `nkClassField`/`nkClassAccessor`/`nkClassStaticBlock`); codegen
  ## lowers it to bytecode. The brand position (class-name line/col,
  ## or the `class` keyword position when anonymous) travels in the
  ## node, so member proc names are unique without parser state.
  ## `super`/private placeholders are bound by the wires lowering
  ## (`jsBindRefs`), using only locals — no class state here.
  var nt = p.next() # class keyword (position for anonymous classes)
  var nameNode: Node = nil
  if p.peek().kind == tkIdent:
    nt = p.next()
    nameNode = ast.newIdent(nt.s, nt.ln, nt.col)
  elif not allowAnonymous:
    raise err(p.peek(), "expected class name")
  var baseNode: Node = nil
  if p.peek().kind == tkExtends:
    discard p.next()
    # Heritage is an assignment expression in spec grammar; the
    # lowering keeps the plain-identifier fast path and evaluates
    # anything else into the meta `base` field.
    baseNode = p.parseExpr()
  if not p.atPunct("{"):
    raise err(p.peek(), "expected '{' in class declaration")
  discard p.next()
  result = ast.newTree(nkClassDef,
    (if nameNode != nil: nameNode else: ast.newEmpty()),
    (if baseNode != nil: baseNode else: ast.newEmpty()),
    ast.newIntLit(nt.ln.int64), ast.newIntLit(nt.col.int64))
  let savedBaseExpr = p.classBaseIsExpr
  p.classBaseIsExpr = baseNode != nil and baseNode.kind != nkIdent
  while not p.atPunct("}"):
    if p.peek().kind == tkEof:
      raise err(p.peek(), "unexpected end of input in class")
    if p.atPunct(";"):
      # Empty class element.
      discard p.next()
      continue
    result.add(p.parseClassMember())
  p.classBaseIsExpr = savedBaseExpr
  p.expectPunct("}")
  if not asExpr:
    # Declaration statements eat a trailing `;`; expression primaries
    # must not (a for-header separator would be swallowed).
    p.optSemi()

proc parseCommaExpr(p: var Parser): Node =
  ## Full JS Expression production: the comma operator folds left
  ## into one flat `nkTuple`. Used where the grammar takes an
  ## Expression (statements, return, conditions); assignment-level
  ## positions (arguments, initializers, for-of RHS) stay parseExpr.
  result = p.parseExpr()
  if p.atPunct(","):
    var tup = ast.newTree(nkTuple, result)
    while p.atPunct(","):
      discard p.next()
      tup.add(p.parseExpr())
    result = tup

proc parseCommaSeq(p: var Parser): Node =
  ## Comma operator sequence (for-header clauses): one flat nkTuple,
  ## evaluated left to right, yielding the last value. Each operand
  ## is parsed once into the tuple.
  result = p.parseExpr()
  var items: seq[Node] = @[result]
  while p.atPunct(","):
    discard p.next()
    items.add(p.parseExpr())
  if items.len > 1:
    result = ast.newTree(nkTuple)
    for it in items:
      result.add(it)

proc parseStmt(p: var Parser): Node =
  # `async function` declarations compile as coroutine procs.
  if p.peek().kind == tkIdent and p.peek().s == "async" and
      p.peekAt(1).kind == tkFunction:
    discard p.next() # async marker
    discard p.next() # function keyword
    var isGenAsyncDecl = false
    if p.peek().kind == tkOp and p.peek().s == "*":
      discard p.next()
      isGenAsyncDecl = true
    return p.parseFunctionDecl(isAsync = true, isGen = isGenAsyncDecl)
  # Labels (`name: stmt`): only loop labels are supported as jump
  # targets. Anything else parses plainly and is rejected at the
  # `break`/`continue <label>` site if referenced.
  if p.peek().kind == tkIdent and p.peekAt(1).kind == tkPunct and
      p.peekAt(1).s == ":":
    let lt = p.next()
    discard p.next() # colon
    block:
      let nxt = p.peek()
      # `let` is a lexical declaration only with a same-line binding
      # (sloppy `L: let\nx` is a labeled identifier expression).
      let letDecl = nxt.kind == tkLet and p.peekAt(1).ln == nxt.ln and
        (p.peekAt(1).kind == tkIdent or
         (p.peekAt(1).kind == tkPunct and p.peekAt(1).s in ["{", "["]))
      if nxt.kind in {tkConst, tkClass} or letDecl:
        raise err(nxt, "lexical declaration cannot be labeled")
    let isLoopish = p.peek().kind in {tkWhile, tkDo, tkFor}
    p.labels.add((name: lt.s, isLoop: isLoopish, ln: lt.ln, col: lt.col))
    let stmt = p.parseStmt()
    discard p.labels.pop()
    return p.applyLabel(lt, stmt, isLoopish)
  let t = p.peek()
  case t.kind
  of tkClass:
    return p.parseClassDecl()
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
    var isGenDecl = false
    if p.peek().kind == tkOp and p.peek().s == "*":
      discard p.next()
      isGenDecl = true
    return p.parseFunctionDecl(isGen = isGenDecl)
  of tkReturn:
    let rt = p.next()
    if p.atPunct(";") or p.atPunct("}") or p.peek().kind == tkEof or
        p.peek().ln > rt.ln:
      p.optSemi()
      return ast.newTree(nkReturn, ast.newEmpty())
    let e = p.parseCommaExpr()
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
    let cond = p.parseCommaExpr()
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
    p.prescanLoopDecay(0)
    p.expectPunct("(")
    let condPos = p.pos
    let condLn = p.ln
    let condCol = p.col
    let condAhead = @(p.ahead)
    let condSnap = p.tyEnvSnapshot()
    let hoistsBeforeCond = p.hoists.len
    var cond = p.parseCommaExpr()
    let hoistsAfterCond = p.hoists.len
    p.expectPunct(")")
    inc p.loopDepth
    let body =
      if p.atPunct("{"): p.parseBlock()
      else: ast.newTree(nkBlock, p.parseStmt())
    dec p.loopDepth
    if p.hoists.len == hoistsAfterCond and
        hoistsAfterCond == hoistsBeforeCond:
      let decayed = p.decayedVars(condSnap)
      if decayed.len > 0 and astReadsAny(cond, decayed):
        # The body decayed a variable this condition reads with a
        # baked static type: re-parse under the decayed env.
        let (nc, ok) = p.reparseCond(condPos, condLn, condCol, condAhead, ")")
        if ok:
          cond = nc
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
    let cond = p.parseCommaExpr()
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
    if isAwait and p.asyncDepth == 0 and
        not (p.allowTopAwait and p.funcDepth == 0):
      raise err(p.peek(), "'for await' is only allowed in async " &
        "functions (or top-level await in the entry script)")
    if isAwait and p.asyncDepth == 0:
      p.hasTopAwait = true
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
      if p.atPunct("{") or p.atPunct("["):
        # destructuring target: bind the pattern per element
        let (arrTmp, idxTmp, stepTmp, prefixIdx, prefixIter) =
          p.forPatPrefix(declKind, isAwait)
        let patHoists = p.flushHoists()
        let oft = p.next()
        if oft.kind != tkOf:
          raise err(oft, "expected 'of' in for-of loop")
        let iter = p.parseExpr()
        let iterHoists = p.flushHoists()
        p.expectPunct(")")
        inc p.loopDepth
        let body =
          if p.atPunct("{"): p.parseBlock()
          else: ast.newTree(nkBlock, p.parseStmt())
        dec p.loopDepth
        return p.forOfLoop(arrTmp, idxTmp, stepTmp, iter, prefixIdx,
          prefixIter, body, patHoists & iterHoists, isAwait)
      let tt = p.next()
      if tt.kind != tkIdent:
        raise err(tt, "for-of loop variables must be plain identifiers")
      let oft = p.next()
      if oft.kind != tkOf:
        raise err(oft, "expected 'of' in for-of loop")
      let iter = p.parseExpr()
      let iterHoists = p.flushHoists()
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
        iter, body, iterHoists, isAwait)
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
      if p.atPunct("{") or p.atPunct("["):
        # destructuring target: bind the pattern per key
        let (arrTmp, idxTmp, stepTmp, prefixIdx, prefixIter) =
          p.forPatPrefix(declKind)
        let patHoists = p.flushHoists()
        let intok = p.next()
        if intok.kind != tkIn:
          raise err(intok, "expected 'in' in for-in loop")
        if isAwait:
          raise err(t, "'for await' is only valid with 'of' in the vancode engine")
        let recv = p.parseExpr()
        let iterHoists = p.flushHoists()
        p.expectPunct(")")
        inc p.loopDepth
        let ibody =
          if p.atPunct("{"): p.parseBlock()
          else: ast.newTree(nkBlock, p.parseStmt())
        dec p.loopDepth
        return p.forOfLoop(arrTmp, idxTmp, stepTmp,
          ast.newTree(nkCall, ast.newIdent("objKeys"), recv), prefixIdx,
          prefixIter, ibody, patHoists & iterHoists)
      let tt = p.next()
      if tt.kind != tkIdent:
        raise err(tt, "for-in loop variables must be plain identifiers")
      let intok = p.next()
      if intok.kind != tkIn:
        raise err(intok, "expected 'in' in for-in loop")
      if isAwait:
        raise err(t, "'for await' is only valid with 'of' in the vancode engine")
      let recv = p.parseExpr()
      let iterHoists = p.flushHoists()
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
        ast.newTree(nkCall, ast.newIdent("objKeys"), recv), ibody,
        iterHoists)
    of 'c':
      if isAwait:
        raise err(t, "'for await' is only valid with 'of' in the vancode engine")
      p.prescanLoopDecay(1)
      # Hoists produced by header expressions (class-expression
      # maker procs) must run before the header, not leak into the
      # body drain. Sliced out below and prepended to the outer
      # block.
      let hoistBase = p.hoists.len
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
          let pa = p.tryParsePatAssign()
          let e = if pa != nil: pa else: p.parseCommaSeq()
          # bare `for (;;)` has empty init: handled above via atPunct(";")
          initN = e
          p.expectPunct(";")
      else:
        discard p.next() # consume `;`
      let initHoists = p.hoists[hoistBase ..< p.hoists.len]
      p.hoists = p.hoists[0 ..< hoistBase]
      var condN = ast.newEmpty()
      var condPos = 0
      var condLn = 0
      var condCol = 0
      var condAhead: seq[Tok] = @[]
      var condSnap = initTable[string, JsTy]()
      var hasCond = false
      var hoistsBeforeCond = 0
      if not p.atPunct(";"):
        hasCond = true
        condPos = p.pos
        condLn = p.ln
        condCol = p.col
        condAhead = @(p.ahead)
        condSnap = p.tyEnvSnapshot()
        hoistsBeforeCond = p.hoists.len
        condN = p.parseCommaSeq()
      let hoistsAfterCond = p.hoists.len
      p.expectPunct(";")
      var updN = ast.newEmpty()
      if not p.atPunct(")"):
        updN = p.parseCommaSeq()
      let headerHoists = p.hoists[hoistBase ..< p.hoists.len]
      p.hoists = p.hoists[0 ..< hoistBase]
      p.expectPunct(")")
      inc p.loopDepth
      let body =
        if p.atPunct("{"): p.parseBlock()
        else: ast.newTree(nkBlock, p.parseStmt())
      dec p.loopDepth
      if hasCond and p.hoists.len == hoistsAfterCond and
          hoistsAfterCond == hoistsBeforeCond:
        let decayed = p.decayedVars(condSnap)
        if decayed.len > 0 and astReadsAny(condN, decayed):
          # Body/update decayed a condition variable: re-parse the
          # condition under the decayed environment (see tkWhile).
          let (nc, ok) = p.reparseCond(condPos, condLn, condCol, condAhead, ";")
          if ok:
            condN = nc
      if initN.kind == nkEmpty and condN.kind == nkEmpty and
          updN.kind == nkEmpty and initHoists.len == 0 and
          headerHoists.len == 0:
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
      if initN.kind == nkEmpty and initHoists.len == 0 and
          headerHoists.len == 0:
        return whileN
      var outer = ast.newTree(nkBlock)
      for h in initHoists: outer.add(h)
      for h in headerHoists: outer.add(h)
      if initN.kind != nkEmpty:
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
      let pa = p.tryParsePatAssign()
      if pa != nil:
        p.optSemi()
        return pa
      let e = p.parseCommaExpr()
      p.optSemi()
      return e
  of tkSwitch:
    discard p.next()
    p.expectPunct("(")
    let disc = p.parseCommaExpr()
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
    # Desugar to a single left-to-right test scan plus per-clause
    # guarded loops over shared matched/done flags:
    #   __d = disc; __idx = -1
    #   if (__idx === -1 && __d===V1) __idx = 0;
    #   if (__idx === -1 && __d===V2) __idx = 1;  (each test evaluated
    #     at most once, in order, and only until the first match)
    #   if (__idx === -1 && hasDefault) __idx = <default index>
    #   __m = false; __done = false
    #   while (!__done && (__m || __idx===i)) { __m = true; Si'; break; }
    # Fallthrough works via __m; `break` becomes `__done = true`.
    let inLoop = p.loopDepth > 0
    let dTmp = p.freshTmp("sw")
    let mTmp = p.freshTmp("swm")
    let doneTmp = p.freshTmp("swd")
    let idxTmp = p.freshTmp("swi")
    var outer = ast.newTree(nkBlock)
    outer.add(letDecl(dTmp, disc))
    # Dynamic discriminant (`any`-typed, e.g. a function param holding
    # a float) would hit the int-family substitution gap through infix
    # `==`; compare through the core dynamic operator instead.
    let dynDisc = p.inferTy(disc) == jtUnknown
    proc discEq(a, b: Node): Node =
      # JS `switch` compares with strict equality.
      if dynDisc:
        dynOpNode("===", a, b)
      else:
        ast.newTree(nkInfix, ast.newIdent("==="), a, b)
    proc idxEq(n: int64): Node =
      ast.newTree(nkInfix, ast.newIdent("==="),
        ast.newIdent(idxTmp.ident, idxTmp.ln, idxTmp.col),
        ast.newIntLit(n))
    outer.add(letDecl(idxTmp, ast.newIntLit(-1)))
    var defaultIdx = -1
    for i, c in clauses:
      if c.isDefault:
        defaultIdx = i
      else:
        let cond = ast.newTree(nkInfix, ast.newIdent("and"),
          idxEq(-1), discEq(dTmp, c.test))
        let setIdx = ast.newTree(nkInfix, ast.newIdent("="),
          ast.newIdent(idxTmp.ident, idxTmp.ln, idxTmp.col),
          ast.newIntLit(int64(i)))
        outer.add(ast.newTree(nkIf, cond, ast.newTree(nkBlock, setIdx)))
    if defaultIdx >= 0:
      let setDef = ast.newTree(nkInfix, ast.newIdent("="),
        ast.newIdent(idxTmp.ident, idxTmp.ln, idxTmp.col),
        ast.newIntLit(int64(defaultIdx)))
      outer.add(ast.newTree(nkIf, idxEq(-1),
        ast.newTree(nkBlock, setDef)))
    outer.add(letDecl(mTmp, ast.newBoolLit(false)))
    outer.add(letDecl(doneTmp, ast.newBoolLit(false)))
    for i, c in clauses:
      let cond = ast.newTree(nkInfix, ast.newIdent("and"),
        ast.newTree(nkPrefix, ast.newIdent("not"), doneTmp),
        ast.newTree(nkInfix, ast.newIdent("or"), mTmp,
          idxEq(int64(i))))
      var cbody = ast.newTree(nkBlock)
      cbody.add(ast.newTree(nkInfix, ast.newIdent("="), mTmp,
        ast.newBoolLit(true)))
      for s in c.body:
        cbody.add(fixSwitchStmt(s, doneTmp, inLoop))
      cbody.add(ast.newTree(nkBreak))
      outer.add(ast.newTree(nkWhile, cond, cbody))
    return outer
  of tkThrow:
    let tt = p.next()
    # `throw` is a restricted production: no LineTerminator between the
    # keyword and the expression (like `return`); `throw` with no
    # operand is a syntax error, like JS.
    let nx = p.peek()
    if nx.kind == tkEof or (nx.kind == tkPunct and nx.s in [";", "}"]) or
        nx.ln > tt.ln:
      raise err(nx, "expected expression after 'throw'")
    let e = p.parseExpr()
    p.optSemi()
    let node = ast.newTree(nkThrow, e)
    node.ln = tt.ln
    node.col = tt.col
    return node
  of tkTry:
    let tk = p.next()
    if not p.atPunct("{"):
      raise err(p.peek(), "expected '{' after 'try'")
    # Open region: nested trys defer their wrapping to the outermost
    # enclosing one (innermost-first cleanup order).
    inc p.tryDefer
    let body = p.parseBlock()
    var param: Node = ast.newEmpty()
    var catchBody: Node = ast.newEmpty()
    var finBody: Node = ast.newEmpty()
    if p.peek().kind == tkCatch:
      discard p.next()
      if p.atPunct("("):
        discard p.next()
        if p.atPunct("{") or p.atPunct("["):
          # destructured catch param: bind the thrown value to a temp,
          # then prepend the pattern bindings (with nil/iterable guards)
          # to the catch body. The temp is the `nkTry` param, so no
          # core changes are needed.
          let isObj = p.atPunct("{")
          discard p.next()
          let tmp = p.freshTmp("catch")
          let tmpId = ast.newIdent(tmp.ident, tk.ln, tk.col)
          param = tmpId
          var bindings: seq[Node] = @[]
          if isObj:
            p.parseObjPat(tmpId, bindings, tk, pbLet)
            p.expectPunct("}")
          else:
            p.parseArrPat(tmpId, bindings, tk, pbLet)
            p.expectPunct("]")
          p.expectPunct(")")
          if not p.atPunct("{"):
            raise err(p.peek(), "expected '{' after 'catch'")
          # Pattern-default arrow hoists belong to the bindings (they
          # run before the catch body); keep the body parse from
          # draining them into its first statement.
          let saveHoists = p.hoists
          p.hoists = @[]
          catchBody = p.parseBlock()
          p.hoists = saveHoists
          var newBody = ast.newTree(nkBlock)
          for h in p.flushHoists(): newBody.add(h)
          newBody.add(patNilGuard(tmpId, tk))
          if not isObj:
            newBody.add(patArrGuard(tmpId, tk))
          for b in bindings: newBody.add(b)
          for s in catchBody: newBody.add(s)
          catchBody = newBody
        else:
          let pt = p.next()
          if pt.kind != tkIdent:
            raise err(pt, "expected identifier in catch parameter")
          param = ast.newIdent(pt.s, pt.ln, pt.col)
          p.expectPunct(")")
      if catchBody.kind == nkEmpty:
        if not p.atPunct("{"):
          raise err(p.peek(), "expected '{' after 'catch'")
        catchBody = p.parseBlock()
    if p.peek().kind == tkFinally:
      discard p.next()
      if not p.atPunct("{"):
        raise err(p.peek(), "expected '{' after 'finally'")
      finBody = p.parseBlock()
    if catchBody.kind == nkEmpty and finBody.kind == nkEmpty:
      raise err(p.peek(), "'try' without 'catch' or 'finally' is not " &
        "supported in the Carne engine")
    let node = ast.newTree(nkTry, body, param, catchBody, finBody)
    node.ln = tk.ln
    node.col = tk.col
    # Deferred when nested: the outermost enclosing `try` wraps the
    # whole subtree at its own completion, ordering nested cleanups
    # innermost-first (an early per-level pass would reverse them).
    dec p.tryDefer
    if p.tryDefer > 0:
      return node
    return p.wrapExits(node, @[], 0)
  of tkCatch, tkFinally:
    let kt = p.next()
    raise err(kt, "'" & kt.s & "' without 'try' is not supported in " &
      "the Carne engine")
  of tkDebugger:
    discard p.next()
    p.optSemi()
    return ast.newTree(nkDiscard, ast.newEmpty())
  of tkCase, tkDefault,
      tkExtends, tkImport, tkExport, tkWith:
    let kt = p.next()
    if t.kind in {tkCase, tkDefault}:
      raise err(kt, "'" & kt.s & "' outside switch in the Carne engine")
    raise err(kt, unsupportedMsg("'" & kt.s & "'"))
  else:
    let pa = p.tryParsePatAssign()
    if pa != nil:
      p.optSemi()
      return pa
    let e = p.parseCommaExpr()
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

proc wrapTopLevelAsync(p: var Parser, nodes: seq[Node]): seq[Node] =
  ## Entry-script top-level await: wrap the program in an async
  ## function and call it (the JSC runtime's async-IIFE wrap,
  ## modelled here so module globals and CommonJS scoping stay as
  ## parsed). A trailing expression statement becomes the wrapper's
  ## return, preserving the completion value.
  let body = ast.newTree(nkBlock)
  for n in nodes:
    body.add(n)
  if body.len > 0:
    let last = body[^1]
    # A trailing `if` statement without `else` completes undefined in
    # JS; promoting it to a return would leak the condition's last
    # temp (e.g. the awaited value) as the completion.
    if last.kind in {nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString,
        nkIdent, nkVarTy, nkPrefix, nkPostfix, nkInfix, nkDot,
        nkBracket, nkIndex, nkCall, nkIf, nkAssign, nkDynOp, nkPatOp,
        nkTuple, nkArray, nkObjectStorage, nkObjDefineAccessor, nkAwait, nkJsNew,
        nkJsCallInd, nkJsCallIndOwn} and
        not (last.kind == nkIf and last.len < 3):
      body.children[^1] = ast.newTree(nkReturn, last)
  let gname = p.freshTmp("tla")
  let formal = ast.newTree(nkFormalParams, ast.newIdent("any"))
  let coro = ast.newTree(nkCoroutine, gname, ast.newEmpty(), formal,
    body)
  let call = ast.newTree(nkCall,
    ast.newIdent(gname.ident, gname.ln, gname.col))
  @[coro, ast.newTree(nkReturn, call)]

proc parseJsToVanCode*(code: string, sourcePath = "script.js",
    allowTLA: bool = false): Ast =
  ## Parse JS subset into a VanCode `Ast`. Raises `JsParseError`.
  ## With `allowTLA` (entry scripts only), top-level await parses and
  ## the program is wrapped in an async function when used.
  var srcText = code
  if srcText.startsWith("\xEF\xBB\xBF"):
    srcText = srcText[3 ..< srcText.len]
  if srcText.len >= 2 and srcText[0] == '#' and srcText[1] == '!':
    # Hashbang line: drop through the newline (kept, so line numbers
    # after it stay 1-based against the original source).
    let nl = srcText.find('\n')
    srcText = if nl >= 0: srcText[nl ..< srcText.len] else: ""
  var p = Parser(src: srcText, pos: 0, ln: 1, col: 1,
    allowTopAwait: allowTLA, regexAllowed: true)
  try:
    var nodes = p.parseProgram()
    if p.hasTopAwait:
      nodes = p.wrapTopLevelAsync(nodes)
    result = Ast(sourcePath: sourcePath, nodes: nodes)
  except ref JsParseError as e:
    raise e
  except CatchableError as e:
    raise (ref JsParseError)(msg: e.msg, ln: p.ln, col: p.col)
