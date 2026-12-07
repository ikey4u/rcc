# RCC

**A relocatable, hermetic C/C++ cross-toolchain in a single binary.**

One `rcc` multicall executable statically links Clang, LLD, and llvm-ar
(LLVM 23.1.7). Headers, sysroots, and compiler-rt ship as an embedded resource
pack. First use verifies that pack and materializes an immutable, read-only
view; `cc`, `cxx`, `ld.lld` / `ld64.lld` / `lld-link`, `ar`, and `ranlib` are
hardlinks of that same controller. No system toolchain is ever invoked.

RCC does not replace Cargo or rustc, does not compile Zig, and does not ship a
Rust standard library. `cargo-rcc` is the Cargo adapter (`cargo rcc`, same role
as `cargo zigbuild`).

Design: [docs/design/ARCH.md](docs/design/ARCH.md). Per-OS matrices:
[macOS](docs/design/RCC_MACOS.md), [Linux](docs/design/RCC_LINUX.md),
[Windows](docs/design/RCC_WINDOWS.md). Delivered status and remaining work:
[docs/ROADMAP.md](docs/ROADMAP.md).

## Highlights

- **Single static binary.** One `rcc` multicall executable statically links
  Clang, LLD, and llvm-ar (LLVM 23.1.7) — no system compiler, no runtime
  dependency to install alongside it.
- **Hermetic and fail-closed.** RCC never invokes the host `clang`, `gcc`, or
  `ld`. Conflicting flags and host search-path variables (`CPATH`, `SDKROOT`,
  `LIBRARY_PATH`, `DYLD_*`, …) fail closed rather than leaking into a build.
- **Relocatable and content-addressed.** The resource pack is embedded and
  SHA-256 verified; first use materializes an immutable, content-addressed
  view, and every tool alias is a hardlink of the one controller.
- **Cross everything.** Linux (musl-static / glibc 2.17), Windows (hermetic
  MinGW gnu & gnullvm, managed MSVC), and macOS (arm64 / x86_64) targets from
  any supported host.
- **Verifiable output.** Every artifact carries a reproducible
  ToolchainIdentity; `rcc verify` checks ELF, PE/COFF, and Mach-O, and negative
  tests prove zero system compiler/linker/binutils on the sanctioned path.
- **Sysroot overlays.** Layer vendor headers and libraries onto a base sysroot
  with `rcc sysroot register-overlay`, folded into the toolchain identity and
  without raising the ABI baseline.
- **Cargo integration.** `cargo rcc` drops in as `cc` and linker; artifacts
  unwind like a plain `cargo build`.
- **External SDKs, never redistributed.** Apple and Windows/MSVC SDKs are
  discovered and validated at runtime, not packed — license-clean by design.

## Architecture

<p align="center">
  <img src="docs/assets/architecture.svg" alt="RCC architecture: tool aliases dispatch into the single static rcc controller, which drives a statically linked Clang/LLD/llvm-ar engine against an immutable content-addressed view materialized from the embedded pack, fed by the profile registry and sysroot overlays, discovering external SDKs at runtime, and emitting a verified ELF/PE/Mach-O artifact without any system toolchain." width="820">
</p>

A single `rcc` controller dispatches every tool alias through a hermetic driver
policy into the statically linked Clang/LLD/llvm-ar engine. The embedded
`.rccpack` is SHA-256 verified and materialized once into an immutable,
content-addressed view; the profile registry and any registered sysroot
overlays bind the target, and external SDKs are discovered at runtime. The
sanctioned path never touches a system `clang`, `gcc`, or `ld`.

## Controllers and targets

| Controller | Host triple | Status |
| --- | --- | --- |
| macOS arm64 | `aarch64-apple-darwin` | Delivered |
| macOS x86_64 | `x86_64-apple-darwin` | Build script wired (`scripts/build-macos-x64-release.sh`) |
| Linux x86_64 | `x86_64-unknown-linux-gnu` | Delivered |
| Linux aarch64 | `aarch64-unknown-linux-gnu` | Build script wired (`scripts/build-linux-aarch64-release.sh`) |
| Windows x86_64 | `x86_64-pc-windows-msvc` | Delivered |
| Windows aarch64 | `aarch64-pc-windows-msvc` | Build script wired (`scripts/build-windows-arm64-release.sh`) |

Targets in a typical payload (confirm with `rcc targets`):

- **Linux:** `linux-{x86_64,aarch64}-musl-static`, `linux-{x86_64,aarch64}-gnu-glibc217`
- **Windows:** hermetic `windows-x86_64-gnu`, `windows-{x86_64,aarch64}-gnullvm`; managed `windows-{x86_64,aarch64}-msvc` (caller SDK + toolset)
- **macOS:** `macos-aarch64` and `macos-x86_64`; both need an external Apple SDK off macOS

Musl artifacts are static PIE (no interpreter, no `GLIBC_`). GNU artifacts are
dynamic with `GLIBC_` ≤ 2.17. Windows gnu/gnullvm sysroots are packed
MinGW-w64. `windows-x86_64-msvc` is a managed profile: RCC ships clang-cl, the
caller supplies a Windows SDK tree and (on Windows) a VS MSVC toolset. Apple
and Windows SDKs are never redistributed.

RCC does not invoke the host `clang`, `gcc`, or `ld`.

## Build and install

Requires Rust 1.85+, CMake, and Ninja. On macOS, Xcode CLT is used only as the
build-time host linker. On Windows, building `rcc.exe` needs VS Build Tools
(the first Windows controller is MSVC-hosted).

```sh
mise setup              # cargo fetch, pinned archives; Apple SDK off macOS; Lima on macOS
mise run setup:env      # only the Apple SDK / host SDK probe (no cargo fetch)
mise release            # rebuild cargo-rcc and rcc; zip dist/rcc-{os}-{arch}-{version}.zip
mise run release:install
```

`release:install` copies into `${CARGO_HOME:-$HOME/.cargo}/bin`. Override with
GNU-make rules: `INSTALL_DIR` is the destination; `DESTDIR` is prepended.

```sh
INSTALL_DIR=/usr/local/bin mise run release:install
DESTDIR=/tmp/stage INSTALL_DIR=/usr/local/bin mise run release:install
```

A development `cargo build -p rcc` has no static LLVM engine. Cross-compiles
need the release `rcc` from `mise release`.

## C and C++

```sh
rcc targets
rcc doctor --profile linux-x86_64-musl-static

rcc cc  --profile linux-x86_64-musl-static -- hello.c -o hello
rcc cxx --profile linux-x86_64-gnu-glibc217 -- hello.cpp -std=c++20 -o hello
rcc ar  --profile linux-x86_64-musl-static -- rcs libhello.a hello.o

rcc print sysroot --profile linux-x86_64-musl-static
rcc env --profile linux-x86_64-musl-static --format cmake
rcc verify --profile linux-x86_64-musl-static hello
```

Arguments after `--` go to the bound alias. Do not restate `--target`,
`--sysroot`, or the linker: the profile owns those. Conflicting flags and host
search-path variables (`CPATH`, `SDKROOT`, `LIBRARY_PATH`, `DYLD_*`, …) fail
closed. `rcc env --format sh` emits the matching unsets.

## Sysroot overlays

An overlay layers an explicit, immutable set of target headers and libraries on
top of a base profile — for a vendor SDK, a board support package, or any extra
roots — without raising the profile's ABI baseline. Registered overlays are
content-addressed and folded into the toolchain identity, so a build's output
reflects exactly which overlays were in effect.

```sh
rcc sysroot digest --path <vendor-sysroot>
rcc sysroot register-overlay \
  --profile linux-aarch64-gnu-glibc217 \
  --path <vendor-sysroot> \
  --manifest <overlay-manifest>
rcc sysroot list --profile linux-aarch64-gnu-glibc217
```

Lookup order is explicit overlay → RCC base sysroot → external managed SDK, with
no host fallback.

## cargo-rcc

`cargo rcc` is `cargo build` with RCC as `cc` / linker. Hosts:
`aarch64-apple-darwin`, `x86_64-apple-darwin`, `x86_64-unknown-linux-gnu`,
`aarch64-unknown-linux-gnu`, `x86_64-pc-windows-msvc`, `aarch64-pc-windows-msvc`,
and `x86_64-pc-windows-gnu`. It locates `rcc` from
`--rcc`, `$RCC`, a sibling of `cargo-rcc`, `$PATH`, then `$CARGO_HOME/bin`.

```sh
rustup target add x86_64-unknown-linux-musl aarch64-unknown-linux-musl
rustup target add x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu

cargo rcc --release \
  --manifest-path examples/openssl-linux/Cargo.toml \
  --target x86_64-unknown-linux-musl
```

Linux GNU targets accept the zigbuild suffix `.2.17` on x86_64 and aarch64. Other glibc suffixes are rejected.

| Triple | Profile | Contract |
| --- | --- | --- |
| `x86_64-unknown-linux-musl` / `aarch64-unknown-linux-musl` | `*-musl-static` | `rustc-linux-musl-v0` |
| `x86_64-unknown-linux-gnu` / `aarch64-unknown-linux-gnu` | `*-gnu-glibc217` | `rustc-linux-gnu-v0` |
| `x86_64-pc-windows-gnu` / `*-gnullvm` / `*-msvc` | matching `windows-*` | `rustc-windows-v0` or `native-rcc-owned` (MSVC) |
| `aarch64-apple-darwin` / `x86_64-apple-darwin` | `macos-*` | `rustc-macos-v0` |

cargo-rcc does not choose a panic strategy. Earlier releases forced
`-C panic=abort` on Linux and Windows targets; binaries now unwind like a plain
`cargo build`, so `catch_unwind` and panicking-thread `join` recover. Set
`panic = "abort"` in the Cargo profile to keep the old behavior. On musl
targets cargo-rcc also passes `--cfg=libc_unstable_musl_v1_2_3`, derived from
the staged musl version, so the `libc` crate matches the sysroot ABI.

`rcc` and `cargo-rcc` need not come from the same release. They share only the
`rcc env --format json` schema, which grows without breaking older readers;
cargo-rcc names the side to upgrade if the schema version ever differs.

Vendored OpenSSL and bundled SQLite are the cc-rs acceptance path. Crates that
need `-lcap-ng` must supply a static library (`examples/libcap-ng-linux`).
Details: [docs/VERIFY.md](docs/VERIFY.md),
[docs/plan/LIBCAP_NG_GLIBC217.md](docs/plan/LIBCAP_NG_GLIBC217.md).

## External SDKs

Place proprietary SDKs under `$RCC_HOME_DIR/vendor/{macos,windows,msvc}`
(`--home-dir` / `RCC_HOME_DIR`; default is the platform local-data `rcc`
directory), or set `RCC_APPLE_SDK_ROOT` / `RCC_WINDOWS_SDK_ROOT` /
`RCC_MSVC_TOOLS_ROOT`. On macOS, if neither Apple path is set, RCC falls back
to `xcrun --sdk macosx --show-sdk-path`. On Windows, missing Windows SDK /
MSVC toolset paths fall back to an installed Kits tree and Visual Studio.

Linux/Windows gnu/gnullvm sysroots are inside the rcc pack. The Apple SDK is
not. Off macOS, `mise setup` (or `./scripts/setup-env.sh`) downloads phracker
MacOSX11.3.sdk and stages it into `vendor/macos`. On Windows the unpacker
flattens Darwin aliases and skips NTFS-illegal names so Clang can use the tree.

`windows-x86_64-msvc` needs a Windows Kits 10 tree and an MSVC toolset
(`RCC_WINDOWS_SDK_ROOT` / `RCC_MSVC_TOOLS_ROOT`, or `vendor/windows` and
`vendor/msvc`; real directories, not junctions). On Windows, rcc also searches
installed Kits and VS. Details: [RCC_WINDOWS.md](docs/design/RCC_WINDOWS.md).

## Check

```sh
mise check
```

Runs nightly rustfmt (`mise format`; `mise check` runs `format:check`),
`cargo test`, Clippy, and script/lock metadata. `rustfmt.toml` needs
unstable rustfmt. If a release
`rcc` is on disk, it also runs the product verify scripts (runtime is skipped
when no guest exists). To require execution on macOS:

```sh
mise setup
export RCC=/absolute/path/to/rcc
RCC_REQUIRE_RUNTIME=1 ./scripts/verify-linux-x86_64-musl.sh
RCC_REQUIRE_RUNTIME=1 ./scripts/verify-linux-x86_64-gnu.sh
```

Linux guest VMs (Homebrew `qemu-system` + Lima) are set up on macOS only.

## Limits

- Apple SDK and Windows SDK / MSVC toolset are never packed (license). Off
  macOS, `mise setup` / `scripts/setup-env.sh` stages a flattened Apple SDK
  under `$RCC_HOME_DIR/vendor/macos`. MSVC uses `RCC_WINDOWS_SDK_ROOT` /
  `RCC_MSVC_TOOLS_ROOT` or `vendor/{windows,msvc}` (real directories).
- Cross-compiled ELF/PE/Mach-O is verified on the build host; execution needs
  a matching OS or emulator (`qemu` / Lima for Linux, `wine64` for x64 PE,
  Darwin for Mach-O). `RCC_REQUIRE_RUNTIME=1` fails closed when none exists.
- Default C++ is static libc++; there is no shared `libc++.so`.
- `.rccpack` is SHA-256 checked, not publisher-signed. External packs need
  `--allow-external-pack`.
- No release code signing, notarization, or generated SBOM yet.

Release history: [CHANGELOG.md](CHANGELOG.md).
Third-party notices: [docs/THIRD_PARTY_NOTICES.md](docs/THIRD_PARTY_NOTICES.md).
License: Apache-2.0.

For release-candidate validation, see [cross-platform production review](docs/PRODUCTION_REVIEW.md).
The [upstream compatibility suite](tests/projects/README.md) builds seven pinned C/C++ projects and checks their output on Apple Silicon.
