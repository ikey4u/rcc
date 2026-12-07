#!/usr/bin/env python3
"""Merge Windows application manifests into an RC input on a Linux host."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('manifest', type=Path)
    parser.add_argument('resource', type=Path)
    parser.add_argument('inputs', nargs='+', type=Path)
    args = parser.parse_args()
    args.manifest.parent.mkdir(parents=True, exist_ok=True)
    tool = os.environ.get('RCC_GN_MT', 'llvm-mt')
    with tempfile.TemporaryDirectory(prefix='win-manifest-', dir=args.manifest.parent) as directory:
        default = Path(directory) / 'default.manifest'
        merged = Path(directory) / 'merged.manifest'
        default.write_text('<?xml version="1.0" standalone="yes"?>\n'
                           '<assembly xmlns="urn:schemas-microsoft-com:asm.v1" '
                           'manifestVersion="1.0"></assembly>\n', encoding='utf-8')
        command = [tool, '/manifest', str(default)]
        for path in args.inputs:
            command.extend(('/manifest', str(path)))
        subprocess.run([*command, '/nologo', f'/out:{merged}'], check=True)
        merged.replace(args.manifest)
    args.resource.write_text(f'LANGUAGE 9, 1\n1 24 {json.dumps(args.manifest.as_posix())}\n',
                             encoding='utf-8')


if __name__ == '__main__':
    main()
