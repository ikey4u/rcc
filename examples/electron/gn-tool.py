#!/usr/bin/env python3
"""Route GN target C/C++ and linker invocations to pre-bound RCC tools."""
import json
import os
import subprocess
import sys
from pathlib import Path


name = Path(sys.argv[0]).name
config = json.loads(Path(sys.argv[0]).with_name('rcc-gn.json').read_text())
args = sys.argv[1:]
platform = config['platform']
windows_cpus = {
    '/arch:avx': 'sandybridge',
    '/arch:avx2': 'haswell',
    '/arch:avx512': 'skylake-avx512',
}


def is_target():
    if platform == 'win':
        return name in ('clang-cl', 'lld-link')
    if platform == 'mac':
        return '--target=arm64-apple-macos' in args
    if '-o' in args:
        output = Path(args[args.index('-o') + 1])
        if any(part in ('clang_x64', 'clang_x64_for_rust_host_build_tools') for part in output.parts):
            return False
    return any(
        arg.startswith('--sysroot=') and Path(arg.split('=', 1)[1]).resolve() == Path(config['sysroot'])
        for arg in args
    )


def bound_arguments():
    result = []
    pending = iter(args)
    for arg in pending:
        if platform == 'mac' and arg == '-isysroot':
            if Path(next(pending)).resolve() != Path(config['sysroot']):
                raise SystemExit('GN supplied a different macOS SDK')
        elif platform == 'linux' and arg.startswith('--sysroot='):
            if Path(arg.split('=', 1)[1]).resolve() != Path(config['sysroot']):
                raise SystemExit('GN supplied a different Linux sysroot')
        elif platform == 'win' and arg.lower().startswith('/winsysroot'):
            path = arg[len('/winsysroot'):].lstrip(':') or next(pending)
            if Path(path).resolve() != Path(config['sysroot']):
                raise SystemExit('GN supplied a different Windows SDK')
        elif platform == 'win' and name == 'clang-cl' and arg.lower() in windows_cpus:
            # Keep Clang's exact CPU selection for SIMD-dispatched objects.
            result.append('/clang:-march=' + windows_cpus[arg.lower()])
        elif config.get('clang_major') == '23' and arg.removeprefix('/clang:') == '-Wno-stringop-overread':
            # Clang 24 introduced this warning. Clang 23 has nothing to suppress.
            continue
        elif platform != 'win' and arg == '-fuse-ld=lld':
            continue
        elif platform == 'linux' and arg.startswith('--ld-path=') and Path(arg.split('=', 1)[1]).name == 'ld.lld':
            continue
        elif platform == 'linux' and arg in ('-Bdynamic', '-Bstatic'):
            result.append('-Wl,' + arg)
        else:
            result.append(arg)
    return result


def mac_link_metadata(arguments):
    install_name = None
    rpaths = {}
    dyld_locations = ('@rpath', '@loader_path', '@executable_path')
    for index, arg in enumerate(arguments):
        if arg == '-rpath':
            value_index = index + 1
            option, prefix, value = arg, '', arguments[value_index]
        elif arg.startswith(('-Wl,-install_name,', '-Wl,-rpath,')):
            _, option, value = arg.split(',', 2)
            value_index, prefix = index, f'-Wl,{option},'
        else:
            continue
        if value.split('/', 1)[0] not in dyld_locations:
            continue
        # RCC rejects forwarded @ tokens because LLD can read them as
        # response files. Use an equal-length load command during linking.
        placeholder = '/' + value[1:]
        arguments[value_index] = prefix + placeholder
        if option == '-install_name':
            install_name = value
        else:
            rpaths[placeholder] = value
    changes = ['-id', install_name] if install_name is not None else []
    for placeholder, value in rpaths.items():
        changes.extend(('-rpath', placeholder, value))
    return changes


metadata = []
if not is_target():
    tool = str(Path(config['upstream_bin']) / name)
else:
    if name == 'lld-link':
        tool = config['linker']
        if args[:1] != ['/lib'] and config.get('libpaths'):
            args.extend(f'/libpath:{path}' for path in config['libpaths'])
    else:
        tool = config['cc']
    args = bound_arguments()
    if config.get('clang_major') == '23' and any(
        arg.endswith('/webrtc/api/transport/network_types.cc') for arg in args
    ):
        # Clang 23 warns when the defaulted copy constructor copies a deprecated field.
        diagnostic = '-Wno-error=deprecated-declarations'
        args.append('/clang:' + diagnostic if name == 'clang-cl' else diagnostic)
    compile_only = bool({'-c', '-E', '-S', '-fsyntax-only'}.intersection(args))
    if platform == 'mac' and not compile_only:
        metadata = mac_link_metadata(args)
    if platform == 'linux' and compile_only:
        # Supply newer declarations for the selected kernel UAPI headers.
        args.extend(('-isystem', str(Path(config['trace']).parent / 'linux-uapi')))
        args.extend(('-idirafter', str(Path(config['sysroot']) / 'usr/include')))
        if name == 'clang++' and any(arg.endswith('/usr/include/glib-2.0') for arg in args):
            # GLib 2.56 has volatile assignments in its C++-visible macros.
            args.append('-Wno-error=deprecated-volatile')
    if platform == 'linux' and not compile_only:
        sysroot = Path(config['sysroot'])
        args.extend((
            f'-L{sysroot / "usr/lib64"}',
            f'-L{sysroot / "lib64"}',
            f'-Wl,-rpath-link,{sysroot / "usr/lib64"}',
            f'-Wl,-rpath-link,{sysroot / "lib64"}',
        ))
        if name == 'clang++':
            # Chromium supplies its own libc++ archives. Satisfy their math and
            # unwind references without adding a dynamic GCC runtime dependency.
            args.extend(('-lm', config['unwind']))
    with open(config['trace'], 'a', encoding='utf-8') as trace:
        trace.write(json.dumps([tool, *args]) + '\n')

if metadata:
    result = subprocess.run([tool, *args])
    if result.returncode:
        sys.exit(result.returncode)
    tool = str(Path(config['upstream_bin']) / 'llvm-install-name-tool')
    args = [*metadata, args[args.index('-o') + 1]]
os.execv(tool, [tool, *args])
