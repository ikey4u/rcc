"""Execute and verify a bundle built by build.py on its target Mac (Python 3.9+)."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import platform
from pathlib import Path
import subprocess
import tempfile

PAYLOAD = bytes(range(256)) * 1024
PROJECTS = {
    "zstd": {"zstd"},
    "xz": {"xz"},
    "protobuf": {"protoc"},
    "webp": {"cwebp", "dwebp"},
    "freetype": {"ft-glyph"},
    "ffmpeg": {"ffmpeg", "ffprobe"},
    "pdfium": {"pdf-render"},
}
FONT = """STARTFONT 2.1
FONT -rcc-test-medium-r-normal--8-80-75-75-c-80-iso10646-1
SIZE 8 75 75
FONTBOUNDINGBOX 8 8 0 0
STARTPROPERTIES 5
FONT_ASCENT 8
FONT_DESCENT 0
DEFAULT_CHAR 65
CHARSET_REGISTRY "ISO10646"
CHARSET_ENCODING "1"
ENDPROPERTIES
CHARS 1
STARTCHAR A
ENCODING 65
SWIDTH 1000 0
DWIDTH 8 0
BBX 8 8 0 0
BITMAP
18
24
42
7E
42
42
42
00
ENDCHAR
ENDFONT
"""


def check_project(name, binaries, work):
    def run(tool, *args, data=None):
        return subprocess.run(
            [binaries / tool, *args],
            cwd=work,
            input=data,
            stdout=subprocess.PIPE,
            check=True,
            timeout=90,
        ).stdout

    if name in ("zstd", "xz"):
        encoded = run(name, "-c", data=PAYLOAD)
        if len(encoded) >= len(PAYLOAD) or run(name, "-d", "-c", data=encoded) != PAYLOAD:
            raise ValueError("compression round trip failed")
        return f"round trip of {len(PAYLOAD)} bytes via {len(encoded)} compressed bytes"
    if name == "protobuf":
        schema = work / "test.proto"
        schema.write_text('syntax="proto3"; package suite; message Greeting { string text=1; }')
        run("protoc", "-I.", "--cpp_out=.", "--descriptor_set_out=descriptor.pb", schema.name)
        message = b'text: "hello"\n'
        wire = run("protoc", "-I.", "--encode=suite.Greeting", schema.name, data=message)
        if (
            wire != b"\x0a\x05hello"
            or run("protoc", "-I.", "--decode=suite.Greeting", schema.name, data=wire) != message
            or not all(
                (work / n).stat().st_size for n in ["test.pb.h", "test.pb.cc", "descriptor.pb"]
            )
        ):
            raise ValueError("protoc code generation or wire conversion failed")
        return "C++ generation, descriptor generation, known wire encoding and decoding"
    if name == "webp":
        pixels = bytes([255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 0])
        (work / "input.ppm").write_bytes(b"P6\n2 2\n255\n" + pixels)
        run("cwebp", "-quiet", "-lossless", "input.ppm", "-o", "image.webp")
        run("dwebp", "image.webp", "-ppm", "-o", "result.ppm")
        header, size, maximum, decoded = (work / "result.ppm").read_bytes().split(b"\n", 3)
        if (header, size.split(), maximum, decoded) != (b"P6", [b"2", b"2"], b"255", pixels):
            raise ValueError("lossless image round trip failed")
        return "lossless encode/decode and exact RGB comparison for 4 pixels"
    if name == "freetype":
        (work / "glyph.bdf").write_text(FONT)
        if run("ft-glyph", "glyph.bdf").strip() != b"glyph-A-ok":
            raise ValueError("FreeType glyph bitmap check failed")
        return "BDF face open, size selection, glyph lookup, rendering and bitmap check"
    if name == "ffmpeg":
        pcm = bytes(range(256)) * 16
        run(
            "ffmpeg",
            "-v",
            "error",
            "-f",
            "s16le",
            "-ar",
            "8000",
            "-ac",
            "1",
            "-i",
            "pipe:0",
            "-c:a",
            "pcm_s16le",
            "sample.wav",
            data=pcm,
        )
        probe = run(
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "stream=codec_name,sample_rate,channels",
            "-of",
            "json",
            "sample.wav",
        )
        audio = json.loads(probe)["streams"][0]
        if (audio["codec_name"], audio["sample_rate"], audio["channels"]) != (
            "pcm_s16le",
            "8000",
            1,
        ):
            raise ValueError("unexpected WAV stream metadata")
        if (
            run(
                "ffmpeg",
                "-v",
                "error",
                "-i",
                "sample.wav",
                "-c:a",
                "pcm_s16le",
                "-f",
                "s16le",
                "pipe:1",
            )
            != pcm
        ):
            raise ValueError("PCM samples changed during WAV round trip")
        frames = bytes((i * 17 + 3) % 256 for i in range(3 * 16 * 16 * 3 // 2))
        run(
            "ffmpeg",
            "-v",
            "error",
            "-f",
            "rawvideo",
            "-pixel_format",
            "yuv420p",
            "-video_size",
            "16x16",
            "-framerate",
            "3",
            "-i",
            "pipe:0",
            "-c:v",
            "ffv1",
            "sample.avi",
            data=frames,
        )
        if (
            run(
                "ffmpeg",
                "-v",
                "error",
                "-i",
                "sample.avi",
                "-c:v",
                "rawvideo",
                "-pix_fmt",
                "yuv420p",
                "-f",
                "rawvideo",
                "pipe:1",
            )
            != frames
        ):
            raise ValueError("FFV1 decoded frames differ from input")
        return "WAV stream metadata, exact PCM samples and three lossless FFV1 frames"
    if name == "pdfium":
        stream = b"1 0 0 rg 8 8 16 16 re f\n"
        objects = [
            b"<< /Type /Catalog /Pages 2 0 R >>",
            b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 32 32] /Resources << >> /Contents 4 0 R >>",
            f"<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"endstream",
        ]
        pdf = bytearray(b"%PDF-1.4\n")
        offsets = []
        for i, obj in enumerate(objects, 1):
            offsets.append(len(pdf))
            pdf.extend(f"{i} 0 obj\n".encode() + obj + b"\nendobj\n")
        xref = len(pdf)
        pdf.extend(b"xref\n0 5\n0000000000 65535 f \n")
        for offset in offsets:
            pdf.extend(f"{offset:010} 00000 n \n".encode())
        pdf.extend(f"trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode())
        (work / "page.pdf").write_bytes(pdf)
        if run("pdf-render", "page.pdf").strip() != b"pdf-render-ok":
            raise ValueError("PDFium page rendering failed")
        return "parse PDF, verify one 32x32 page, render and check red and white pixels"
    raise ValueError(f"unknown project {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("projects", nargs="*", help="project names (default: full suite)")
    args = parser.parse_args()
    bundle = args.bundle.resolve()
    if platform.system() != "Darwin":
        parser.error("run on the target Mac")
    records = []
    names = args.projects or PROJECTS
    if any(name not in PROJECTS for name in names) or len(set(names)) != len(names):
        parser.error("unknown or duplicate project")
    for name in names:
        project = bundle / name
        record = {"project": name}
        try:
            record.update(json.loads((project / "build.json").read_text()))
            arch = {"aarch64-apple-darwin": "arm64", "x86_64-apple-darwin": "x86_64"}[
                record["target"]
            ]
            if record["project"] != name or arch != platform.machine():
                raise ValueError(f"{name}: project or execution architecture mismatch")
            if set(record["binaries"]) != PROJECTS[name]:
                raise ValueError(f"{name}: unexpected binary list")
            for file, expected in record["binaries"].items():
                if hashlib.sha256((project / file).read_bytes()).hexdigest() != expected:
                    raise ValueError(f"{name}: digest mismatch for {file}")
            with tempfile.TemporaryDirectory() as tmp:
                record["check"] = check_project(name, project, Path(tmp))
            record["result"] = "passed"
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
            record["result"] = "failed"
            record["error"] = str(error)
        print(f"{name}: {record['result']}")
        records.append(record)
    receipt = dict(
        ran_at=datetime.now(timezone.utc).isoformat(),
        runner_os=platform.mac_ver()[0],
        runner_arch=platform.machine(),
        python=platform.python_version(),
        projects=records,
    )
    args.receipt.write_text(json.dumps(receipt, indent=2) + "\n")
    if any(r["result"] == "failed" for r in records):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
