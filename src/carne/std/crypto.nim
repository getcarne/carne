# Native std/crypto provider for the vancode JS engine.
#
# Hashing, AEAD sealing, signatures, passwords, X25519, AES-GCM,
# ECDSA and RSA. Member bodies mirror `src/carne/std/crypto.nim`
# (the JSC version) through the native bridge; the eight groups are
# assembled as setup wrapper lines over the internal host procs.
#
#   const crypto = require("std/crypto");
#   crypto.hash.sha256hex("abc")     -> hex digest (lowercase)
#   crypto.aead.seal(text, keyHex)   -> {nonce, mac, cipher} (hex)
#   crypto.aead.open(env, keyHex)    -> text (throws on MAC failure)
#   crypto.sign.keypair()            -> {publicKey, secretKey} hex
#   crypto.sign.sign(secretHex, msg) -> sigHex (ed25519)
#   crypto.sign.verify(pubHex, msg, sigHex) -> bool
#   crypto.password.hash(pw)         -> "hex(salt):hex(hash)" (argon2id)
#   crypto.password.verify(pw, stored) -> bool
#   crypto.x25519.keypair([secretHex]) -> {secret, public} hex
#   crypto.x25519.sharedKey(mySecretHex, theirPublicHex[, infoHex]) -> hex
#   crypto.aes.seal(text, keyHex[, nonceHex[, adHex]]) -> {nonce, tag, cipher}
#   crypto.aes.open({nonce, tag, cipher}, keyHex[, adHex]) -> text
#   crypto.ecdsa.keypair(curve)      -> {privateKey, x, y, curve}
#   crypto.ecdsa.sign(privHex, text, curve) -> sigHex (R||S)
#   crypto.ecdsa.verify(xHex, yHex, text, sigHex, curve) -> bool
#   crypto.ecdsa.sharedKey(privHex, xHex, yHex, curve[, infoHex]) -> hex
#   crypto.rsa.keypair([bits])       -> {privateKey, publicKey}
#   crypto.rsa.sign(privObj, text, hash[, padding]) -> sigHex
#   crypto.rsa.verify(pubObj, text, sigHex, hash[, padding]) -> bool
#   crypto.rsa.encrypt(pubObj, text, hash) -> cipherHex (OAEP)
#   crypto.rsa.decrypt(privObj, cipherHex, hash) -> text
#
# All binary values cross the boundary as lowercase hex strings.
# Hash `data` params accept a string, a Uint8Array, or a plain
# byte-number array. `open`/`decrypt` throw
# on failure; `verify` returns false on mismatch instead.

import std/[math, strutils, tables]

import pkg/nimcypher/[hash, encrypt, sign, password, utils, aes, ecdsa, rsa]
import pkg/nimcypher/algos/bigint_ext

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

const hexDigitsLower = "0123456789abcdef"

proc hexOut(data: openArray[byte]): string =
  ## Lowercase hex, single alloc. (nimcypher's toHex is uppercase and
  ## allocates per byte, plus toLowerAscii would copy again.)
  result = newString(data.len * 2)
  for i, b in data:
    result[2 * i] = hexDigitsLower[b shr 4]
    result[2 * i + 1] = hexDigitsLower[b and 0xF]

proc parseBytes(s, field: string): seq[byte] =
  ## Variable-length hex -> bytes. Raises ValueError with context.
  ## Callers prefix the function name.
  if s.len == 0 or s.len mod 2 != 0:
    raise newException(ValueError, field & " must be non-empty even-length hex")
  result = newSeq[byte](s.len div 2)
  try:
    for i in 0 ..< result.len:
      result[i] = byte(parseHexInt(s[i * 2 .. i * 2 + 1]))
  except ValueError:
    raise newException(ValueError, field & " is not valid hex")

proc parseKey32(s: string): Key32 =
  if s.len != 64:
    raise newException(ValueError, "key must be 64 hex chars (32 bytes)")
  try:
    fromHex[32, uint8](s)
  except ValueError:
    raise newException(ValueError, "key is not valid hex")

proc cryptoErr(rt: Runtime, docBlock, name, detail: string): Value =
  ## Domain-error throw with the JSDoc block first (CLI info).
  ## Raises HostThrow; bodies `return cryptoErr(...)`.
  var msg = ""
  if docBlock.len > 0:
    msg = docBlock & "\n"
  msg &= name & ": " & detail
  let e = new(HostThrow)
  e.value = makeError(rt, "Error", msg)
  raise e

proc bytesParam(rt: Runtime, v: Value, fname, pname: string): string =
  ## Hash `data` arg: string bytes or a byte-number array.
  ## Raises ValueError with the detail (bodies add the name prefix).
  if isStringValue(v):
    return asString(rt, v)
  if isBytesValue(v) or isArrayBufferValue(v):
    let (ok, s) = valueBytes(rt, v)
    if ok:
      return s
  if isArrayValue(v):
    var data = newString(arrayLength(v))
    for i in 0 ..< arrayLength(v):
      let item = arrayGet(v, i)
      if isInt32(item) or isDouble(item):
        data[i] = char(uint8(int64(toNumberValue(item)) and 0xFF))
      else:
        raise newException(ValueError,
          "expected string or byte array for '" & pname & "', got " &
          valueTypeName(rt, item))
    return data
  raise newException(ValueError,
    "expected string or byte array for '" & pname & "', got " &
    valueTypeName(rt, v))

proc envFieldStr(env: HostValue, field: string): string =
  ## String field of an envelope object. Raises ValueError.
  if env.kind != hvObject:
    raise newException(ValueError, "envelope must be an object")
  if field notin env.objVal:
    raise newException(ValueError,
      "envelope." & field & " missing")
  let f = env.objVal[field]
  if f.kind != hvString:
    raise newException(ValueError, "envelope needs hex \"" & field & "\"")
  f.strVal

proc parseAesKey(s: string): seq[byte] =
  ## 16/24/32-byte key from hex. Raises ValueError.
  if s.len notin [32, 48, 64]:
    raise newException(ValueError,
      "key must be 32, 48 or 64 hex chars (16, 24 or 32 bytes)")
  parseBytes(s, "key")

proc parseGcmNonce(s: string): array[12, uint8] =
  if s.len != 24:
    raise newException(ValueError,
      "nonce must be 24 hex chars (12 bytes)")
  try:
    fromHex[12, uint8](s)
  except ValueError:
    raise newException(ValueError, "nonce is not valid hex")

proc parseGcmTag(s: string): array[16, uint8] =
  if s.len != 32:
    raise newException(ValueError,
      "tag must be 32 hex chars (16 bytes)")
  try:
    fromHex[16, uint8](s)
  except ValueError:
    raise newException(ValueError, "tag is not valid hex")

proc parseCurve(s: string): EcCurve =
  case s
  of "P-256": P256
  of "P-384": P384
  of "P-521": P521
  of "secp256k1": Secp256k1
  else:
    raise newException(ValueError,
      "curve must be one of P-256, P-384, P-521, secp256k1")

proc coordLenFor(c: EcCurve): int =
  case c
  of P256: 32
  of P384: 48
  of P521: 66
  of Secp256k1: 32

proc bigFromHex(s, field: string): auto =
  ## Hex -> BigInt. Raises ValueError.
  if s.len == 0 or s.len mod 2 != 0:
    raise newException(ValueError,
      field & " must be non-empty even-length hex")
  parseBytes(s, field).fromBytesBE()

proc bigToHexFixed(x: auto; width: int): string =
  hexOut(x.toBytesBE(width))

proc parseRsaHash(s: string): RsaHash =
  case s
  of "SHA-256": rhSha256
  of "SHA-384": rhSha384
  of "SHA-512": rhSha512
  of "SHA-1": rhSha1
  else:
    raise newException(ValueError,
      "hash must be one of SHA-256, SHA-384, SHA-512, SHA-1 " &
      "(SHA-1 is OAEP-only)")

proc bigToHexTrimmed(x: auto): string =
  let b = x.toBytesBETrimmed()
  if b.len == 0:
    return "00"
  hexOut(b)

proc rsaStrField(obj: HostValue, key, what: string): string =
  if obj.kind != hvObject:
    raise newException(ValueError, what & " must be an object")
  if key notin obj.objVal:
    raise newException(ValueError, what & "." & key & " missing")
  let f = obj.objVal[key]
  if f.kind != hvString:
    raise newException(ValueError, what & "." & key & " must be hex")
  f.strVal

proc rsaIntField(obj: HostValue, key, what: string): int =
  if obj.kind != hvObject:
    raise newException(ValueError, what & " must be an object")
  if key notin obj.objVal:
    raise newException(ValueError, what & "." & key & " missing")
  let f = obj.objVal[key]
  case f.kind
  of hvInt:
    int(f.intVal)
  of hvFloat:
    if f.floatVal == trunc(f.floatVal):
      int(f.floatVal)
    else:
      raise newException(ValueError,
        what & "." & key & " must be an integer")
  else:
    raise newException(ValueError, what & "." & key & " must be an integer")

proc readRsaPriv(obj: HostValue): RsaPrivateKey =
  let what = "privateKey"
  let n = bigFromHex(rsaStrField(obj, "n", what), what & ".n")
  let e = bigFromHex(rsaStrField(obj, "e", what), what & ".e")
  let d = bigFromHex(rsaStrField(obj, "d", what), what & ".d")
  let p = bigFromHex(rsaStrField(obj, "p", what), what & ".p")
  let q = bigFromHex(rsaStrField(obj, "q", what), what & ".q")
  let dp = bigFromHex(rsaStrField(obj, "dp", what), what & ".dp")
  let dq = bigFromHex(rsaStrField(obj, "dq", what), what & ".dq")
  let qinv = bigFromHex(rsaStrField(obj, "qinv", what), what & ".qinv")
  let k = rsaIntField(obj, "k", what)
  if k < 128 or k > 512:
    raise newException(ValueError, what & ".k out of range (128..512)")
  RsaPrivateKey(n: n, e: e, d: d, p: p, q: q, dp: dp, dq: dq,
    qinv: qinv, k: k)

proc readRsaPub(obj: HostValue): RsaPublicKey =
  let what = "publicKey"
  let n = bigFromHex(rsaStrField(obj, "n", what), what & ".n")
  let e = bigFromHex(rsaStrField(obj, "e", what), what & ".e")
  let k = rsaIntField(obj, "k", what)
  if k < 128 or k > 512:
    raise newException(ValueError, what & ".k out of range (128..512)")
  RsaPublicKey(n: n, e: e, k: k)

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn hashSha256(data: Value):
      ## hash.sha256hex(data) -> hex digest (data: string or byte array)
      try:
        toJS(ctx, hexOut(sha256(bytesParam(ctx, data, "hash.sha256hex",
          "data"))))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "hash.sha256hex", e.msg)

    module.registerFn hashMd5(data: Value):
      ## hash.md5(data) -> hex digest (legacy interop only, do not use for security; data: string or byte array)
      try:
        toJS(ctx, md5Hex(bytesParam(ctx, data, "hash.md5",
          "data")).toLowerAscii())
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "hash.md5", e.msg)

    module.registerFn hashSha384(data: Value):
      ## hash.sha384hex(data) -> hex digest (data: string or byte array)
      try:
        toJS(ctx, hexOut(sha384(bytesParam(ctx, data, "hash.sha384hex",
          "data"))))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "hash.sha384hex", e.msg)

    module.registerFn hashSha512(data: Value):
      ## hash.sha512hex(data) -> hex digest (data: string or byte array)
      try:
        toJS(ctx, hexOut(sha512(bytesParam(ctx, data, "hash.sha512hex",
          "data"))))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "hash.sha512hex", e.msg)

    module.registerFn hashBlake2b(data: Value,
        size: default(int64, Blake2bDefaultDigestSize)):
      ## hash.blake2bhex(data[, size]) -> hex digest (size 1..64, default 32; data: string or byte array)
      if size < 1 or size > 64:
        return cryptoErr(ctx, docBlock, "hash.blake2bhex",
          "size must be 1..64")
      try:
        toJS(ctx, blakeHex(bytesParam(ctx, data, "hash.blake2bhex",
          "data"), int(size)).toLowerAscii())
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "hash.blake2bhex", e.msg)

    module.registerFn hashHmacSha256(keyHex: string, data: Value):
      ## hash.hmacSha256hex(keyHex, data) -> hex mac (data: string or byte array)
      try:
        let key = parseBytes(keyHex, "key")
        let text = bytesParam(ctx, data, "hash.hmacSha256hex", "data")
        toJS(ctx, hexOut(sha256Hmac(key,
          toOpenArrayByte(text, 0, text.high))))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "hash.hmacSha256hex", e.msg)

    module.registerFn aeadSeal(text: string, keyHex: string):
      ## aead.seal(text, keyHex) -> {nonce, mac, cipher}
      try:
        let msg = seal(text, parseKey32(keyHex))
        var obj = initOrderedTable[string, HostValue]()
        obj["nonce"] = hvString(hexOut(msg.nonce))
        obj["mac"] = hvString(hexOut(msg.mac))
        obj["cipher"] = hvString(hexOut(msg.cipherText))
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "aead.seal", e.msg)

    module.registerFn aeadOpen(envObj: HostValue, keyHex: string):
      ## aead.open({nonce, mac, cipher}, keyHex) -> text
      try:
        let nonceHex = envFieldStr(envObj, "nonce")
        let macHex = envFieldStr(envObj, "mac")
        let cipherHex = envFieldStr(envObj, "cipher")
        if nonceHex.len != 48:
          raise newException(ValueError,
            "envelope.nonce must be 48 hex chars (24 bytes)")
        if macHex.len != 32:
          raise newException(ValueError,
            "envelope.mac must be 32 hex chars (16 bytes)")
        let msg = SealedMessage(nonce: fromHex[24, uint8](nonceHex),
          mac: fromHex[16, uint8](macHex),
          cipherText: if cipherHex.len == 0: @[]
            else: parseBytes(cipherHex, "envelope.cipher"))
        toJS(ctx, toString(unseal(msg, parseKey32(keyHex))))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "aead.open", e.msg)

    module.registerFn signKeypair():
      ## sign.keypair() -> {publicKey, secretKey} hex
      try:
        let kp = generateSigningKeyPair()
        var obj = initOrderedTable[string, HostValue]()
        obj["publicKey"] = hvString(
          publicKeyToHex(kp.publicKey).toLowerAscii())
        obj["secretKey"] = hvString(
          secretKeyToHex(kp.secretKey).toLowerAscii())
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "sign.keypair", e.msg)

    module.registerFn signKeypairFromSeed(seedHex: string):
      ## sign.keypairFromSeed(seedHex) -> {publicKey, secretKey} hex
      try:
        if seedHex.len != 64:
          raise newException(ValueError,
            "seed must be 64 hex chars (32 bytes)")
        let kp = generateSigningKeyPair(fromHex[32, uint8](seedHex))
        var obj = initOrderedTable[string, HostValue]()
        obj["publicKey"] = hvString(
          publicKeyToHex(kp.publicKey).toLowerAscii())
        obj["secretKey"] = hvString(
          secretKeyToHex(kp.secretKey).toLowerAscii())
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "sign.keypairFromSeed", e.msg)

    module.registerFn signSign(secretHex: string, text: string):
      ## sign.sign(secretHex, text) -> hex signature
      try:
        let sig = sign(secretKeyFromHex(secretHex), text)
        toJS(ctx, signatureToHex(sig).toLowerAscii())
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "sign.sign", e.msg)

    module.registerFn signVerify(publicHex: string, text: string,
        sigHex: string):
      ## sign.verify(publicHex, text, sigHex) -> bool
      try:
        toJS(ctx, verify(publicKeyFromHex(publicHex), text,
          signatureFromHex(sigHex)))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "sign.verify", e.msg)

    module.registerFn passwordHash(pw: string):
      ## password.hash(pw) -> "hex(salt):hex(hash)"
      try:
        # nimcypher hex is uppercase; the JS side is lowercase
        # (verify accepts both, so stored strings interoperate).
        toJS(ctx, hashPassword(pw).toLowerAscii())
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "password.hash", e.msg)

    module.registerFn passwordVerify(pw: string, stored: string):
      ## password.verify(pw, stored) -> bool
      try:
        toJS(ctx, verifyPassword(pw, stored))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "password.verify", e.msg)

    module.registerFn xKeypair(secretHex ?: string):
      ## x25519.keypair([secretHex]) -> {secret, public} hex
      try:
        var sec, pub: Key32
        if secretHex.len == 0:
          (sec, pub) = x25519KeyPair()
        else:
          if secretHex.len != 64:
            raise newException(ValueError,
              "secret must be 64 hex chars (32 bytes)")
          (sec, pub) = x25519KeyPair(fromHex[32, uint8](secretHex))
        var obj = initOrderedTable[string, HostValue]()
        obj["secret"] = hvString(hexOut(sec))
        obj["public"] = hvString(hexOut(pub))
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "x25519.keypair", e.msg)

    module.registerFn xSharedKey(mySecretHex: string,
        theirPublicHex: string, infoHex ?: string):
      ## x25519.sharedKey(mySecretHex, theirPublicHex[, infoHex]) -> hex
      try:
        if mySecretHex.len != 64:
          raise newException(ValueError,
            "secret must be 64 hex chars (32 bytes)")
        if theirPublicHex.len != 64:
          raise newException(ValueError,
            "public must be 64 hex chars (32 bytes)")
        let sec = fromHex[32, uint8](mySecretHex)
        let pub = fromHex[32, uint8](theirPublicHex)
        var info: seq[byte] = @[]
        if infoHex.len > 0:
          info = parseBytes(infoHex, "info")
        let shared = sharedSecretHashed(sec, pub, info)
        toJS(ctx, hexOut(shared.data))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "x25519.sharedKey", e.msg)

    module.registerFn aesSeal(text: string, keyHex: string,
        nonceHex ?: string, adHex ?: string):
      ## aes.seal(text, keyHex[, nonceHex[, adHex]]) -> {nonce, tag, cipher}
      try:
        let key = parseAesKey(keyHex)
        var ad: seq[byte] = @[]
        if adHex.len > 0:
          ad = parseBytes(adHex, "ad")
        var sealed: GcmSealed
        if nonceHex.len == 0:
          sealed = gcmSeal(text, key, ad)
        else:
          let nonce = parseGcmNonce(nonceHex)
          let (ct, tag) = aesGcmEncrypt(key, nonce, toBytes(text), ad)
          sealed = GcmSealed(nonce: nonce, tag: tag, cipherText: ct)
        var obj = initOrderedTable[string, HostValue]()
        obj["nonce"] = hvString(hexOut(sealed.nonce))
        obj["tag"] = hvString(hexOut(sealed.tag))
        obj["cipher"] = hvString(hexOut(sealed.cipherText))
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "aes.seal", e.msg)

    module.registerFn aesOpen(envObj: HostValue, keyHex: string,
        adHex ?: string):
      ## aes.open({nonce, tag, cipher}, keyHex[, adHex]) -> text
      try:
        let key = parseAesKey(keyHex)
        var ad: seq[byte] = @[]
        if adHex.len > 0:
          ad = parseBytes(adHex, "ad")
        let nonceHex = envFieldStr(envObj, "nonce")
        let tagHex = envFieldStr(envObj, "tag")
        let cipherHex = envFieldStr(envObj, "cipher")
        let msg = GcmSealed(nonce: parseGcmNonce(nonceHex),
          tag: parseGcmTag(tagHex),
          cipherText: if cipherHex.len == 0: @[]
            else: parseBytes(cipherHex, "envelope.cipher"))
        toJS(ctx, gcmOpenStr(msg, key, ad))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "aes.open", e.msg)

    module.registerFn ecKeypair(curve: string):
      ## ecdsa.keypair(curve) -> {privateKey, x, y, curve}
      try:
        let c = parseCurve(curve)
        let (priv, pub) = generateEcKeyPair(c)
        let n = coordLenFor(c)
        var obj = initOrderedTable[string, HostValue]()
        obj["privateKey"] = hvString(bigToHexFixed(priv.d, n))
        obj["x"] = hvString(bigToHexFixed(pub.x, n))
        obj["y"] = hvString(bigToHexFixed(pub.y, n))
        obj["curve"] = hvString(curve)
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "ecdsa.keypair", e.msg)

    module.registerFn ecSign(privateHex: string, text: string,
        curve: string):
      ## ecdsa.sign(privateHex, text, curve) -> hex signature (R||S)
      try:
        let c = parseCurve(curve)
        let n = coordLenFor(c)
        if privateHex.len != n * 2:
          raise newException(ValueError, "privateKey must be " &
            $(n * 2) & " hex chars (" & $n & " bytes for " & curve & ")")
        let priv = EcPrivateKey(curve: c,
          d: bigFromHex(privateHex, "privateKey"))
        toJS(ctx, hexOut(ecdsaSign(priv, text)))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "ecdsa.sign", e.msg)

    module.registerFn ecVerify(xHex: string, yHex: string, text: string,
        sigHex: string, curve: string):
      ## ecdsa.verify(xHex, yHex, text, sigHex, curve) -> bool
      try:
        let c = parseCurve(curve)
        let n = coordLenFor(c)
        if xHex.len != n * 2:
          raise newException(ValueError, "x must be " & $(n * 2) &
            " hex chars (" & $n & " bytes for " & curve & ")")
        if yHex.len != n * 2:
          raise newException(ValueError, "y must be " & $(n * 2) &
            " hex chars (" & $n & " bytes for " & curve & ")")
        if sigHex.len != n * 4:
          raise newException(ValueError, "signature must be " &
            $(n * 4) & " hex chars (R||S for " & curve & ")")
        let pub = EcPublicKey(curve: c, x: bigFromHex(xHex, "x"),
          y: bigFromHex(yHex, "y"))
        toJS(ctx, ecdsaVerify(pub, text, parseBytes(sigHex, "signature")))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "ecdsa.verify", e.msg)

    module.registerFn ecSharedKey(privHex: string, xHex: string,
        yHex: string, curve: string, infoHex ?: string):
      ## ecdsa.sharedKey(privHex, xHex, yHex, curve[, infoHex]) -> hex
      try:
        let c = parseCurve(curve)
        let n = coordLenFor(c)
        if privHex.len != n * 2:
          raise newException(ValueError, "privateKey must be " &
            $(n * 2) & " hex chars (" & $n & " bytes for " & curve & ")")
        if xHex.len != n * 2 or yHex.len != n * 2:
          raise newException(ValueError, "peer x/y must each be " &
            $(n * 2) & " hex chars for " & curve)
        let priv = EcPrivateKey(curve: c,
          d: bigFromHex(privHex, "privateKey"))
        let peer = EcPublicKey(curve: c, x: bigFromHex(xHex, "x"),
          y: bigFromHex(yHex, "y"))
        var info: seq[byte] = @[]
        if infoHex.len > 0:
          info = parseBytes(infoHex, "info")
        toJS(ctx, hexOut(ecdhHashedSecret(priv, peer, info)))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "ecdsa.sharedKey", e.msg)

    module.registerFn rsaKeypair(bits: default(int, 2048)):
      ## rsa.keypair([bits]) -> {privateKey, publicKey} (1024 is tests-only)
      try:
        if bits != 1024 and bits != 2048 and bits != 3072 and
            bits != 4096:
          raise newException(ValueError,
            "bits must be one of 1024, 2048, 3072, 4096 " &
            "(1024 is tests-only)")
        var priv = generateRsaKeyPair(int(bits), 65537, bits < 2048)
        defer: wipeRsaKey(priv)
        let pub = rsaPublicKey(priv)
        var privObj = initOrderedTable[string, HostValue]()
        privObj["n"] = hvString(bigToHexTrimmed(priv.n))
        privObj["e"] = hvString(bigToHexTrimmed(priv.e))
        privObj["d"] = hvString(bigToHexTrimmed(priv.d))
        privObj["p"] = hvString(bigToHexTrimmed(priv.p))
        privObj["q"] = hvString(bigToHexTrimmed(priv.q))
        privObj["dp"] = hvString(bigToHexTrimmed(priv.dp))
        privObj["dq"] = hvString(bigToHexTrimmed(priv.dq))
        privObj["qinv"] = hvString(bigToHexTrimmed(priv.qinv))
        privObj["k"] = hvInt(int64(priv.k))
        privObj["bits"] = hvInt(bits)
        var pubObj = initOrderedTable[string, HostValue]()
        pubObj["n"] = hvString(bigToHexTrimmed(pub.n))
        pubObj["e"] = hvString(bigToHexTrimmed(pub.e))
        pubObj["k"] = hvInt(int64(pub.k))
        pubObj["bits"] = hvInt(bits)
        var obj = initOrderedTable[string, HostValue]()
        obj["privateKey"] = hvObject(privObj)
        obj["publicKey"] = hvObject(pubObj)
        toJS(ctx, hvObject(obj))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "rsa.keypair", e.msg)

    module.registerFn rsaSign(privObj: HostValue, text: string,
        hashName: string, padding ?: string):
      ## rsa.sign(privateKey, text, hash[, padding]) -> hex signature
      try:
        var priv = readRsaPriv(privObj)
        defer: wipeRsaKey(priv)
        let h = parseRsaHash(hashName)
        if h == rhSha1:
          raise newException(ValueError,
            "SHA-1 is OAEP-only, not for signing")
        let pad = if padding.len == 0: "pss" else: padding.toLowerAscii()
        let sig =
          case pad
          of "pss": rsaPssSign(priv, h, text)
          of "pkcs1v15", "pkcs1-v1_5": rsaPkcs1v15Sign(priv, h, text)
          else:
            raise newException(ValueError,
              "padding must be \"pss\" or \"pkcs1v15\"")
        toJS(ctx, hexOut(sig))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "rsa.sign", e.msg)

    module.registerFn rsaVerify(pubObj: HostValue, text: string,
        sigHex: string, hashName: string, padding ?: string):
      ## rsa.verify(publicKey, text, sigHex, hash[, padding]) -> bool
      try:
        let pub = readRsaPub(pubObj)
        let h = parseRsaHash(hashName)
        let pad = if padding.len == 0: "pss" else: padding.toLowerAscii()
        let sig = parseBytes(sigHex, "signature")
        let ok =
          case pad
          of "pss": rsaPssVerify(pub, h, text, sig)
          of "pkcs1v15", "pkcs1-v1_5": rsaPkcs1v15Verify(pub, h, text, sig)
          else:
            raise newException(ValueError,
              "padding must be \"pss\" or \"pkcs1v15\"")
        toJS(ctx, ok)
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "rsa.verify", e.msg)

    module.registerFn rsaEncrypt(pubObj: HostValue, text: string,
        hashName: string):
      ## rsa.encrypt(publicKey, text, hash) -> hex cipher (OAEP)
      try:
        let pub = readRsaPub(pubObj)
        let h = parseRsaHash(hashName)
        toJS(ctx, hexOut(rsaOaepEncrypt(pub, h, text)))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "rsa.encrypt", e.msg)

    module.registerFn rsaDecrypt(privObj: HostValue, cipherHex: string,
        hashName: string):
      ## rsa.decrypt(privateKey, cipherHex, hash) -> text (OAEP)
      try:
        var priv = readRsaPriv(privObj)
        defer: wipeRsaKey(priv)
        let h = parseRsaHash(hashName)
        let ct = parseBytes(cipherHex, "cipher")
        toJS(ctx, toString(rsaOaepDecrypt(priv, h, ct)))
      except CatchableError as e:
        return cryptoErr(ctx, docBlock, "rsa.decrypt", e.msg)

  # Assemble the eight groups over the internal host procs, then
  # drop the internal exports so the surface matches the JSC module.
  module.addWrapperLine("""
const hash = {};
const aead = {};
const sign = {};
const password = {};
const x25519 = {};
const aes = {};
const ecdsa = {};
const rsa = {};
""")
  for (group, jsName, internal) in [
      ("hash", "md5", "hashMd5"), ("hash", "sha256hex", "hashSha256"),
      ("hash", "sha384hex", "hashSha384"),
      ("hash", "sha512hex", "hashSha512"),
      ("hash", "blake2bhex", "hashBlake2b"),
      ("hash", "hmacSha256hex", "hashHmacSha256"),
      ("aead", "seal", "aeadSeal"), ("aead", "open", "aeadOpen"),
      ("sign", "keypair", "signKeypair"),
      ("sign", "keypairFromSeed", "signKeypairFromSeed"),
      ("sign", "sign", "signSign"), ("sign", "verify", "signVerify"),
      ("password", "hash", "passwordHash"),
      ("password", "verify", "passwordVerify"),
      ("x25519", "keypair", "xKeypair"),
      ("x25519", "sharedKey", "xSharedKey"),
      ("aes", "seal", "aesSeal"), ("aes", "open", "aesOpen"),
      ("ecdsa", "keypair", "ecKeypair"), ("ecdsa", "sign", "ecSign"),
      ("ecdsa", "verify", "ecVerify"),
      ("ecdsa", "sharedKey", "ecSharedKey"),
      ("rsa", "keypair", "rsaKeypair"), ("rsa", "sign", "rsaSign"),
      ("rsa", "verify", "rsaVerify"),
      ("rsa", "encrypt", "rsaEncrypt"),
      ("rsa", "decrypt", "rsaDecrypt")]:
    module.addWrapperLine(group & "." & jsName & " = exports." &
      internal & ";\n")
  for g in ["hash", "aead", "sign", "password", "x25519", "aes",
      "ecdsa", "rsa"]:
    module.addWrapperLine("exports." & g & " = " & g & ";\n")
  for internal in ["hashMd5", "hashSha256", "hashSha384", "hashSha512",
      "hashBlake2b", "hashHmacSha256", "aeadSeal", "aeadOpen",
      "signKeypair", "signKeypairFromSeed", "signSign", "signVerify",
      "passwordHash", "passwordVerify", "xKeypair", "xSharedKey",
      "aesSeal", "aesOpen", "ecKeypair", "ecSign", "ecVerify",
      "ecSharedKey", "rsaKeypair", "rsaSign", "rsaVerify",
      "rsaEncrypt", "rsaDecrypt"]:
    module.addWrapperLine("delete exports." & internal & ";\n")
