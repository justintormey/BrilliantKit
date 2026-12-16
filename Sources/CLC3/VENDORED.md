# Vendored: liblc3

- Upstream: https://github.com/google/liblc3
- Commit: `f9c127fd35975a0494b9e187589501ee984dc4b6` (2026-10-23, `main`; the v1.1.3 tag has a link error in `lc3_frame_block_bytes` and lacks `lc3_encoder_disable_ltpf`)
- Licence: Apache-2.0, text in `LICENSE` (copied from upstream). Per-file headers kept.
- Changes: none. Every file is byte-for-byte the upstream file.
- Copied: `include/lc3.h`, `include/lc3_private.h`, `src/*.c`, `src/*.h`, `LICENSE`.
- Left out: `include/lc3_cpp.h` (C++; SwiftPM's umbrella header would pull it into the C module and the build fails on `<cassert>`), `src/makefile.mk`, `src/meson.build`, and the rest of the upstream tree (tables, tests, Python, wasm, zephyr).
- Build settings (`Package.swift`): `LC3_PLUS=0`, `LC3_PLUS_HR=0` (Bluetooth LC3 only: 7.5/10 ms frames up to 48 kHz). No `-ffast-math`, no unsafe flags.

Re-vendor (from a clone of upstream next to this repo):

```sh
git -C liblc3 checkout <sha>
cp liblc3/include/lc3.h liblc3/include/lc3_private.h Sources/CLC3/include/
cp liblc3/src/*.c liblc3/src/*.h Sources/CLC3/src/
cp liblc3/LICENSE Sources/CLC3/
```

Then update the commit above and in `THIRD_PARTY_NOTICES.md`.
