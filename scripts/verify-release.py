"""Verify a signed RCC inventory and the archive it identifies."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess


def verify(archive, inventory, signature, public_key):
    subprocess.run(["openssl", "dgst", "-sha256", "-verify", public_key,
                    "-signature", signature, inventory], check=True)
    product = json.loads(inventory.read_bytes())["metadata"]["component"]
    with archive.open("rb") as stream:
        expected = hashlib.file_digest(stream, "sha256").hexdigest()
    if product["name"] != archive.name or product["hashes"] != [{"alg": "SHA-256", "content": expected}]:
        raise SystemExit("archive name or digest differs from signed inventory")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("archive", "inventory", "signature", "public_key"):
        parser.add_argument(field, type=Path)
    args = parser.parse_args()
    verify(args.archive, args.inventory, args.signature, args.public_key)
