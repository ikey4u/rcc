"""Package staged executables with normalized metadata in a stable order."""
from pathlib import Path
import shutil
import sys
import tempfile
import zipfile


def package(output, files):
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        candidate = Path(tmp) / output.name
        with zipfile.ZipFile(candidate, "w") as archive:
            for path in sorted(files, key=lambda item: item.name):
                entry = zipfile.ZipInfo(path.name, (1980, 1, 1, 0, 0, 0))
                entry.create_system = 3
                entry.external_attr = 0o100755 << 16
                entry.compress_type = zipfile.ZIP_DEFLATED
                with path.open("rb") as source, archive.open(entry, "w") as dest:
                    shutil.copyfileobj(source, dest)
        candidate.replace(output)


if __name__ == "__main__":
    package(Path(sys.argv[1]), [Path(arg) for arg in sys.argv[2:]])
