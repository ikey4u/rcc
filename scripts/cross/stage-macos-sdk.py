"""Create an SDK copy usable by LLVM 22's TAPI v4 reader on standard ARM64/x64."""
import argparse
from pathlib import Path
import re
import shutil
import tempfile

TARGETS = re.compile(rb"(?m)^([ \t]*(?:- )?targets:[ \t]*\[)([^\]]*)(\])")
EXTENSION = b"arm64e.x1-"


def compatible_stub(data):
    def filter_targets(match):
        targets = [item.strip() for item in match[2].split(b",")]
        if not any(target.startswith(EXTENSION) for target in targets):
            return match[0]
        kept = [target for target in targets if not target.startswith(EXTENSION)]
        if not kept:
            raise ValueError("TBD contains a target group exclusive to arm64e.x1")
        return match[1] + b" " + b", ".join(kept) + b" " + match[3]

    filtered = TARGETS.sub(filter_targets, data)
    if EXTENSION in filtered:
        raise ValueError("unexpected arm64e.x1 reference outside a targets list")
    return filtered


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    src, dest = args.sdk.resolve(strict=True), args.destination.resolve()
    if not (src / "SDKSettings.json").is_file() or dest.exists() or src in dest.parents:
        parser.error("provide an SDK and a new destination outside the SDK")
    changed = 0

    def copy_file(source, output):
        nonlocal changed
        if source.endswith(".tbd"):
            data = Path(source).read_bytes()
            if EXTENSION in data:
                Path(output).write_bytes(compatible_stub(data))
                shutil.copystat(source, output)
                changed += 1
                return output
        return shutil.copy2(source, output)

    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp) / "sdk"
        shutil.copytree(str(src), stage, symlinks=True, copy_function=copy_file)
        stage.rename(dest)
    print(f"Staged {dest} with {changed} filtered TBD files")


if __name__ == "__main__":
    main()
