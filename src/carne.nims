switch("path", "../vendor/bigints")
--mm:arc
--threads:on
--define:boogieNoCrashHandlers
--define:features.nimcypher.nimsimd
--define:features.nimcypher.nimdynasm
--define:powpowNtls
--define:features.vancode.dynamic
--define:features.vancode.caseSensitive

when defined(release):
  --passC:"-O3"
  # Release builds link the vancode backend in-process instead of
  # dlopen'ing dist/libvancode.dylib (see ffi/client.nim); debug
  # builds keep the dynlib flavor for fast backend iteration.
  --define:vancodeStaticLink
  # Native addons built against a static host resolve the backend
  # C ABI from the host executable, so export its symbols.
  when defined(macosx):
    --passL:"-Wl,-export_dynamic"
  elif defined(linux):
    --passL:"-Wl,--export-dynamic"
