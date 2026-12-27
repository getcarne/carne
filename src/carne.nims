switch("path", "../vendor/bigints")
--mm:arc
--threads:on
--define:boogieNoCrashHandlers
--define:features.nimcypher.nimsimd
--define:features.nimcypher.nimdynasm
--define:features.vancode.dynamic
--define:features.vancode.caseSensitive

when defined(release):
  --passC:"-O3"
