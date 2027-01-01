# Package

version       = "0.1.0"
author        = "George Lemon"
description   = "A new awesome nimble package"
license       = "MIT"
srcDir        = "src"


# Dependencies

requires "nim >= 2.2.0"
# Engine-only Carne: no --features:stdlib, so no pkg manager/std/addons.
requires "carne >= 0.2.0"
