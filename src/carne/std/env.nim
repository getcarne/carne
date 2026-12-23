# Native std/env provider for the vancode JS engine.
#
# Process environment, argv, cwd, dotenv parsing/stringifying and
# exit requests. Process argv/exit state lives in the runtime session
# (ProcessState) shared with the JS adapter. Member bodies mirror
# `src/carne/std/env.nim` (the JSC version) through the native
# bridge macros.

import std/[math, os, strutils, tables]

import pkg/openparser/dotenv

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import ../bridge

init proc(module: bridge.Module) =
  ## Builds the std/env namespace object.
  exportObject:

    module.registerFn args():
      ## env.args() -> process.argv as a fresh array
      let p = module.ctx.process
      var argv: seq[string] = @[]
      if p != nil:
        argv = p.argv
      toJS(ctx, argv)

    module.registerFn getEnv(key: string):
      ## env.getEnv("HOME") -> string | undefined
      if not existsEnv(key):
        return undefinedValue()
      toJS(ctx, getEnv(key))

    module.registerFn putEnv(key: string, value: string):
      ## env.putEnv("KEY", "value") -> undefined
      try:
        putEnv(key, value)
      except CatchableError as e:
        return throwError(ctx, "putEnv: " & e.msg, exception)
      undefinedValue()

    module.registerFn delEnv(key: string):
      ## env.delEnv("KEY") -> undefined
      try:
        delEnv(key)
      except CatchableError as e:
        return throwError(ctx, "delEnv: " & e.msg, exception)
      undefinedValue()

    module.registerFn hasEnv(key: string):
      ## env.hasEnv("KEY") -> bool
      toJS(ctx, existsEnv(key))

    module.registerFn parse(text: string):
      ## env.parse(text) -> object (with variable expansion applied)
      try:
        var local = initTable[string, string]()
        var cmdCache = initTable[string, string]()
        let obj = newObjectValue(ctx)
        discard pushRoot(ctx, obj)
        for e in parseEnv(text):
          let v =
            if e.expand: expandValue(e.value, local, cmdCache)
            else: e.value
          local[e.key] = v
          let sv = hostStringValue(ctx, v)
          discard pushRoot(ctx, sv)
          let key = internKeyZ(ctx, e.key.cstring)
          discard objectAddProperty(ctx, obj, key, sv)
          discard popRoot(ctx)
        discard popRoot(ctx)
        obj
      except CatchableError as e:
        return throwError(ctx, "parse: " & e.msg, exception)

    module.registerFn load(path: default(string, ".env"),
        override ?: bool):
      ## env.load([path][, override]) -> undefined (writes into
      ## process env, defaults to ".env")
      try:
        loadDotenv(path, override)
      except CatchableError as e:
        return throwError(ctx, "load: " & e.msg, exception)
      undefinedValue()

    module.registerFn cwd():
      ## env.cwd() -> string
      try:
        toJS(ctx, getCurrentDir())
      except OSError as e:
        return throwError(ctx, "cwd: " & e.msg, exception)

    module.registerFn stringify(value: HostValue):
      ## env.stringify(obj) -> string (dotenv text)
      if value.kind != hvObject:
        return throwError(ctx, "stringify: expected object, got " &
          hostTypeName(value), exception)
      try:
        var lines: seq[string] = @[]
        for k, v in value.objVal.pairs:
          if k.len == 0:
            return throwError(ctx, "stringify: empty key", exception)
          var valid = (k[0].isAlphaAscii or k[0] == '_')
          for c in k:
            if not (c.isAlphaNumeric or c == '_'):
              valid = false
              break
          if not valid:
            return throwError(ctx, "stringify: invalid key \"" & k &
              "\"", exception)
          var s: string
          case v.kind
          of hvString:
            s = v.strVal
          of hvInt:
            s = $v.intVal
          of hvFloat:
            if v.floatVal == trunc(v.floatVal) and
                abs(v.floatVal) < 9007199254740991.0:
              s = $(int64(v.floatVal))
            else:
              s = $v.floatVal
          of hvBool:
            s = if v.boolVal: "true" else: "false"
          of hvNull, hvUndefined:
            s = ""
          else:
            return throwError(ctx, "stringify: value for \"" & k &
              "\" must be a scalar, got " & hostTypeName(v), exception)
          var bare = s.len > 0
          for c in s:
            if not (c.isAlphaNumeric or c in {'_', '.', '/', '-', ':', '@'}):
              bare = false
              break
          if bare:
            lines.add(k & "=" & s)
          else:
            var q = newStringOfCap(s.len + 2)
            q.add('"')
            for c in s:
              case c
              of '"': q.add("\\\"")
              of '\\': q.add("\\\\")
              of '\n': q.add("\\n")
              of '\r': q.add("\\r")
              of '\t': q.add("\\t")
              of '$': q.add("\\$")
              else: q.add(c)
            q.add('"')
            lines.add(k & "=" & q)
        toJS(ctx, lines.join("\n") & (if lines.len > 0: "\n" else: ""))
      except CatchableError as e:
        return throwError(ctx, "stringify: " & e.msg, exception)

    module.registerFn exit(code ?: float):
      ## env.exit(2) -> terminates the run with exit code 2
      let p = module.ctx.process
      if p != nil:
        p.exitCode = int(code)
        p.exitRequested = true
      return throwError(ctx, "process.exit(" & $int(code) & ")",
        exception)
