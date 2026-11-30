# 跨平台发布审查记录

本轮基线为 9faad7d。目标按宿主、目标 triple、运行时契约和实际启动产物分别验收。

| 宿主 | Linux 目标 | Windows 目标 | macOS 目标 |
| --- | --- | --- | --- |
| Linux x64 | 最终候选已编译并原生运行 x64 GNU，宿主 glibc 2.41 与指定 glibc 2.17 均通过；最低内核 3.2 待验。 | 最终候选已构建 x64 GNU EXE 和 DLL，导入导出与 PE 校验通过；本次 Windows 运行回执待验。 | ARM64 探针在 macOS 27.0.1 原生通过；同机尝试 x64 探针返回 errno 86，Intel Mac 或可运行 x64 的翻译环境待验。 |
| Windows x64 | 待验 | 待验 | 待验，需要宿主可读的 Apple SDK |
| macOS ARM64 | C/C++ 夹具交叉编译为 Linux x64 GNU，在 Linux x86_64、glibc 2.41 原生运行通过。Linux sysroot 缓存使用区分大小写的 APFS。 | 两个 C/C++ 夹具生成 Windows x64 GNU PE，RCC 校验通过；Windows 原生运行待验。 | 本机 ARM64 RCC 编译并原生运行 C/C++ 夹具和七个上游项目（九个程序），错误目标响应文件被拒绝。 |

历史记录见 [ROADMAP](ROADMAP.md)。本轮 Linux ELF 的 SHA-256 为
`169e378c67acf4edf9c6888d21b6c14bfc2601815ed12844278fcd72094324a6`。
该次使用本地旧控制器 0.2.0-e7ad210 与本轮适配器，目标程序成功调用 cc-rs 和 CMake 编译的两个 C 函数并输出 rcc-release-ok。该结果只覆盖这一套输入。

## 实施记录与复核顺序

1. **缓存正确性**。glibc shim 的缓存键包含 target、工具链身份、编译器、实际编译参数和源码。unwind 归档按内容摘要隔离，两个缓存均在同一文件系统的临时目录完成写入后才发布。并发首次写入与构建失败后重试有回归测试。适配器查询 Rust 编译器时读取 RUSTC 和 CARGO_BUILD_RUSTC；补验时已改为通过 cargo-config2 一次解析 Cargo 选定的 rustc（含包装器），供 host 与 sysroot 查询共同使用。测试从嵌套成员目录读取祖先 .cargo/config.toml 中的相对编译器路径，并断言返回指定的 sysroot。
2. **命令迁移**。在 x86_64 和 aarch64 上，Cargo build 等受适配器管理的子命令接受精确的 GNU .2.17 后缀，其他版本报错。Cargo 接收到规范化的 Rust triple。
3. **构建与运行验收**。release-probe 使用宿主 build.rs、cc-rs、CMake、Ninja 和目标静态库。构建端必须通过 doctor、Cargo 构建和 rcc verify。目标端验证可执行文件摘要、退出码和输出。构建及运行分别写出 build.json 和 run.json；没有目标端回执的组合仍待验。
4. **SDK**。Apple 目标在非 Darwin 宿主上需要用户提供扁平化 SDK 并设置 RCC_APPLE_SDK_ROOT。Windows MSVC 需要 RCC_WINDOWS_SDK_ROOT 和 RCC_MSVC_TOOLS_ROOT。用同一候选控制器运行 doctor --profile PROFILE。对包含 macOS x64 的发行包，在完整构建时设置 RCC_REQUIRE_DARWIN_X64=1，同时检查成品 rcc targets 的 IN_PAYLOAD。该开关作用于 Darwin 内建库暂存步骤，复用旧 pack 不会补入切片。
5. **发行物**。package-release.sh 使用规范化 ZIP 条目，按实际归档生成 CycloneDX 1.5 清单，含两个程序、嵌入 pack 和其中的文件哈希。相同二进制输入的 ZIP 可复现性已用小型夹具测试。设置 RCC_RELEASE_SIGNING_KEY 后用 OpenSSL 对清单签名，verify-release.py 同时检查签名和归档摘要。本地临时密钥正例和替换 ZIP 的反例已通过。生产密钥、公钥分发、Apple notarization、Windows Authenticode、全链路源码重构复现及 CVE 处置仍需发行方验证。
6. **真实项目迁移**。探针补上 cc-rs 与 CMake 组合。现有 OpenSSL、SQLite、libcap-ng 脚本继续用于大型依赖验收。业务项目的 Cargo 配置、bindgen/libclang、pkg-config、DLL 和 framework 仍须逐项目留存证据。

## 复现

需要 Python 3.11+、CMake、Ninja、Cargo 和对应 target 的 rust-std。指定尚不存在的输出目录。使用从同一候选包解出的两个程序，以及目标 profile 对应的 SDK。

```sh
cargo test --workspace --locked --offline
cargo clippy --workspace --all-targets --all-features --locked --offline -- -D warnings
python3 scripts/release-probe.py build linux-x86_64-gnu-glibc217 evidence --rcc ./tools/rcc --adapter ./tools/cargo-rcc
# 将 evidence 整个目录传到目标操作系统，保留可执行位
python3 scripts/release-probe.py run evidence
```

release-matrix.yml 可对指定 release tag 执行三种宿主和三个代表性目标的九组合验收。候选 tag 需要三个宿主的 ZIP、同名 .cdx.json 和 .cdx.json.sig。仓库变量 RCC_RELEASE_PUBLIC_KEY 存放独立信任的 PEM 公钥。RCC_LINUX_RUNNER 和 RCC_WINDOWS_RUNNER 可指定配有 SDK、gh、unzip 和构建依赖的受控 runner 标签。每个组合独立保存运行回执。工作流尚未在线运行；工作流覆盖的 Windows 目标是 x64 GNU，macOS 同时覆盖 ARM64 与 x64（共十二个任务组合），Linux 是 x64 GNU。其他架构、ABI 和最低系统版本使用对应目标机单独验收。

代码入口见 [Cargo 适配器](../crates/cargo-rcc/src/main.rs)、[验收工具](../scripts/release-probe.py)、[候选矩阵](../.github/workflows/release-matrix.yml)和[打包脚本](../scripts/package-release.sh)。

## 最终复核

在 Linux 复现并修复了两个连续的 macOS x64 暂存错误。LLVM 的 Darwin CMake 配置在非 Darwin 宿主上无法通过 xcrun 获得 SDK 版本；现在使用所提供 SDK 的 SDKSettings.json 和对应 LLVM 工具。随后 llvm-lipo 无法直接合并现有单切片 universal archive；现在先提取 ARM64，再与编译产生的 x86_64 薄归档合并。使用本机 macOS 11.3 SDK，llvm-lipo -archs 确认同时有 x86_64、arm64。直接用 Clang/LLD 链接引用 __divti3 的 x64 程序得到 Mach-O 64-bit x86_64 executable。该检查覆盖暂存及链接；带新 pack 的 RCC 候选及目标 macOS 实际执行仍待验证。

最终工作区离线测试 152 项通过，所有目标和特性的 Clippy 通过。已运行归档可复现性、签名、篡改拒绝和 Linux GNU 端到端探针。尚未使用生产密钥，也未向外部服务发布产物。


## 当前源码候选包复验

使用当前 rcc-pack 创建新 pack，在原有 profile 基础上加入 macos-x86_64 和 host-macos-x86_64，再用本机已有 LLVM 引擎重链接当前 RCC。构建 release 适配器，从 ZIP 解包至新目录，使用独立冷缓存。两个程序的版本均为 `0.2.0-9faad7d+dirty`。

| 输入 | SHA-256 |
| --- | --- |
| Linux x64 候选 ZIP | 7258b6e07d09e2777d20efdf1c3df2292e3a5de32feffae9198ebfa8891e2d58 |
| 新 pack | dfdbc77ff966eed866d5c0a43c7f4c320484aaa3ef342018c64b7373babab8d8 |
| 解包后的 rcc | 5b78f8852efbfce02969d574d74f801e2fe180a57962a0025f602918668015e5 |
| 解包后的 cargo-rcc | 7c2f9654d62c684cf7f846f805b7d673844357c56dd294c414f896a8d3b306f0 |

探针的构建端还需要可加载的 libclang 和 pkg-config（或 pkgconf）。可通过 LIBCLANG_PATH 指定宿主的 libclang 目录。bindgen 以 Rust target triple 及 RCC_TARGET_SYSROOT 解析含 stdint.h 的头文件；pkg-config 的目标级搜索路径提供计算结果必需的 C 宏。Windows 程序调用旁加载 DLL，Darwin 程序调用 CoreFoundation。设置 RCC_LINUX_TARGET_RUNNER、RCC_WINDOWS_TARGET_RUNNER 或 RCC_MACOS_TARGET_RUNNER、RCC_MACOS_X64_TARGET_RUNNER 可以让 CI 将产物送至指定版本的执行机。执行机须能运行工作流使用的 GitHub Actions、Python 和 shell。

### 宿主视图修复及第二轮候选

首轮当前源码候选成功运行 Linux x64 GNU 探针，并使用 pack 中的 glibc 2.17 加载器和库再次运行成功。构建 macOS x64 时发现，适配器准备宿主 build.rs 所需的 host-linux-x86_64-gnu-glibc217 视图会查找 sysroots/host-linux-x86_64-gnu-glibc217，而发行资源实际位于 sysroots/linux-x86_64-gnu-glibc217。这也会影响 Linux 宿主上的其他交叉目标。

修复点包括 sysroot 选择、C++ 头文件选择和 view/doctor 共用的包文件过滤器。显式宿主目录优先，同 ABI 的目标目录可共享，其他架构目录不可见。新增的回归用例验证了上述共享与架构隔离。第二次候选重链接后重新打包，从独立目录解包并重建缓存。ZIP SHA-256 为 `96a3e52bdddec6c4defec3896bde782e4c00c94b790fb8badddb388897cc3946`，控制器为 `9de18a38379b8acec87d45d530e75e8050c843fe6cbb3030e5aad9c01d78588f`，pack 和适配器摘要见上表。

注册表声明 Linux x64 GNU 使用 glibc 2.17、最低内核 3.2，macOS x64 最低 10.12，macOS ARM64 最低 11.0，Windows x64 GNU 最低 10.0。Linux 基线执行可以使用下列命令；回执包含实际内核、libc 版本、加载器摘要和每个共享库的解析路径。此方式复核用户空间，最低内核需对应的 VM 或原生执行机。

```sh
python3 scripts/release-probe.py run evidence --glibc-libdir "$RCC_STAGE_DIR/sysroots/linux-x86_64-gnu-glibc217/lib64"
```

第二轮在 Linux 上用同一候选控制器及适配器完成 Linux ELF 和 x64 Mach-O 的正常 Cargo 构建。Mach-O 的 LC_VERSION_MIN_MACOSX 为 10.12，依赖包括 CoreFoundation 和 libSystem；Linux 在宿主 glibc 2.41、指定 glibc 2.17 两次均输出 rcc-release-ok。Windows 的 CMake 阶段生成 DLL 和 GNU import library，cc-rs 随后传入 x86_64-pc-windows-gnu，RCC 注入的是 x86_64-w64-windows-gnu。策略误拒绝了这一重复目标声明。修复限制在该确切别名上，实际传给编译器的唯一目标仍是 RCC 注入的值，换架构和换 MSVC ABI 的反例仍被拒绝。

第三轮 ZIP SHA-256 为 `facaebaa3d84bfb75df315931c7c67ccbbe833c591319c06b2a20034756e99d7`，控制器为 `fb4a9cda63523e84097c747ba7e870e17366c158ab89ef304f4ec62e75b2a6d5`。已将 ZIP 和两个解包程序逐一与 CycloneDX 中的摘要比对。当前源码工作区离线测试 155 项通过，Clippy 全目标、全特性通过。

### 最终候选的验收结果

| 构建方向 | 探针 SHA-256 | 实际证据 |
| --- | --- | --- |
| Linux → Linux x64 GNU | 1a0c8dff11460070224269cf0c56cd1e0fe021be3eb36d7b67c5058e16d64a3e | rcc verify 通过；Linux 6.12.107 原生执行成功；另外使用指定 glibc 2.17 加载器并核对每个动态依赖来源后执行成功。 |
| Linux → macOS x64 | 86fe8c59b989feeceb94a7b21cadcb55120e244a4ca228487fb0c42a24f31072 | rcc verify 通过；llvm-objdump 确认 LC_VERSION_MIN_MACOSX 10.12 和 CoreFoundation framework。在 macOS 27.0.1 ARM64 实测启动失败，系统返回 Bad CPU type in executable；Intel Mac 待验。 |
| Linux → Windows x64 GNU | f12c405bbff8cfb677b154e9d0be66b9ca0bfc81cb2a303c551559575d6510f3 | EXE 与 DLL 均通过 rcc verify；llvm-readobj 核实 EXE 从 rcc_probe_dll.dll 导入 rcc_dll_value，DLL 导出同名函数。DLL SHA-256 为 c12a3c5f621448c6af0374ac54caa38eae187bd8d4676eb064d8af01b2e09392。无当前候选的 Windows 原生运行回执。 |

三个产物均从同一份解包后的第三轮候选构建，包含目标 bindgen、pkg-config、cc-rs 和 CMake 探针。每个目标的 evidence ZIP 包含构建回执。解包目标 evidence ZIP，在目标机执行 `python3 release-probe.py run evidence` 会再次核对哈希、加载 DLL 或 framework 并写入 run.json。后续通过 MCP 在 macOS 27.0.1 ARM64 上完成实机补验；Windows 原生回执仍待验。Linux 最低内核仍待对应 VM 或机器验证。


### macOS 27.0.1 Apple Silicon 实机补验

同一 Linux x64 第三轮候选完成两个架构的构建。上传后在目标机重算程序 SHA-256，均与本地构建记录匹配。ARM64 程序在 Mac 上输出 `rcc-release-ok` 并以 0 退出，覆盖探针中实际调用的 CoreFoundation 函数。x64 程序在启动时收到 errno 86，独立执行 `arch -x86_64` 系统命令也失败；Intel 硬件及可用翻译环境下的程序行为仍待验证。目标机自带 Python 3.9.5，验收脚本的 SHA-256 计算已兼容该版本。

[ARM64 原生运行回执](evidence/macos-aarch64-run.json) · [x64 启动失败回执](evidence/macos-x86_64-run.json)

### 上游项目兼容性验收

Linux x86_64 从当前工作区重链 RCC，使用基线提交 `9faad7d20f33c4d6d674615ac0ee920517e18581` 及工作区修改。控制器 SHA-256 为 `bad7234a54868547b268c5dabff6829c28d0ef73e7e0a944a44bd064cecd1ce6`，内嵌 pack SHA-256 为 `dfdbc77ff966eed866d5c0a43c7f4c320484aaa3ef342018c64b7373babab8d8`。此次构建使用 Clang/ld64.lld 22.1.8、macOS SDK 11.3、CMake 3.31.6、Ninja 1.12.1、Meson 1.7.0、GNU Make 4.4.1、GN 2595 (0035961837fb) 和 llvm-nm 19.1.7。

七个锁定工程生成九个可执行文件，均经 RCC 校验为 ARM64 Mach-O。逐个读取 Mach-O load command 得到最低 macOS 11.0。Apple Silicon 目标机在 macOS 27.0.1 上通过全部七项功能检查。最低版本 11.0 上的实际运行，以及其余宿主与目标组合的上游项目运行，均待验证。该轮使用重链后的本地控制器，发布工作流中的签名 ZIP 路径尚待线上运行。

| 构建或运行时发现 | 改动与验收 |
| --- | --- |
| Protobuf 链接时找不到部分 libc++ 符号 | macOS 优先使用 SDK 提供的 libc++ 头文件以匹配 SDK 的导出符号，缺失时回退 pack 中的头文件。单元测试覆盖这两种 SDK 布局，实机 protoc 已完成代码生成与消息编解码。 |
| Meson 查询链接器版本时 RCC 拒绝单独的 `-Wl,--version` | 将独立查询转给该 profile 绑定的链接器。FreeType 的 Meson 配置识别出 ld64.lld 22.1.8，并在 Mac 上通过字形渲染。 |
| FFmpeg 在 Linux 探测 Mach-O 符号时产生错误的汇编符号前缀 | 配置显式使用 llvm-nm。arm64 汇编参与链接，实机通过 WAV/PCM 与 FFV1/AVI 往返。 |
| 历史 PDFium 构建图使用旧 GN 语法 | 在临时源码中迁移 Apple framework 声明、移除源文件清单里的 JPEG makefile。沿用上游渲染源码与依赖目标，实机通过 PDF 像素检查。 |

[七个项目的版本、构建入口与复现步骤](../tests/projects/README.md) · [Mac 原生功能回执及九个产物的 SHA-256](evidence/upstream-compat-macos-arm64.json)

### Linux 构建的 macOS ARM64 宿主 RCC

控制器从 Linux x86_64 上的当前工作区交叉链接。源码基线为 `9faad7d20f33c4d6d674615ac0ee920517e18581`，含工作区修改；Rust 为 1.99.1。构建复用了先前基于 SDK 11.3 编译的 Darwin LLVM 22.1.8 静态引擎，以及 macOS 资源包。此次控制器最终链接使用 zsdk 提交 `dcc6421707224f663d4e5eb42843c510b2c1ba8a` 中的 macOS 27.0 SDK。Mach-O 的 LC_BUILD_VERSION 记录 SDK 27.0 和 minos 11.0。SDK 自身声明最低部署版本 12.0，实际运行验证的系统为 macOS 27.0.1。

原始 SDK 中的 `arm64e.x1` TBD 标签导致 LLVM 22 在 Linux 交叉链接及 Mac 原生链接时均报 unknown architecture。两端各自在独立副本中过滤该扩展目标，分别处理了 3,635 个 TBD 文件。原 SDK 和 Xcode 安装保留。Mac 对接收的控制器验签成功，SHA-256 与 Linux 产物一致，为 `9ca8c53c51c7fb6fc788c7627c83c66cc5989e0a80e5a3a9959aff78f6945c8c`。doctor 返回 aarch64-apple-darwin、静态引擎和内嵌 pack。Mac 留存的候选目录包含 `rcc` 和 `MacOSX27.0.sdk`。将 RCC_APPLE_SDK_ROOT 指向这里的 SDK，已从该路径重新编译并执行 C 夹具。

Mac 在本机用该 RCC 编译 tests/fixtures 中的 C 与 C++，两个程序分别输出 `rcc-c-ok` 及 `rcc-cxx-ok:10`。错误架构响应文件返回 78。相同夹具交叉编为 Linux x64 GNU 及 Windows x64 GNU。默认大小写不敏感缓存解包 Linux sysroot 时出现 xt_CONNMARK.h/xt_connmark.h 冲突，换用区分大小写的 APFS 缓存重试成功。两份 ELF 回传 Linux 后通过摘要与原生运行检查，两份 PE 通过 RCC 校验，Windows 原生运行待验。

[SDK 处理和交叉构建复现命令](design/CROSS_BUILD.md#sdk-27-and-llvm-22)

Mac 从外部缓存中的锁定源码离线编译七个上游项目。最终复测 7/7 通过，九个程序的构建回执均指向同一个 macOS RCC 摘要。FFmpeg 完成 PCM、FFV1 往返，PDFium 完成 444 步 GN/Ninja 构建并通过像素检查。XZ 原先由 Autoconf 选用调试构建选项，使部分编译并链接的配置探测由于缺少 dsymutil 而失败；显式使用 Release 的 CFLAGS=-O2 后 pthread 探测和压缩往返均通过。本轮没有验证 dSYM 生成。

九个测试程序实际使用兼容副本中的 SDK 27.0 头文件及库。otool 读取其 LC_BUILD_VERSION 得到 minos 11.0、sdk 11.0；该 sdk 字段与实际 SDK 输入有差异。这与宿主控制器自身正确记录 sdk 27.0 的交叉链接属于两条不同的链接路径。所有 Mac 原生验证都在 27.0.1 完成。

[Mac 宿主完整回执（构建主机、版本、摘要、跨目标结果与最低系统标记）](evidence/macos-arm64-host-acceptance.json)
