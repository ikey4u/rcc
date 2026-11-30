# 上游项目兼容性测试

这组用例从锁定的源码构建实际的 C/C++ 工具，再到目标系统验证输出。构建与运行可以在两台机器上完成。已实测 Linux x86_64 → macOS ARM64，以及 macOS ARM64 → macOS ARM64。后一轮在 Mac 本机使用从 Linux 交叉链接的 RCC 编译全部项目。[Mac 宿主回执](../../docs/evidence/macos-arm64-host-acceptance.json)

| 项目 | 锁定版本 | 实际构建入口 | 目标机验收 |
| --- | --- | --- | --- |
| FFmpeg | 7.1.2 | FFmpeg configure + GNU Make | ffmpeg 封装 WAV，ffprobe 检查 PCM 格式、采样率和声道数。解码后比对全部样本，并对三帧 YUV420p 做 FFV1/AVI 无损往返 |
| PDFium | 47ca692c8150cb39abef5737e866b91e6a105b80 | 上游 BUILD.gn + GN + Ninja | 加载生成的单页 PDF，核对页数、尺寸，将页面渲染到位图，检查红色矩形内外两个像素 |
| Protobuf | 3.20.3 | CMake + Ninja | protoc 生成 C++ 源码和描述符，将消息与已知字节编码互转 |
| Zstandard | 1.5.7 | 上游 GNU Makefile | zstd 压缩 256 KiB 输入，解压后逐字节比对 |
| XZ Utils | 5.8.1 | Autoconf configure + Automake/Libtool + Make | xz 压缩、解压并逐字节比对同一输入 |
| libwebp | 1.5.0 | CMake + Unix Makefiles | cwebp 无损编码，dwebp 解码后比对所有 RGB 像素 |
| FreeType | 2.13.3 | Meson cross file + Ninja | 链接静态库，打开 BDF 字体、查找字形并检查渲染的位图 |

FFmpeg 用例启用上述媒体格式及所需组件。PDFium 选用随源码提供渲染依赖的历史快照，可在只缓存一份归档的环境中离线编译。仓库中的 GN 文件负责把 RCC 接入该快照的构建图。构建脚本在临时副本中调整两处旧 GN 语法。验收范围是该提交的核心页面渲染，V8、XFA 和现代 Chromium 依赖图另待验证。

## 下载与交叉构建

Linux 或 macOS 构建机需要 Python 3.12+、GNU Make、CMake、Ninja、Meson、GN、llvm-nm，以及可供 RCC 使用的 macOS SDK。实测工具版本见[生产审查记录](../../docs/PRODUCTION_REVIEW.md#上游项目兼容性验收)。GN 可通过环境变量 `GN` 指定可执行文件。FFmpeg 配置阶段通过 llvm-nm 读取目标架构的 Mach-O 对象，Linux 的 GNU nm 在此处不能正确探测汇编符号前缀。

```sh
export RCC_APPLE_SDK_ROOT=/path/to/MacOSX.sdk
python3 tests/projects/build.py --rcc /path/to/rcc \
  --profile macos-aarch64 --out /tmp/upstream-arm64 -j 8
```

[sources.json](sources.json) 固定每个项目的来源、版本或提交及 SHA-256。首次下载校验成功后原子写入 `${XDG_CACHE_HOME:-$HOME/.cache}/rcc/upstream-compat/<sha256>/`。每次构建重新校验归档并在临时目录解包。可用 `--cache` 指定其他外部缓存，使用 `--offline` 要求全部命中。校验失败或缺少离线缓存会返回错误。输出目录为每个选中的项目保留二进制和 build.json。再次构建同一项目时，选择新的输出目录即可复用源码缓存。

```sh
python3 tests/projects/build.py --rcc /path/to/rcc --offline \
  --profile macos-aarch64 --out /tmp/media-arm64 -j 8 ffmpeg pdfium
```

## 在目标 Mac 上执行

将输出目录及 [run.py](run.py) 一起传输，保留可执行位。例如在构建机打包全套产物：

```sh
tar -czf /tmp/upstream-arm64.tar.gz -C /tmp/upstream-arm64 .
```

在对应架构的 Mac 上使用 Python 3.9+ 运行。脚本在执行前核对项目、架构、文件清单与 SHA-256。每项结果写入 JSON，任一失败时脚本以非零状态退出。

```sh
mkdir upstream-arm64
tar -xzf upstream-arm64.tar.gz -C upstream-arm64
python3 run.py upstream-arm64 receipt.json
# 仅运行刚构建的两个项目
python3 run.py upstream-arm64 media-receipt.json ffmpeg pdfium
```

[发布候选工作流](../../.github/workflows/release-matrix.yml) 在 Linux x64 → macOS ARM64 组合构建并运行完整套件，复用按源码锁定文件区分的缓存。构建机需预先提供上述宿主工具和 SDK。其他组合的基础探针与这组上游验收各自记录结果。
