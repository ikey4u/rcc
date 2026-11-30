#!/bin/sh
# Stage cargo-rcc and the release rcc into dist/bin and zip them as
# dist/rcc-{os}-{arch}-{version}.zip.
#
# cargo-rcc and rcc are always rebuilt. LLVM objects under inner/ are reused
# when present; a missing engine falls back to the full host release script.
# An existing dist/rcc-release/rcc is only a pack source, never the product.
set -eu

script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repository=$(CDPATH= cd -- "$script_directory/.." && pwd)
archive_cache=${RCC_ARCHIVE_CACHE:-$repository/.cache}
bin_dir=$repository/dist/bin
rcc_release_dir=$repository/dist/rcc-release

workspace_version() {
    awk '
        $0 == "[workspace.package]" { in_section = 1; next }
        /^\[/ { in_section = 0 }
        in_section && $1 == "version" {
            gsub(/"/, "", $3)
            print $3
            exit
        }
    ' "$repository/Cargo.toml"
}

host_label() {
    host=$(rustc -vV | awk '/^host:/{print $2}')
    case "$host" in
        aarch64-apple-darwin) printf '%s\n' macos-arm64 ;;
        x86_64-apple-darwin) printf '%s\n' macos-x64 ;;
        aarch64-unknown-linux-gnu|aarch64-unknown-linux-musl) printf '%s\n' linux-arm64 ;;
        x86_64-unknown-linux-gnu|x86_64-unknown-linux-musl) printf '%s\n' linux-x64 ;;
        x86_64-pc-windows-msvc|x86_64-pc-windows-gnu) printf '%s\n' windows-x64 ;;
        aarch64-pc-windows-msvc) printf '%s\n' windows-arm64 ;;
        *)
            echo "unsupported rustc host for release packaging: $host" >&2
            exit 64
            ;;
    esac
}

build_full_rcc() (
    mkdir -p "$repository/dist"
    build_root=$(mktemp -d "$repository/dist/.rcc-release-build.XXXXXXXX")
    trap 'rm -rf "$build_root"' EXIT
    build_output=$build_root/rcc-release

    bootstrap_archive=$archive_cache/LLVM-22.1.8-macOS-ARM64.tar.xz
    source_archive=$archive_cache/llvm-project-22.1.8.src.tar.xz
    musl_archive=$archive_cache/musl-1.2.5.tar.gz
    for archive in "$bootstrap_archive" "$source_archive" "$musl_archive"; do
        if [ ! -f "$archive" ]; then
            echo "pinned archive missing after fetch: $archive" >&2
            exit 66
        fi
    done
    (. "$script_directory/lib/posix.sh"; make_command >/dev/null)

    echo "building release rcc into $build_output" >&2
    host=$(rustc -vV | awk '/^host:/{print $2}')
    case "$host" in
        aarch64-apple-darwin)
            RCC_ARCHIVE_CACHE=$archive_cache \
            RCC_GLIBC_RUNTIME_RPM=$archive_cache/glibc-2.17-326.el7_9.x86_64.rpm \
            RCC_GLIBC_HEADERS_RPM=$archive_cache/glibc-headers-2.17-326.el7_9.x86_64.rpm \
            RCC_GLIBC_DEVEL_RPM=$archive_cache/glibc-devel-2.17-326.el7_9.x86_64.rpm \
            RCC_KERNEL_HEADERS_RPM=$archive_cache/kernel-headers-3.10.0-1160.el7.x86_64.rpm \
            "$script_directory/build-macos-arm64-release.sh" \
                "$bootstrap_archive" \
                "$source_archive" \
                "$musl_archive" \
                "$build_output"
            ;;
        x86_64-apple-darwin)
            RCC_ARCHIVE_CACHE=$archive_cache \
            "$script_directory/build-macos-x64-release.sh" \
                "$bootstrap_archive" \
                "$source_archive" \
                "$musl_archive" \
                "$build_output"
            ;;
        x86_64-unknown-linux-gnu|x86_64-unknown-linux-musl)
            resource_archive=$archive_cache/LLVM-22.1.8-macOS-ARM64.tar.xz
            RCC_ARCHIVE_CACHE=$archive_cache \
            "$script_directory/build-linux-x86_64-release.sh" \
                "$resource_archive" \
                "$source_archive" \
                "$musl_archive" \
                "$build_output"
            ;;
        aarch64-unknown-linux-gnu|aarch64-unknown-linux-musl)
            resource_archive=$archive_cache/LLVM-22.1.8-macOS-ARM64.tar.xz
            RCC_ARCHIVE_CACHE=$archive_cache \
            "$script_directory/build-linux-aarch64-release.sh" \
                "$resource_archive" \
                "$source_archive" \
                "$musl_archive" \
                "$build_output"
            ;;
        x86_64-pc-windows-msvc|x86_64-pc-windows-gnu)
            resource_archive=$archive_cache/LLVM-22.1.8-macOS-ARM64.tar.xz
            RCC_ARCHIVE_CACHE=$archive_cache \
            "$script_directory/build-windows-x64-release.sh" \
                "$resource_archive" \
                "$source_archive" \
                "$musl_archive" \
                "$build_output"
            ;;
        aarch64-pc-windows-msvc)
            resource_archive=$archive_cache/LLVM-22.1.8-macOS-ARM64.tar.xz
            RCC_ARCHIVE_CACHE=$archive_cache \
            "$script_directory/build-windows-arm64-release.sh" \
                "$resource_archive" \
                "$source_archive" \
                "$musl_archive" \
                "$build_output"
            ;;
        *)
            echo "no release build script for rustc host $host" >&2
            exit 64
            ;;
    esac

    if [ -e "$rcc_release_dir" ] || [ -L "$rcc_release_dir" ]; then
        mv "$rcc_release_dir" "$build_root/previous"
    fi
    if ! mv "$build_output" "$rcc_release_dir"; then
        if [ -e "$build_root/previous" ] || [ -L "$build_root/previous" ]; then
            mv "$build_root/previous" "$rcc_release_dir"
        fi
        exit 73
    fi
)

rebuild_rcc() {
    relink_status=0
    "$script_directory/relink-rcc.sh" || relink_status=$?
    if [ "$relink_status" -eq 0 ]; then
        rcc=$rcc_release_dir/rcc
        if [ ! -x "$rcc" ] && [ -x "$rcc.exe" ]; then
            rcc=$rcc.exe
        fi
        return 0
    fi
    if [ "$relink_status" -ne 69 ]; then
        exit "$relink_status"
    fi
    build_full_rcc
    rcc=$rcc_release_dir/rcc
    if [ ! -x "$rcc" ] && [ -x "$rcc.exe" ]; then
        rcc=$rcc.exe
    fi
}

version=$(workspace_version)
if [ -z "$version" ]; then
    echo "could not read workspace.package version from Cargo.toml" >&2
    exit 65
fi
os_arch=$(host_label)
archive=$repository/dist/rcc-${os_arch}-${version}.zip

echo "fetching pinned LLVM, musl, and glibc archives into $archive_cache"
RCC_ARCHIVE_CACHE=$archive_cache "$script_directory/fetch-pinned-archives.sh"

echo "fetching locked Cargo dependencies"
cargo fetch --locked --manifest-path "$repository/Cargo.toml"

echo "building cargo-rcc"
cargo build \
    --manifest-path "$repository/Cargo.toml" \
    --release \
    --offline \
    --locked \
    -p cargo-rcc

cargo_rcc=$repository/target/release/cargo-rcc
if [ ! -x "$cargo_rcc" ] && [ -x "$cargo_rcc.exe" ]; then
    cargo_rcc=$cargo_rcc.exe
fi
if [ ! -x "$cargo_rcc" ]; then
    echo "cargo-rcc was not produced at $cargo_rcc" >&2
    exit 65
fi

rebuild_rcc
if [ ! -x "$rcc" ] && [ -x "$rcc.exe" ]; then
    rcc=$rcc.exe
fi
if [ ! -x "$rcc" ]; then
    echo "release rcc is not an executable: $rcc" >&2
    exit 65
fi

rm -rf "$bin_dir"
mkdir -p "$bin_dir"
cargo_rcc_name=$(basename "$cargo_rcc")
rcc_name=$(basename "$rcc")
install -m 755 "$cargo_rcc" "$bin_dir/$cargo_rcc_name"
install -m 755 "$rcc" "$bin_dir/$rcc_name"

python3 "$script_directory/release-zip.py" "$archive" "$bin_dir/$cargo_rcc_name" "$bin_dir/$rcc_name"

echo "release binaries: $bin_dir/$cargo_rcc_name $bin_dir/$rcc_name"
echo "release archive: $archive"

python3 "$script_directory/release-sbom.py" "$archive"
if [ -n "${RCC_RELEASE_SIGNING_KEY:-}" ]; then
    inventory=${archive%.zip}.cdx.json
    openssl dgst -sha256 -sign "$RCC_RELEASE_SIGNING_KEY" -out "$inventory.sig" "$inventory"
fi
