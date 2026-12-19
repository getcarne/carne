--mm:arc
--threads:on
--define:boogieNoCrashHandlers
--define:features.nimcypher.nimsimd
--define:features.nimcypher.nimdynasm
--define:features.vancode.dynGetField
--define:features.vancode.dynSetField
--define:features.vancode.dynOps
--define:features.vancode.patOps
--define:features.vancode.strictUndeclared
--define:features.vancode.disableUFCS
--define:features.vancode.discardAny
--define:features.vancode.gradualTypes
--define:features.vancode.jit
--define:features.vancode.registerVm

when defined(release):
  --passC:"-O3"