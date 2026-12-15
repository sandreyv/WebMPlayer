#!/usr/bin/env python3
"""End-to-end dual-source temporal runner check with a synthetic lossless clip."""

from __future__ import annotations

import json
import math
import os
import subprocess
import tempfile
import time
from pathlib import Path

import cv2
import numpy as np


ROOT = Path(__file__).resolve().parent.parent
WRAPPER = ROOT / "script" / "webmplayer-source-locked-restorer"
FFMPEG = Path("/opt/homebrew/bin/ffmpeg")
FFPROBE = Path("/opt/homebrew/bin/ffprobe")


def run(
    command: list[str], env: dict[str, str] | None = None
) -> subprocess.CompletedProcess[str]:
    completed = subprocess.run(
        command, text=True, capture_output=True, check=False, env=env
    )
    if completed.returncode != 0:
        raise RuntimeError(completed.stderr or completed.stdout)
    return completed


def clean_frame(width: int, height: int) -> np.ndarray:
    y, x = np.mgrid[0:height, 0:width].astype(np.float32)
    red = 0.45 + 0.22 * np.sin(x * 0.22) + 0.12 * np.cos(y * 0.31)
    green = 0.50 + 0.19 * np.cos(x * 0.17 + y * 0.09)
    blue = 0.48 + 0.20 * np.sin(y * 0.25) + 0.09 * ((x // 8 + y // 7) % 2)
    return np.clip(np.stack([red, green, blue], axis=2), 0.02, 0.98)


def main() -> int:
    if not WRAPPER.is_file() or not FFMPEG.is_file() or not FFPROBE.is_file():
        raise FileNotFoundError("temporal wrapper or FFmpeg toolchain is missing")
    cv2.setNumThreads(1)
    cv2.ocl.setUseOpenCL(False)
    with tempfile.TemporaryDirectory(prefix="webmplayer-temporal-runner-check-") as temporary:
        root = Path(temporary)
        runner_temp = root / "runner-temp"
        runner_temp.mkdir()
        runner_environment = os.environ.copy()
        runner_environment["TMPDIR"] = str(runner_temp)

        def assert_runner_cache_removed(stage: str) -> None:
            leftovers = sorted(runner_temp.glob("webmplayer-source-locked-*"))
            if leftovers:
                raise RuntimeError(f"runner cache survived {stage}: {leftovers}")

        frames = root / "frames"
        frames.mkdir()
        rng = np.random.default_rng(20260722)
        clean = clean_frame(128, 96)
        for index in range(25):
            phase = (index - 12) / 12.0
            dx = math.sin(phase * math.pi) * 1.2
            dy = math.sin(phase * math.pi * 0.7) * 0.7
            shifted = cv2.warpAffine(
                clean,
                np.array([[1, 0, dx], [0, 1, dy]], dtype=np.float32),
                (128, 96),
                flags=cv2.INTER_CUBIC,
                borderMode=cv2.BORDER_REFLECT101,
            )
            noisy = np.clip(shifted + rng.normal(0.0, 0.012, shifted.shape), 0.0, 1.0)
            rgb = np.rint(noisy * 65535.0).astype(np.uint16)
            if not cv2.imwrite(str(frames / f"frame-{index:03d}.png"), rgb[:, :, ::-1]):
                raise RuntimeError("failed to write synthetic frame")
        video = root / "synthetic.mkv"
        run(
            [
                str(FFMPEG),
                "-y",
                "-hide_banner",
                "-loglevel",
                "error",
                "-framerate",
                "24",
                "-i",
                str(frames / "frame-%03d.png"),
                "-c:v",
                "ffv1",
                "-level",
                "3",
                "-pix_fmt",
                "gbrp16le",
                str(video),
            ]
        )
        output = root / "temporal-crop-4x.png"
        completed = run(
            [
                str(WRAPPER),
                "--input-frame",
                str(frames / "frame-012.png"),
                "--input-video",
                str(video),
                "--time",
                "0.5",
                "--output",
                str(output),
                "--crop-x",
                "16",
                "--crop-y",
                "12",
                "--crop-width",
                "96",
                "--crop-height",
                "64",
                "--target-base-width",
                "96",
                "--candidate-pool",
                "17",
                "--temporal-radius",
                "0.4",
                "--prealign-limit",
                "12",
                "--max-selected",
                "4",
            ],
            env=runner_environment,
        )
        assert_runner_cache_removed("successful crop restoration")
        metrics_line = next(
            (line for line in completed.stdout.splitlines() if line.startswith("METRICS: ")),
            None,
        )
        if metrics_line is None:
            raise RuntimeError("runner did not emit temporal metrics")
        metrics = json.loads(metrics_line.removeprefix("METRICS: "))
        if metrics.get("temporalApplied") is not True:
            raise RuntimeError(f"synthetic temporal path fell back: {metrics}")
        if not (
            metrics.get("decodedCandidates", 0) >= metrics.get("selectedCandidates", 0) >= 2
            and metrics.get("acceptedCandidates", 0) >= 2
            and metrics.get("medianAcceptedPerPixel", 0) >= 2
        ):
            raise RuntimeError(f"candidate/acceptance counts are invalid: {metrics}")
        probe = run(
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
                str(output),
            ]
        )
        stream = json.loads(probe.stdout)["streams"][0]
        if (int(stream["width"]), int(stream["height"])) != (384, 256):
            raise RuntimeError(f"temporal crop geometry regressed: {stream}")
        if stream.get("pix_fmt") not in {"rgb48be", "rgb48le"}:
            raise RuntimeError(f"temporal output is not RGB48: {stream}")

        full_output = root / "temporal-full-4x.png"
        full_completed = run(
            [
                str(WRAPPER),
                "--input-frame",
                str(frames / "frame-012.png"),
                "--input-video",
                str(video),
                "--time",
                "0.5",
                "--output",
                str(full_output),
                "--candidate-pool",
                "17",
                "--temporal-radius",
                "0.4",
                "--prealign-limit",
                "12",
                "--max-selected",
                "4",
            ],
            env=runner_environment,
        )
        assert_runner_cache_removed("successful full-frame restoration")
        full_metrics_line = next(
            (line for line in full_completed.stdout.splitlines() if line.startswith("METRICS: ")),
            None,
        )
        if full_metrics_line is None or json.loads(
            full_metrics_line.removeprefix("METRICS: ")
        ).get("temporalApplied") is not True:
            raise RuntimeError("full-frame temporal branch did not run")
        full_probe = run(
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
                str(full_output),
            ]
        )
        full_stream = json.loads(full_probe.stdout)["streams"][0]
        if (int(full_stream["width"]), int(full_stream["height"])) != (512, 384):
            raise RuntimeError(f"full-frame 4x geometry regressed: {full_stream}")
        if full_stream.get("pix_fmt") not in {"rgb48be", "rgb48le"}:
            raise RuntimeError(f"full-frame temporal output is not RGB48: {full_stream}")

        broken_video = root / "broken.mkv"
        broken_video.write_bytes(b"not-a-video")
        failed = subprocess.run(
            [
                str(WRAPPER),
                "--input-frame",
                str(frames / "frame-012.png"),
                "--input-video",
                str(broken_video),
                "--time",
                "0.5",
                "--output",
                str(root / "must-not-exist.png"),
            ],
            text=True,
            capture_output=True,
            check=False,
            env=runner_environment,
        )
        if failed.returncode == 0:
            raise RuntimeError("broken-video branch unexpectedly succeeded")
        assert_runner_cache_removed("runner error")

        cancelled = subprocess.Popen(
            [
                str(WRAPPER),
                "--input-frame",
                str(frames / "frame-012.png"),
                "--input-video",
                str(video),
                "--time",
                "0.5",
                "--output",
                str(root / "cancelled.png"),
                "--candidate-pool",
                "241",
                "--temporal-radius",
                "0.5",
            ],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=runner_environment,
        )
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if list(runner_temp.glob("webmplayer-source-locked-*")):
                break
            if cancelled.poll() is not None:
                raise RuntimeError("cancellation probe exited before creating its cache")
            time.sleep(0.01)
        else:
            cancelled.kill()
            cancelled.wait(timeout=5)
            raise RuntimeError("cancellation probe never created its cache")
        cancelled.terminate()
        cancelled.communicate(timeout=10)
        if cancelled.returncode == 0:
            raise RuntimeError("cancelled temporal runner unexpectedly succeeded")
        assert_runner_cache_removed("SIGTERM cancellation")
    print("Source-locked adaptive temporal runner check passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
