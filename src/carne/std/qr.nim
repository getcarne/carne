# Native std/qr provider for the vancode JS engine.
#
# QR code generation, decoding and payload builders via openparser.
# Member bodies mirror `src/carne/std/qr.nim` (the JSC version)
# through the native bridge. Key params accept a string, a
# Uint8Array, or a plain byte-number array.

import std/[math, strutils, tables]

import pkg/openparser/qr/common
import pkg/openparser/qr/model2
import pkg/openparser/qr/model1
import pkg/openparser/qr/micro
import pkg/openparser/qr/rmqr
import pkg/openparser/qr/aqr
import pkg/openparser/qr/sqrc
import pkg/openparser/qr/payload
import pkg/openparser/qr/render

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

type QrFam = enum
  qfModel2
  qfModel1
  qfMicro
  qfRmqr

proc ecName(level: QrEcLevel): string =
  ## "L" | "M" | "Q" | "H" for result objects.
  case level
  of ecLow: "L"
  of ecMedium: "M"
  of ecQuartile: "Q"
  of ecHigh: "H"

proc optField(opts: HostValue; key: string): HostValue =
  if opts.kind != hvObject or key notin opts.objVal:
    return hvUndefined()
  opts.objVal[key]

proc ecLevelArg(opts: HostValue): QrEcLevel =
  ## Reads {ecLevel?}; absent and undefined both mean M. Raises with a
  ## bare options message (callers add their "fn: " prefix once).
  result = ecMedium
  if opts.kind in {hvUndefined, hvNull}:
    return
  if opts.kind != hvObject:
    raise newException(CatchableError,
      "options must be an object")
  let f = optField(opts, "ecLevel")
  if f.kind == hvUndefined:
    return
  if f.kind != hvString:
    raise newException(CatchableError,
      "options.ecLevel must be one of L, M, Q, H")
  case f.strVal.toUpperAscii()
  of "L":
    result = ecLow
  of "M":
    result = ecMedium
  of "Q":
    result = ecQuartile
  of "H":
    result = ecHigh
  else:
    raise newException(CatchableError,
      "options.ecLevel must be one of L, M, Q, H")

proc getOptStr(opts: HostValue; key: string): tuple[present: bool,
    val: string] =
  ## Optional string option (bare options messages, like JSC).
  let f = optField(opts, key)
  if f.kind == hvUndefined:
    return (false, "")
  if f.kind != hvString:
    raise newException(CatchableError, "options." & key &
      " must be a string, got " & hostTypeName(f))
  (true, f.strVal)

proc getOptInt(opts: HostValue; key: string): tuple[present: bool,
    val: int64] =
  ## Optional integer option (integral floats accepted).
  let f = optField(opts, key)
  if f.kind == hvUndefined:
    return (false, 0)
  case f.kind
  of hvInt:
    (true, f.intVal)
  of hvFloat:
    if f.floatVal == trunc(f.floatVal):
      (true, int64(f.floatVal))
    else:
      raise newException(CatchableError, "options." & key &
        " must be an integer, got " & hostTypeName(f))
  else:
    raise newException(CatchableError, "options." & key &
      " must be an integer, got " & hostTypeName(f))

proc getOptBool(opts: HostValue; key: string): tuple[present: bool,
    val: bool] =
  ## Optional boolean option.
  let f = optField(opts, key)
  if f.kind == hvUndefined:
    return (false, false)
  if f.kind != hvBool:
    raise newException(CatchableError, "options." & key &
      " must be a boolean, got " & hostTypeName(f))
  (true, f.boolVal)

proc parseFamily(s: string): QrFam =
  ## "model2" | "model1" | "micro" | "rmqr", forgiving on separators.
  case s.toLowerAscii()
  of "model2", "model-2", "m2", "qr":
    qfModel2
  of "model1", "model-1", "m1":
    qfModel1
  of "micro", "microqr", "micro-qr", "micro-qr-code":
    qfMicro
  of "rmqr", "r-mqr", "rectangular", "rectangular-micro":
    qfRmqr
  else:
    raise newException(CatchableError,
      "options.family must be one of model2, model1, micro, rmqr")

proc versionInt(f: HostValue; lo, hi: int; label: string): int =
  ## Integer version pin for Model 2 / Model 1. Raises with a bare,
  ## family-specific range message.
  var v: int64 = 0
  case f.kind
  of hvInt:
    v = f.intVal
  of hvFloat:
    if f.floatVal != trunc(f.floatVal):
      raise newException(CatchableError,
        "options.version for " & label & " must be " &
        $lo & " .. " & $hi)
    v = int64(f.floatVal)
  else:
    raise newException(CatchableError, "options.version for " &
      label & " must be " & $lo & " .. " & $hi)
  if v < lo or v > hi:
    raise newException(CatchableError, "options.version for " &
      label & " must be " & $lo & " .. " & $hi)
  int(v)

proc parseMicroVersion(f: HostValue): MicroVersion =
  ## "M1" .. "M4" (case-insensitive) or 1 .. 4.
  if f.kind == hvString:
    case f.strVal.toUpperAscii()
    of "M1": return mvM1
    of "M2": return mvM2
    of "M3": return mvM3
    of "M4": return mvM4
    else: discard
    raise newException(CatchableError,
      "options.version for Micro QR must be \"M1\" .. \"M4\" (or 1 .. 4)")
  MicroVersion(versionInt(f, 1, 4, "Micro QR"))

proc microVersionName(width: int): string =
  ## Size class from symbol width (11/13/15/17).
  case width
  of 11: "M1"
  of 13: "M2"
  of 15: "M3"
  of 17: "M4"
  else: $width

proc rmqrVersionName(m: QrMatrix): string =
  ## Canonical "R{height}x{width}" designation by table lookup.
  for idx in 0 .. 31:
    if rmqrHeight[idx] == m.height and rmqrWidth[idx] == m.width:
      return rmqrSizeName(idx)
  $m.height & "x" & $m.width

proc aqrCoreVersion(outer: int): int =
  ## Inverts aqrOuterSize: Model 2 core version behind an AQR symbol.
  var n = 21
  while n <= 177:
    if aqrOuterSize(n) == outer:
      return (n - 17) div 4
    inc n, 4
  0

proc matrixResult(m: QrMatrix; family, version,
    ec: string; mask: int): HostValue =
  ## Shared encode-shape object: {family, version, width, height, size,
  ## ecLevel, mask, svg, terminal, modules}.
  var obj = initOrderedTable[string, HostValue]()
  obj["family"] = hvString(family)
  obj["version"] = hvString(version)
  obj["width"] = hvInt(int64(m.width))
  obj["height"] = hvInt(int64(m.height))
  obj["size"] = hvInt(int64(m.width))
  obj["ecLevel"] = hvString(ec)
  obj["mask"] = hvInt(int64(mask))
  obj["svg"] = hvString(toSvg(m))
  obj["terminal"] = hvString(toTerminal(m))
  var rows: seq[HostValue] = @[]
  for y in 0 ..< m.height:
    var cols: seq[HostValue] = @[]
    for x in 0 ..< m.width:
      cols.add(hvInt(if m[x, y]: 1 else: 0))
    rows.add(hvArray(cols))
  obj["modules"] = hvArray(rows)
  hvObject(obj)

proc doEncodeQr(text: string; fam: QrFam; ec: QrEcLevel; ver: HostValue;
    mask: int; eci: int64): tuple[m: QrMatrix, version: string] =
  ## Family dispatch for encode. Raises bare messages; the member
  ## adds its prefix once.
  case fam
  of qfModel2:
    var pinned = 0
    if ver.kind != hvUndefined:
      pinned = versionInt(ver, 1, 40, "Model 2")
    var opts = defaultQrEncodeOptions()
    opts.ecLevel = ec
    if pinned > 0:
      opts.minVersion = pinned
      opts.maxVersion = pinned
    opts.mask = mask
    opts.eci = int(eci)
    let m = encodeQr(text, opts)
    (m, $((m.width - 17) div 4))
  of qfModel1:
    var v = 0
    if ver.kind != hvUndefined:
      v = versionInt(ver, 0, 12, "Model 1")
    let m = encodeModel1(text, ec, v, mask)
    (m, $((m.width - 17) div 4))
  of qfMicro:
    var mv = mvAuto
    if ver.kind != hvUndefined:
      mv = parseMicroVersion(ver)
    let m = encodeMicro(text, ec, mv, mask)
    (m, microVersionName(m.width))
  of qfRmqr:
    var name = ""
    if ver.kind != hvUndefined:
      if ver.kind != hvString:
        raise newException(CatchableError,
          "options.version for rMQR must be a size designation like \"R11x139\"")
      name = ver.strVal
    let m = encodeRmqr(text, ec, name)
    (m, rmqrVersionName(m))

proc matrixFromHost(v: HostValue; fname: string): QrMatrix =
  ## 2D grid of 0/1 (booleans accepted) into a QrMatrix. Raises on
  ## ragged, empty, oversized or non-binary input.
  if v.kind != hvArray or v.arrVal.len == 0:
    raise newException(CatchableError,
      fname & ": matrix must be a non-empty array of rows")
  let h = v.arrVal.len
  if h > 512:
    raise newException(CatchableError,
      fname & ": matrix has too many rows (" & $h & ", cap 512)")
  var w = -1
  for row in v.arrVal:
    if row.kind != hvArray or row.arrVal.len == 0:
      raise newException(CatchableError,
        fname & ": matrix rows must be non-empty arrays")
    if w < 0:
      w = row.arrVal.len
      if w > 512:
        raise newException(CatchableError,
          fname & ": matrix has too many columns (" & $w & ", cap 512)")
    elif row.arrVal.len != w:
      raise newException(CatchableError, fname &
        ": matrix rows have uneven lengths (" & $row.arrVal.len &
        " vs " & $w & ")")
    for cell in row.arrVal:
      case cell.kind
      of hvBool, hvInt:
        if cell.kind == hvInt and cell.intVal != 0 and cell.intVal != 1:
          raise newException(CatchableError, fname &
            ": matrix cells must be 0, 1 or boolean")
      else:
        raise newException(CatchableError, fname &
          ": matrix cells must be 0, 1 or boolean, got " &
          hostTypeName(cell))
  result = initQrMatrix(w, h)
  for y in 0 ..< h:
    for x in 0 ..< w:
      let cell = v.arrVal[y].arrVal[x]
      result[x, y] = cell.kind == hvBool and cell.boolVal or
        cell.kind == hvInt and cell.intVal == 1

proc decodeFamilyName(f: QrFamily): string =
  case f
  of famModel2: "model2"
  of famModel1: "model1"
  of famMicro: "micro"
  of famRmqr: "rmqr"

proc decodeVersionName(r: QrDecodeResult): string =
  ## Human version: ints for Model 1/2, "M1" for Micro, "R11x139" for rMQR.
  case r.family
  of famMicro:
    if r.version >= 1 and r.version <= 4:
      "M" & $r.version
    else:
      $r.version
  of famRmqr:
    if r.version >= 1 and r.version <= 32:
      rmqrSizeName(r.version - 1)
    else:
      $r.version
  else:
    $r.version

proc bytesParam(rt: Runtime, v: Value, pname: string): string =
  ## String-or-byte-array key arg (bridge type-mismatch format).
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
        raise newException(CatchableError,
          "type mismatch parameter: `" & pname & "`. Got `" &
          valueTypeName(rt, item) & "`, expected `string`")
    return data
  raise newException(CatchableError,
    "type mismatch parameter: `" & pname & "`. Got `" &
    valueTypeName(rt, v) & "`, expected `string`")

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn encode(text: string, optsObj ?: HostValue):
      ## qr.encode(text[, {ecLevel, family, version, mask, eci}]) ->
      ## {family, version, width, height, size, ecLevel, mask, svg,
      ## terminal, modules}. family is model2 (default), model1, micro
      ## or rmqr; version pins the symbol (Model 2: 1-40, Model 1:
      ## 0-12 with 0 = auto, Micro: "M1"-"M4", rMQR: "R11x139"; omit
      ## for smallest fit); mask is 0-7 (-1 = auto, not for rMQR);
      ## eci is Model 2 only.
      var level = ecMedium
      var fam = qfModel2
      var mask = -1
      var eci: int64 = 0
      var ver = hvUndefined()
      if optsObj.kind == hvObject:
        try:
          level = ecLevelArg(optsObj)
          let (hasFam, famStr) = getOptStr(optsObj, "family")
          if hasFam:
            fam = parseFamily(famStr)
          ver = optField(optsObj, "version")
          let (hasMask, maskV) = getOptInt(optsObj, "mask")
          if hasMask:
            if maskV < -1 or maskV > 7:
              raise newException(CatchableError,
                "options.mask must be 0 .. 7 (-1 = auto)")
            mask = int(maskV)
          let (hasEci, eciV) = getOptInt(optsObj, "eci")
          if hasEci:
            if eciV < 0:
              raise newException(CatchableError,
                "options.eci must be a non-negative integer")
            eci = eciV
        except CatchableError as e:
          return throwError(ctx, "encode: " & e.msg, exception, "TypeError")
      elif optsObj.kind notin {hvUndefined, hvNull}:
        return throwError(ctx, "encode: options must be an object",
          exception, "TypeError")
      if fam == qfRmqr and mask != -1:
        return throwError(ctx,
          "encode: options.mask is not supported for rMQR", exception,
          "TypeError")
      if eci != 0 and fam != qfModel2:
        return throwError(ctx,
          "encode: options.eci is only supported for Model 2", exception,
          "TypeError")
      try:
        let (m, version) = doEncodeQr(text, fam, level, ver, mask, eci)
        let famName = case fam
          of qfModel2: "model2"
          of qfModel1: "model1"
          of qfMicro: "micro"
          of qfRmqr: "rmqr"
        toJS(ctx, matrixResult(m, famName, version, ecName(level), mask))
      except CatchableError as e:
        return throwError(ctx, "encode: " & e.msg, exception, "TypeError")

    module.registerFn encodeAqr(mainPayload: string, ringPayload: string,
        optsObj ?: HostValue):
      ## qr.encodeAqr(mainPayload, ringPayload[, {ecLevel, version}]) ->
      ## encode-shape object with family "aqr": a Model 2 core plus a
      ## data ring around it. version pins the core Model 2 version.
      var level = ecMedium
      var pinned = 0
      if optsObj.kind == hvObject:
        try:
          level = ecLevelArg(optsObj)
          let ver = optField(optsObj, "version")
          if ver.kind != hvUndefined:
            pinned = versionInt(ver, 0, 40, "AQR core")
        except CatchableError as e:
          return throwError(ctx, "encodeAqr: " & e.msg, exception,
            "TypeError")
      elif optsObj.kind notin {hvUndefined, hvNull}:
        return throwError(ctx, "encodeAqr: options must be an object",
          exception, "TypeError")
      try:
        let m = encodeAqr(mainPayload, ringPayload, level, pinned)
        let core = aqrCoreVersion(m.width)
        let version = if core > 0: $core else: $m.width
        toJS(ctx, matrixResult(m, "aqr", version, ecName(level), -1))
      except CatchableError as e:
        return throwError(ctx, "encodeAqr: " & e.msg, exception, "TypeError")

    module.registerFn decode(matrix: HostValue, optsObj ?: HostValue):
      ## qr.decode(matrix[, {family}]) -> {text, family, version,
      ## ecLevel, mask, eci} (plus ring for AQR). matrix is an array of
      ## equal-length rows of 0/1 (booleans work too), e.g. from
      ## .modules. Without family the symbol type is auto-detected;
      ## pass family ("model2", "model1", "micro", "rmqr", "aqr") to
      ## pin it.
      var famName = ""
      if optsObj.kind == hvObject:
        try:
          let (hasFam, famVal) = getOptStr(optsObj, "family")
          if hasFam:
            famName = famVal
        except CatchableError as e:
          return throwError(ctx, "decode: " & e.msg, exception, "TypeError")
      elif optsObj.kind notin {hvUndefined, hvNull}:
        return throwError(ctx, "decode: options must be an object",
          exception, "TypeError")
      if famName.len > 0 and famName.toLowerAscii() notin
          ["model2", "model-2", "m2", "qr", "model1", "model-1", "m1",
           "micro", "microqr", "micro-qr", "micro-qr-code", "rmqr",
           "r-mqr", "rectangular", "rectangular-micro", "aqr"]:
        return throwError(ctx, "decode: options.family must be one of " &
          "model2, model1, micro, rmqr, aqr", exception, "TypeError")
      let famKey = famName.toLowerAscii()
      var m: QrMatrix
      try:
        m = matrixFromHost(matrix, "decode")
      except CatchableError as e:
        return throwError(ctx, e.msg, exception, "TypeError")
      let square = m.width == m.height
      var res: QrDecodeResult
      var ring = ""
      var viaAqr = false
      var found = false
      try:
        if famKey.len == 0 or famKey in ["model2", "model-2", "m2", "qr"]:
          if square:
            try:
              res = decodeQrMatrix(m)
              found = res.ok
            except CatchableError:
              discard
        if not found and (famKey.len == 0 or
            famKey in ["model1", "model-1", "m1"]) and square:
          try:
            res = decodeModel1Matrix(m)
            found = res.ok
          except CatchableError:
            discard
        if not found and (famKey.len == 0 or famKey in ["micro",
            "microqr", "micro-qr", "micro-qr-code"]) and square:
          try:
            res = decodeMicroMatrix(m)
            found = res.ok
          except CatchableError:
            discard
        if not found and (famKey.len == 0 or famKey in ["rmqr", "r-mqr",
            "rectangular", "rectangular-micro"]):
          try:
            res = decodeRmqrMatrix(m)
            found = res.ok
          except CatchableError:
            discard
        if not found and (famKey.len == 0 or famKey == "aqr"):
          try:
            let core = decodeAqrCore(m)
            if core.ok:
              res = core
              found = true
              viaAqr = true
              try:
                ring = readAqrRing(m)
              except QrError:
                ring = ""
          except CatchableError:
            discard
      except CatchableError as e:
        return throwError(ctx, "decode: " & e.msg, exception, "TypeError")
      if not found:
        if famKey.len > 0:
          return throwError(ctx, "decode: matrix is not a readable " &
            famName & " symbol", exception)
        return throwError(ctx, "decode: no readable QR symbol in matrix",
          exception)
      var obj = initOrderedTable[string, HostValue]()
      obj["text"] = hvString(res.text)
      let famStr = if viaAqr: "aqr" else: decodeFamilyName(res.family)
      obj["family"] = hvString(famStr)
      obj["version"] = hvString(decodeVersionName(res))
      obj["ecLevel"] = hvString(ecName(res.ecLevel))
      obj["mask"] = hvInt(int64(res.mask))
      obj["eci"] = hvInt(int64(res.eci))
      if famStr == "aqr":
        obj["ring"] = hvString(ring)
      toJS(ctx, hvObject(obj))

    module.registerFn wifi(ssid: string, optsObj ?: HostValue):
      ## qr.wifi(ssid[, {password, encryption, hidden}]) -> string
      ## ("WIFI:..."). encryption is WPA, WEP or nopass; an empty
      ## password implies nopass. hidden marks the network hidden.
      var password = ""
      var encryption = "WPA"
      var hidden = false
      if optsObj.kind == hvObject:
        try:
          let (hasPw, pwVal) = getOptStr(optsObj, "password")
          if hasPw:
            password = pwVal
          let (hasEnc, encVal) = getOptStr(optsObj, "encryption")
          if hasEnc:
            encryption = encVal
          let (hasHidden, hiddenVal) = getOptBool(optsObj, "hidden")
          if hasHidden:
            hidden = hiddenVal
        except CatchableError as e:
          return throwError(ctx, "wifi: " & e.msg, exception, "TypeError")
      elif optsObj.kind notin {hvUndefined, hvNull}:
        return throwError(ctx, "wifi: options must be an object",
          exception, "TypeError")
      try:
        toJS(ctx, makeWifi(ssid, password, encryption, hidden))
      except CatchableError as e:
        return throwError(ctx, "wifi: " & e.msg, exception, "TypeError")

    module.registerFn mecard(name: string, optsObj ?: HostValue):
      ## qr.mecard(name[, {phone, email, url}]) -> string
      ## ("MECARD:...").
      var phone = ""
      var email = ""
      var url = ""
      if optsObj.kind == hvObject:
        try:
          phone = getOptStr(optsObj, "phone").val
          email = getOptStr(optsObj, "email").val
          url = getOptStr(optsObj, "url").val
        except CatchableError as e:
          return throwError(ctx, "mecard: " & e.msg, exception, "TypeError")
      elif optsObj.kind notin {hvUndefined, hvNull}:
        return throwError(ctx, "mecard: options must be an object",
          exception, "TypeError")
      try:
        toJS(ctx, makeMecard(name, phone, email, url))
      except CatchableError as e:
        return throwError(ctx, "mecard: " & e.msg, exception, "TypeError")

    module.registerFn url(url: string):
      ## qr.url(url) -> string. A bare domain gains an https:// scheme;
      ## absolute URLs pass through unchanged.
      try:
        toJS(ctx, makeUrl(url))
      except CatchableError as e:
        return throwError(ctx, "url: " & e.msg, exception, "TypeError")

    module.registerFn sms(phone: string, message ?: string):
      ## qr.sms(phone[, message]) -> string ("SMSTO:...").
      try:
        toJS(ctx, makeSms(phone, message))
      except CatchableError as e:
        return throwError(ctx, "sms: " & e.msg, exception, "TypeError")

    module.registerFn email(to: string, optsObj ?: HostValue):
      ## qr.email(to[, {subject, body}]) -> string ("mailto:...").
      var subject = ""
      var body = ""
      if optsObj.kind == hvObject:
        try:
          subject = getOptStr(optsObj, "subject").val
          body = getOptStr(optsObj, "body").val
        except CatchableError as e:
          return throwError(ctx, "email: " & e.msg, exception, "TypeError")
      elif optsObj.kind notin {hvUndefined, hvNull}:
        return throwError(ctx, "email: options must be an object",
          exception, "TypeError")
      try:
        toJS(ctx, makeEmail(to, subject, body))
      except CatchableError as e:
        return throwError(ctx, "email: " & e.msg, exception, "TypeError")

    module.registerFn sqrc(publicData: string, privateData: string,
        key: Value, optsObj ?: HostValue):
      ## qr.sqrc(publicData, privateData, key[, {ecLevel, extended}]) ->
      ## encode-shape object with family "sqrc": a Model 2 symbol whose
      ## private area opens only with the key (string or byte array).
      var keyBytes: string
      try:
        keyBytes = bytesParam(ctx, key, "key")
      except CatchableError as e:
        return throwError(ctx, e.msg, exception, "TypeError")
      var level = ecMedium
      var extended = false
      if optsObj.kind == hvObject:
        try:
          level = ecLevelArg(optsObj)
          extended = getOptBool(optsObj, "extended").val
        except CatchableError as e:
          return throwError(ctx, "sqrc: " & e.msg, exception, "TypeError")
      elif optsObj.kind notin {hvUndefined, hvNull}:
        return throwError(ctx, "sqrc: options must be an object",
          exception, "TypeError")
      try:
        var opts = defaultQrEncodeOptions()
        opts.ecLevel = level
        let m =
          if keyBytes.len > 0:
            encodeSqrc(publicData, privateData,
              keyBytes.toOpenArrayByte(0, keyBytes.high), opts, extended)
          else:
            encodeSqrc(publicData, privateData, newSeq[byte](), opts,
              extended)
        toJS(ctx, matrixResult(m, "sqrc", $((m.width - 17) div 4),
          ecName(level), -1))
      except CatchableError as e:
        return throwError(ctx, "sqrc: " & e.msg, exception, "TypeError")

    module.registerFn unsqrc(text: string, key: Value):
      ## qr.unsqrc(text, key) -> {ok, publicText, privateText}. Opens a
      ## scanned SQRC payload; privateText is empty when the key is
      ## wrong (ok stays true, the public area still reads).
      var keyBytes: string
      try:
        keyBytes = bytesParam(ctx, key, "key")
      except CatchableError as e:
        return throwError(ctx, e.msg, exception, "TypeError")
      let r =
        if keyBytes.len > 0:
          decodeSqrcText(text,
            keyBytes.toOpenArrayByte(0, keyBytes.high))
        else:
          decodeSqrcText(text, newSeq[byte]())
      var obj = initOrderedTable[string, HostValue]()
      obj["ok"] = hvBool(r.ok)
      obj["publicText"] = hvString(r.publicText)
      obj["privateText"] = hvString(r.privateText)
      toJS(ctx, hvObject(obj))
