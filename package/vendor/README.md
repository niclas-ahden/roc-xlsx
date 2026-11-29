# Release candidate dependencies

The candidate builds and bundles the optimized XML and ZIP packages from
relative paths. The published `roc-xml` and Unicode pins still apply.

| Source | Candidate changes |
| --- | --- |
| roc-parser 7.0.0 at `23e44a47` | The XML and parser modules reachable from XLSX at `67d81b6`, including subtree projection, source dispatch, and one-byte name handling. |
| roc-zip 0.3.0-rc5 at `0e124519` | Compact path indexing, raw bulk and streamed repack, owned directory storage, and an internal workspace for short balanced entries. |
| roc-deflate 0.6.0-rc1 at `8a2d3409` | Shared fixed Huffman tables, short-stream matchfinder reuse, and validated hash-chain updates. |
| roc-crc32 PR 1 at `857099653e2ba9064cf08dc541cea437a5c4f29c` | The slicing-by-16 implementation used in the checksum comparisons. |

Each package retains its upstream license. The package manifests also
carry the notices so normal Roc bundles include them.

The required workflow runs the combined expectations in `dev` because
Roc RC2 crashes while optimizing the full test suite. Optimized consumer
builds and the bundle check remain part of candidate validation.
