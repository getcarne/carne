switch("path", "$projectDir/../src")
# pkgman links datpkgr/operations (install thread pool)
switch("threads", "on")
# native JS engine (jsnative) needs VanCode gradual typing
switch("define", "features.vancode.gradualTypes")
# Register backend (matches src/carne.nims + the nimble feature).
switch("define", "features.vancode.registerVm")
# JS discardable completions: bare `any`-typed statements drop their
# value in file mode (the file-mode regression test pins this)
switch("define", "features.vancode.discardAny")
# Dynamic reads resolve by name at runtime (`opcGetDyn`, nil on miss);
# without it dot reads see declaration-time field ids. Dynamic stores
# go through `opcSetDyn` (nil base throws, arrays grow, `length`
# truncates); dynamic operators go through `opcDynOp` (JS-shaped
# coercions for statically-`any` operands); undeclared reads/calls
# throw instead of degrading. JS has no UFCS, so method calls never
# resolve as `b(a)` (the parser lowers them). Must match
# src/carne.nims (binary and tests must behave identically).
switch("define", "features.vancode.dynGetField")
switch("define", "features.vancode.dynSetField")
switch("define", "features.vancode.dynOps")
switch("define", "features.vancode.patOps")
switch("define", "features.vancode.strictUndeclared")
switch("define", "features.vancode.disableUFCS")
