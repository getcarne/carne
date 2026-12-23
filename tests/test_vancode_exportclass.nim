import std/unittest

import carne/runtime
import carne/bridge
import ./native_point

registerNativeStd("std/point", install)

test "nativebridge exportClass creates checked constructors":
  check runCodeEx(
    "const {Point} = require('std/point'); " &
    "const p = new Point(42); (p instanceof Point) + ':' + p.value").output == "true:42"
  check runCodeEx(
    "try { new (require('std/point').Point)(); 'no' } " &
    "catch (e) { e.constructor.name + ':' + e.message.split('\\n')[0] }").output ==
    "TypeError:Point: expected 1 argument(s), got 0"
  check runCodeEx(
    "try { new (require('std/point').Broken)(); 'no' } " &
    "catch (e) { e.constructor.name + ':' + e.message.split('\\n')[0] }").output ==
    "TypeError:Broken: constructor must return an object"
  check runCodeEx(
    "const P1 = require('std/point').Point; " &
    "const P2 = require('std/point').Point; P1 === P2").output == "true"
