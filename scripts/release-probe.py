"""Build on the host, then copy the output directory to the target and run it."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def build(args):
    rcc = args.rcc.resolve(strict=True)
    adapter = args.adapter.resolve(strict=True)
    profiles = [line.split() for line in output(rcc, "targets").splitlines()[1:]]
    row = next((row for row in profiles if row[:2] == [args.profile, "Target"]), None)
    if row is None or row[-1] != "yes":
        raise SystemExit(f"profile missing from release payload: {args.profile}")
    triple = row[2]
    subprocess.run([rcc, "doctor", "--profile", args.profile], check=True)
    name = "release-probe.exe" if "windows" in triple else "release-probe"
    args.directory.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run([adapter, "--rcc", rcc, "build", "--locked", "--release",
                        "--target", triple, "--manifest-path",
                        ROOT / "examples/release-probe/Cargo.toml"],
                       env=dict(os.environ, CARGO_TARGET_DIR=tmp, RCC_PROBE_RUNTIME_DIR=str(args.directory.resolve())), check=True)
        binary = args.directory / name
        shutil.copy2(Path(tmp) / triple / "release" / name, binary)
        subprocess.run([rcc, "verify", "--profile", args.profile, binary], check=True)
    evidence = dict(host=platform.platform(), profile=args.profile, target=triple,
                    rcc_sha256=digest(rcc), adapter_sha256=digest(adapter),
                    version=output(rcc, "--version"), adapter_version=output(adapter, "--version"),
                    native_identity=output(rcc, "print", "identity", "--profile", args.profile),
                    rustc=output(os.environ.get("RUSTC", "rustc"), "-vV"), binary_sha256=digest(binary))
    if "windows" in triple:
        dll = args.directory / "rcc_probe_dll.dll"
        subprocess.run([rcc, "verify", "--profile", args.profile, dll], check=True)
        evidence["dll_sha256"] = digest(dll)
    (args.directory / "build.json").write_text(json.dumps(evidence, indent=2))


def run(args):
    record = json.loads((args.directory / "build.json").read_text())
    triple = record["target"]
    system = "Windows" if "windows" in triple else "Darwin" if "darwin" in triple else "Linux"
    if platform.system() != system:
        raise SystemExit(f"requires a {system} target runner")
    binary = args.directory.resolve() / ("release-probe.exe" if system == "Windows" else "release-probe")
    if system == "Windows" and digest(args.directory / "rcc_probe_dll.dll") != record["dll_sha256"]:
        raise SystemExit("runtime DLL digest differs from build receipt")
    if digest(binary) != record["binary_sha256"] or output(binary) != "rcc-release-ok":
        raise SystemExit("release probe failed")
    receipt = dict(record, runner=platform.platform(), runner_arch=platform.machine(), result="passed")
    if args.glibc_libdir:
        if record["profile"] != "linux-x86_64-gnu-glibc217":
            raise SystemExit("this baseline runner requires the x86_64 GNU 2.17 profile")
        libdir = args.glibc_libdir.resolve(strict=True)
        loader = libdir / "ld-linux-x86-64.so.2"
        invocation = [loader, "--inhibit-cache", "--library-path", libdir]
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("LD_")}
        def execute(arguments):
            return subprocess.check_output(invocation + arguments, text=True, env=clean_env).strip()
        libc_banner = execute([libdir / "libc.so.6"]).splitlines()[0]
        if "release version 2.17," not in libc_banner:
            raise SystemExit(f"unexpected libc: {libc_banner}")
        resolved = execute(["--list", binary])
        for line in resolved.splitlines():
            if " => " in line and line.split(" => ", 1)[0].strip() != "linux-vdso.so.1":
                dependency = line.split(" => ", 1)[1].rsplit(" (", 1)[0]
                if not Path(dependency).resolve().is_relative_to(libdir):
                    raise SystemExit(f"dependency outside baseline directory: {dependency}")
        if execute([binary]) != "rcc-release-ok":
            raise SystemExit("glibc baseline probe failed")
        receipt.update(baseline_libc=libc_banner, baseline_libraries=resolved,
                       baseline_loader_sha256=digest(loader))
    (args.directory / "run.json").write_text(json.dumps(receipt, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    builder = commands.add_parser("build")
    builder.add_argument("profile")
    builder.add_argument("--rcc", required=True, type=Path)
    builder.add_argument("--adapter", required=True, type=Path)
    builder.set_defaults(action=build)
    runner = commands.add_parser("run")
    runner.add_argument("--glibc-libdir", type=Path, help="also run with the pinned x86_64 glibc 2.17 loader and libraries")
    runner.set_defaults(action=run)
    for command in (builder, runner):
        command.add_argument("directory", type=Path)
    options = parser.parse_args()
    options.action(options)
