"""Cross-build the locked upstream projects with an RCC macOS target view."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

HERE = Path(__file__).resolve().parent
LOCK = json.loads((HERE / "sources.json").read_text())


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def source(name, cache, work, offline):
    spec = LOCK[name]
    archive = cache / spec["sha256"] / spec["archive"]
    archive.parent.mkdir(parents=True, exist_ok=True)
    if not archive.exists():
        if offline:
            raise FileNotFoundError(f"{name}: offline cache miss at {archive}")
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            download = Path(tmp) / "download"
            urllib.request.urlretrieve(spec["url"], download)
            if sha(download) != spec["sha256"]:
                raise ValueError(f"{name}: download digest mismatch")
            download.replace(archive)
    if sha(archive) != spec["sha256"]:
        raise ValueError(f"{name}: cached source digest mismatch")
    with tarfile.open(archive) as tar:
        tar.extractall(work, filter="data")
    (src,) = work.iterdir()
    return src


def build(name, src, work, env, target, jobs):
    builddir = work / "build"
    builddir.mkdir()
    tc = env["CMAKE_TOOLCHAIN_FILE"]

    def run(*args, cwd=builddir):
        subprocess.run(args, cwd=cwd, env=env, check=True)

    if name == "pdfium":
        root = work / "gn-root"
        shutil.copytree(HERE / "pdfium-gn", root)
        # GN moved Apple framework declarations from libs to frameworks.
        gn_file = src / "BUILD.gn"
        legacy = "if (is_mac) {\n    libs += ["
        original = gn_file.read_text()
        if original.count(legacy) != 1:
            raise ValueError("PDFium GN compatibility edit no longer matches pinned source")
        gn_file.write_text(original.replace(legacy, "if (is_mac) {\n    frameworks = ["))
        third_party = src / "third_party/BUILD.gn"
        third_party.write_text(third_party.read_text().replace('    "libjpeg/makefile",\n', ""))
        src.rename(root / "third_party/pdfium")
        run(
            os.environ.get("GN", "gn"),
            "gen",
            builddir,
            f"--root={root}",
            "--args=pdf_enable_v8=false pdf_enable_xfa=false",
            cwd=root,
        )
        run("ninja", "-C", builddir, "-j", jobs, "pdf-render")
        return [builddir / "pdf-render"]
    if name == "ffmpeg":
        run(
            src / "configure",
            "--enable-cross-compile",
            "--target-os=darwin",
            f"--arch={target['arch']}",
            f"--cc={env['CC']}",
            f"--cxx={env['CXX']}",
            "--nm=llvm-nm",
            f"--ar={env['AR']}",
            f"--ranlib={env['RANLIB']}",
            f"--sysroot={target['sysroot']}",
            "--disable-autodetect",
            "--disable-doc",
            "--disable-debug",
            "--disable-network",
            "--disable-stripping",
            "--disable-shared",
            "--enable-static",
            "--disable-everything",
            "--enable-ffmpeg",
            "--enable-ffprobe",
            "--enable-protocol=file,pipe",
            "--enable-demuxer=pcm_s16le,wav,rawvideo,avi",
            "--enable-muxer=pcm_s16le,wav,rawvideo,avi",
            "--enable-decoder=pcm_s16le,ffv1,rawvideo",
            "--enable-encoder=pcm_s16le,ffv1,rawvideo",
            "--enable-filter=aresample,aformat,anull",
        )
        run("make", "-j", jobs, "ffmpeg", "ffprobe")
        return [builddir / "ffmpeg", builddir / "ffprobe"]
    if name == "protobuf":
        run(
            "cmake",
            "-G",
            "Ninja",
            "-S",
            src / "cmake",
            "-B",
            builddir,
            f"-DCMAKE_TOOLCHAIN_FILE={tc}",
            "-DCMAKE_BUILD_TYPE=Release",
            "-Dprotobuf_BUILD_TESTS=OFF",
            "-Dprotobuf_WITH_ZLIB=OFF",
        )
        run("cmake", "--build", builddir, "--target", "protoc", "-j", jobs)
        return [builddir / "protoc"]
    if name == "webp":
        run(
            "cmake",
            "-G",
            "Unix Makefiles",
            "-S",
            src,
            "-B",
            builddir,
            f"-DCMAKE_TOOLCHAIN_FILE={tc}",
            "-DCMAKE_BUILD_TYPE=Release",
            "-DWEBP_BUILD_VWEBP=OFF",
            "-DWEBP_BUILD_ANIM_UTILS=OFF",
            "-DWEBP_BUILD_EXTRAS=OFF",
            "-DBUILD_SHARED_LIBS=OFF",
        )
        run("cmake", "--build", builddir, "--target", "cwebp", "dwebp", "-j", jobs)
        return [builddir / "cwebp", builddir / "dwebp"]
    if name == "zstd":
        run(
            "make",
            "-C",
            src / "programs",
            "-j",
            jobs,
            "zstd",
            f"CC={env['CC']}",
            f"AR={env['AR']}",
            "HAVE_ZLIB=0",
            "HAVE_LZMA=0",
            "HAVE_LZ4=0",
        )
        return [src / "programs/zstd"]
    if name == "xz":
        build_triple = subprocess.check_output(
            ["sh", src / "build-aux/config.guess"], text=True
        ).strip()
        run(
            src / "configure",
            f"--build={build_triple}",
            f"--host={target['target_triple']}",
            # Autoconf defaults to -g on Darwin. A single-step debug link
            # requests dsymutil and can turn configure probes into false negatives.
            "CFLAGS=-O2",
            "--disable-shared",
            "--enable-static",
            "--disable-nls",
            "--disable-doc",
            "--disable-scripts",
        )
        run("make", "-j", jobs)
        return [builddir / "src/xz/xz"]
    cross = work / "cross.ini"
    cross.write_text(
        "[binaries]\n"
        + "".join(
            f"{key} = '{env[var]}'\n" for key, var in [("c", "CC"), ("cpp", "CXX"), ("ar", "AR")]
        )
        + f"[host_machine]\nsystem = 'darwin'\ncpu_family = '{target['arch']}'\n"
        f"cpu = '{target['arch']}'\nendian = 'little'\n[properties]\nneeds_exe_wrapper = true\n"
    )
    run(
        "meson",
        "setup",
        builddir,
        src,
        "--cross-file",
        cross,
        "--default-library=static",
        "--buildtype=release",
        "--wrap-mode=nodownload",
        "-Dauto_features=disabled",
        "-Dzlib=none",
    )
    run("meson", "compile", "-C", builddir, "-j", jobs)
    run(
        env["CC"],
        "-I",
        src / "include",
        HERE / "glyph.c",
        builddir / "libfreetype.a",
        "-o",
        builddir / "ft-glyph",
    )
    return [builddir / "ft-glyph"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rcc", type=Path, required=True)
    parser.add_argument("--profile", choices=["macos-aarch64", "macos-x86_64"], required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument(
        "--cache",
        type=Path,
        default=Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
        / "rcc/upstream-compat",
    )
    parser.add_argument(
        "--offline", action="store_true", help="require a verified local source archive"
    )
    parser.add_argument("-j", type=int, default=4)
    parser.add_argument("projects", nargs="*")
    args = parser.parse_args()
    names = args.projects or list(LOCK)
    if args.j < 1 or any(n not in LOCK for n in names):
        parser.error("invalid jobs or project name")
    if len(names) != len(set(names)):
        parser.error("each project may be selected once per run")
    rcc = args.rcc.resolve(strict=True)
    output = args.out.resolve()
    if any((output / name).exists() for name in names):
        parser.error("select a fresh output directory for these projects")
    output.mkdir(exist_ok=True, parents=True)
    manifest = json.loads(
        subprocess.check_output([rcc, "env", "--profile", args.profile, "--format", "json"])
    )
    target = manifest["target"]
    env = os.environ.copy()
    for key in target["forbidden_env"]:
        env.pop(key, None)
    env.update(manifest["variables"])
    for key in ["cc", "cxx", "ar", "ranlib"]:
        env[key.upper()] = target["tools"][key]["path"]
    for name in names:
        with tempfile.TemporaryDirectory(prefix=f"rcc-{name}-") as tmp:
            work = Path(tmp)
            src = source(name, args.cache, work, args.offline)
            binaries = build(name, src, work, env, target, str(args.j))
            with tempfile.TemporaryDirectory(dir=output) as stage:
                dst = Path(stage)
                hashes = {}
                for binary in binaries:
                    path = dst / binary.name
                    shutil.copy2(binary.resolve(strict=True), path)
                    subprocess.run([rcc, "verify", "--profile", args.profile, path], check=True)
                    hashes[path.name] = sha(path)
                receipt = dict(
                    project=name,
                    source=LOCK[name],
                    host=platform.platform(),
                    profile=args.profile,
                    target=target["target_triple"],
                    identity=manifest["toolchain_identity"],
                    rcc_version=subprocess.check_output([rcc, "--version"], text=True).strip(),
                    rcc_sha256=sha(rcc),
                    binaries=hashes,
                )
                (dst / "build.json").write_text(json.dumps(receipt, indent=2) + "\n")
                dst.rename(output / name)


if __name__ == "__main__":
    main()
