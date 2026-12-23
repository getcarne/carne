# Native std/uuid provider for the vancode JS engine.

import pkg/openparser/uuid

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

proc variantName(v: UuidVariant): string =
  case v
  of variantNCS: "ncs"
  of variantRFC4122: "rfc4122"
  of variantMicrosoft: "microsoft"
  of variantFuture: "future"

init proc(module: bridge.Module) =
  exportObject:

    module.property NIL = $nilUuid()
    module.property NAMESPACE_DNS = $nsDNS
    module.property NAMESPACE_URL = $nsURL
    module.property NAMESPACE_OID = $nsOID
    module.property NAMESPACE_X500 = $nsX500

    module.registerFn uuid1():
      ## uuid.uuid1() -> string
      toJS(ctx, $newUuidV1())

    module.registerFn v1():
      ## uuid.v1() -> string
      toJS(ctx, $newUuidV1())

    module.registerFn uuid2(domain: float, localId: float):
      ## uuid.uuid2(domain, localId) -> string
      let d = int(domain)
      let l = int64(localId)
      if d < 0 or d > 255:
        return throwError(ctx,
          "uuid2: domain out of range (0..255)", exception)
      if l < 0 or l > 0xFFFFFFFF'i64:
        return throwError(ctx,
          "uuid2: localId out of range (0..4294967295)", exception)
      toJS(ctx, $newUuidV2(byte(d), uint32(l)))

    module.registerFn v2(domain: float, localId: float):
      ## uuid.v2(domain, localId) -> string
      let d = int(domain)
      let l = int64(localId)
      if d < 0 or d > 255:
        return throwError(ctx,
          "v2: domain out of range (0..255)", exception)
      if l < 0 or l > 0xFFFFFFFF'i64:
        return throwError(ctx,
          "v2: localId out of range (0..4294967295)", exception)
      toJS(ctx, $newUuidV2(byte(d), uint32(l)))

    module.registerFn uuid3(namespace: string, name: string):
      ## uuid.uuid3(namespace, name) -> string
      try:
        toJS(ctx, $newUuidV3(parseUuid(namespace), name))
      except CatchableError as e:
        return throwError(ctx, "uuid3: " & e.msg, exception)

    module.registerFn v3(namespace: string, name: string):
      ## uuid.v3(namespace, name) -> string
      try:
        toJS(ctx, $newUuidV3(parseUuid(namespace), name))
      except CatchableError as e:
        return throwError(ctx, "v3: " & e.msg, exception)

    module.registerFn uuid4():
      ## uuid.uuid4() -> string
      try:
        toJS(ctx, $newUuidV4())
      except CatchableError as e:
        return throwError(ctx, "uuid4: " & e.msg, exception)

    module.registerFn v4():
      ## uuid.v4() -> string
      try:
        toJS(ctx, $newUuidV4())
      except CatchableError as e:
        return throwError(ctx, "v4: " & e.msg, exception)

    module.registerFn uuid5(namespace: string, name: string):
      ## uuid.uuid5(namespace, name) -> string
      try:
        toJS(ctx, $newUuidV5(parseUuid(namespace), name))
      except CatchableError as e:
        return throwError(ctx, "uuid5: " & e.msg, exception)

    module.registerFn v5(namespace: string, name: string):
      ## uuid.v5(namespace, name) -> string
      try:
        toJS(ctx, $newUuidV5(parseUuid(namespace), name))
      except CatchableError as e:
        return throwError(ctx, "v5: " & e.msg, exception)

    module.registerFn uuid6():
      ## uuid.uuid6() -> string
      toJS(ctx, $newUuidV6())

    module.registerFn v6():
      ## uuid.v6() -> string
      toJS(ctx, $newUuidV6())

    module.registerFn uuid7():
      ## uuid.uuid7() -> string
      try:
        toJS(ctx, $newUuidV7())
      except CatchableError as e:
        return throwError(ctx, "uuid7: " & e.msg, exception)

    module.registerFn v7():
      ## uuid.v7() -> string
      try:
        toJS(ctx, $newUuidV7())
      except CatchableError as e:
        return throwError(ctx, "v7: " & e.msg, exception)

    module.registerFn uuid8(data: string):
      ## uuid.uuid8(data) -> string
      try:
        toJS(ctx, $newUuidV8(parseUuid(data).bytes))
      except CatchableError as e:
        return throwError(ctx, "uuid8: " & e.msg, exception)

    module.registerFn v8(data: string):
      ## uuid.v8(data) -> string
      try:
        toJS(ctx, $newUuidV8(parseUuid(data).bytes))
      except CatchableError as e:
        return throwError(ctx, "v8: " & e.msg, exception)

    module.registerFn parse(s: string):
      ## uuid.parse(s) -> string
      try:
        toJS(ctx, $parseUuid(s))
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn isValid(s: string):
      ## uuid.isValid(s) -> bool
      toJS(ctx, isValidUuid(s))

    module.registerFn version(s: string):
      ## uuid.version(s) -> number
      try:
        toJS(ctx, int64(parseUuid(s).version()))
      except CatchableError as e:
        return throwError(ctx, "version: " & e.msg, exception)

    module.registerFn variant(s: string):
      ## uuid.variant(s) -> string
      try:
        toJS(ctx, variantName(parseUuid(s).variant()))
      except CatchableError as e:
        return throwError(ctx, "variant: " & e.msg, exception)

    module.registerFn isNil(s: string):
      ## uuid.isNil(s) -> bool
      try:
        toJS(ctx, parseUuid(s).isNil())
      except CatchableError as e:
        return throwError(ctx, "isNil: " & e.msg, exception)
