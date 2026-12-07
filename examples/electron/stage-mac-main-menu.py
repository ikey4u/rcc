#!/usr/bin/env python3
"""Stage Electron's pinned compiled MainMenu while building on Linux."""
import argparse
import hashlib
from pathlib import Path
import subprocess
import tempfile
import zipfile


ASSET = 'electron-v45.6.1-darwin-arm64.zip'
ASSET_URL = 'https://github.com/electron/electron/releases/download/v45.6.1/' + ASSET
ASSET_SHA256 = 'dc75a922132e76691ab5fbbbd35c57faf0f584752ceb047cdb1cd207b3711eec'
XIB_SHA256 = '8513d73723a33ef46a3492059640e171e74edff86553f730918c75408857aa5c'
NIB_SHA256 = '4b2168de2d6d9a09b20faaa23139d5f25f73b2595671de25872d191b6939d819'
NIB_MEMBER = ('Electron.app/Contents/Frameworks/Electron Framework.framework/'
              'Versions/A/Resources/MainMenu.nib')


def digest(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('xib', type=Path)
    parser.add_argument('cache', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    if digest(args.xib) != XIB_SHA256:
        raise SystemExit(f'Compiled resource does not match this MainMenu.xib: {args.xib}')
    if args.output.is_file() and digest(args.output) == NIB_SHA256:
        return

    args.cache.mkdir(parents=True, exist_ok=True)
    archive = args.cache / ASSET
    if not archive.is_file() or digest(archive) != ASSET_SHA256:
        with tempfile.TemporaryDirectory(prefix='stock-electron-', dir=args.cache) as directory:
            downloaded = Path(directory) / ASSET
            subprocess.run(['curl', '-fsSL', '--retry', '2', ASSET_URL, '-o', str(downloaded)], check=True)
            if digest(downloaded) != ASSET_SHA256:
                raise SystemExit('Electron macOS release ZIP checksum mismatch')
            downloaded.replace(archive)

    with zipfile.ZipFile(archive) as package:
        nib = package.read(NIB_MEMBER)
    if not nib.startswith(b'NIBArchive') or hashlib.sha256(nib).hexdigest() != NIB_SHA256:
        raise SystemExit('Electron macOS MainMenu.nib checksum or format mismatch')
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='main-menu-', dir=args.output.parent) as directory:
        staged = Path(directory) / args.output.name
        staged.write_bytes(nib)
        staged.replace(args.output)


if __name__ == '__main__':
    main()
