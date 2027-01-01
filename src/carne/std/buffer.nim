# Native std/buffer provider for the vancode JS engine.
#
# utf8-only strict subset (not Node's Buffer), mirroring
# `src/carne/std/buffer.nim` (the JSC version): lone surrogates throw
# on encode; any malformed sequence throws on decode. Destinations
# and sources are uint8 typed array views or ArrayBuffers.

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../jsnative/hostapi
import ../bridge

proc utf8ValidBytes(s: string): bool =
  ## Strict UTF-8 check (rejects overlongs, surrogate range, code
  ## points above U+10FFFF, stray continuations). Empty is valid.
  let n = s.len
  var i = 0
  while i < n:
    let b0 = int(uint8(s[i]))
    var need = 0
    var lo = 0
    if b0 < 0x80:
      inc i
      continue
    elif b0 >= 0xC2 and b0 <= 0xDF:
      need = 1
      lo = 0x80
    elif b0 >= 0xE0 and b0 <= 0xEF:
      need = 2
      lo = 0x800
    elif b0 >= 0xF0 and b0 <= 0xF4:
      need = 3
      lo = 0x10000
    else:
      return false
    if i + need >= n:
      return false
    var cp = b0 and (0xFF shr (need + 1))
    for k in 1 .. need:
      let bx = int(uint8(s[i + k]))
      if bx < 0x80 or bx > 0xBF:
        return false
      cp = (cp shl 6) or (bx and 0x3F)
    if cp < lo or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF):
      return false
    i += 1 + need
  true

proc loneSurrogate(rt: Runtime, v: Value): bool =
  ## True when a UTF-16 string cell holds an unpaired surrogate.
  ## Latin-1 cells store bytes directly and never match the range.
  let units = stringUnitsOf(rt, v)
  var i = 0
  while i < units.len:
    let c = int(units[i])
    if c >= 0xD800 and c <= 0xDBFF:
      if i + 1 >= units.len:
        return true
      let lo = int(units[i + 1])
      if lo < 0xDC00 or lo > 0xDFFF:
        return true
      inc i
    elif c >= 0xDC00 and c <= 0xDFFF:
      return true
    inc i
  false

proc dstLength(v: Value): int =
  ## Byte length of a bytes view or ArrayBuffer (-1 otherwise).
  if isBytesValue(v):
    bytesLength(v)
  elif isArrayBufferValue(v):
    arrayBufferLength(v)
  else:
    -1

proc writeInto(rt: Runtime, dst: Value, offset: int, data: string) =
  ## Copy host bytes into a view (or a temporary full view of an
  ## ArrayBuffer) at `offset`. Bounds are checked by the caller.
  if data.len == 0:
    return
  if isBytesValue(dst):
    discard setBytes(dst, cast[pointer](addr data[0]), data.len, offset)
  else:
    let view = newUint8ArrayValue(rt, dst, 0, arrayBufferLength(dst))
    discard setBytes(view, cast[pointer](addr data[0]), data.len, offset)

init proc(module: bridge.Module) =
  exportObject:

    module.registerFn utf8EncodeInto(dst: Value, offset: int64,
        str: Value):
      ## buffer.utf8EncodeInto(dst, offset, str) -> bytes written.
      ## dst is a Uint8Array (clamped ok) or ArrayBuffer, str must be
      ## a string and lone-surrogate-free (throws otherwise).
      ## Bounds-checked.
      let n = dstLength(dst)
      if n < 0:
        return throwError(ctx,
          "buffer.utf8EncodeInto: dst must be a Uint8Array or " &
          "ArrayBuffer, got " & jsDisplayString(ctx,
            jsTypeofValue(ctx, dst)), exception, "TypeError")
      if offset < 0 or offset > n:
        return throwError(ctx,
          "buffer.utf8EncodeInto: offset out of range", exception)
      if not isStringValue(str):
        return throwError(ctx,
          "buffer.utf8EncodeInto: str must be a string, got " &
          jsDisplayString(ctx, jsTypeofValue(ctx, str)), exception,
          "TypeError")
      if loneSurrogate(ctx, str):
        return throwError(ctx,
          "buffer.utf8EncodeInto: string holds a lone surrogate",
          exception)
      let s = asString(ctx, str)
      if not utf8ValidBytes(s):
        return throwError(ctx,
          "buffer.utf8EncodeInto: string holds a lone surrogate",
          exception)
      if offset + s.len > n:
        return throwError(ctx,
          "buffer.utf8EncodeInto: destination too small", exception)
      writeInto(ctx, dst, int(offset), s)
      doubleValue(float64(s.len))

    module.registerFn utf8DecodeStrict(data: Value, start: int64,
        stop: int64):
      ## buffer.utf8DecodeStrict(data, start, end) -> string.
      ## Throws on any malformed sequence. Bounds-checked.
      let n = dstLength(data)
      if n < 0:
        return throwError(ctx,
          "buffer.utf8DecodeStrict: data must be a Uint8Array or " &
          "ArrayBuffer, got " & jsDisplayString(ctx,
            jsTypeofValue(ctx, data)), exception, "TypeError")
      if start < 0 or stop < start or stop > n:
        return throwError(ctx,
          "buffer.utf8DecodeStrict: range out of bounds", exception)
      let (ok, all) = valueBytes(ctx, data)
      if not ok:
        return throwError(ctx,
          "buffer.utf8DecodeStrict: unreadable data", exception)
      let slice = all[int(start) ..< int(stop)]
      if not utf8ValidBytes(slice):
        return throwError(ctx,
          "buffer.utf8DecodeStrict: invalid UTF-8 sequence", exception)
      hostStringValue(ctx, slice)
