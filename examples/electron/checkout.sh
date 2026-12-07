#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
work=${ELECTRON_WORK_DIR:-$repo/.cache/electron-cross}
electron_url=https://github.com/electron/electron.git
version=v45.6.1
revision=5be310e6f2e0fe786f6496fb7cfbf113f99c8139
action=${1:-source}
case "$action" in
    source|sync|hooks) ;;
    *) printf 'Usage: %s [source|sync|hooks]\n' "$0" >&2; exit 2 ;;
esac
mkdir -p "$work/src"
cd "$work"
if [[ ! -e src/electron/.git ]]; then
    git clone --depth=1 --branch="$version" "$electron_url" src/electron
fi
if [[ $(git -C src/electron rev-parse HEAD) != "$revision" ]]; then
    printf 'Expected Electron %s (%s) in %s/src/electron\n' "$version" "$revision" "$PWD" >&2
    exit 1
fi
for patch_file in "$repo/examples/electron/"glibc217-{stdio,file-dialog}.patch; do
    if ! git -C src/electron apply --reverse --check "$patch_file" 2>/dev/null; then
        git -C src/electron apply "$patch_file"
    fi
done
if [[ $action == source ]]; then
    exit 0
fi

if [[ ! -e depot_tools/.git ]]; then
    git clone --depth=1 https://chromium.googlesource.com/chromium/tools/depot_tools.git depot_tools
fi
if [[ ! -e .gclient ]]; then
    cat > .gclient <<CONFIG
solutions = [{"name": "src/electron", "url": "$electron_url@$revision", "managed": False, "custom_deps": {}, "custom_vars": {"checkout_clang_tidy": False}}]
target_os = ["linux", "mac", "win"]
CONFIG
fi
export PATH="$PWD/depot_tools:$PATH" DEPOT_TOOLS_UPDATE=0 DEPOT_TOOLS_METRICS=0 DEPOT_TOOLS_WIN_TOOLCHAIN=0
if [[ $action == sync ]]; then
    exec gclient sync --no-history --nohooks --jobs "${ELECTRON_SYNC_JOBS:-16}"
fi
exec gclient runhooks
