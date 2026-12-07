#!/usr/bin/env bash
set -euo pipefail

example=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$example/../.." && pwd)
work=${ELECTRON_WORK_DIR:-$repo/.cache/electron-cross}
sdk=${ZSDK_DIR:-$HOME/zsdk}
if [[ ! -d $sdk && -z ${ZSDK_DIR:-} && -d /data/zsdk ]]; then
    sdk=/data/zsdk
fi
platform=${1:-}
action=${2:-gen}
case "$platform:$action" in
    linux:gen|linux:build|mac:gen|mac:build|win:gen|win:build) ;;
    *) printf 'Usage: %s linux|mac|win [gen|build]\n' "$0" >&2; exit 2 ;;
esac
if [[ $platform == linux ]]; then
    sysroot=$(realpath -e -- "${ELECTRON_LINUX_SYSROOT:?Set ELECTRON_LINUX_SYSROOT to the glibc 2.17 desktop sysroot}")
else
    sdk=$(realpath -e -- "$sdk")
fi
"$example/checkout.sh" source
cd "$work/src"
gn=$PWD/buildtools/linux64/gn
if [[ ! -x $gn || ! -f build/util/LASTCHANGE.committime ]]; then
    printf 'Run Electron dependency sync and hooks before generating the build graph.\n' >&2
    exit 1
fi
# Node's config.gypi generator runs GN from PATH.
export PATH="${gn%/*}:$PATH"
out=${ELECTRON_GN_OUT:-out/electron-upstream-$platform}
mkdir -p "$out"
patch_file=$example/resource-allowlist-paths.patch
if ! git apply --reverse --check "$patch_file" 2>/dev/null; then
    git apply "$patch_file"
fi
export DEPOT_TOOLS_WIN_TOOLCHAIN=0
case "$platform" in
    linux)
        target_cpu=x64
        for patch_file in "$example/"glibc217-{gin,memfd,socket,wayland}.patch; do
            if ! git apply --reverse --check "$patch_file" 2>/dev/null; then
                git apply "$patch_file"
            fi
        done
        patch_file=$example/glibc217-v8.patch
        if ! git -C v8 apply --reverse --check "$patch_file" 2>/dev/null; then
            git -C v8 apply "$patch_file"
        fi
        patch_file=$example/glibc217-node-cares.patch
        if ! git -C third_party/electron_node apply --reverse --check "$patch_file" 2>/dev/null; then
            git -C third_party/electron_node apply "$patch_file"
        fi
        ;;
    mac)
        target_cpu=arm64
        patch_file=$example/macos-squirrel-dtrace.patch
        if ! git -C third_party/squirrel.mac apply --reverse --check "$patch_file" 2>/dev/null; then
            git -C third_party/squirrel.mac apply "$patch_file"
        fi
        patch_file=$example/macos-main-menu.patch
        if ! git -C electron apply --reverse --check "$patch_file" 2>/dev/null; then
            git -C electron apply "$patch_file"
        fi
        python3 "$example/stage-mac-main-menu.py" \
            electron/shell/common/resources/mac/MainMenu.xib \
            "$work/macos-ibtool" out/rcc-macos-assets/MainMenu.nib
        xcode=$(realpath -e -- "$sdk/macos/27.0/xcode")
        mkdir -p build/mac_files
        if [[ ! -e build/mac_files/xcode_binaries && ! -L build/mac_files/xcode_binaries ]]; then
            ln -s "$xcode" build/mac_files/xcode_binaries
        fi
        if [[ $(realpath -e -- build/mac_files/xcode_binaries) != "$xcode" ]]; then
            printf 'Chromium already points to a different Xcode SDK.\n' >&2
            exit 1
        fi
        ;;
    win)
        target_cpu=x64
        patch_file=$example/windows-node-header-case.patch
        if ! git -C third_party/electron_node apply --reverse --check "$patch_file" 2>/dev/null; then
            git -C third_party/electron_node apply "$patch_file"
        fi
        patch_file=$example/windows-manifest.patch
        if ! git -C electron apply --reverse --check "$patch_file" 2>/dev/null; then
            git -C electron apply "$patch_file"
        fi
        manifest_script=electron/build/rcc_windows_manifest.py
        if ! cmp -s "$example/win-manifest.py" "$manifest_script"; then
            install -m 0644 "$example/win-manifest.py" "$manifest_script"
        fi
        rc=build/toolchain/win/rc/linux64/rc
        if [[ ! -x $rc ]]; then
            rc_sha=$(cat "$rc.sha1")
            if [[ ! $rc_sha =~ ^[0-9a-f]{40}$ ]]; then
                printf 'Invalid Chromium resource compiler checksum.\n' >&2
                exit 1
            fi
            rc_download=$(mktemp "$rc.XXXXXX")
            curl -fsSL --retry 2 --max-time 60 \
                "https://storage.googleapis.com/chromium-browser-clang/rc/$rc_sha" -o "$rc_download"
            printf '%s  %s\n' "$rc_sha" "$rc_download" | sha1sum -c -
            chmod +x "$rc_download"
            mv -- "$rc_download" "$rc"
        fi
        python3 "$sdk/scripts/windows.py" json "$sdk/windows/10.0.28000" > "$out/win_toolchain.json"
        if [[ ! -e build/win_toolchain.json ]]; then
            cp "$out/win_toolchain.json" build/win_toolchain.json
        elif ! cmp -s "$out/win_toolchain.json" build/win_toolchain.json; then
            printf 'Chromium already points to a different Windows SDK.\n' >&2
            exit 1
        fi
        export DEPOT_TOOLS_WIN_TOOLCHAIN=1
        ;;
esac
cat > "$out/args.gn" <<ARGS
import("//electron/build/args/all.gn")
target_os = "$platform"
target_cpu = "$target_cpu"
is_debug = false
is_component_build = false
is_component_ffmpeg = true
symbol_level = 0
chrome_pgo_phase = 0
use_remoteexec = false
clang_use_chrome_plugins = false
ARGS
case "$platform" in
    linux) printf 'target_sysroot = "%s"\nsystem_libdir = "lib64"\nuse_system_libffi = true\n' "$sysroot" >> "$out/args.gn" ;;
    mac) printf 'use_system_xcode = false\nmac_sdk_official_version = "27.0"\nenable_dsyms = false\nuse_v8_context_snapshot = true\nenable_precompiled_headers = false\n' >> "$out/args.gn" ;;
    win) printf 'use_v8_context_snapshot = true\nenable_precompiled_headers = false\n' >> "$out/args.gn" ;;
esac
if [[ -n ${ELECTRON_CLANG_BASE_PATH:-} ]]; then
    printf 'clang_base_path = "%s"\n' "$ELECTRON_CLANG_BASE_PATH" >> "$out/args.gn"
    if [[ $platform == linux ]]; then
        printf 'use_mold = false\n' >> "$out/args.gn"
    fi
fi
"$gn" gen "$out"
if [[ $action == build ]]; then
    exec "${NINJA:-ninja}" -C "$out" -j "${ELECTRON_BUILD_JOBS:-4}" electron:electron_dist_zip
fi
