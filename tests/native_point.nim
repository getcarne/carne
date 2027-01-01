# Test-only native std/point provider exercising `exportClass`.

import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/symbols
import vancode/ffi/client

import carne/bridge

init proc(module: bridge.Module) =
  exportObject:
    module.exportClass Point(value: int):
      ## Point(value) -> point object
      let point = newObjectValue(ctx)
      setProp(ctx, point, "value", toJS(ctx, value))
      point

    module.exportClass Broken():
      ## Broken() -> invalid constructor result
      int32Value(1)
