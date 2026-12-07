#!/usr/bin/env bash
set -euo pipefail

example=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$example/../.." && pwd)
work=${ELECTRON_WORK_DIR:-$repo/.cache/electron-cross}
rcc=$(realpath -e -- "$(command -v "${RCC:-rcc}")")
sdk=${ZSDK_DIR:-$HOME/zsdk}
if [[ ! -d $sdk && -z ${ZSDK_DIR:-} && -d /data/zsdk ]]; then
    sdk=/data/zsdk
fi
platform=${1:-all}
case "$platform" in
    all|linux|mac|win) ;;
    *) printf 'Usage: %s [all|linux|mac|win]\n' "$0" >&2; exit 2 ;;
esac
"$example/checkout.sh" source
src=$(cd -- "$work/src/electron" && pwd)
mkdir -p "$work/probes"
out=$(cd -- "$work/probes" && pwd)

if [[ $platform == all || $platform == linux ]]; then
    profile=linux-x86_64-gnu-glibc217
    "$rcc" cxx --profile "$profile" -- -std=c++20 -I"$src" \
        "$example/stdio-probe.cc" "$src/shell/app/uv_stdio_fix.cc" -o "$out/electron-stdio"
    "$rcc" verify --profile "$profile" "$out/electron-stdio"
    sysroot=$("$rcc" print sysroot --profile "$profile")
    env -u LD_PRELOAD -u LD_LIBRARY_PATH -u LD_AUDIT \
        "$sysroot/lib64/ld-linux-x86-64.so.2" --inhibit-cache \
        --library-path "$sysroot/lib64:$sysroot/usr/lib64" "$out/electron-stdio"
fi
if [[ $platform == all || $platform == mac ]]; then
    profile=macos-aarch64
    default_sdk=$sdk/macos/27.0/xcode/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
    RCC_APPLE_SDK_ROOT=$(realpath -e -- "${RCC_APPLE_SDK_ROOT:-$default_sdk}")
    export RCC_APPLE_SDK_ROOT
    "$rcc" cxx --profile "$profile" -- -fobjc-arc -fblocks \
        "$src/shell/app/electron_login_helper.mm" -framework Cocoa -o "$out/electron_login_helper"
    "$rcc" verify --profile "$profile" "$out/electron_login_helper"
fi
if [[ $platform == all || $platform == win ]]; then
    profile=windows-x86_64-msvc
    vs=$sdk/windows/10.0.28000/vs_files
    RCC_WINDOWS_SDK_ROOT=$(realpath -e -- "${RCC_WINDOWS_SDK_ROOT:-$vs/Windows Kits/10}")
    RCC_MSVC_TOOLS_ROOT=$(realpath -e -- "${RCC_MSVC_TOOLS_ROOT:-$vs/VC/Tools/MSVC/14.50.35717}")
    export RCC_WINDOWS_SDK_ROOT RCC_MSVC_TOOLS_ROOT
    (
        cd "$out"
        "$rcc" cxx --profile "$profile" -- /std:c++20 /EHsc "/I$src" \
            "$example/command-line-probe.cc" "$src/shell/common/command_line_util_win.cc" \
            /Feelectron-command-line.exe
        "$rcc" verify --profile "$profile" electron-command-line.exe
    )
fi
