# Package

version       = "0.2.0"
author        = "George Lemon"
description   = "JavaScript runtime in Nim (pure-Nim vancode engine)"
license       = "MIT"
srcDir        = "src"
bin           = @["carne"]
binDir        = "bin"


# Dependencies

requires "nim >= 2.2.0"
requires "vancode >= 0.5.13"
# Engine-only dependencies (jsnative): the JS engine embeds without the
# pkg manager or std providers behind the `stdlib` feature.
requires "powpow >= 0.3.0[ntls]"
requires "voodoo >= 0.2.3"
requires "openparser >= 0.4.12"

feature "stdlib":
  requires "datpkgr >= 0.1.15"
  requires "nimcypher >= 0.5.2"
  requires "marvdown >= 0.2.7"
  requires "mimedb >= 0.1.5"
  requires "multipart >= 0.1.4"
  requires "pluginkit >= 0.2.0"
  requires "archive >= 0.1.1"
  requires "semver >= 1.2.3"
  requires "db_connector >= 0.1.0"
  requires "sweetsyntax >= 0.2.5"
  requires "squeezy >= 0.1.1"
