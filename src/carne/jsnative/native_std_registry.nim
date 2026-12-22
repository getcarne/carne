# Registry of native std providers available to the vanjit JS engine.
# Ported modules live here; unported JSC-backed modules remain rejected
# by the native loader via std/catalog.nim.

import ./hostapi
import ./native_std_path as pathNative
import ./native_std_mimetype as mimetypeNative
import ./native_std_uuid as uuidNative
import ./native_std_nanoid as nanoidNative
import ./native_std_toml as tomlNative
import ./native_std_yaml as yamlNative
import ./native_std_csv as csvNative
import ./native_std_plist as plistNative
import ./native_std_xml as xmlNative
import ./native_std_svg as svgNative
import ./native_std_html as htmlNative
import ./native_std_sql as sqlNative
import ./native_std_os as osNative
import ./native_std_env as envNative
import ./native_std_crypto as cryptoNative
import ./native_std_terminal as terminalNative
import ./native_std_diff as diffNative
import ./native_std_markdown as markdownNative
import ./native_std_gettext as gettextNative
import ./native_std_feed as feedNative
import ./native_std_css as cssNative
import ./native_std_qr as qrNative
import ./native_std_vcard as vcardNative
import ./native_std_ical as icalNative
import ./native_std_benchmark as benchmarkNative
import ./native_std_udp as udpNative
import ./native_std_tcp as tcpNative
import ./native_std_http as httpNative
import ./native_std_watcher as watcherNative
import ./native_std_ws as wsNative
import ./native_std_db as dbNative
import ./native_std_buffer as bufferNative
import ./native_std_archive as archiveNative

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
