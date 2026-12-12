switch("path", "$projectDir/../src")
# pkgman links datpkgr/operations (install thread pool)
switch("threads", "on")
# native JS engine (jsnative) needs VanCode gradual typing
switch("define", "vancodeGradualTypes")
# JS discardable completions: bare `any`-typed statements drop their
# value in file mode (the file-mode regression test pins this)
switch("define", "features.vancode.discardAny")
