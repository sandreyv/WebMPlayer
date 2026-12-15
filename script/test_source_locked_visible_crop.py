#!/usr/bin/env python3
"""Deterministic integration check for rotate -> crop -> source-locked 4x."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
RUNNER = ROOT / "script" / "source_locked_frame_runner.py"
FFMPEG = Path("/opt/homebrew/bin/ffmpeg")
FFPROBE = Path("/opt/homebrew/bin/ffprobe")


def run(command: list[str], expect_success: bool = True) -> subprocess.CompletedProcess[str]:
    completed = subprocess.run(command, text=True, capture_output=True, check=False)
    if expect_success and completed.returncode != 0:
        raise RuntimeError(completed.stderr or completed.stdout)
    if not expect_success and completed.returncode == 0:
        raise RuntimeError("command unexpectedly succeeded")
    return completed


def probe(path: Path) -> tuple[int, int, str]:
    completed = run(
        [
            str(FFPROBE),
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,pix_fmt",
            "-of",
            "json",
            str(path),
        ]
    )
    stream = json.loads(completed.stdout)["streams"][0]
    return int(stream["width"]), int(stream["height"]), str(stream["pix_fmt"])


def main() -> int:
    if not RUNNER.is_file() or not FFMPEG.is_file() or not FFPROBE.is_file():
        raise FileNotFoundError("runner or ffmpeg toolchain is missing")

    with tempfile.TemporaryDirectory(prefix="webmplayer-visible-crop-check-") as temporary:
        root = Path(temporary)
        source = root / "source.png"
        output = root / "visible-crop-4x.png"
        run(
            [
                str(FFMPEG),
                "-y",
                "-hide_banner",
                "-loglevel",
                "error",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=64x48:rate=1",
                "-frames:v",
                "1",
                "-pix_fmt",
                "rgb48be",
                str(source),
            ]
        )
        completed = run(
            [
                sys.executable,
                str(RUNNER),
                "--input-frame",
                str(source),
                "--output",
                str(output),
                "--ffmpeg",
                str(FFMPEG),
                "--ffprobe",
                str(FFPROBE),
                "--rotation",
                "90",
                "--crop-x",
                "5",
                "--crop-y",
                "7",
                "--crop-width",
                "20",
                "--crop-height",
                "12",
                "--target-base-width",
                "40",
            ]
        )
        width, height, pixel_format = probe(output)
        if (width, height) != (160, 96):
            raise RuntimeError(f"visible crop output was {width}x{height}, expected 160x96")
        if pixel_format not in {"rgb48be", "rgb48le"}:
            raise RuntimeError(f"visible crop output was not RGB48: {pixel_format}")
        if "x=5, y=7, 20x12 of 48x64" not in completed.stdout:
            raise RuntimeError("runner did not prove rotation-before-crop geometry")
        if "virtual 4K base 40x24 -> 4x 160x96" not in completed.stdout:
            raise RuntimeError("runner did not prove crop -> virtual base -> 4x geometry")
        if "source_locked=true" not in completed.stdout or "100.00%" not in completed.stdout:
            raise RuntimeError("runner did not complete its source-lock/fidelity contract")

        partial_output = root / "partial-crop-must-fail.png"
        failed = run(
            [
                sys.executable,
                str(RUNNER),
                "--input-frame",
                str(source),
                "--output",
                str(partial_output),
                "--crop-x",
                "5",
            ],
            expect_success=False,
        )
        if "must be passed together" not in failed.stderr:
            raise RuntimeError("partial crop arguments did not fail with the expected contract")
        if partial_output.exists():
            raise RuntimeError("failed partial crop left an output artifact")

    print("Source-locked visible crop integration check passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
