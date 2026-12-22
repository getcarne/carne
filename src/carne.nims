--mm:arc
--threads:on
--define:boogieNoCrashHandlers
--define:features.nimcypher.nimsimd
--define:features.nimcypher.nimdynasm
--define:features.vancode.dynamic

when defined(release):
  --passC:"-O3"
