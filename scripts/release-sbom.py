"""Generate a CycloneDX 1.5 inventory from the packaged binaries (Python 3.11+)."""
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import zipfile


def component(name, kind, digest):
    return {"type": kind, "name": name, "hashes": [{"alg": "SHA-256", "content": digest}]}


def inventory(archive):
    with archive.open("rb") as stream:
        product = component(archive.name, "application", hashlib.file_digest(stream, "sha256").hexdigest())
    parts = []
    with tempfile.TemporaryDirectory() as tmp, zipfile.ZipFile(archive) as bundle:
        windows = "rcc.exe" in bundle.namelist()
        suffix = ".exe" if windows else ""
        for name in ("rcc" + suffix, "cargo-rcc" + suffix):
            with bundle.open(name) as stream:
                parts.append(component(name, "application", hashlib.file_digest(stream, "sha256").hexdigest()))
        controller = bundle.extract("rcc" + suffix, tmp)
        pack = Path(tmp) / "embedded.rccpack"
        subprocess.run([sys.executable, Path(__file__).with_name("extract-embedded-pack.py"),
                        controller, pack], check=True)
        with pack.open("rb") as stream:
            pack_hash = hashlib.file_digest(stream, "sha256").hexdigest()
            stream.seek(12)
            size, = struct.unpack("<Q", stream.read(8))
            manifest = json.loads(stream.read(size))
        payload = component(manifest["pack_id"], "library", pack_hash)
        payload["version"] = manifest["revision"]
        payload["components"] = [component(item["path"], "file", item["sha256"])
                                 for item in manifest["files"]]
        parts.append(payload)
    return {"bomFormat": "CycloneDX", "specVersion": "1.5", "version": 1,
            "metadata": {"component": product}, "components": parts}


if __name__ == "__main__":
    archive = Path(sys.argv[1])
    destination = archive.with_suffix(".cdx.json")
    destination.write_text(json.dumps(inventory(archive), indent=2) + "\n", encoding="utf-8")
