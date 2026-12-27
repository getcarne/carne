# Tests for the vendored bigints package (Carne vendor copy).
import std/[math, options, strutils, tables, unittest]

import bigints

proc bi(s: string): BigInt = initBigInt(s)

proc fromLimbs(limbs: seq[uint32], neg = false): BigInt =
  initBigInt(limbs, neg)

# Small deterministic PRNG for limb patterns.
var rngState = 0x12345678'u32
proc rnd(): uint32 =
  rngState = rngState * 1664525'u32 + 1013904223'u32
  rngState xor (rngState shr 13)

proc randBigInt(maxLimbs: int): BigInt =
  let n = 1 + int(rnd() mod uint32(maxLimbs))
  var limbs = newSeq[uint32](n)
  for i in 0 ..< n:
    limbs[i] = rnd()
  if limbs[^1] == 0'u32:
    limbs[^1] = 0x8000_0000'u32
  result = initBigInt(limbs)
  if (rnd() and 1'u32) == 1'u32:
    result = -result

test "canonical zero and signs":
  check sign(zeroBigInt) == 0
  check sign(-zeroBigInt) == 0
  check (-zeroBigInt) == zeroBigInt
  check $bi("-0") == "0"
  check sign(bi("-0")) == 0
  check isNegative(-5.initBigInt)
  check not isNegative(zeroBigInt)
  check isEven(4.initBigInt)
  check isOdd(-7.initBigInt)
  check bitLength(zeroBigInt) == 0
  check bitLength(255.initBigInt) == 8
  check bitLength(-256.initBigInt) == 9

test "negative shift saturation":
  check (bi("-8") shr 100) == bi("-1")
  check (bi("-1") shr 1) == bi("-1")
  check (bi("-8") shr 3) == bi("-1")
  check (bi("-9") shr 1) == bi("-5")
  check (bi("8") shr 100) == zeroBigInt
  check (zeroBigInt shl 40) == zeroBigInt
  check sign(zeroBigInt shl 40) == 0
  check (bi("-8") shl 2) == bi("-32")

test "in-place operators keep aliasing correct":
  var a = 21.initBigInt
  a += a
  check a == 42.initBigInt
  a -= a
  check a == zeroBigInt
  var b = 12.initBigInt
  b *= b
  check b == 144.initBigInt
  var c = 10.initBigInt
  c += 5.initBigInt
  c -= 3.initBigInt
  c *= 4.initBigInt
  check c == 48.initBigInt

test "mixed machine-integer operators":
  check (5.initBigInt + 2'i64) == 7.initBigInt
  check (2'i64 + 5.initBigInt) == 7.initBigInt
  check (5.initBigInt - 9'i64) == (-4).initBigInt
  check (9'i64 - 5.initBigInt) == 4.initBigInt
  check (6.initBigInt * (-3'i64)) == (-18).initBigInt
  check (5.initBigInt < 6'i64)
  check (6'i64 > 5.initBigInt)
  check (5.initBigInt == 5'i64)
  check cmpInt64(bi("-100"), 3'i64) < 0
  check mulSmall(bi("-123456789"), 1000'u32) == bi("-123456789000")

test "floor and truncating division identities":
  let pairs = [
    (bi("17"), bi("5")), (bi("-17"), bi("5")),
    (bi("17"), bi("-5")), (bi("-17"), bi("-5")),
    (bi("1000000000000000000000000000000"), bi("999999937")),
    (bi("-1000000000000000000000000000000"), bi("999999937")),
    (bi("1000000000000000000000000000000"), bi("-999999937")),
  ]
  for (a, b) in pairs:
    let (fq, fr) = divmod(a, b)
    check fq * b + fr == a
    check fr == zeroBigInt or sign(fr) == sign(b)
    check abs(fr) < abs(b)
    let (tq, tr) = divmodTrunc(a, b)
    check tq * b + tr == a
    check tr == zeroBigInt or sign(tr) == sign(a)
    check abs(tr) < abs(b)
    check divTrunc(a, b) == tq
    check rem(a, b) == tr

test "division on crafted limb patterns":
  let cases = [
    (fromLimbs(@[0xFFFF_FFFF'u32, 0xFFFF_FFFF'u32, 0x8000_0000'u32]),
     fromLimbs(@[0xFFFF_FFFF'u32, 0x8000_0000'u32])),
    (fromLimbs(@[0'u32, 0'u32, 0x8000_0000'u32], true),
     fromLimbs(@[0xFFFF_FFFF'u32, 0xFFFF_FFFF'u32])),
    (fromLimbs(@[1'u32, 0'u32, 0xFFFF_FFFF'u32]),
     fromLimbs(@[0xFFFF_FFFF'u32, 0x8000_0001'u32], true)),
    (fromLimbs(@[0xFFFF_FFFF'u32, 1'u32]),
     fromLimbs(@[0x8000_0000'u32, 0x8000_0000'u32])),
  ]
  for (a, b) in cases:
    for (x, y) in [(a, b), (-a, b), (a, -b), (-a, -b)]:
      let (fq, fr) = divmod(x, y)
      check fq * y + fr == x
      check fr == zeroBigInt or sign(fr) == sign(y)
      check abs(fr) < abs(y)
      let (tq, tr) = divmodTrunc(x, y)
      check tq * y + tr == x
      check tr == zeroBigInt or sign(tr) == sign(x)
      check abs(tr) < abs(y)

test "division random identities":
  for _ in 0 ..< 300:
    let a = randBigInt(6)
    var b = randBigInt(4)
    if b.isZero:
      b = 7.initBigInt
    let (fq, fr) = divmod(a, b)
    check fq * b + fr == a
    check fr == zeroBigInt or sign(fr) == sign(b)
    check abs(fr) < abs(b)
    let (tq, tr) = divmodTrunc(a, b)
    check tq * b + tr == a
    check tr == zeroBigInt or sign(tr) == sign(a)
    check abs(tr) < abs(b)

test "divModSmall":
  let (q1, r1) = divModSmall(bi("-17"), 5'u32)
  check q1 == bi("-3") and r1 == 2'u32
  let (q2, r2) = divModSmall(bi("17"), 5'u32)
  check q2 == bi("3") and r2 == 2'u32
  let big = bi("1000000000000000000000000000000")
  let (q3, r3) = divModSmall(big, 10'u32)
  check q3 * 10.initBigInt + int64(r3).initBigInt == big

test "checked parsing and decimal fast path":
  check tryInitBigInt("12345678901234567890") == some(bi("12345678901234567890"))
  check tryInitBigInt("18446744073709551615") == some(bi("18446744073709551615"))
  check tryInitBigInt("18446744073709551616").isSome
  check $tryInitBigInt("18446744073709551616").get == "18446744073709551616"
  check tryInitBigInt("12a3").isNone
  check tryInitBigInt("").isNone
  check tryInitBigInt("_1").isNone
  check tryInitBigInt("1_").isNone
  check tryInitBigInt("-0") == some(zeroBigInt)
  check $bi("000123") == "123"
  check $bi("-9223372036854775808") == "-9223372036854775808"

test "float conversion":
  check toFloat(zeroBigInt) == 0.0
  check toFloat(1.initBigInt) == 1.0
  check toFloat((-1).initBigInt) == -1.0
  check toFloat(bi("9007199254740993")) == 9007199254740992.0
  check toFloat(bi("9007199254740995")) == 9007199254740996.0
  check toFloat(bi("-9007199254740993")) == -9007199254740992.0
  check toFloat(pow(2.initBigInt, 64)) == pow(2.0, 64.0)
  check toFloat(bi("1" & repeat("0", 400))) == Inf
  check toFloat(bi("-1" & repeat("0", 400))) == -Inf
  check toFloat(bi("123456789")) == 123456789.0

test "hash consistency and table use":
  check hash(bi("-0")) == hash(zeroBigInt)
  check hash(bi("12345")) == hash(bi("12345"))
  check hash(fromLimbs(@[5'u32], true)) == hash(bi("-5"))
  var t = initTable[BigInt, string]()
  t[bi("42")] = "x"
  check t.getOrDefault(bi("42"), "") == "x"
  check t.hasKey(fromLimbs(@[42'u32]))

test "limbs and bytes roundtrip":
  for s in ["0", "1", "-1", "123456789012345678901234567890",
      "-987654321987654321"]:
    let v = bi(s)
    check fromBytesLE(v.toBytesLE, v.isNegative) == v
  check toBytesLE(zeroBigInt).len == 0
  check fromBytesLE(newSeq[byte](0)) == zeroBigInt
  check toLimbs(bi("4294967297")) == @[1'u32, 1'u32]

test "pow and gcd still behave":
  check pow(2.initBigInt, 10) == 1024.initBigInt
  check pow((-3).initBigInt, 3) == (-27).initBigInt
  check pow(5.initBigInt, 0) == oneBigInt
  check gcd(bi("-54"), bi("24")) == 6.initBigInt
  check invmod(3.initBigInt, 7.initBigInt) == 5.initBigInt
