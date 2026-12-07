# Changelog

All notable changes to RCC are documented in this file. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and RCC follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.4.0] - 2026-12-07

### Changed

- Upgraded the statically linked Clang/LLD/llvm-ar engine and embedded resource packs from LLVM 22.1.8 to **LLVM 23.1.7**, natively supporting macOS 27 SDK `.tbd` (`arm64e.x1`) stubs and removing the LLVM 22 `arm64e.x1` backport patch.

### Added

- Native macOS deployment-target floor enforcement and upward override: requests via `-mmacos-version-min=` / `-mmacosx-version-min=` below the profile floor clamp back to the floor, while valid versions at or above it update both `-mmacosx-version-min=` and `--target=<arch>-apple-macosx<ver>` (accepting canonical `arm64-apple-macos`), with matching `ld64.lld` `-platform_version` and `-macosx_version_min` floor validation.
- Windows MSVC `lld-link` support in `rcc` and `cargo-rcc`: `cargo-rcc` selects `ToolKind::Linker` (`lld-link`) for `*-pc-windows-msvc` hosts and targets, `layout` injects the bound MSVC toolset and Windows SDK `/libpath:` directories (including `clang_rt` builtins) while bypassing `/libpath:` injection in `/lib` archive mode, `dispatch` validates profile-matching `/machine:` / `-machine:` arguments, and `policy` decodes UTF-16LE and UTF-16BE BOM response files.
- Pure-Python RPM/cpio archive extraction fallback (`scripts/lib/extract-rpm.py`) when `rpm2cpio`/`cpio` or `bsdtar` are unavailable.
- Electron 45.6.1 three-platform (Linux x86_64 glibc 2.17, macOS arm64, Windows x64 MSVC) cross-compilation example and verifier (`examples/electron/`).

### Fixed

- Built Linux musl and Windows gnullvm AArch64 `compiler-rt` builtins with `-DCOMPILER_RT_BAREMETAL_BUILD=OFF` so LLVM 23 defines `__arm_sme_state` and avoids missing symbols on AArch64 links.
- Built thin `arm64` and `x86_64` Darwin `compiler-rt` slices (`stage-darwin-compiler-rt.sh`) and combined universal `libclang_rt.osx.a` via `llvm-lipo` on Linux hosts.
- Used `zstd --long=31` when unpacking Windows LLVM release archives so LLVM 23 `.tar.zst` bundles extract reliably.
- Cleared ambient `RCC_*` path overrides in `provider` unit tests so `scripts/check.sh` succeeds when external SDK environment variables are set.

## [0.3.0] - 2026-11-30

### Added

- Accept the Cargo Linux GNU target suffix `.2.17` for the supported x86_64 and AArch64 glibc 2.17 profiles.
- Package each host's controller and Cargo adapter with a CycloneDX inventory. Release tooling supports signing and verifying the inventory.
- Add release probes for bindgen, pkg-config, Windows DLLs and Apple frameworks, and a seven-project C/C++ compatibility suite with pinned source archives.

### Fixed

- Resolve the active Rust compiler from Cargo configuration and isolate cached glibc compatibility objects by build inputs.
- Support Meson's linker version probe, use the macOS SDK's matching libc++ headers when available, and stage Darwin runtime slices for Intel and Apple Silicon targets.
- Provide an SDK staging helper for standard ARM64 and x86_64 builds with macOS SDK 27 and LLVM 22.

## [0.2.0] - 2026-10-31

### Added

- **Sysroot overlay provider.** New `rcc sysroot register-overlay`,
  `rcc sysroot list`, and `rcc sysroot digest` subcommands let a profile be
  extended with vendor header/library/framework roots without rebuilding the
  base toolchain. Overlay roots are injected ahead of the base sysroot for
  gcc-style `cc`/`cxx` drivers (`-isystem` / `-L` / `-iframework` + `-F`), each
  overlay is content-addressed by a symlink-rejecting tree digest, and every
  registered overlay is folded into the toolchain identity so a new overlay
  yields a new immutable view. Lookup order is explicit overlay → RCC base
  sysroot → external managed SDK, with no host fallback.
- Overlay manifest schema (`OverlayManifest`) with validation that rejects
  raising the ABI baseline and rejects unsafe paths.
- **Per-profile view materialization.** A view now extracts only the requested
  profile's sysroot plus the shared payload, instead of the whole pack. This
  lets the macOS and Windows controllers materialize views on their default
  case-insensitive filesystems (APFS, NTFS): whole-pack extraction previously
  failed because the packed Linux kernel headers carry case-only filename
  variants (`xt_CONNMARK.h` vs `xt_connmark.h`) that cannot coexist there.
- **Linux-hosted cross builds of the macOS and Windows controllers.** The
  macOS (`aarch64-apple-darwin`) and Windows (`x86_64-pc-windows-msvc`)
  controllers can now be built on a Linux host — the patched LLVM engine is
  cross-compiled with clang/clang-cl + ld64.lld/lld-link against a staged Apple
  SDK and a Windows SDK/MSVC toolset. `build.rs` gained opt-in cross hooks
  (`RCC_LLVM_CONFIG`, `RCC_LLVM_SYSTEM_LIBS`, `RCC_ENGINE_EXTRA_CXXFLAGS`).

### Fixed

- Windows MSVC-toolset discovery (`provider.rs`) had a latent type error that
  only compiled when targeting Windows; it now builds.

### Verified

- Overlay compile/run/verify acceptance passes on all three platforms, each
  artifact cross-compiled on Linux and run on the matching native host:
  Linux (`linux-x86_64-musl-static`, ELF), Windows (`windows-x86_64-gnu`,
  PE32+ x86-64), and macOS (`macos-aarch64`, Mach-O arm64). In each case the
  compile fails without the overlay (missing header) and succeeds after
  registration, the artifact passes `rcc verify`, and running it prints
  `vendor_answer=42` (exit 0).
- The Linux-cross-built macOS and Windows controllers run on their native hosts
  and pass the full overlay acceptance on default (case-insensitive) APFS/NTFS.

### Documentation

- Rewrote `README.md` with a feature-highlight overview and a hand-crafted SVG
  architecture graph (`docs/assets/architecture.svg`).
- Translated all design and plan documents to English.

## [0.1.0] - 2026-09-25

### Added

- Initial pre-release. Single static multicall `rcc` binary with statically
  linked Clang / LLD / llvm-ar (LLVM 22.1.8), embedded `.rccpack`,
  content-addressed cache, immutable read-only views, hermetic driver policy,
  ELF / PE-COFF / Mach-O verifiers, the control-layer CLI, the target profile
  registry, and the `cargo-rcc` adapter. Host controllers for macOS AArch64,
  Linux x86_64, and Windows x86_64-msvc.

[0.4.0]: https://github.com/ikey4u/rcc/releases/tag/v0.4.0
[0.3.0]: https://github.com/ikey4u/rcc/releases/tag/v0.3.0
[0.2.0]: https://github.com/ikey4u/rcc/releases/tag/v0.2.0
[0.1.0]: https://github.com/ikey4u/rcc/releases/tag/v0.1.0
