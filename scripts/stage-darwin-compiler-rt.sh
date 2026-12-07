#!/bin/sh
# Build and merge arm64 + x86_64 Darwin compiler-rt builtins into staged
# lib/clang/23/lib/darwin/libclang_rt.osx.a. Apple SDK is never packed.
#
# usage: stage-darwin-compiler-rt.sh <stage-dir> <llvm-source> <bootstrap-prefix>
#
# Off macOS this uses RCC_APPLE_SDK_ROOT (or SDKROOT), falling back to a
# cached MacOSX11.3.sdk.tar.xz if present. Pack macos-x86_64 only when
# lib/clang/23/lib/darwin/.rcc-osx-x86_64 exists after this script.
set -eu

if [ "$#" -ne 3 ]; then
    echo "usage: $0 <stage-dir> <llvm-source> <bootstrap-prefix>" >&2
    exit 64
fi

stage=$1
llvm_source=$2
bootstrap_prefix=$3

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/posix.sh
. "$script_directory/lib/posix.sh"
repository=$(CDPATH= cd -- "$script_directory/.." && pwd)
archive_cache=${RCC_ARCHIVE_CACHE:-$repository/.cache}

stage=$(CDPATH= cd -- "$stage" && pwd)
llvm_source=$(CDPATH= cd -- "$llvm_source" && pwd)
bootstrap_prefix=$(CDPATH= cd -- "$bootstrap_prefix" && pwd)
darwin_dir=$stage/lib/clang/23/lib/darwin
osx_archive=$darwin_dir/libclang_rt.osx.a
stamp=$darwin_dir/.rcc-osx-x86_64

if [ ! -d "$darwin_dir" ]; then
    echo "Darwin compiler-rt directory is missing: $darwin_dir" >&2
    exit 66
fi
if [ ! -d "$llvm_source/compiler-rt" ]; then
    echo "compiler-rt source is missing under $llvm_source" >&2
    exit 66
fi

lipo=
for prefix in "$bootstrap_prefix" "${RCC_LLVM_BUILD_DIR:-}" "$(dirname "$llvm_source")/llvm-build"; do
    if [ -n "$prefix" ] && lipo_tool=$(find_tool "$prefix" llvm-lipo); then
        lipo=$lipo_tool
        break
    fi
done
if [ -z "$lipo" ]; then
    if command -v llvm-lipo >/dev/null 2>&1; then
        lipo=$(command -v llvm-lipo)
    elif command -v lipo >/dev/null 2>&1; then
        lipo=$(command -v lipo)
    fi
fi

archive_has_arch() {
    archive=$1
    want=$2
    if [ ! -f "$archive" ] || [ -z "$lipo" ]; then
        return 1
    fi
    archs=$("$lipo" -archs "$archive" 2>/dev/null || true)
    for arch in $archs; do
        if [ "$arch" = "$want" ]; then
            return 0
        fi
    done
    return 1
}

archive_has_arm64() {
    archive=$1
    archive_has_arch "$archive" arm64 || archive_has_arch "$archive" aarch64
}

mark_x86_64_slice() {
    if archive_has_arch "$osx_archive" x86_64; then
        touch "$stamp"
        return 0
    fi
    rm -f "$stamp"
    return 1
}

temp_roots=
cleanup() {
    for dir in $temp_roots; do
        rm -rf "$dir"
    done
}
trap cleanup EXIT HUP INT TERM

need_arm64=1
need_x86_64=1
if archive_has_arm64 "$osx_archive"; then
    need_arm64=0
fi
if mark_x86_64_slice; then
    need_x86_64=0
fi
if [ "$need_arm64" -eq 0 ] && [ "$need_x86_64" -eq 0 ]; then
    echo "libclang_rt.osx.a already contains arm64 and x86_64"
    exit 0
fi

fail_or_skip_missing_x86_64() {
    rm -f "$stamp"
    echo "$1" >&2
    if [ "${RCC_REQUIRE_DARWIN_X64:-0}" = 1 ]; then
        exit 65
    fi
    case "$(uname -s)" in
        Darwin)
            exit 65
            ;;
    esac
    if [ "$need_arm64" -eq 1 ] && ! archive_has_arm64 "$osx_archive"; then
        exit 65
    fi
    exit 0
}

sdk=
case "$(uname -s)" in
    Darwin)
        if [ -n "${RCC_APPLE_SDK_ROOT:-}" ]; then
            sdk=$RCC_APPLE_SDK_ROOT
        elif [ -n "${SDKROOT:-}" ]; then
            sdk=$SDKROOT
        else
            sdk=$(xcrun --sdk macosx --show-sdk-path)
        fi
        ;;
    *)
        sdk=${RCC_APPLE_SDK_ROOT:-${SDKROOT:-}}
        if [ -z "$sdk" ]; then
            sdk_archive=
            for candidate in \
                "$archive_cache/MacOSX11.3.sdk.tar.xz" \
                "$repository/inner/MacOSX11.3.sdk.tar.xz"
            do
                if [ -f "$candidate" ]; then
                    sdk_archive=$candidate
                    break
                fi
            done
            if [ -n "$sdk_archive" ]; then
                sdk_expected_sha256=cd4f08a75577145b8f05245a2975f7c81401d75e9535dcffbb879ee1deefcbf4
                sdk_actual_sha256=$(file_sha256 "$sdk_archive")
                if [ "$sdk_actual_sha256" != "$sdk_expected_sha256" ]; then
                    echo "Apple SDK archive digest mismatch: expected $sdk_expected_sha256, got $sdk_actual_sha256" >&2
                    exit 65
                fi
                temp_sdk=$(mktemp -d "${TMPDIR:-/tmp}/rcc-darwin-rt-sdk.XXXXXX")
                temp_roots="$temp_roots $temp_sdk"
                "$script_directory/stage-apple-sdk.sh" "$sdk_archive" "$temp_sdk/MacOSX11.3.sdk" >/dev/null
                sdk=$temp_sdk/MacOSX11.3.sdk
            fi
        fi
        if [ -z "$sdk" ]; then
            fail_or_skip_missing_x86_64 "skipping Darwin compiler-rt (set RCC_APPLE_SDK_ROOT or stage MacOSX11.3.sdk.tar.xz)"
        fi
        ;;
esac
if [ ! -d "$sdk/usr/include" ]; then
    fail_or_skip_missing_x86_64 "Apple SDK is not usable at $sdk; Darwin compiler-rt was not built"
fi

clang=$(require_tool "$bootstrap_prefix" clang)
clangxx=$(require_tool "$bootstrap_prefix" clang++)
archiver=$(require_tool "$bootstrap_prefix" llvm-ar)
ranlib=$(require_tool "$bootstrap_prefix" llvm-ranlib)

cmake_command=${RCC_LLVM_CMAKE:-cmake}
ninja_command=${RCC_LLVM_NINJA:-ninja}
if ! command -v "$cmake_command" >/dev/null 2>&1; then
    echo "CMake is required to build Darwin compiler-rt" >&2
    exit 69
fi
if ! command -v "$ninja_command" >/dev/null 2>&1; then
    echo "Ninja is required to build Darwin compiler-rt" >&2
    exit 69
fi

build_jobs=${RCC_LLVM_BUILD_JOBS:-}
if [ -z "$build_jobs" ]; then
    if command -v nproc >/dev/null 2>&1; then
        build_jobs=$(nproc)
    else
        build_jobs=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
    fi
fi

darwin_ld=
darwin_libtool=
sdk_version=
if [ "$(uname -s)" != Darwin ]; then
    if [ -z "$lipo" ]; then
        echo "llvm-lipo is required to build Darwin compiler-rt off macOS" >&2
        exit 69
    fi
    sdk_version=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["Version"])' "$sdk/SDKSettings.json")
    for prefix in "$bootstrap_prefix" "${RCC_LLVM_BUILD_DIR:-}" "$(dirname "$llvm_source")/llvm-build"; do
        if [ -n "$prefix" ] && [ -z "$darwin_ld" ] && ld_tool=$(find_tool "$prefix" ld64.lld); then
            darwin_ld=$ld_tool
        fi
        if [ -n "$prefix" ] && [ -z "$darwin_libtool" ] && libtool_tool=$(find_tool "$prefix" llvm-libtool-darwin); then
            darwin_libtool=$libtool_tool
        fi
    done
    if [ -z "$darwin_ld" ] || [ -z "$darwin_libtool" ]; then
        echo "ld64.lld and llvm-libtool-darwin are required to build Darwin compiler-rt off macOS" >&2
        exit 69
    fi
fi

build_darwin_slice() {
    arch=$1
    min_os=$2
    build_dir=$3
    target=$arch-apple-macosx$min_os
    echo "building Darwin compiler-rt builtins for $target" >&2
    rm -rf "$build_dir"
    mkdir -p "$build_dir"
    (
        set -- \
            "-DDARWIN_osx_ARCHS=$arch" \
            "-DDARWIN_osx_BUILTIN_ARCHS=$arch" \
            "-DDARWIN_osx_BUILTIN_MIN_VER=$min_os"
        if [ "$(uname -s)" != Darwin ]; then
            set -- "$@" \
                "-DDARWIN_macosx_CACHED_SYSROOT=$sdk" \
                "-DDARWIN_macosx_OVERRIDE_SDK_VERSION=$sdk_version" \
                "-DCMAKE_LINKER=$darwin_ld" \
                "-DCMAKE_LIBTOOL=$darwin_libtool" \
                "-DCMAKE_LIPO=$lipo" \
                "-DCMAKE_EXE_LINKER_FLAGS=-fuse-ld=lld"
        fi
        "$cmake_command" "$@" \
            -S "$llvm_source/compiler-rt" \
            -B "$build_dir" \
            -G Ninja \
            "-DCMAKE_MAKE_PROGRAM=$ninja_command" \
            -DCMAKE_BUILD_TYPE=MinSizeRel \
            -DCMAKE_SYSTEM_NAME=Darwin \
            "-DCMAKE_SYSTEM_PROCESSOR=$arch" \
            "-DCMAKE_OSX_SYSROOT=$sdk" \
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=$min_os" \
            "-DCMAKE_OSX_ARCHITECTURES=$arch" \
            "-DCMAKE_C_COMPILER=$clang" \
            "-DCMAKE_CXX_COMPILER=$clangxx" \
            "-DCMAKE_ASM_COMPILER=$clang" \
            "-DCMAKE_C_COMPILER_TARGET=$target" \
            "-DCMAKE_CXX_COMPILER_TARGET=$target" \
            "-DCMAKE_ASM_COMPILER_TARGET=$target" \
            "-DCMAKE_C_FLAGS=--target=$target -isysroot $sdk -mmacosx-version-min=$min_os" \
            "-DCMAKE_ASM_FLAGS=--target=$target -isysroot $sdk -mmacosx-version-min=$min_os" \
            "-DCMAKE_AR=$archiver" \
            "-DCMAKE_RANLIB=$ranlib" \
            -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
            -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON \
            -DCOMPILER_RT_BUILD_BUILTINS=ON \
            -DCOMPILER_RT_BUILD_CRT=OFF \
            -DCOMPILER_RT_BUILD_SANITIZERS=OFF \
            -DCOMPILER_RT_BUILD_XRAY=OFF \
            -DCOMPILER_RT_BUILD_LIBFUZZER=OFF \
            -DCOMPILER_RT_BUILD_PROFILE=OFF \
            -DCOMPILER_RT_BUILD_MEMPROF=OFF \
            -DCOMPILER_RT_BUILD_CTX_PROFILE=OFF \
            -DCOMPILER_RT_BUILD_GWP_ASAN=OFF \
            -DCOMPILER_RT_BUILD_ORC=OFF \
            -DCOMPILER_RT_ENABLE_IOS=OFF \
            -DCOMPILER_RT_ENABLE_WATCHOS=OFF \
            -DCOMPILER_RT_ENABLE_TVOS=OFF \
            -DCOMPILER_RT_ENABLE_XROS=OFF \
            -DCOMPILER_RT_ENABLE_MACCATALYST=OFF \
            -DCOMPILER_RT_INCLUDE_TESTS=OFF >&2
    )
    "$ninja_command" -C "$build_dir" -j "$build_jobs" "clang_rt.builtins_${arch}_osx" >&2
    slice=$build_dir/lib/builtins/libclang_rt.builtins_${arch}_osx.a
    if [ ! -f "$slice" ]; then
        echo "Darwin compiler-rt slice was not produced at $slice" >&2
        return 1
    fi
    printf '%s\n' "$slice"
}

thin_if_needed() {
    archive=$1
    want=$2
    archs=$("$lipo" -archs "$archive" | xargs)
    if [ "$archs" = "$want" ]; then
        printf '%s\n' "$archive"
        return 0
    fi
    thin_dir=$(mktemp -d "${TMPDIR:-/tmp}/rcc-darwin-thin.XXXXXX")
    temp_roots="$temp_roots $thin_dir"
    "$lipo" -thin "$want" "$archive" -output "$thin_dir/$want.a"
    printf '%s\n' "$thin_dir/$want.a"
}

arm64_slice=
if [ "$need_arm64" -eq 1 ]; then
    arm64_build=${RCC_DARWIN_ARM64_COMPILER_RT_BUILD:-$(dirname "$llvm_source")/compiler-rt-darwin-arm64}
    arm64_slice=$(build_darwin_slice arm64 11.0 "$arm64_build")
elif [ -n "$lipo" ]; then
    arm64_slice=$(thin_if_needed "$osx_archive" arm64)
fi

x64_slice=
if [ "$need_x86_64" -eq 1 ]; then
    x64_build=${RCC_DARWIN_X64_COMPILER_RT_BUILD:-$(dirname "$llvm_source")/compiler-rt-darwin-x86_64}
    if ! x64_slice=$(build_darwin_slice x86_64 10.12 "$x64_build"); then
        x64_slice=
    fi
elif [ -n "$lipo" ]; then
    x64_slice=$(thin_if_needed "$osx_archive" x86_64)
fi

if [ -z "$arm64_slice" ] && ! archive_has_arm64 "$osx_archive"; then
    echo "failed to stage arm64 Darwin compiler-rt builtins" >&2
    exit 65
fi

if [ -n "$arm64_slice" ] && [ -n "$x64_slice" ]; then
    if [ -z "$lipo" ]; then
        fail_or_skip_missing_x86_64 "llvm-lipo/lipo is missing; cannot merge arm64 and x86_64 Darwin compiler-rt"
    fi
    merged=$darwin_dir/libclang_rt.osx.merged.a
    rm -f "$merged"
    "$lipo" -create "$arm64_slice" "$x64_slice" -output "$merged"
    mv "$merged" "$osx_archive"
    echo "staged universal arm64+x86_64 Darwin compiler-rt at $osx_archive"
elif [ -n "$arm64_slice" ]; then
    cp -L "$arm64_slice" "$osx_archive"
    echo "staged arm64 Darwin compiler-rt at $osx_archive"
fi

if ! archive_has_arm64 "$osx_archive"; then
    echo "staged $osx_archive is missing arm64 slice" >&2
    exit 65
fi

if mark_x86_64_slice; then
    echo "verified Darwin compiler-rt slices at $osx_archive: $("$lipo" -archs "$osx_archive" | xargs)"
    exit 0
fi
fail_or_skip_missing_x86_64 "could not confirm the staged x86_64 Darwin compiler-rt slice"
