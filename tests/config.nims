switch("define", "features.carne.stdlib")
switch("path", "$projectDir/../src")
switch("path", "../vendor/bigints")
--define:features.vancode.dynamic
--define:features.vancode.caseSensitive
# pkgman links datpkgr/operations (install thread pool)
switch("threads", "on")
