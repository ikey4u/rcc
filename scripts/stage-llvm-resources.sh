#!/bin/sh
# Stage LLVM 23.1.7 Clang resource headers, RCC-owned libc++ headers, and
# optional Windows MSVC compiler-rt builtins into a new stage directory.
#
# usage:
#   stage-llvm-resources.sh <llvm-build-dir> <llvm-source-dir> <new-stage-dir>
set -eu

if [ "$#" -ne 3 ]; then
    echo "usage: $0 <llvm-build-dir> <llvm-source-dir> <new-stage-dir>" >&2
    exit 64
fi

llvm_build=$1
llvm_source=$2
destination=$3

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/posix.sh
. "$script_directory/lib/posix.sh"
repository=$(CDPATH= cd -- "$script_directory/.." && pwd)
archive_cache=${RCC_ARCHIVE_CACHE:-$repository/.cache}

clang_include=$llvm_build/lib/clang/23/include
libcxx_include=$llvm_source/libcxx/include
assertion_template=$llvm_source/libcxx/vendor/llvm/default_assertion_handler.in
llvm_license=$llvm_source/llvm/LICENSE.TXT
source_lock=$repository/toolchains/llvm-project-23.1.7-source.lock.json

if [ ! -d "$clang_include" ] || [ ! -f "$clang_include/stddef.h" ]; then
    echo "Clang 23 resource headers are missing under $clang_include" >&2
    exit 66
fi
if [ ! -d "$libcxx_include" ] || [ ! -f "$libcxx_include/vector" ]; then
    echo "libc++ headers are missing under $libcxx_include" >&2
    exit 66
fi
if [ ! -f "$assertion_template" ] || [ ! -f "$llvm_license" ] || [ ! -f "$source_lock" ]; then
    echo "required LLVM source metadata is missing under $llvm_source" >&2
    exit 66
fi
if [ -e "$destination" ]; then
    echo "destination already exists: $destination" >&2
    exit 73
fi

mkdir -p \
    "$destination/lib/clang/23/lib/darwin" \
    "$destination/lib/clang/23/lib/windows" \
    "$destination/lib/c++/v1" \
    "$destination/licenses" \
    "$destination/provenance"

# Dereference symbolic links because RCC packs reject symlinks and bind every
# payload file to a digest.
cp -RL "$clang_include" "$destination/lib/clang/23/include"
cp -RL "$libcxx_include/." "$destination/lib/c++/v1/"
rm -rf "$destination/lib/c++/v1/__cxx03"
cp -L "$assertion_template" "$destination/lib/c++/v1/__assertion_handler"
sed 's|@LIBCXX_CONFIG_SITE_MODULE_ENTRY@|textual header "__config_site"|g' \
    "$libcxx_include/module.modulemap.in" > "$destination/lib/c++/v1/module.modulemap"
rm -f \
    "$destination/lib/c++/v1/CMakeLists.txt" \
    "$destination/lib/c++/v1/__config_site.in" \
    "$destination/lib/c++/v1/module.modulemap.in"

cat > "$destination/lib/c++/v1/__config_site" <<'EOF'
#ifndef _LIBCPP___CONFIG_SITE
#define _LIBCPP___CONFIG_SITE

#define _LIBCPP_ABI_VERSION 1
#define _LIBCPP_ABI_NAMESPACE __1
#define _LIBCPP_ABI_FORCE_ITANIUM 0
#define _LIBCPP_ABI_FORCE_MICROSOFT 0
#define _LIBCPP_HAS_THREADS 1
#define _LIBCPP_HAS_MONOTONIC_CLOCK 1
#define _LIBCPP_HAS_MUSL_LIBC 0
#define _LIBCPP_HAS_THREAD_API_PTHREAD 0
#define _LIBCPP_HAS_THREAD_API_EXTERNAL 0
#define _LIBCPP_HAS_THREAD_API_WIN32 0
#define _LIBCPP_HAS_THREAD_API_C11 0
/* #undef _LIBCPP_DISABLE_VISIBILITY_ANNOTATIONS */
#define _LIBCPP_HAS_VENDOR_AVAILABILITY_ANNOTATIONS 0
/* #undef _LIBCPP_NO_VCRUNTIME */
/* #undef _LIBCPP_TYPEINFO_COMPARISON_IMPLEMENTATION */
#define _LIBCPP_HAS_FILESYSTEM 1
#define _LIBCPP_HAS_RANDOM_DEVICE 1
#define _LIBCPP_HAS_LOCALIZATION 1
#define _LIBCPP_HAS_UNICODE 1
#define _LIBCPP_HAS_WIDE_CHARACTERS 1
#define _LIBCPP_HAS_TIME_ZONE_DATABASE 0
#define _LIBCPP_INSTRUMENTED_WITH_ASAN 0

// PSTL backends
/* #undef _LIBCPP_PSTL_BACKEND_SERIAL */
#define _LIBCPP_PSTL_BACKEND_STD_THREAD
/* #undef _LIBCPP_PSTL_BACKEND_LIBDISPATCH */

// Hardening.
#define _LIBCPP_HARDENING_MODE_DEFAULT 2
#define _LIBCPP_ASSERTION_SEMANTIC_DEFAULT 2

// C libraries
#define _LIBCPP_LIBC_PICOLIBC 0
#define _LIBCPP_LIBC_NEWLIB 0
#define _LIBCPP_LIBC_LLVM_LIBC 0

#endif // _LIBCPP___CONFIG_SITE
EOF

cp -L "$llvm_license" "$destination/licenses/LLVM-LICENSE.TXT"
cp -L "$source_lock" "$destination/provenance/llvm-source.lock.json"

win_archive=${RCC_LLVM_WINDOWS_X64_ARCHIVE:-}
if [ -z "$win_archive" ]; then
    for candidate in \
        "$archive_cache/clang+llvm-23.1.7-x86_64-pc-windows-msvc.tar.zst" \
        "$repository/inner/clang+llvm-23.1.7-x86_64-pc-windows-msvc.tar.zst" \
        "$archive_cache/clang+llvm-23.1.7-x86_64-pc-windows-msvc.tar.xz" \
        "$repository/inner/clang+llvm-23.1.7-x86_64-pc-windows-msvc.tar.xz"
    do
        if [ -f "$candidate" ]; then
            win_archive=$candidate
            break
        fi
    done
fi

if [ -n "$win_archive" ]; then
    if [ ! -f "$win_archive" ]; then
        echo "Windows LLVM archive is not a regular file: $win_archive" >&2
        exit 66
    fi
    win_root=clang+llvm-23.1.7-x86_64-pc-windows-msvc
    case "$win_archive" in
        *.tar.zst)
            win_expected_sha256=525654af41500b4ead89a02f1657d23fc1351ffb3950a936155fd19bf77c5322
            ;;
        *.tar.xz)
            win_expected_sha256=3e54d03209f260e806a303304766ce1c8451b931f846fbfb94938416c632eac0
            ;;
        *)
            echo "unsupported Windows LLVM archive extension: $win_archive" >&2
            exit 64
            ;;
    esac
    win_actual_sha256=$(file_sha256 "$win_archive")
    if [ "$win_actual_sha256" != "$win_expected_sha256" ]; then
        echo "Windows LLVM archive digest mismatch: expected $win_expected_sha256, got $win_actual_sha256" >&2
        exit 65
    fi
    temporary=$(mktemp -d "${TMPDIR:-/tmp}/rcc-win-rt.XXXXXX")
    cleanup_win_rt() {
        rm -rf "$temporary"
    }
    trap cleanup_win_rt EXIT HUP INT TERM
    case "$win_archive" in
        *.tar.zst)
            if ! command -v zstd >/dev/null 2>&1; then
                echo "zstd is required to extract $win_archive" >&2
                exit 69
            fi
            zstd --long=31 -dc "$win_archive" | tar -xf - -C "$temporary" \
                "$win_root/lib/clang/23/lib/windows/clang_rt.builtins-x86_64.lib" \
                "$win_root/lib/clang/23/lib/windows/clang_rt.profile-x86_64.lib"
            ;;
        *.tar.xz)
            tar -xf "$win_archive" -C "$temporary" \
                "$win_root/lib/clang/23/lib/windows/clang_rt.builtins-x86_64.lib" \
                "$win_root/lib/clang/23/lib/windows/clang_rt.profile-x86_64.lib"
            ;;
    esac
    cp -L \
        "$temporary/$win_root/lib/clang/23/lib/windows/clang_rt.builtins-x86_64.lib" \
        "$destination/lib/clang/23/lib/windows/clang_rt.builtins-x86_64.lib"
    if [ -f "$temporary/$win_root/lib/clang/23/lib/windows/clang_rt.profile-x86_64.lib" ]; then
        cp -L \
            "$temporary/$win_root/lib/clang/23/lib/windows/clang_rt.profile-x86_64.lib" \
            "$destination/lib/clang/23/lib/windows/clang_rt.profile-x86_64.lib"
    fi
    rm -rf "$temporary"
    trap - EXIT HUP INT TERM
    if [ -f "$repository/toolchains/llvm-23.1.7-windows-x64.lock.json" ]; then
        cp -L \
            "$repository/toolchains/llvm-23.1.7-windows-x64.lock.json" \
            "$destination/provenance/llvm-windows-x64.lock.json"
    fi
fi

test -f "$destination/lib/clang/23/include/stddef.h"
test -f "$destination/lib/c++/v1/vector"
test -f "$destination/lib/c++/v1/__config_site"
test -f "$destination/lib/c++/v1/__assertion_handler"
test -d "$destination/lib/clang/23/lib/darwin"
test ! -e "$destination/bin"
test ! -e "$destination/launchers"

echo "staged verified LLVM 23.1.7 resource-only payload at $destination"
