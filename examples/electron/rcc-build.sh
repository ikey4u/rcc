#!/usr/bin/env bash
set -euo pipefail

example=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$example/../.." && pwd)
work=$(realpath -e -- "${ELECTRON_WORK_DIR:-$repo/.cache/electron-cross}")
platform=${1:-}
action=${2:-build}
sdk=${ZSDK_DIR:-$HOME/zsdk}
if [[ ! -d $sdk && -z ${ZSDK_DIR:-} && -d /data/zsdk ]]; then sdk=/data/zsdk; fi
case "$platform" in
    linux) profile=linux-x86_64-gnu-glibc217; sysroot=$(realpath -e -- "${ELECTRON_LINUX_SYSROOT:?Set the glibc 2.17 desktop sysroot}") ;;
    mac)
        profile=macos-aarch64
        sysroot=$(realpath -e -- "$sdk/macos/27.0/xcode/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk")
        export RCC_APPLE_SDK_ROOT=$sysroot
        ;;
    win)
        profile=windows-x86_64-msvc
        sysroot=$(realpath -e -- "$sdk/windows/10.0.28000/vs_files")
        export RCC_WINDOWS_SDK_ROOT="$sysroot/Windows Kits/10"
        export RCC_MSVC_TOOLS_ROOT="$sysroot/VC/Tools/MSVC/14.50.35717"
        ;;
    *) printf 'Usage: %s linux|mac|win [gen|build]\n' "$0" >&2; exit 2 ;;
esac
rcc=$(realpath -e -- "${RCC:?Set RCC to the controller under test}")
pack_args=()
if [[ -n ${RCC_GN_PACK:-} ]]; then
    pack=$(realpath -e -- "$RCC_GN_PACK")
    pack_args=(--pack "$pack" --allow-external-pack)
fi
upstream=$work/src/third_party/llvm-build/Release+Asserts
shim=$work/gn-rcc-$platform
mkdir -p "$shim/bin"
for tool in "$upstream"/bin/*; do ln -sfn "$tool" "$shim/bin/${tool##*/}"; done
ln -sfn "$upstream/lib" "$shim/lib"
for tool in clang clang++ clang-cl lld-link; do ln -sfn "$example/gn-tool.py" "$shim/bin/$tool"; done
cc=$("$rcc" "${pack_args[@]}" print tool --profile "$profile" --kind cc)
clang_major=$("$cc" --version | sed -nE '1s/.*clang version ([0-9]+).*/\1/p')
linker=
linker_has_libpaths=0
unwind=
if [[ $platform == win ]]; then
    linker=$("$rcc" "${pack_args[@]}" print tool --profile "$profile" --kind linker)
    if "$rcc" "${pack_args[@]}" env --profile "$profile" --format json | python3 -c '
import json, sys
data = json.load(sys.stdin)
args = data.get("target", {}).get("tools", {}).get("linker", {}).get("injected_args", [])
sys.exit(0 if any(a.lower().startswith("/libpath:") for a in args) else 1)
'; then
        linker_has_libpaths=1
    fi
elif [[ $platform == linux ]]; then
    mkdir -p "$shim/linux-uapi/linux"
    uapi_dir=$work/src/build/linux/debian_bullseye_amd64-sysroot/usr/include/linux
    install -m 0644 "$uapi_dir/"{sync_file,input-event-codes,kcmp,media,videodev2,v4l2-common,v4l2-controls}.h \
        "$shim/linux-uapi/linux/"
    unwind=${RCC_GN_UNWIND:-}
    if [[ -z $unwind ]]; then
        runtime_root=$("$rcc" "${pack_args[@]}" print sysroot --profile "$profile")
        unwind=$runtime_root/usr/lib/libunwind.a
    fi
    unwind=$(realpath -e -- "$unwind")
fi
python3 - "$shim/bin/rcc-gn.json" "$platform" "$sysroot" "$upstream/bin" "$cc" "$linker" "$shim/trace.jsonl" "$unwind" "$clang_major" "$linker_has_libpaths" <<'PY'
import json, sys
import tempfile
from pathlib import Path
output, platform, sysroot, upstream, cc, linker, trace, unwind, clang_major, linker_has_libpaths = sys.argv[1:]
root = Path(sysroot)
libpaths = [str(root / path) for path in (
    'VC/Tools/MSVC/14.50.35717/lib/x64',
    'VC/Tools/MSVC/14.50.35717/atlmfc/lib/x64',
    'Windows Kits/10/Lib/10.0.28000.0/ucrt/x64',
    'Windows Kits/10/Lib/10.0.28000.0/um/x64',
)] if platform == 'win' and linker_has_libpaths != '1' else []
output = Path(output)
with tempfile.NamedTemporaryFile(mode='w', dir=output.parent, delete=False) as config:
    json.dump(dict(platform=platform, sysroot=sysroot, upstream_bin=upstream,
        cc=cc, linker=linker, trace=trace, libpaths=libpaths, unwind=unwind, clang_major=clang_major), config)
Path(config.name).replace(output)
PY
export ELECTRON_CLANG_BASE_PATH=$shim
export ELECTRON_GN_OUT=${ELECTRON_GN_OUT:-out/electron-rcc-$platform}
"$example/upstream-build.sh" "$platform" "$action"
if [[ $action == build ]]; then
    verify_args=()
    if [[ $platform == linux ]]; then verify_args+=(--glibc-root "$sysroot"); fi
    cd "$work/src"
    exec "$example/verify-dist.py" "$platform" "$ELECTRON_GN_OUT/dist.zip" --rcc "$rcc" "${verify_args[@]}"
fi
