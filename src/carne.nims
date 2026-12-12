--mm:arc
--threads:on
--define:boogieNoCrashHandlers
--define:features.nimcypher.nimsimd
--define:features.nimcypher.nimdynasm
--define:features.vancode.dynGetField
--define:features.vancode.disableUFCS
--define:features.vancode.discardAny
--define:vancodeGradualTypes
--define:vancodeJitNim

when defined(release):
  --passC:"-O3"