# Rosette vendor record

This directory contains a source-only pin of Valve's MIT-licensed
`dxil-spirv` project and the source dependencies required by its C API build.
It is not copied from a dirty working tree.

- Upstream: `https://github.com/HansKristian-Work/dxil-spirv`
- Commit: `b540c8a2484eecc7c2155994c806bbd8a8706f41`
- Nested `dxbc-spirv`: `d82d9eaa6cab5c7277a6839f328e1b4d2f146894`
- Nested `SPIRV-Headers`: `c63848ecf2200425511319fd8bf2c17b751e501e`
- Upstream license: `LICENSE.MIT`; nested notices remain in their directories.

Rosette's package disables the optional CLI, fuzzing, test, and native-LLVM
builds. No game shader or proprietary title file is included here.
