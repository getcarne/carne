# Native std/nanoid provider for the vancode JS engine.

import std/math

import pkg/openparser/nanoid

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

init proc(module: bridge.Module) =
  exportObject:

    module.property urlAlphabet = urlAlphabet
    module.property defaultSize = defaultSize

    module.registerFn nanoid(size: default(float, 21.0)):
      ## nanoid.nanoid([size]) -> string
      let n = int(size)
      if size != trunc(size) or n <= 0 or n > 1024:
        return throwError(ctx, "nanoid: size must be 1..1024, got " &
          $n, exception)
      try:
        toJS(ctx, nanoid(n))
      except CatchableError as e:
        return throwError(ctx, "nanoid: " & e.msg, exception)

    module.registerFn customAlphabet(alphabet: string,
        size: default(float, 21.0)):
      ## nanoid.customAlphabet(alphabet, [size]) -> string
      let n = int(size)
      if size != trunc(size) or n <= 0 or n > 1024:
        return throwError(ctx, "customAlphabet: size must be " &
          "1..1024, got " & $n, exception)
      try:
        toJS(ctx, customAlphabet(alphabet, n))
      except CatchableError as e:
        return throwError(ctx, "customAlphabet: " & e.msg, exception)

    module.registerFn nanoidNonSecure(size: default(float, 21.0)):
      ## nanoid.nanoidNonSecure([size]) -> string
      let n = int(size)
      if size != trunc(size) or n <= 0 or n > 1024:
        return throwError(ctx, "nanoidNonSecure: size must be " &
          "1..1024, got " & $n, exception)
      try:
        toJS(ctx, nanoidNonSecure(n))
      except CatchableError as e:
        return throwError(ctx, "nanoidNonSecure: " & e.msg, exception)
