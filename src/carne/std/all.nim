# Registry of native std providers available to the vancode JS engine.

import ../jsnative/hostapi

import ./path as pathNative
import ./mimetype as mimetypeNative
import ./uuid as uuidNative
import ./nanoid as nanoidNative
import ./toml as tomlNative
import ./yaml as yamlNative
import ./csv as csvNative
import ./plist as plistNative
import ./xml as xmlNative
import ./svg as svgNative
import ./html as htmlNative
import ./sql as sqlNative
import ./os as osNative
import ./env as envNative
import ./crypto as cryptoNative
import ./terminal as terminalNative
import ./diff as diffNative
import ./markdown as markdownNative
import ./gettext as gettextNative
import ./feed as feedNative
import ./css as cssNative
import ./qr as qrNative
import ./vcard as vcardNative
import ./ical as icalNative
import ./benchmark as benchmarkNative
import ./udp as udpNative
import ./tcp as tcpNative
import ./http as httpNative
import ./watcher as watcherNative
import ./ws as wsNative
import ./db as dbNative
import ./buffer as bufferNative
import ./archive as archiveNative

var registered = false

proc ensureNativeStdRegistered*() =
  if registered:
    return
  registered = true
  registerNativeStd("std/path", pathNative.install)
  registerNativeStd("std/mimetype", mimetypeNative.install)
  registerNativeStd("std/uuid", uuidNative.install)
  registerNativeStd("std/nanoid", nanoidNative.install)
  registerNativeStd("std/toml", tomlNative.install)
  registerNativeStd("std/yaml", yamlNative.install)
  registerNativeStd("std/csv", csvNative.install)
  registerNativeStd("std/plist", plistNative.install)
  registerNativeStd("std/xml", xmlNative.install)
  registerNativeStd("std/svg", svgNative.install)
  registerNativeStd("std/html", htmlNative.install)
  registerNativeStd("std/sql", sqlNative.install)
  registerNativeStd("std/env", envNative.install)
  registerNativeStd("std/os", osNative.install)
  registerNativeStd("std/crypto", cryptoNative.install)
  registerNativeStd("std/terminal", terminalNative.install)
  registerNativeStd("std/diff", diffNative.install)
  registerNativeStd("std/markdown", markdownNative.install)
  registerNativeStd("std/gettext", gettextNative.install)
  registerNativeStd("std/feed", feedNative.install)
  registerNativeStd("std/css", cssNative.install)
  registerNativeStd("std/qr", qrNative.install)
  registerNativeStd("std/vcard", vcardNative.install)
  registerNativeStd("std/ical", icalNative.install)
  registerNativeStd("std/benchmark", benchmarkNative.install)
  registerNativeStd("std/udp", udpNative.install)
  registerNativeStd("std/tcp", tcpNative.install)
  registerNativeStd("std/http", httpNative.install)
  registerNativeStd("std/watcher", watcherNative.install)
  registerNativeStd("std/ws", wsNative.install)
  registerNativeStd("std/db/driver", dbNative.install)
  registerNativeStd("std/buffer", bufferNative.install)
  registerNativeStd("std/archive", archiveNative.install)
