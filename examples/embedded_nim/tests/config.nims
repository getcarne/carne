switch("path", "$projectDir/../src")
# Same embedder defines as ../src/config.nims (package configs of
# dependencies are not read from this project's main files).
--mm:arc
--threads:on
--define:powpowNtls
--define:features.vancode.dynamic
--define:features.vancode.caseSensitive
