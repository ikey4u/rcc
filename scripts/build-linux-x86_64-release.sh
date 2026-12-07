#!/bin/sh
# Build the Linux x86_64 static RCC controller (ELF) with linux/macOS/Windows
# sysroots in the embedded pack. Apple SDK is never packed; set
# RCC_APPLE_SDK_ROOT at runtime.
set -eu

musl_archive=${RCC_MUSL_SOURCE_ARCHIVE:-}

case "$#" in
    4)
        echo "warning: ignoring obsolete first resource-archive argument $1" >&2
        source_archive=$2
        musl_archive=$3
        output=$4
        ;;
    3)
        source_archive=$1
        musl_archive=$2
        output=$3
        ;;
    2)
        source_archive=$1
        output=$2
        ;;
    *)
        echo "usage: $0 <llvm-project-23.1.7.src.tar.xz> <musl archive> <new-output-dir>" >&2
        exit 64
        ;;
esac

if [ -z "$musl_archive" ]; then
    echo "the musl 1.2.5 source archive is required" >&2
    exit 64
fi

source_expected_sha256=dad1251bcc0b96000c6dc68097b571b7de9794cb77c30c0adbd35d297de6923c
source_root=llvm-project-23.1.7.src

for archive in "$source_archive" "$musl_archive"; do
    if [ ! -f "$archive" ]; then
        echo "archive is not a regular file: $archive" >&2
        exit 66
    fi
done
if [ -e "$output" ]; then
    echo "output already exists: $output" >&2
    exit 73
fi

source_actual_sha256=$(sha256sum "$source_archive" | awk '{print $1}')
if [ "$source_actual_sha256" != "$source_expected_sha256" ]; then
    echo "LLVM source archive digest mismatch: expected $source_expected_sha256, got $source_actual_sha256" >&2
    exit 65
fi

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repository=$(CDPATH= cd -- "$script_directory/.." && pwd)
archive_cache=${RCC_ARCHIVE_CACHE:-$repository/.cache}

default_archive() {
    name=$1
    if [ -f "$archive_cache/$name" ]; then
        printf '%s\n' "$archive_cache/$name"
    elif [ -f "$repository/inner/$name" ]; then
        printf '%s\n' "$repository/inner/$name"
    else
        printf '%s\n' "$archive_cache/$name"
    fi
}

linux_host=${RCC_LINUX_HOST:-x86_64-unknown-linux-gnu}
linux_bootstrap_name=LLVM-23.1.7-Linux-X64.tar.xz
linux_bootstrap_root=LLVM-23.1.7-Linux-X64
linux_bootstrap_expected_sha256=18d3b71c62d87d2593e10fb8043b2c7484f3467fd2628c0055ff4629bfe48d78
linux_pack_id=llvm-23.1.7-linux-x64-static
linux_pack_file=llvm-23.1.7-linux-x64.rccpack
linux_engine_dir=llvm-engine-linux-23
linux_host_profile=host-linux-x86_64-gnu-glibc217
linux_linker_env=CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER
case "$linux_host" in
    x86_64-unknown-linux-gnu) ;;
    aarch64-unknown-linux-gnu)
        linux_bootstrap_name=LLVM-23.1.7-Linux-ARM64.tar.xz
        linux_bootstrap_root=LLVM-23.1.7-Linux-ARM64
        linux_arm64_lock=$repository/toolchains/llvm-23.1.7-linux-arm64.lock.json
        if [ ! -f "$linux_arm64_lock" ]; then
            echo "missing $linux_arm64_lock" >&2
            exit 66
        fi
        linux_bootstrap_expected_sha256=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["sha256"])' "$linux_arm64_lock")
        linux_pack_id=llvm-23.1.7-linux-arm64-static
        linux_pack_file=llvm-23.1.7-linux-arm64.rccpack
        linux_engine_dir=llvm-engine-linux-arm64-23
        linux_host_profile=host-linux-aarch64-gnu-glibc217
        linux_linker_env=CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER
        ;;
    *)
        echo "unsupported RCC_LINUX_HOST: $linux_host" >&2
        exit 64
        ;;
esac
host_machine=$(uname -m)
case "$linux_host" in
    aarch64-unknown-linux-gnu)
        case "$host_machine" in
            aarch64|arm64) ;;
            *)
                echo "RCC_LINUX_HOST=$linux_host requires an aarch64 host (got $host_machine)" >&2
                exit 64
                ;;
        esac
        ;;
esac

engine_patch=$script_directory/patches/clang-integrated-cc1-multijob.patch
engine_patch_expected_sha256=41d5e092ac23ac44c90714e95425a3be25775bf0127d5f9539000f306863b759
if [ ! -f "$engine_patch" ]; then
    echo "static engine patch is missing: $engine_patch" >&2
    exit 66
fi
engine_patch_sha256=$(sha256sum "$engine_patch" | awk '{print $1}')
if [ "$engine_patch_sha256" != "$engine_patch_expected_sha256" ]; then
    echo "static engine patch digest mismatch" >&2
    exit 65
fi
mkdir -p "$output"
output=$(CDPATH= cd -- "$output" && pwd)

temporary=${RCC_LLVM_WORK_DIR:-$repository/inner/$linux_engine_dir}
mkdir -p "$temporary"
temporary=$(CDPATH= cd -- "$temporary" && pwd)

if [ ! -d "$temporary/$source_root/llvm" ]; then
    echo "extracting pinned LLVM source archive"
    tar -xf "$source_archive" -C "$temporary"
fi

source_directory=$temporary/$source_root
llvm_build_directory=${RCC_LLVM_BUILD_DIR:-$temporary/llvm-build}
if [ ! -d "$source_directory/llvm" ] || [ ! -d "$source_directory/clang" ] || [ ! -d "$source_directory/lld" ]; then
    echo "LLVM source archive has an unexpected layout: $source_directory" >&2
    exit 65
fi
if ! command -v patch >/dev/null 2>&1; then
    echo "patch is required to apply the pinned RCC Clang integration patch" >&2
    exit 69
fi
if grep -q "RCC statically integrates the Clang frontend" \
    "$source_directory/clang/lib/Driver/Driver.cpp"
then
    echo "pinned RCC Clang static-integration patch already applied"
else
    echo "applying pinned RCC Clang static-integration patch"
    patch -d "$source_directory" -p1 < "$engine_patch"
fi

linux_bootstrap_archive=${RCC_LLVM_LINUX_BOOTSTRAP_ARCHIVE:-$(default_archive "$linux_bootstrap_name")}
bootstrap_prefix=
if [ -f "$linux_bootstrap_archive" ]; then
    bootstrap_actual_sha256=$(sha256sum "$linux_bootstrap_archive" | awk '{print $1}')
    if [ "$bootstrap_actual_sha256" != "$linux_bootstrap_expected_sha256" ]; then
        echo "LLVM Linux bootstrap digest mismatch: expected $linux_bootstrap_expected_sha256, got $bootstrap_actual_sha256" >&2
        exit 65
    fi
    if [ ! -x "$temporary/$linux_bootstrap_root/bin/clang++" ]; then
        echo "extracting Linux LLVM bootstrap archive"
        tar -xf "$linux_bootstrap_archive" -C "$temporary"
    fi
    if [ -x "$temporary/$linux_bootstrap_root/bin/clang++" ]; then
        if "$temporary/$linux_bootstrap_root/bin/clang++" --version >/dev/null 2>&1; then
            bootstrap_prefix=$temporary/$linux_bootstrap_root
            echo "using official $linux_bootstrap_root clang as bootstrap"
        else
            echo "official $linux_bootstrap_root clang does not run on this host; falling back to system clang" >&2
        fi
    fi
fi
if [ -z "$bootstrap_prefix" ] && { [ "${RCC_LLVM_SKIP_CMAKE:-0}" != 1 ] || [ ! -f "$llvm_build_directory/build.ninja" ]; }; then
    if ! command -v clang >/dev/null 2>&1 || ! command -v clang++ >/dev/null 2>&1; then
        echo "system clang/clang++ is required to compile the LLVM engine" >&2
        exit 69
    fi
    echo "using system $(clang --version | head -1) as CMake compiler"
fi

cmake_command=${RCC_LLVM_CMAKE:-cmake}
ninja_command=${RCC_LLVM_NINJA:-ninja}
if command -v nproc >/dev/null 2>&1; then
    default_jobs=$(nproc)
else
    default_jobs=8
fi
build_jobs=${RCC_LLVM_BUILD_JOBS:-$default_jobs}
targets_to_build=${RCC_LLVM_TARGETS_TO_BUILD:-AArch64;X86}
build_type=${RCC_LLVM_BUILD_TYPE:-MinSizeRel}
llvm_lto=${RCC_LLVM_LTO:-OFF}
python_executable=${RCC_LLVM_PYTHON:-/usr/bin/python3.8}
if [ ! -x "$python_executable" ]; then
    python_executable=$(command -v python3)
fi

normalize_identity_component() {
    printf '%s' "$1" \
        | tr '[:upper:]' '[:lower:]' \
        | tr -cs '[:alnum:]' '-' \
        | sed 's/^-*//;s/-*$//'
}

identity_targets=$(normalize_identity_component "$targets_to_build")
identity_build_type=$(normalize_identity_component "$build_type")
identity_lto_input=$(normalize_identity_component "$llvm_lto")
case "$identity_lto_input" in
    off)
        identity_lto=nolto
        ;;
    thin)
        identity_lto=thinlto
        ;;
    full)
        identity_lto=fulllto
        ;;
    *)
        identity_lto=$identity_lto_input
        ;;
esac
if [ -z "$identity_targets" ] || [ -z "$identity_build_type" ] || [ -z "$identity_lto" ]; then
    echo "LLVM target, build type and LTO values must produce a non-empty build identity" >&2
    exit 64
fi
engine_patch_identity=$(printf '%.12s' "$engine_patch_sha256")
engine_build_id=llvm-23.1.7-$identity_targets-elf-$identity_build_type-$identity_lto-patch-$engine_patch_identity

case "$build_jobs" in
    ''|*[!0-9]*)
        echo "RCC_LLVM_BUILD_JOBS must be a positive integer" >&2
        exit 64
        ;;
    0)
        echo "RCC_LLVM_BUILD_JOBS must be greater than zero" >&2
        exit 64
        ;;
esac
if ! command -v "$cmake_command" >/dev/null 2>&1; then
    echo "CMake is required; set RCC_LLVM_CMAKE to its executable path" >&2
    exit 69
fi
if ! command -v "$ninja_command" >/dev/null 2>&1; then
    echo "Ninja is required; set RCC_LLVM_NINJA to its executable path" >&2
    exit 69
fi

if [ "${RCC_LLVM_SKIP_CMAKE:-0}" = 1 ] && [ -f "$llvm_build_directory/build.ninja" ]; then
    echo "reusing configured static LLVM engine at $llvm_build_directory"
else
    echo "configuring static LLVM engine ($targets_to_build, $build_type, LTO=$llvm_lto)"
    set -- \
        "$cmake_command" \
        -S "$source_directory/llvm" \
        -B "$llvm_build_directory" \
        -G Ninja \
        "-DCMAKE_MAKE_PROGRAM=$ninja_command" \
        "-DCMAKE_BUILD_TYPE=$build_type" \
        "-DPython3_EXECUTABLE=$python_executable" \
        '-DLLVM_ENABLE_PROJECTS=clang;lld' \
        "-DLLVM_TARGETS_TO_BUILD=$targets_to_build" \
        "-DLLVM_ENABLE_LTO=$llvm_lto" \
        -DBUILD_SHARED_LIBS=OFF \
        -DLLVM_BUILD_LLVM_DYLIB=OFF \
        -DLLVM_LINK_LLVM_DYLIB=OFF \
        -DLLVM_ENABLE_ASSERTIONS=OFF \
        -DLLVM_ENABLE_ZLIB=OFF \
        -DLLVM_ENABLE_ZSTD=OFF \
        -DLLVM_ENABLE_LIBXML2=OFF \
        -DLLVM_ENABLE_LIBEDIT=OFF \
        -DLLVM_ENABLE_LIBPFM=OFF \
        -DLLVM_ENABLE_CURL=OFF \
        -DLLVM_ENABLE_HTTPLIB=OFF \
        -DLLVM_ENABLE_BINDINGS=OFF \
        -DLLVM_ENABLE_TERMINFO=OFF \
        -DLLVM_INCLUDE_TESTS=OFF \
        -DLLVM_INCLUDE_EXAMPLES=OFF \
        -DLLVM_INCLUDE_BENCHMARKS=OFF \
        -DLLVM_BUILD_DOCS=OFF \
        -DLLVM_BUILD_RUNTIME=OFF \
        -DLLVM_INSTALL_UTILS=OFF \
        -DCLANG_ENABLE_STATIC_ANALYZER=OFF \
        -DCLANG_ENABLE_ARCMT=OFF \
        -DCLANG_INCLUDE_TESTS=OFF
    if [ -n "$bootstrap_prefix" ]; then
        set -- "$@" \
            "-DCMAKE_C_COMPILER=$bootstrap_prefix/bin/clang" \
            "-DCMAKE_CXX_COMPILER=$bootstrap_prefix/bin/clang++"
    else
        set -- "$@" \
            -DCMAKE_C_COMPILER=clang \
            -DCMAKE_CXX_COMPILER=clang++
    fi
    if [ -n "${RCC_LLVM_CMAKE_INIT_CACHE:-}" ]; then
        if [ ! -f "$RCC_LLVM_CMAKE_INIT_CACHE" ]; then
            echo "RCC_LLVM_CMAKE_INIT_CACHE is not a regular file" >&2
            exit 66
        fi
        set -- "$@" -C "$RCC_LLVM_CMAKE_INIT_CACHE"
    fi
    "$@"
fi

echo "building static Clang, LLD and llvm-ar libraries"
"$ninja_command" -C "$llvm_build_directory" -j "$build_jobs" \
    clang lld llvm-ar llvm-ranlib llvm-config llvm-dlltool llvm-windres llvm-nm llvm-lib \
    llvm-lipo llvm-libtool-darwin \
    lib/libLLVMMCA.a lib/libLLVMX86TargetMCA.a lib/libLLVMDTLTO.a

if [ ! -x "$llvm_build_directory/bin/llvm-ranlib" ] && [ -x "$llvm_build_directory/bin/llvm-ar" ]; then
    ln -f "$llvm_build_directory/bin/llvm-ar" "$llvm_build_directory/bin/llvm-ranlib"
fi
if [ ! -x "$llvm_build_directory/bin/ld.lld" ]; then
    echo "ld.lld is missing from $llvm_build_directory/bin" >&2
    exit 65
fi

# Staging (musl/mingw/libc++) must use a Linux-runnable clang 23. Prefer the
# just-built engine clang so we do not depend on the official Linux-X64 glibc.
stage_bootstrap=$llvm_build_directory
if [ -n "$bootstrap_prefix" ] && [ -x "$bootstrap_prefix/bin/clang" ]; then
    stage_bootstrap=$bootstrap_prefix
fi
# gnu/darwin staging read these instead of taking LLVM paths as arguments.
export RCC_LLVM_BUILD_DIR="$llvm_build_directory"
export RCC_LLVM_SOURCE_DIR="$source_directory"
export RCC_LLVM_BOOTSTRAP_PREFIX="$stage_bootstrap"
export RCC_ARCHIVE_CACHE="$archive_cache"

cargo build \
    --manifest-path "$repository/Cargo.toml" \
    --release \
    --offline \
    -p rcc-pack

stage=$output/stage
pack=$output/$linux_pack_file
"$script_directory/stage-llvm-resources.sh" "$llvm_build_directory" "$source_directory" "$stage"
"$script_directory/stage-darwin-compiler-rt.sh" \
    "$stage" \
    "$source_directory" \
    "$stage_bootstrap"
"$script_directory/stage-linux-musl.sh" \
    x86_64 \
    "$musl_archive" \
    "$stage_bootstrap" \
    "$source_directory" \
    "$stage"

musl_aarch64_in_payload=0
aarch64_kernel_rpm=${RCC_KERNEL_HEADERS_AARCH64_RPM:-$(default_archive kernel-headers-4.18.0-193.28.1.el7.aarch64.rpm)}
if [ -f "$aarch64_kernel_rpm" ]; then
    "$script_directory/stage-linux-musl.sh" \
        aarch64 \
        "$musl_archive" \
        "$stage_bootstrap" \
        "$source_directory" \
        "$stage"
    musl_aarch64_in_payload=1
else
    echo "skipping linux-aarch64-musl-static: aarch64 kernel-headers RPM missing" >&2
fi

gnu_glibc_rpm=${RCC_GLIBC_RUNTIME_RPM:-$(default_archive glibc-2.17-326.el7_9.x86_64.rpm)}
gnu_headers_rpm=${RCC_GLIBC_HEADERS_RPM:-$(default_archive glibc-headers-2.17-326.el7_9.x86_64.rpm)}
gnu_devel_rpm=${RCC_GLIBC_DEVEL_RPM:-$(default_archive glibc-devel-2.17-326.el7_9.x86_64.rpm)}
gnu_kernel_rpm=${RCC_KERNEL_HEADERS_RPM:-$(default_archive kernel-headers-3.10.0-1160.el7.x86_64.rpm)}
gnu_in_payload=0
if [ -f "$gnu_glibc_rpm" ] && [ -f "$gnu_headers_rpm" ] && [ -f "$gnu_devel_rpm" ] && [ -f "$gnu_kernel_rpm" ]; then
    "$script_directory/stage-linux-gnu-glibc217.sh" \
        x86_64 \
        "$gnu_glibc_rpm" \
        "$gnu_headers_rpm" \
        "$gnu_devel_rpm" \
        "$gnu_kernel_rpm" \
        "$stage"
    gnu_in_payload=1
fi

gnu_aarch64_glibc_rpm=${RCC_GLIBC_AARCH64_RUNTIME_RPM:-$(default_archive glibc-2.17-326.el7_9.aarch64.rpm)}
gnu_aarch64_headers_rpm=${RCC_GLIBC_AARCH64_HEADERS_RPM:-$(default_archive glibc-headers-2.17-326.el7_9.aarch64.rpm)}
gnu_aarch64_devel_rpm=${RCC_GLIBC_AARCH64_DEVEL_RPM:-$(default_archive glibc-devel-2.17-326.el7_9.aarch64.rpm)}
gnu_aarch64_in_payload=0
if [ "$musl_aarch64_in_payload" -eq 1 ] \
    && [ -f "$gnu_aarch64_glibc_rpm" ] \
    && [ -f "$gnu_aarch64_headers_rpm" ] \
    && [ -f "$gnu_aarch64_devel_rpm" ] \
    && [ -f "$aarch64_kernel_rpm" ]; then
    "$script_directory/stage-linux-gnu-glibc217.sh" \
        aarch64 \
        "$gnu_aarch64_glibc_rpm" \
        "$gnu_aarch64_headers_rpm" \
        "$gnu_aarch64_devel_rpm" \
        "$aarch64_kernel_rpm" \
        "$stage"
    gnu_aarch64_in_payload=1
fi

set -- \
    "$repository/target/release/rcc-pack" create \
    "$stage" \
    "$pack" \
    --pack-id "$linux_pack_id" \
    --revision llvmorg-23.1.7 \
    --host "$linux_host" \
    --profile macos-aarch64 \
    --profile host-macos-aarch64 \
    --profile linux-x86_64-musl-static
if [ "$musl_aarch64_in_payload" -eq 1 ]; then
    set -- "$@" --profile linux-aarch64-musl-static
fi
if [ "$gnu_in_payload" -eq 1 ]; then
    set -- "$@" --profile linux-x86_64-gnu-glibc217 --profile host-linux-x86_64-gnu-glibc217
fi
if [ "$gnu_aarch64_in_payload" -eq 1 ]; then
    set -- "$@" --profile linux-aarch64-gnu-glibc217 --profile host-linux-aarch64-gnu-glibc217
fi
# $linux_host_profile is packed only when that gnu sysroot was staged above.

mingw_archive=${RCC_MINGW_ARCHIVE:-$(default_archive mingw-w64-v12.0.0.tar.bz2)}
windows_x64_gnullvm_in_payload=0
windows_aarch64_gnullvm_in_payload=0
windows_gnu_in_payload=0
if [ -f "$mingw_archive" ]; then
    "$script_directory/stage-windows-gnullvm.sh" \
        x86_64 \
        "$mingw_archive" \
        "$stage_bootstrap" \
        "$source_directory" \
        "$stage"
    windows_x64_gnullvm_in_payload=1
    "$script_directory/stage-windows-gnullvm.sh" \
        aarch64 \
        "$mingw_archive" \
        "$stage_bootstrap" \
        "$source_directory" \
        "$stage"
    windows_aarch64_gnullvm_in_payload=1
    "$script_directory/stage-windows-gnu.sh" \
        "$mingw_archive" \
        "$stage_bootstrap" \
        "$source_directory" \
        "$stage"
    windows_gnu_in_payload=1
else
    echo "skipping windows sysroots: mingw-w64 archive not present" >&2
fi
if [ "$windows_x64_gnullvm_in_payload" -eq 1 ]; then
    set -- "$@" --profile windows-x86_64-gnullvm
fi
if [ "$windows_aarch64_gnullvm_in_payload" -eq 1 ]; then
    set -- "$@" --profile windows-aarch64-gnullvm
fi
if [ "$windows_gnu_in_payload" -eq 1 ]; then
    set -- "$@" --profile windows-x86_64-gnu
fi
set -- "$@" --profile windows-x86_64-msvc --profile windows-aarch64-msvc
if [ -f "$stage/lib/clang/23/lib/darwin/.rcc-osx-x86_64" ]; then
    set -- "$@" --profile macos-x86_64 --profile host-macos-x86_64
fi
"$@"
"$repository/target/release/rcc-pack" verify "$pack"

link_clang=${stage_bootstrap}/bin/clang++
if [ ! -x "$link_clang" ]; then
    echo "clang++ missing at $link_clang" >&2
    exit 65
fi

env \
    RCC_LLVM_BUILD_DIR="$llvm_build_directory" \
    RCC_LLVM_SOURCE_DIR="$source_directory" \
    RCC_LLVM_BOOTSTRAP_PREFIX="$stage_bootstrap" \
    RCC_LLVM_SOURCE_SHA256="$source_expected_sha256" \
    RCC_ENGINE_BUILD_ID="$engine_build_id" \
    RCC_EMBED_PACK="$pack" \
    "$linux_linker_env=$link_clang" \
    cargo build \
        --manifest-path "$repository/Cargo.toml" \
        --release \
        --offline \
        -p rcc

cp -L "$repository/target/release/rcc" "$output/rcc"
chmod 755 "$output/rcc"

echo "release executable: $output/rcc"
echo "debug resource pack: $pack"
echo "engine: $engine_build_id"
