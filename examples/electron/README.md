# Electron 45.6.1 cross-compilation

`checkout.sh source` checks out Electron v45.6.1 at
`5be310e6f2e0fe786f6496fb7cfbf113f99c8139`. The checkout lives under
`.cache/electron-cross` by default. `ELECTRON_WORK_DIR` overrides that location.
The script applies the glibc 2.17 standard-stream and file-dialog header
patches to this checkout.

Run on an x86-64 Linux host with a rebuilt RCC. The default SDK location is
`~/zsdk`, with `/data/zsdk` as a fallback. `ZSDK_DIR` overrides it.

```sh
RCC="$PWD/dist/rcc-release/rcc" examples/electron/probe.sh
```

| Argument | RCC profile | Electron source exercised |
| --- | --- | --- |
| `linux` | `linux-x86_64-gnu-glibc217` | Standard file-descriptor repair, run using the profile's glibc 2.17 loader and libraries |
| `mac` | `macos-aarch64` | Objective-C++ login helper, linked against Cocoa from the macOS 27 SDK |
| `win` | `windows-x86_64-msvc` | Windows command-line quoting, linked using the Windows SDK 10.0.28000.0 and MSVC 14.50.35717 |

The default `all` runs all three probes. RCC verifies each artifact's target
format and ABI. The macOS and Windows probes require their respective operating
systems for native execution. Outputs are under `ELECTRON_WORK_DIR/probes`.

`checkout.sh sync` fetches Chromium 156.0.8078.129 and the dependencies declared
by Electron and Chromium. `checkout.sh hooks` runs the upstream setup hooks
with Node on `PATH`.

`upstream-build.sh mac|win|linux gen` generates the complete reference build
graph with Chromium's pinned LLVM. Use `build` in place of `gen` to run the
`electron:electron_dist_zip` target. For Linux, set `ELECTRON_LINUX_SYSROOT` to
a sysroot with the required desktop development packages and glibc 2.17,
including libffi and libcurl development headers, libpci and libatomic. This
build uses the sysroot's libffi via `pkg-config`.
The tested Linux sysroot uses ATK 2.38.0 built against glibc 2.17 and GLib
2.56.1, libva 2.22.0 with its DRM and X11 backends, and CUPS 2.4.18
with GnuTLS and Avahi. These supply the scrolling interfaces, VA-API
definitions, and IPP interfaces used by Chromium.
The Linux entry point applies compatibility patches to Chromium, V8, and
Node's c-ares after Electron's upstream patches have been installed. On
older glibc, c-ares calls the kernel's `getrandom` directly and retains its
existing fallback when the syscall is unavailable.
On glibc 2.17, the Wayland cursor library uses its existing anonymous-file
fallback through `XDG_RUNTIME_DIR`.
On a Linux host, the Windows entry point also installs the resource compiler
using the checksum pinned by Chromium if the dependency hooks left it absent.
This reference build is for diagnosing Chromium and SDK configuration. RCC
compatibility is verified by `probe.sh` on the source units listed above.

`rcc-build.sh linux|mac|win build` generates a separate GN graph and routes
target C, C++, and linker actions through RCC. Chromium's tools still build
Linux host utilities and run build-time generators. Set `RCC` to the
controller under test. The build uses the controller's embedded LLVM 23.1.7
resource pack directly without `RCC_GN_PACK` or prototype patches. Set
`RCC_GN_PACK` only if testing an external pack with matching Clang 23 headers
and target runtimes.

RCC `0.4.0` embeds LLVM 23.1.7 (`dad1251bcc0b96000c6dc68097b571b7de9794cb77c30c0adbd35d297de6923c`
plus RCC's integrated-cc1 patch), supports macOS 27 SDK `.tbd` (`arm64e.x1`)
files natively, honors Electron's `--target=arm64-apple-macos -mmacos-version-min=13.0`
deployment-target override above the `macos-aarch64` `11.0` floor, and validates
Windows MSVC `lld-link` `/machine:x64` and SDK/MSVC `/libpath:` roots natively.
The official Linux x64 release package (`dist/rcc-linux-x64-0.4.0.zip`) completes
the Electron 45.6.1 target compiles and distribution packaging for Linux x64
(glibc 2.17), macOS arm64 (SDK 27.0), and Windows x64 (MSVC), and passes
`verify-dist.py` including Linux glibc 2.17 Node and Chromium Xvfb browser checks.

Earlier releases (`v0.3.0`, LLVM 22.1.8) lacked macOS 27 `arm64e.x1` support,
upward macOS deployment-target overrides, and native Windows `lld-link`
`/machine:`/`/libpath:` handling, and therefore could not complete Electron 45.6.1
unchanged. Archived candidate and clean validation bundles remain preserved
under `dist/electron-45.6.1-rcc-llvm23`, `dist/electron-45.6.1-rcc-llvm23-clean`,
and `dist/electron-45.6.1-rcc-llvm23-official`.

The GN adapter omits the `stringop-overread` warning suppression on Clang 23
and keeps the deprecated-field diagnostic in WebRTC's defaulted copy
constructor as a warning during that translation unit's build.
The macOS adapter restores dyld paths in Mach-O load commands after linking,
so LLD never receives the `@` paths as response-file arguments.
On Linux hosts, the macOS build generates the disabled ReactiveObjC DTrace
probe macros from their provider files, matching the upstream GN setting.
For the MainMenu XIB, Linux hosts stage the corresponding compiled
`MainMenu.nib` from the pinned upstream Electron release. The staging script
verifies the release archive, the source XIB, and the extracted NIB against
SHA-256 pins. GN builds the executable and frameworks from source.
`ELECTRON_LINUX_SYSROOT` supplies the CentOS 7 desktop headers and shared libraries,
which `gn-tool.py` layers via `-idirafter` and `-L`/`-Wl,-rpath-link` alongside
stock RCC's embedded glibc 2.17 sysroot without requiring a customized embedded pack.
The Linux adapter uses a small set of kernel UAPI headers from Chromium's
pinned sysroot, including `linux/sync_file.h` for libsync and V4L2 capture
headers. The target C library stays at 2.17.

The build runs `verify-dist.py` on `dist.zip` after Ninja succeeds. The Linux
check inspects the imported glibc versions of every bundled ELF and runs
Electron in Node mode with the glibc 2.17 loader and libraries. Install
`patchelf` on the build host so the verifier can select the old loader in a
temporary copy while preserving Chromium's executable-relative resource paths.
Pass `--browser` to `verify-dist.py` to also launch Chromium under Xvfb, render
a page, and check that the browser and renderer both load glibc 2.17. This
check requires `xvfb-run` and `xauth`. The macOS check covers the main executable,
the Electron Framework and its menu resource. The Windows check covers the
main executable and all packaged DLLs.

On Linux, GN uses the host `llvm-mt` to merge the Windows application
manifest, which RCC then links as a resource. Set `RCC_GN_MT` to override
its executable path.
