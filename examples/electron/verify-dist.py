#!/usr/bin/env python3
"""Verify a zipped Electron distribution produced by the GN build."""
import argparse
import os
import re
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path


def verify_glibc(files):
    maximum = (0, 0)
    for path in files:
        versions = subprocess.check_output(['readelf', '--version-info', str(path)], text=True)
        needs = versions.partition('Version needs section')[2]
        for label in re.findall(r'\bName: (GLIBC_\S+)', needs):
            version = label.removeprefix('GLIBC_')
            if not re.fullmatch(r'\d+(?:\.\d+)+', version):
                raise SystemExit(f'{path.name}: unsupported glibc version {label}')
            required = tuple(map(int, version.split('.')))
            if required > (2, 17):
                raise SystemExit(f'{path.name}: {label} exceeds glibc 2.17')
            maximum = max(maximum, required)
    print(f'{len(files)} Linux ELF files checked, highest GLIBC requirement: {".".join(map(str, maximum))}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('platform', choices=('linux', 'mac', 'win'))
    parser.add_argument('archive', type=Path)
    parser.add_argument('--rcc', default='rcc')
    parser.add_argument('--glibc-root', type=Path)
    parser.add_argument('--patchelf', default='patchelf')
    parser.add_argument('--browser', action='store_true',
                        help='also render a page on glibc 2.17 using xvfb-run')
    args = parser.parse_args()
    if args.platform == 'linux' and args.glibc_root is None:
        parser.error('--glibc-root is required to run the Linux runtime check')
    if args.browser and args.platform != 'linux':
        parser.error('--browser is only supported for Linux distributions')
    profiles = {'linux': 'linux-x86_64-gnu-glibc217', 'mac': 'macos-aarch64', 'win': 'windows-x86_64-msvc'}
    executables = {'linux': 'electron', 'mac': 'Electron.app/Contents/MacOS/Electron', 'win': 'electron.exe'}
    with tempfile.TemporaryDirectory(prefix='rcc-electron-dist-') as workspace:
        root = Path(workspace)
        with zipfile.ZipFile(args.archive) as archive:
            names = {Path(member.filename).name for member in archive.infolist() if not member.is_dir()}
            missing = {'icudtl.dat', 'resources.pak'} - names
            if missing:
                raise SystemExit(f'missing Electron distribution resources: {", ".join(sorted(missing))}')
            for member in archive.infolist():
                path = root / member.filename
                if not path.resolve().is_relative_to(root):
                    raise SystemExit(f'unsafe archive member: {member.filename}')
                if member.is_dir():
                    continue
                path.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(member) as source, path.open('wb') as destination:
                    shutil.copyfileobj(source, destination)
        main_executable = root / executables[args.platform]
        binaries = [main_executable]
        if args.platform == 'mac':
            framework = root / 'Electron.app/Contents/Frameworks/Electron Framework.framework/Versions/A'
            binaries.append(framework / 'Electron Framework')
            if not (framework / 'Resources/MainMenu.nib').stat().st_size:
                raise SystemExit('empty macOS MainMenu.nib')
        elif args.platform == 'win':
            binaries.extend(sorted(root.rglob('*.dll')))
        for binary in binaries:
            subprocess.run([args.rcc, 'verify', '--profile', profiles[args.platform], str(binary)], check=True)
        if args.platform == 'linux':
            files = []
            for path in root.rglob('*'):
                if path.is_file():
                    with path.open('rb') as source:
                        if source.read(4) == b'\x7fELF':
                            files.append(path)
            verify_glibc(files)
            sysroot = args.glibc_root.resolve(strict=True)
            libraries = ':'.join(str(sysroot / path) for path in ('lib64', 'usr/lib64', 'lib', 'usr/lib'))
            env = {key: value for key, value in os.environ.items()
                   if key not in ('LD_PRELOAD', 'LD_LIBRARY_PATH', 'LD_AUDIT')}
            loader = [str(sysroot / 'lib64/ld-linux-x86-64.so.2'), '--inhibit-cache',
                      '--library-path', libraries]
            libc = subprocess.check_output([*loader, str(sysroot / 'lib64/libc.so.6')],
                                           env=env, text=True, timeout=30)
            if not re.search(r'\brelease version 2\.17\b', libc):
                raise SystemExit(f'invalid glibc 2.17 runtime root: {sysroot}')
            dependencies = subprocess.check_output([*loader, '--list', str(main_executable)],
                                                   env=env, cwd=root, text=True, timeout=30)
            for path in re.findall(r'=> (/.+?) \(0x', dependencies):
                resolved = Path(path).resolve()
                if not (resolved.is_relative_to(root) or resolved.is_relative_to(sysroot)):
                    raise SystemExit(f'Electron dependency resolved outside distribution and sysroot: {path}')
            patchelf = shutil.which(args.patchelf)
            if patchelf is None:
                raise SystemExit('Linux runtime verification requires patchelf')
            # A direct loader invocation makes /proc/self/exe point to the loader.
            # Set the interpreter in the temporary copy so Chromium can find ICU.
            subprocess.run([patchelf, '--set-interpreter', loader[0], str(main_executable)], check=True)
            main_executable.chmod(0o700)
            env['LD_LIBRARY_PATH'] = libraries
            env['ELECTRON_RUN_AS_NODE'] = '1'
            version = subprocess.check_output([str(main_executable), '--version'],
                                              env=env, cwd=root, text=True, timeout=30)
            if not re.fullmatch(r'v\d+\.\d+\.\d+\s*', version):
                raise SystemExit(f'unexpected Electron runtime version: {version!r}')
            print(f'Electron embedded Node ran on glibc 2.17: {version.strip()}')
            if args.browser:
                crashpad = root / 'chrome_crashpad_handler'
                subprocess.run([patchelf, '--set-interpreter', loader[0], str(crashpad)], check=True)
                crashpad.chmod(0o700)
                smoke = Path(__file__).resolve().with_name('browser-smoke.cjs')
                del env['ELECTRON_RUN_AS_NODE']
                del env['LD_LIBRARY_PATH']
                subprocess.run([
                    'xvfb-run', '-a', 'env', f'LD_LIBRARY_PATH={libraries}',
                    f"EXPECT_LIBC={(sysroot / 'lib64/libc.so.6').resolve()}",
                    str(main_executable), '--ozone-platform=x11', '--no-sandbox',
                    '--disable-gpu', '--disable-dev-shm-usage', str(smoke),
                ], env=env, cwd=root, check=True, timeout=120)


if __name__ == '__main__':
    main()
