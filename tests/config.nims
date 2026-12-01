switch("path", "$projectDir/../src")
# pkgman links datpkgr/operations (install thread pool)
switch("threads", "on")
# native JS engine (jsnative) needs VanCode gradual typing
switch("define", "vancodeGradualTypes")
