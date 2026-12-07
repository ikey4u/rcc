#!/bin/sh
# Relink the static-engine rcc controller against an already-built LLVM tree.
# Does not compile LLVM. Writes dist/rcc-release/rcc.
#
# The embedded pack is RCC_EMBED_PACK, or the pack already inside
# dist/rcc-release/rcc. Exit 69 if the engine or pack is missing so the caller
# can fall back to a full release build.
# RCC_RELEASE_USE_PREBUILT_LLVM=1 selects explicit engine and linker inputs.
set -eu

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repository=$(CDPATH= cd -- "$script_directory/.." && pwd)
rcc_release_dir=$repository/dist/rcc-release
source_sha256=dad1251bcc0b96000c6dc68097b571b7de9794cb77c30c0adbd35d297de6923c
engine_patch=$script_directory/patches/clang-integrated-cc1-multijob.patch

if [ ! -f "$engine_patch" ]; then
    echo "static engine patch is missing: $engine_patch" >&2
    exit 66
fi
engine_patch_sha256=$(shasum -a 256 "$engine_patch" | awk '{print $1}')
engine_patch_identity=$(printf '%.12s' "$engine_patch_sha256")

host=$(rustc -vV | awk '/^host:/{print $2}')
case "$host" in
    aarch64-apple-darwin)
        llvm_engine=${RCC_LLVM_WORK_DIR:-$repository/inner/llvm-engine-23}
        source_directory=$llvm_engine/llvm-project-23.1.7.src
        llvm_build_directory=$llvm_engine/llvm-build
        bootstrap_prefix=$llvm_build_directory
        engine_build_id=llvm-23.1.7-aarch64-x86-macho-minsizerel-nolto-patch-$engine_patch_identity
        linker=$bootstrap_prefix/bin/clang++
        if [ "${RCC_RELEASE_USE_PREBUILT_LLVM:-0}" != 1 ] &&
            { [ ! -x "$linker" ] || ! "$linker" --version >/dev/null 2>&1; }
        then
            linker=$(xcrun -f clang++)
        fi
        linker_env=CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER
        rcc_name=rcc
        ;;
    x86_64-apple-darwin)
        llvm_engine=${RCC_LLVM_WORK_DIR:-$repository/inner/llvm-engine-macos-x64-23}
        source_directory=$llvm_engine/llvm-project-23.1.7.src
        llvm_build_directory=$llvm_engine/llvm-build
        bootstrap_prefix=$llvm_build_directory
        engine_build_id=llvm-23.1.7-aarch64-x86-macho-minsizerel-nolto-patch-$engine_patch_identity
        linker=$bootstrap_prefix/bin/clang++
        if [ "${RCC_RELEASE_USE_PREBUILT_LLVM:-0}" != 1 ] &&
            { [ ! -x "$linker" ] || ! "$linker" --version >/dev/null 2>&1; }
        then
            linker=$(xcrun -f clang++)
        fi
        linker_env=CARGO_TARGET_X86_64_APPLE_DARWIN_LINKER
        rcc_name=rcc
        ;;
    x86_64-unknown-linux-gnu|x86_64-unknown-linux-musl)
        llvm_engine=${RCC_LLVM_WORK_DIR:-$repository/inner/llvm-engine-linux-23}
        bootstrap_prefix=$llvm_engine/LLVM-23.1.7-Linux-X64
        source_directory=$llvm_engine/llvm-project-23.1.7.src
        llvm_build_directory=$llvm_engine/llvm-build
        if [ ! -x "$bootstrap_prefix/bin/clang++" ] && [ -x "$llvm_build_directory/bin/clang++" ]; then
            bootstrap_prefix=$llvm_build_directory
        fi
        engine_build_id=llvm-23.1.7-aarch64-x86-elf-minsizerel-nolto-patch-$engine_patch_identity
        linker=$bootstrap_prefix/bin/clang++
        linker_env=CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER
        rcc_name=rcc
        ;;
    aarch64-unknown-linux-gnu|aarch64-unknown-linux-musl)
        llvm_engine=${RCC_LLVM_WORK_DIR:-$repository/inner/llvm-engine-linux-arm64-23}
        bootstrap_prefix=$llvm_engine/LLVM-23.1.7-Linux-ARM64
        source_directory=$llvm_engine/llvm-project-23.1.7.src
        llvm_build_directory=$llvm_engine/llvm-build
        if [ ! -x "$bootstrap_prefix/bin/clang++" ] && [ -x "$llvm_build_directory/bin/clang++" ]; then
            bootstrap_prefix=$llvm_build_directory
        fi
        engine_build_id=llvm-23.1.7-aarch64-x86-elf-minsizerel-nolto-patch-$engine_patch_identity
        linker=$bootstrap_prefix/bin/clang++
        linker_env=CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER
        rcc_name=rcc
        ;;
    x86_64-pc-windows-msvc|x86_64-pc-windows-gnu)
        llvm_engine=${RCC_LLVM_WORK_DIR:-$repository/inner/llvm-engine-windows-23}
        bootstrap_prefix=$llvm_engine/clang+llvm-23.1.7-x86_64-pc-windows-msvc
        source_directory=$llvm_engine/llvm-project-23.1.7.src
        llvm_build_directory=$llvm_engine/llvm-build
        engine_build_id=llvm-23.1.7-aarch64-x86-coff-minsizerel-nolto-patch-$engine_patch_identity
        linker=$llvm_build_directory/bin/lld-link.exe
        if [ ! -x "$linker" ]; then
            linker=$bootstrap_prefix/bin/lld-link.exe
        fi
        linker_env=CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER
        rcc_name=rcc.exe
        ;;
    aarch64-pc-windows-msvc)
        llvm_engine=${RCC_LLVM_WORK_DIR:-$repository/inner/llvm-engine-windows-arm64-23}
        bootstrap_prefix=$llvm_engine/clang+llvm-23.1.7-aarch64-pc-windows-msvc
        source_directory=$llvm_engine/llvm-project-23.1.7.src
        llvm_build_directory=$llvm_engine/llvm-build
        engine_build_id=llvm-23.1.7-aarch64-x86-coff-minsizerel-nolto-patch-$engine_patch_identity
        linker=$llvm_build_directory/bin/lld-link.exe
        if [ ! -x "$linker" ]; then
            linker=$bootstrap_prefix/bin/lld-link.exe
        fi
        linker_env=CARGO_TARGET_AARCH64_PC_WINDOWS_MSVC_LINKER
        rcc_name=rcc.exe
        ;;
    *)
        echo "no relink recipe for rustc host $host" >&2
        exit 69
        ;;
esac

if [ "${RCC_RELEASE_USE_PREBUILT_LLVM:-0}" = 1 ]; then
    llvm_build_directory=${RCC_LLVM_BUILD_DIR:?Set the prepared LLVM build directory}
    source_directory=${RCC_LLVM_SOURCE_DIR:?Set the matching LLVM source directory}
    bootstrap_prefix=${RCC_LLVM_BOOTSTRAP_PREFIX:?Set the host bootstrap prefix}
    source_sha256=${RCC_LLVM_SOURCE_SHA256:?Set the LLVM source archive SHA-256}
    engine_build_id=${RCC_ENGINE_BUILD_ID:?Set the prepared engine build ID}
    linker=${RCC_RELEASE_LINKER:?Set the controller host linker}
fi

if [ ! -x "$bootstrap_prefix/bin/clang++" ] \
    && [ ! -x "$bootstrap_prefix/bin/clang++.exe" ]
then
    if [ ! -x "$llvm_build_directory/bin/llvm-config" ] \
        && [ ! -x "$llvm_build_directory/bin/llvm-config.exe" ]
    then
        echo "existing LLVM engine is missing under $llvm_engine" >&2
        exit 69
    fi
elif [ ! -x "$llvm_build_directory/bin/llvm-config" ] \
    && [ ! -x "$llvm_build_directory/bin/llvm-config.exe" ]
then
    echo "existing LLVM engine is missing under $llvm_engine" >&2
    exit 69
fi
if [ ! -x "$linker" ]; then
    echo "host linker is missing: $linker" >&2
    exit 69
fi

pack=${RCC_EMBED_PACK:-}
if [ -n "$pack" ]; then
    if [ ! -f "$pack" ]; then
        echo "RCC_EMBED_PACK is not a file: $pack" >&2
        exit 66
    fi
elif [ -x "$rcc_release_dir/rcc" ] || [ -x "$rcc_release_dir/rcc.exe" ]; then
    mkdir -p "$rcc_release_dir"
    pack=$rcc_release_dir/.embedded-for-relink.rccpack
    relink_source=$rcc_release_dir/rcc
    if [ -x "$rcc_release_dir/rcc.exe" ]; then
        relink_source=$rcc_release_dir/rcc.exe
    fi
    echo "extracting embedded pack from $relink_source"
    python3 "$script_directory/extract-embedded-pack.py" "$relink_source" "$pack"
else
    echo "no embedded pack: set RCC_EMBED_PACK or keep dist/rcc-release/rcc" >&2
    exit 69
fi

deployment_target=${RCC_MACOS_DEPLOYMENT_TARGET:-11.0}
build_sdkroot=${RCC_MACOS_BUILD_SDKROOT:-${SDKROOT:-}}
if [ "$host" = aarch64-apple-darwin ] || [ "$host" = x86_64-apple-darwin ]; then
    if [ -z "$build_sdkroot" ]; then
        build_sdkroot=$(xcrun --sdk macosx --show-sdk-path)
    fi
    SDKROOT=$build_sdkroot
    export SDKROOT
fi

echo "relinking rcc (engine $engine_build_id)"
mkdir -p "$rcc_release_dir"

env \
    RCC_LLVM_BUILD_DIR="$llvm_build_directory" \
    RCC_LLVM_SOURCE_DIR="$source_directory" \
    RCC_LLVM_BOOTSTRAP_PREFIX="$bootstrap_prefix" \
    RCC_LLVM_SOURCE_SHA256="$source_sha256" \
    RCC_ENGINE_BUILD_ID="$engine_build_id" \
    RCC_EMBED_PACK="$pack" \
    RCC_MACOS_DEPLOYMENT_TARGET="$deployment_target" \
    "$linker_env=$linker" \
    cargo build \
        --manifest-path "$repository/Cargo.toml" \
        --release \
        --offline \
        --locked \
        -p rcc

install -m 755 "$repository/target/release/$rcc_name" "$rcc_release_dir/$rcc_name"
echo "release executable: $rcc_release_dir/$rcc_name"
echo "embedded pack: $pack"
echo "engine: $engine_build_id"
