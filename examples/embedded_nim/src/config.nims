# Embedder-side config: dependency package configs (carne.nims) are
# not read from an external main file, so carry the defines the
# engine requires here (mirrors src/carne.nims in the carne repo).
--mm:arc
--threads:on
--define:powpowNtls
--define:features.vancode.dynamic
--define:features.vancode.caseSensitive
