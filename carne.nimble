# Package

version       = "0.2.0"
author        = "George Lemon"
description   = "JavaScript runtime in Nim (pure-Nim vancode engine)"
license       = "MIT"
srcDir        = "src"
bin           = @["carne"]
binDir        = "bin"


# Dependencies

requires "nim >= 2.2.12"
requires "datpkgr >= 0.1.13"
requires "vancode >= 0.5.4"
# bigints is vendored in vendor/bigints (see src/carne.nims path switch)

requires "nimcypher >= 0.2.5"
requires "openparser >= 0.4.1"
requires "marvdown >= 0.2.7"
requires "mimedb >= 0.1.4"
requires "powpow >= 0.3.0[ntls]"
requires "multipart >= 0.1.4"
requires "pluginkit >= 0.2.0"
requires "archive >= 0.1.0"
requires "semver >= 1.2.3"
requires "db_connector >= 0.1.0"
requires "sweetsyntax >= 0.2.5"
requires "squeezy >= 0.1.1"
requires "voodoo >= 0.2.2"
requires "thetos >= 0.11.0"
