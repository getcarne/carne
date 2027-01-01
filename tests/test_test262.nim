# Test262 subset wired into the regular suite.
#
# The full tc39/test262 suite is cloned into `tests/test262/`
# (gitignored; CI clones it in test.yml's pre-test step). Running
# the whole corpus in CI is impractical and the engine does not
# pass it yet, so this suite pins a curated list of known-passing
# tests (harvested with `test262_runner --pass-list`) as regression
# anchors: every entry must keep passing, and the runner's own
# classification (expected failures, denied features, harness
# assembly) is sanity-checked so the list cannot go vacuous.
#
# To harvest/extend the list:
#   clue build tests/test262_runner.nim
#   ./test262_runner --mode run --pass-list <dirs...>
# Full sweeps: `./test262_runner --mode parse <prefix>` for parser
# gaps, `--isolated` for hang/crash-proof runtime sweeps.

import std/[os, unittest]

import ./test262_runner

let inCi = getEnv("GITHUB_ACTIONS") == "true"
  ## CI clones the corpus in test.yml's pre-test step; a missing
  ## clone there is a wiring failure, not a skip.

const knownPassing = [
  "test/language/expressions/modulus/S11.5.3_A2.4_T1.js",
  "test/language/expressions/modulus/S11.5.3_A2.4_T2.js",
  "test/language/expressions/modulus/S11.5.3_A2.4_T4.js",
  "test/language/expressions/modulus/S11.5.3_A3_T1.4.js",
  "test/language/expressions/modulus/S11.5.3_A3_T1.5.js",
  "test/language/expressions/modulus/S11.5.3_A3_T2.4.js",
  "test/language/expressions/modulus/S11.5.3_A3_T2.6.js",
  "test/language/expressions/modulus/S11.5.3_A3_T2.8.js",
  "test/language/expressions/modulus/S11.5.3_A4_T1.1.js",
  "test/language/expressions/modulus/S11.5.3_A4_T1.2.js",
  "test/language/expressions/modulus/S11.5.3_A4_T3.js",
  "test/language/expressions/modulus/S11.5.3_A4_T4.js",
  "test/language/expressions/modulus/S11.5.3_A4_T7.js",
  "test/language/expressions/modulus/line-terminator.js",
  "test/language/expressions/modulus/S11.5.3_A2.1_T1.js",
  "test/language/expressions/modulus/S11.5.3_A2.3_T1.js",
  "test/language/expressions/modulus/S11.5.3_A3_T1.2.js",
  "test/language/expressions/modulus/S11.5.3_A3_T1.3.js",
  "test/language/expressions/modulus/S11.5.3_A3_T2.1.js",
  "test/language/expressions/modulus/S11.5.3_A3_T2.2.js",
  "test/language/expressions/modulus/S11.5.3_A3_T2.3.js",
  "test/language/expressions/modulus/S11.5.3_A3_T2.5.js",
  "test/language/expressions/modulus/S11.5.3_A3_T2.7.js",
  "test/language/expressions/modulus/S11.5.3_A3_T2.9.js",
  "test/language/expressions/modulus/bigint-and-number.js",
  "test/language/expressions/modulus/bigint-arithmetic.js",
  "test/language/expressions/modulus/bigint-errors.js",
  "test/language/expressions/modulus/bigint-modulo-zero.js",
  "test/language/expressions/modulus/bigint-toprimitive.js",
  "test/language/literals/numeric/S7.8.3_A1.1_T1.js",
  "test/language/literals/numeric/S7.8.3_A1.1_T2.js",
  "test/language/literals/numeric/S7.8.3_A1.2_T1.js",
  "test/language/literals/numeric/S7.8.3_A1.2_T2.js",
  "test/language/literals/numeric/S7.8.3_A1.2_T3.js",
  "test/language/literals/numeric/S7.8.3_A1.2_T4.js",
  "test/language/literals/numeric/S7.8.3_A1.2_T5.js",
  "test/language/literals/numeric/S7.8.3_A1.2_T6.js",
  "test/language/literals/numeric/S7.8.3_A1.2_T7.js",
  "test/language/literals/numeric/S7.8.3_A1.2_T8.js",
  "test/language/literals/numeric/S7.8.3_A2.1_T1.js",
  "test/language/literals/numeric/S7.8.3_A2.1_T2.js",
  "test/language/literals/numeric/S7.8.3_A2.1_T3.js",
  "test/language/literals/numeric/S7.8.3_A2.2_T1.js",
  "test/language/literals/numeric/S7.8.3_A2.2_T2.js",
  "test/language/literals/numeric/S7.8.3_A2.2_T3.js",
  "test/language/literals/numeric/S7.8.3_A2.2_T4.js",
  "test/language/literals/numeric/S7.8.3_A2.2_T5.js",
  "test/language/literals/numeric/S7.8.3_A2.2_T6.js",
  "test/language/literals/numeric/S7.8.3_A2.2_T7.js",
  "test/language/literals/numeric/S7.8.3_A2.2_T8.js",
  "test/language/literals/numeric/S7.8.3_A3.1_T1.js",
  "test/language/literals/numeric/S7.8.3_A3.1_T2.js",
  "test/language/literals/numeric/S7.8.3_A3.2_T1.js",
  "test/language/literals/numeric/S7.8.3_A3.2_T2.js",
  "test/language/literals/numeric/S7.8.3_A3.2_T3.js",
  "test/language/literals/numeric/S7.8.3_A3.3_T1.js",
  "test/language/literals/numeric/S7.8.3_A3.3_T2.js",
  "test/language/literals/numeric/S7.8.3_A3.3_T3.js",
  "test/language/literals/numeric/S7.8.3_A3.3_T4.js",
  "test/language/literals/numeric/S7.8.3_A3.3_T5.js",
  "test/language/literals/numeric/S7.8.3_A3.3_T6.js",
  "test/language/literals/numeric/S7.8.3_A3.3_T7.js",
  "test/language/literals/numeric/S7.8.3_A3.3_T8.js",
  "test/language/literals/numeric/S7.8.3_A3.4_T1.js",
  "test/language/literals/numeric/S7.8.3_A3.4_T2.js",
  "test/language/literals/numeric/S7.8.3_A3.4_T3.js",
  "test/language/literals/numeric/S7.8.3_A3.4_T4.js",
  "test/language/literals/numeric/S7.8.3_A3.4_T5.js",
  "test/language/literals/numeric/S7.8.3_A3.4_T6.js",
  "test/language/literals/numeric/S7.8.3_A3.4_T7.js",
  "test/language/literals/numeric/S7.8.3_A3.4_T8.js",
  "test/language/literals/numeric/S7.8.3_A4.2_T1.js",
  "test/language/literals/numeric/S7.8.3_A4.2_T2.js",
  "test/language/literals/numeric/S7.8.3_A4.2_T3.js",
  "test/language/literals/numeric/S7.8.3_A4.2_T4.js",
  "test/language/literals/numeric/S7.8.3_A4.2_T5.js",
  "test/language/literals/numeric/S7.8.3_A4.2_T6.js",
  "test/language/literals/numeric/S7.8.3_A4.2_T7.js",
  "test/language/literals/numeric/S7.8.3_A4.2_T8.js",
  "test/language/literals/numeric/S7.8.3_A5.1_T1.js",
  "test/language/literals/numeric/S7.8.3_A5.1_T2.js",
  "test/language/literals/numeric/S7.8.3_A5.1_T3.js",
  "test/language/literals/numeric/S7.8.3_A5.1_T4.js",
  "test/language/literals/numeric/S7.8.3_A5.1_T5.js",
  "test/language/literals/numeric/S7.8.3_A5.1_T6.js",
  "test/language/literals/numeric/S7.8.3_A5.1_T7.js",
  "test/language/literals/numeric/S7.8.3_A5.1_T8.js",
  "test/language/literals/numeric/S7.8.3_A6.1_T1.js",
  "test/language/literals/numeric/S7.8.3_A6.1_T2.js",
  "test/language/literals/numeric/S7.8.3_A6.2_T1.js",
  "test/language/literals/numeric/S7.8.3_A6.2_T2.js",
  "test/language/literals/numeric/binary-invalid-digit.js",
  "test/language/literals/numeric/binary-invalid-truncated.js",
  "test/language/literals/numeric/binary.js",
  "test/language/literals/numeric/legacy-octal-integer.js",
  "test/language/literals/numeric/non-octal-decimal-integer.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-bil-bd-nsl-bd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-bil-bd-nsl-bds.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-bil-bds-nsl-bd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-bil-bds-nsl-bds.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dd-dot-dd-ep-sign-minus-dd-nsl-dd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dd-dot-dd-ep-sign-minus-dds-nsl-dd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dd-dot-dd-ep-sign-plus-dd-nsl-dd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dd-dot-dd-ep-sign-plus-dds-nsl-dd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dd-nsl-dd-one-of.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dds-dot-dd-nsl-dd-ep-dd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dds-nsl-dd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dot-dd-nsl-dd-ep.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dot-dd-nsl-dds-ep.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dot-dds-nsl-dd-ep.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dot-dds-nsl-dds-ep.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dot-nsl-ep-err.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-dot-nsl-err.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-hil-hd-nsl-hd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-hil-hd-nsl-hds.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-hil-hds-nsl-hd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-hil-hds-nsl-hds.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-hil-od-nsl-od-one-of.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-nzd-nsl-dd-one-of.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-nzd-nsl-dd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-nzd-nsl-dds.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-oil-od-nsl-od-one-of.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-oil-od-nsl-od.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-oil-od-nsl-ods.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-oil-ods-nsl-od.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-oil-ods-nsl-ods.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-sign-minus-dds-nsl-dd.js",
  "test/language/literals/numeric/numeric-separators/numeric-separator-literal-sign-plus-dds-nsl-dd.js",
  "test/language/literals/numeric/octal-invalid-digit.js",
  "test/language/literals/numeric/octal-invalid-truncated.js",
  "test/language/literals/numeric/octal.js",
  "test/language/expressions/array/spread-err-sngl-err-itr-value.js",
  "test/language/expressions/array/spread-err-mult-err-itr-value.js",
  "test/language/expressions/array/spread-err-sngl-err-itr-step.js",
  "test/language/expressions/array/spread-err-mult-err-itr-step.js",
  "test/language/expressions/call/spread-err-sngl-err-itr-value.js",
  "test/language/expressions/arrow-function/dstr/ary-ptrn-elem-id-iter-val-err.js",
  "test/language/expressions/arrow-function/dstr/ary-ptrn-rest-id-iter-val-err.js",
  "test/language/expressions/function/dstr/ary-ptrn-elem-id-iter-val-err.js",
  "test/language/statements/const/dstr/ary-ptrn-elem-id-iter-val-err.js",
  "test/language/statements/for-of/dstr/let-ary-ptrn-elem-id-iter-val-err.js",
  "test/language/expressions/arrow-function/dstr/ary-init-iter-close.js",
  "test/language/expressions/generators/dstr/ary-init-iter-close.js",
  "test/language/expressions/class/dstr/meth-ary-init-iter-close.js",
  "test/language/expressions/assignment/dstr/array-empty-iter-close-err.js",
  "test/language/expressions/class/accessor-name-inst/literal-numeric-exponent.js",
  "test/language/expressions/class/accessor-name-inst/literal-numeric-leading-decimal.js",
  "test/language/expressions/class/accessor-name-inst/literal-numeric-non-canonical.js",
  "test/language/expressions/class/accessor-name-static/literal-numeric-exponent.js",
  "test/language/expressions/class/accessor-name-inst-computed-in.js",
  "test/language/expressions/class/accessor-name-inst/computed-err-evaluation.js",
  "test/language/statements/for-of/break-label-from-catch.js",
  "test/language/statements/for-of/continue-label-from-catch.js",
  "test/language/statements/for-of/continue-label-from-finally.js",
  "test/language/identifiers/part-unicode-5.2.0-class.js",
  "test/language/identifiers/part-unicode-6.0.0-class.js",
  "test/language/rest-parameters/array-pattern.js",
  "test/language/rest-parameters/object-pattern.js",
  "test/language/statements/for-of/iterator-close-via-break.js",
  "test/language/statements/for-of/iterator-close-via-return.js",
  "test/language/statements/for-of/iterator-close-non-object.js",
]

suite "test262":
  test "frontmatter parsing":
    let flow = parseMeta("""
      /*---
      flags: [onlyStrict]
      includes: [propertyHelper.js]
      features: [BigInt, generators]
      negative:
        phase: parse
        type: SyntaxError
      ---*/
      code();
      """)
    check flow.flags == @["onlyStrict"]
    check flow.includes == @["propertyHelper.js"]
    check flow.features == @["BigInt", "generators"]
    check flow.negativePhase == "parse"
    check flow.negativeType == "SyntaxError"

    let blkMeta = parseMeta("""
      /*---
      features:
        - async-iteration
        - generators
      flags:
        - noStrict
      ---*/
      code();
      """)
    check blkMeta.features == @["async-iteration", "generators"]
    check blkMeta.flags == @["noStrict"]
    check blkMeta.negativePhase.len == 0

  test "suite cloned (missing locally is a warning, CI clones it)":
    let root = defaultRoot()
    if dirExists(root / "test" / "language"):
      check fileExists(root / "harness" / "assert.js")
      check fileExists(root / "harness" / "sta.js")
      check collectTests(root, @["test/language/literals/numeric"]).len > 100
    else:
      echo "WARNING: test262 not cloned into tests/test262; skipping ",
        "corpus checks. Clone: git clone --depth 1 ",
        "--filter=blob:none --sparse https://github.com/tc39/test262.git ",
        "tests/test262 && git -C tests/test262 sparse-checkout set ",
        "test/language harness"
      check (not inCi)

  test "curated known-passing tests still pass":
    let root = defaultRoot()
    if dirExists(root / "test" / "language"):
      check knownPassing.len == 161
      var failures: seq[string] = @[]
      for rel in knownPassing:
        let r = runOne(root, rel, "run", @[])
        if r.verdict != "pass":
          failures.add(rel & " [" & r.verdict & "/" & r.category & "] " &
            r.msg)
      for f in failures:
        echo "REGRESSED: ", f
      check failures.len == 0
    else:
      echo "WARNING: test262 not cloned; skipping curated corpus"
      check (not inCi)

  test "runner classification is not vacuous":
    let root = defaultRoot()
    if dirExists(root / "test" / "language"):
      # Deterministic classifications (not tied to engine gaps,
      # which move as fixes land): missing file, and a synthetic
      # throwing test written into the (gitignored) clone.
      let miss = runOne(root,
        "test/language/zz-no-such-file.js", "run", @[])
      check miss.verdict == "fail"
      check miss.category == "missing-file"
      let tmpRel = "test/language/zz-t262-classify-tmp.js"
      writeFile(root / tmpRel, "throw new Error('classify');\n")
      let bad = runOne(root, tmpRel, "run", @[])
      removeFile(root / tmpRel)
      check bad.verdict == "fail"
      check bad.category == "runtime-error"
      # Async protocol: $DONE() completion passes, $DONE(error)
      # fails as runtime-error, never calling $DONE fails as
      # async-not-completed (synthetic files, cleaned up).
      let asyncHead = "/*---\nflags: [async]\n---*/\n"
      writeFile(root / tmpRel, asyncHead &
        "Promise.resolve().then(function () { $DONE(); });\n")
      let aOk = runOne(root, tmpRel, "run", @[])
      check aOk.verdict == "pass"
      writeFile(root / tmpRel, asyncHead &
        "Promise.resolve().then(function () { $DONE(new Error('boom')); });\n")
      let aBad = runOne(root, tmpRel, "run", @[])
      removeFile(root / tmpRel)
      check aBad.verdict == "fail"
      check aBad.category == "runtime-error"
      writeFile(root / tmpRel, asyncHead &
        "Promise.resolve().then(function () {});\n")
      let aNever = runOne(root, tmpRel, "run", @[])
      removeFile(root / tmpRel)
      check aNever.verdict == "fail"
      check aNever.category == "async-not-completed"
      # Denied features skip without executing (this file segfaults
      # the engine in-process when actually run).
      let tco = runOne(root,
        "test/language/expressions/call/tco-call-args.js", "run",
        @["tail-call-optimization"])
      check tco.verdict == "skip"
      check tco.category == "skip-feature:tail-call-optimization"
      # Module-flag tests skip by design on a CommonJS-first engine.
      let files = collectTests(root, @["test/language/import"])
      check files.len > 0
      let modRes = runOne(root, files[0], "run", @[])
      check modRes.verdict == "skip"
      check modRes.category == "skip-module"
    else:
      echo "WARNING: test262 not cloned; skipping classification checks"
      check (not inCi)
