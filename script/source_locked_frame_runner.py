#!/usr/bin/env python3
"""Create an adaptive, source-locked 4x RGB48 frame without synthesis."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Sequence

import cv2
import numpy as np

from adaptive_multi_frame_fusion import (
    DEFAULT_MAX_SELECTED,
    DEFAULT_PREALIGN_LIMIT,
    FusionAccumulator,
    FusionMetrics,
    PreviewCandidate,
    SelectionMetrics,
    select_candidates,
)


SCALE = 4
LUMA_SHARPEN_AMOUNT = 0.15
MINIMUM_LARGE_FRAME_SSIM = 0.985
DEFAULT_CANDIDATE_POOL = 121
DEFAULT_TEMPORAL_RADIUS = 2.0
_active_process: subprocess.Popen[str] | None = None


@dataclass(frozen=True)
class SourceCrop:
    x: int
    y: int
    width: int
    height: int


@dataclass(frozen=True)
class VideoTiming:
    duration: float | None
    frames_per_second: float
    width: int = 0
    height: int = 0


@dataclass(frozen=True)
class NeighbourPreparation:
    """How FFmpeg prepares frames of the video so that they match the central frame.

    The player gives the central frame as mpv stores it: not turned, pixels already square,
    colours decoded by mpv's rule. Neighbours decoded by FFmpeg's own defaults did not match it:
    FFmpeg turned a phone video by the file's mark and the runner turned it again, a video with
    non-square pixels came in another size, an untagged HD video came in other colours
    (report 15.12, items 2, 3 and 5). Without a given frame FFmpeg decodes the central frame too,
    and its defaults stay as they are.
    """

    autorotate: bool = True
    frame_size: tuple[int, int] | None = None
    color_matrix: str | None = None
    color_range: str | None = None

    def input_options(self) -> list[str]:
        return [] if self.autorotate else ["-noautorotate"]

    def size_filters(self, timing: VideoTiming) -> list[str]:
        if self.frame_size is None or self.frame_size == (timing.width, timing.height):
            return []
        width, height = self.frame_size
        return [
            f"scale=w={width}:h={height}:flags=lanczos+accurate_rnd+full_chroma_int",
            "setsar=1",
        ]

    def color_options(self) -> str:
        if self.color_matrix is None:
            return ""
        return f":in_color_matrix={self.color_matrix}:in_range={self.color_range or 'limited'}"


_TOOL_ERROR_WORDS = re.compile(
    r"error|invalid|failed|unable|cannot|could not|no such|not found|unrecognized|denied|"
    r"too big|unsupported|does not",
    re.IGNORECASE,
)
_TOOL_NOISE = re.compile(
    r"^(Input #|Output #|Stream #|Stream mapping|Press \[q\]|frame=|size=|video:|Conversion failed)"
)


def summarize_tool_error(stderr: str, limit: int = 3) -> str:
    """The lines of a tool's output that name the cause, the first ones first.

    FFmpeg prints the cause in the middle of its output and ends with lines such as
    «Task finished with error code: -22» and «Conversion failed!». The player showed the end,
    so the cause never reached the window (report 15.12, item 6).
    """
    lines = [line.strip() for line in stderr.splitlines() if line.strip()]
    picked: list[str] = []
    for line in lines:
        if _TOOL_NOISE.match(line) or not _TOOL_ERROR_WORDS.search(line):
            continue
        # "[Parsed_crop_3 @ 0x7800c25080] [IMGUTILS @ 0x16d7dd148] text" -> "text"
        clean = re.sub(r"^(\[[^\]]*@ 0x[0-9a-fA-F]+\]\s*)+", "", line)
        if clean and clean not in picked:
            picked.append(clean)
    if not picked:
        picked = lines[-limit:]
    return "\n".join(picked[:limit])


def status(message: str) -> None:
    print(f"STATUS: {message}", flush=True)


def progress(value: float) -> None:
    print(f"{max(0.0, min(100.0, value)):.2f}%", flush=True)


def emit_metrics(values: dict[str, object]) -> None:
    print(
        "METRICS: " + json.dumps(values, ensure_ascii=False, separators=(",", ":")),
        flush=True,
    )


def stop_process(process: subprocess.Popen[str]) -> None:
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=3)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=3)


def handle_termination(_signum: int, _frame: object) -> None:
    global _active_process
    if _active_process is not None:
        stop_process(_active_process)
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, handle_termination)
signal.signal(signal.SIGINT, handle_termination)


def run_capture(command: Sequence[str]) -> tuple[str, str]:
    global _active_process
    process = subprocess.Popen(
        list(command),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    _active_process = process
    try:
        stdout, stderr = process.communicate()
    except BaseException:
        stop_process(process)
        raise
    finally:
        _active_process = None
    if process.returncode != 0:
        detail = summarize_tool_error(stderr) or stdout.strip() or f"exit {process.returncode}"
        raise RuntimeError(detail)
    return stdout, stderr


def probe_image(ffprobe: Path, image: Path) -> tuple[int, int, str]:
    stdout, _ = run_capture(
        [
            str(ffprobe),
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,pix_fmt",
            "-of",
            "json",
            str(image),
        ]
    )
    payload = json.loads(stdout)
    streams = payload.get("streams") or []
    if not streams:
        raise RuntimeError(f"ffprobe did not find image: {image}")
    stream = streams[0]
    width = int(stream.get("width") or 0)
    height = int(stream.get("height") or 0)
    if width <= 0 or height <= 0:
        raise RuntimeError(f"ffprobe did not return image size: {image}")
    return width, height, str(stream.get("pix_fmt") or "unknown")


def _fraction(value: object, default: float) -> float:
    if isinstance(value, (int, float)):
        numeric = float(value)
        return numeric if math.isfinite(numeric) and numeric > 0 else default
    if not isinstance(value, str) or not value:
        return default
    if "/" in value:
        numerator, denominator = value.split("/", 1)
        try:
            denominator_value = float(denominator)
            numeric = float(numerator) / denominator_value if denominator_value else 0.0
        except ValueError:
            return default
    else:
        try:
            numeric = float(value)
        except ValueError:
            return default
    return numeric if math.isfinite(numeric) and numeric > 0 else default


def probe_video_timing(ffprobe: Path, video: Path) -> VideoTiming:
    stdout, _ = run_capture(
        [
            str(ffprobe),
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,avg_frame_rate,r_frame_rate,duration:format=duration",
            "-of",
            "json",
            str(video),
        ]
    )
    payload = json.loads(stdout)
    stream = (payload.get("streams") or [{}])[0]
    format_info = payload.get("format") or {}
    duration_raw = stream.get("duration") or format_info.get("duration")
    try:
        duration = float(duration_raw) if duration_raw is not None else None
    except (TypeError, ValueError):
        duration = None
    if duration is not None and (not math.isfinite(duration) or duration <= 0):
        duration = None
    frames_per_second = _fraction(
        stream.get("avg_frame_rate"),
        _fraction(stream.get("r_frame_rate"), 30.0),
    )
    return VideoTiming(
        duration=duration,
        frames_per_second=frames_per_second,
        width=int(stream.get("width") or 0),
        height=int(stream.get("height") or 0),
    )


def rotation_filter(rotation: int) -> str | None:
    normalized = rotation % 360
    if normalized == 0:
        return None
    if normalized == 90:
        return "transpose=clock"
    if normalized == 180:
        return "hflip,vflip"
    if normalized == 270:
        return "transpose=cclock"
    raise ValueError("--rotation must be a multiple of 90°")


def oriented_crop_filters(rotation: int, crop: SourceCrop | None) -> list[str]:
    filters: list[str] = []
    if (filter_value := rotation_filter(rotation)) is not None:
        filters.append(filter_value)
    if crop is not None:
        filters.append(
            f"crop=w={crop.width}:h={crop.height}:x={crop.x}:y={crop.y}:exact=1"
        )
    return filters


def extract_video_frame(
    ffmpeg: Path,
    video: Path,
    second: float,
    rotation: int,
    output: Path,
) -> None:
    coarse_seek = max(0.0, second - 2.0)
    fine_seek = max(0.0, second - coarse_seek)
    command = [
        str(ffmpeg),
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-nostdin",
        "-ss",
        f"{coarse_seek:.9f}",
        "-i",
        str(video),
        "-ss",
        f"{fine_seek:.9f}",
        "-map",
        "0:v:0",
        "-an",
        "-sn",
        "-dn",
        "-frames:v",
        "1",
    ]
    if (filter_value := rotation_filter(rotation)) is not None:
        command.extend(["-vf", filter_value])
    command.extend(["-pix_fmt", "rgb48be", "-compression_level", "2", str(output)])
    status(f"decoding exact source frame around {second:.3f} s")
    progress(2)
    run_capture(command)


def extract_candidate_previews(
    ffmpeg: Path,
    ffprobe: Path,
    video: Path,
    second: float,
    rotation: int,
    crop: SourceCrop | None,
    root: Path,
    candidate_pool: int,
    temporal_radius: float,
    preparation: NeighbourPreparation,
) -> tuple[list[PreviewCandidate], VideoTiming]:
    timing = probe_video_timing(ffprobe, video)
    start = max(0.0, second - temporal_radius)
    end = second + temporal_radius
    if timing.duration is not None:
        end = min(end, timing.duration)
    window = max(0.05, end - start)
    requested_rate = max(1.0, (candidate_pool - 1) / window)
    sample_rate = min(timing.frames_per_second, requested_rate)
    preview_root = root / "candidate-previews"
    preview_root.mkdir(parents=True, exist_ok=True)
    filters = ["setpts=PTS-STARTPTS", f"fps=fps={sample_rate:.9f}:round=near"]
    filters.extend(preparation.size_filters(timing))
    filters.extend(oriented_crop_filters(rotation, crop))
    filters.extend(
        [
            f"scale=w='min(720,iw)':h=-2:flags=area{preparation.color_options()}",
            "format=rgb24",
            "showinfo",
        ]
    )
    pattern = preview_root / "candidate-%04d.png"
    command = [
        str(ffmpeg),
        "-y",
        "-hide_banner",
        "-loglevel",
        "info",
        "-nostdin",
        *preparation.input_options(),
        "-ss",
        f"{start:.9f}",
        "-i",
        str(video),
        "-t",
        f"{window:.9f}",
        "-map",
        "0:v:0",
        "-an",
        "-sn",
        "-dn",
        "-vf",
        ",".join(filters),
        # Keep every decoded frame with its own timestamp. FFmpeg 9 removed the old
        # "-vsync 0" spelling; "-fps_mode passthrough" is the same mode since FFmpeg 5.1.
        "-fps_mode",
        "passthrough",
        "-start_number",
        "0",
        "-frames:v",
        str(candidate_pool),
        "-compression_level",
        "2",
        str(pattern),
    ]
    status(
        f"decoding neighbor candidate pool: up to {candidate_pool} frames "
        f"in window {start:.3f}-{end:.3f} s"
    )
    progress(14)
    _, stderr = run_capture(command)
    timestamps: dict[int, float] = {}
    for match in re.finditer(r"\bn:\s*([0-9]+).*?\bpts_time:([-+0-9.eE]+)", stderr):
        try:
            timestamps[int(match.group(1))] = start + float(match.group(2))
        except ValueError:
            continue
    candidates: list[PreviewCandidate] = []
    central_exclusion = max(0.001, 0.45 / max(1.0, timing.frames_per_second))
    for index, path in enumerate(sorted(preview_root.glob("candidate-*.png"))):
        timestamp = timestamps.get(index, start + index / max(1.0, sample_rate))
        delta = timestamp - second
        if abs(delta) <= central_exclusion:
            continue
        candidates.append(PreviewCandidate(path=path, timestamp=timestamp, delta=delta))
    status(
        f"candidate pool decoded: {len(candidates)} frames; "
        f"source {timing.frames_per_second:.3f} fps"
    )
    progress(23)
    return candidates, timing


def extract_candidate_frame(
    ffmpeg: Path,
    video: Path,
    second: float,
    rotation: int,
    crop: SourceCrop | None,
    output: Path,
    preparation: NeighbourPreparation,
    timing: VideoTiming,
) -> None:
    coarse_seek = max(0.0, second - 2.0)
    fine_seek = max(0.0, second - coarse_seek)
    command = [
        str(ffmpeg),
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-nostdin",
        *preparation.input_options(),
        "-ss",
        f"{coarse_seek:.9f}",
        "-i",
        str(video),
        "-ss",
        f"{fine_seek:.9f}",
        "-map",
        "0:v:0",
        "-an",
        "-sn",
        "-dn",
        "-frames:v",
        "1",
    ]
    filters = preparation.size_filters(timing) + oriented_crop_filters(rotation, crop)
    if preparation.color_matrix is not None:
        # YUV turns into RGB here, by the rule mpv used for the central frame.
        filters.append(f"scale=flags=accurate_rnd+full_chroma_int{preparation.color_options()}")
    if filters:
        command.extend(["-vf", ",".join(filters)])
    command.extend(["-pix_fmt", "rgb48be", "-compression_level", "2", str(output)])
    run_capture(command)


def decode_source_raw(
    ffmpeg: Path,
    ffprobe: Path,
    source: Path,
    rotation: int,
    crop: SourceCrop | None,
    raw_output: Path,
) -> tuple[int, int]:
    width, height, _ = probe_image(ffprobe, source)
    command = [
        str(ffmpeg),
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-nostdin",
        "-i",
        str(source),
        "-frames:v",
        "1",
    ]
    filters: list[str] = []
    if (filter_value := rotation_filter(rotation)) is not None:
        filters.append(filter_value)
        if rotation % 360 in {90, 270}:
            width, height = height, width
    if crop is not None:
        if (
            crop.x < 0
            or crop.y < 0
            or crop.width <= 0
            or crop.height <= 0
            or crop.x + crop.width > width
            or crop.y + crop.height > height
        ):
            raise ValueError(
                f"Crop {crop.x},{crop.y} {crop.width}x{crop.height} exceeds "
                f"rotated frame bounds {width}x{height}"
            )
        filters.append(
            f"crop=w={crop.width}:h={crop.height}:x={crop.x}:y={crop.y}:exact=1"
        )
        status(
            f"cropping exact visible region: x={crop.x}, y={crop.y}, "
            f"{crop.width}x{crop.height} of {width}x{height}"
        )
        width, height = crop.width, crop.height
    if filters:
        command.extend(["-vf", ",".join(filters)])
    command.extend(["-pix_fmt", "rgb48le", "-f", "rawvideo", str(raw_output)])
    status("locking visible region source pixels in RGB48 without generative synthesis")
    progress(6)
    run_capture(command)
    expected_bytes = width * height * 3 * 2
    actual_bytes = raw_output.stat().st_size if raw_output.is_file() else 0
    if actual_bytes != expected_bytes:
        raise RuntimeError(
            f"Invalid RGB48 source buffer: {actual_bytes} bytes, expected {expected_bytes}"
        )
    progress(12)
    return width, height


def read_rgb48_raw(path: Path, width: int, height: int) -> np.ndarray:
    expected_values = width * height * 3
    values = np.fromfile(path, dtype="<u2")
    if values.size != expected_values:
        raise RuntimeError(
            f"Invalid RGB48 raw buffer: {values.size} values, expected {expected_values}"
        )
    return values.reshape((height, width, 3))


def read_rgb48_png(path: Path, width: int, height: int) -> np.ndarray:
    image = cv2.imread(str(path), cv2.IMREAD_UNCHANGED)
    if image is None:
        raise RuntimeError(f"OpenCV failed to read neighbor frame: {path}")
    if image.dtype != np.uint16 or image.ndim != 3 or image.shape[2] < 3:
        raise RuntimeError(
            f"Neighbor frame is not RGB48: shape={image.shape}, dtype={image.dtype}"
        )
    image = image[:, :, :3][:, :, ::-1]
    if image.shape[:2] != (height, width):
        raise RuntimeError(
            f"Neighbor dimensions {image.shape[1]}x{image.shape[0]}, expected {width}x{height}"
        )
    return np.ascontiguousarray(image)


def write_rgb48_raw(path: Path, image: np.ndarray) -> None:
    if image.dtype != np.uint16 or image.ndim != 3 or image.shape[2] != 3:
        raise ValueError("write_rgb48_raw expects uint16 RGB")
    image.astype("<u2", copy=False).tofile(path)


def no_temporal_metrics(candidate_pool: int = 0) -> dict[str, object]:
    return {
        "candidatePoolLimit": candidate_pool,
        "decodedCandidates": 0,
        "sceneCompatibleCandidates": 0,
        "alignedCandidates": 0,
        "selectedCandidates": 0,
        "acceptedCandidates": 0,
        "medianAcceptedPerPixel": 0.0,
        "meanAcceptedPerPixel": 0.0,
        "fusedPixelFraction": 0.0,
        "centerSSIM": 1.0,
        "temporalApplied": False,
    }


def adaptive_temporal_restore(
    ffmpeg: Path,
    ffprobe: Path,
    video: Path,
    second: float,
    rotation: int,
    crop: SourceCrop | None,
    source_raw: Path,
    width: int,
    height: int,
    root: Path,
    candidate_pool: int,
    temporal_radius: float,
    prealign_limit: int,
    max_selected: int,
    preparation: NeighbourPreparation,
) -> tuple[Path, dict[str, object]]:
    central = read_rgb48_raw(source_raw, width, height)
    previews, timing = extract_candidate_previews(
        ffmpeg,
        ffprobe,
        video,
        second,
        rotation,
        crop,
        root,
        candidate_pool,
        temporal_radius,
        preparation,
    )
    if not previews:
        status("no neighbor frames found; keeping exact central frame")
        progress(58)
        return source_raw, no_temporal_metrics(candidate_pool)

    def report_selection(phase: str, current: int, total: int) -> None:
        if total <= 0:
            return
        if phase == "scene":
            measured = 23.0 + 7.0 * current / total
            if current == total or current == 1 or current % 10 == 0:
                status(f"scoring scene match and sharpness: {current}/{total} candidates")
        else:
            measured = 30.0 + 12.0 * current / total
            if current == total or current == 1 or current % 4 == 0:
                status(f"checking motion and alignment: {current}/{total}")
        progress(measured)

    selected, selection = select_candidates(
        central,
        previews,
        prealign_limit=prealign_limit,
        max_selected=max_selected,
        progress_callback=report_selection,
    )
    status(
        f"adaptive selection: scene-matched {selection.scene_compatible_candidates}/"
        f"{selection.decoded_candidates}, aligned {selection.aligned_candidates}, "
        f"finalists {selection.selected_candidates}"
    )
    progress(42)
    if not selected:
        status("no neighbor passed safety checks; using central frame only")
        progress(58)
        metrics = no_temporal_metrics(candidate_pool)
        metrics.update(
            {
                "decodedCandidates": selection.decoded_candidates,
                "sceneCompatibleCandidates": selection.scene_compatible_candidates,
                "alignedCandidates": selection.aligned_candidates,
            }
        )
        return source_raw, metrics

    accumulator = FusionAccumulator(central, len(selected))
    for index, analysis in enumerate(selected, start=1):
        candidate_path = root / f"full-candidate-{index:03d}.png"
        status(
            f"fusing verified neighbor {index}/{len(selected)} "
            f"(delta {analysis.candidate.delta:+.3f} s); accepted {accumulator.accepted_candidates}"
        )
        extract_candidate_frame(
            ffmpeg,
            video,
            max(0.0, analysis.candidate.timestamp),
            rotation,
            crop,
            candidate_path,
            preparation,
            timing,
        )
        candidate = read_rgb48_png(candidate_path, width, height)
        accumulator.add(candidate, analysis)
        candidate_path.unlink(missing_ok=True)
        progress(42.0 + 16.0 * index / len(selected))

    fused, fusion = accumulator.finish()
    metrics = {
        "candidatePoolLimit": candidate_pool,
        "decodedCandidates": selection.decoded_candidates,
        "sceneCompatibleCandidates": selection.scene_compatible_candidates,
        "alignedCandidates": selection.aligned_candidates,
        "selectedCandidates": selection.selected_candidates,
        "acceptedCandidates": fusion.accepted_candidates,
        "medianAcceptedPerPixel": round(fusion.median_accepted_per_pixel, 3),
        "meanAcceptedPerPixel": round(fusion.mean_accepted_per_pixel, 3),
        "fusedPixelFraction": round(fusion.fused_pixel_fraction, 6),
        "centerSSIM": round(fusion.center_ssim, 8),
        "temporalApplied": fusion.temporal_applied,
    }
    if not fusion.temporal_applied:
        status(
            "fusion did not pass central fidelity gate; reverted completely to center frame"
        )
        progress(58)
        return source_raw, metrics
    fused_raw = root / "adaptive-fused-rgb48le.raw"
    write_rgb48_raw(fused_raw, fused)
    status(
        f"multi-frame fusion applied: accepted {fusion.accepted_candidates}/"
        f"{selection.selected_candidates} neighbors, median {fusion.median_accepted_per_pixel:.1f} "
        f"neighbors per pixel, center SSIM {fusion.center_ssim:.6f}"
    )
    progress(58)
    return fused_raw, metrics


def scale_source_locked(
    ffmpeg: Path,
    source_raw: Path,
    output_raw: Path,
    width: int,
    height: int,
    target_base_width: int | None,
    progress_start: float = 60.0,
    progress_end: float = 84.0,
) -> tuple[int, int]:
    global _active_process
    if target_base_width is None:
        base_width, base_height = width, height
    else:
        if target_base_width <= 0:
            raise ValueError("--target-base-width must be positive")
        base_width = target_base_width
        base_height = max(1, (height * base_width + width // 2) // width)
    output_width = base_width * SCALE
    output_height = base_height * SCALE
    expected_bytes = output_width * output_height * 3 * 2
    filter_value = (
        f"scale={output_width}:{output_height}:"
        "flags=lanczos+accurate_rnd+full_chroma_int,"
        f"unsharp=5:5:{LUMA_SHARPEN_AMOUNT:.2f}:5:5:0"
    )
    command = [
        str(ffmpeg),
        "-y",
        "-hide_banner",
        "-loglevel",
        "error",
        "-nostdin",
        "-f",
        "rawvideo",
        "-pixel_format",
        "rgb48le",
        "-video_size",
        f"{width}x{height}",
        "-i",
        str(source_raw),
        "-frames:v",
        "1",
        "-vf",
        filter_value,
        "-pix_fmt",
        "rgb48le",
        "-f",
        "rawvideo",
        str(output_raw),
    ]
    if target_base_width is None:
        status(
            f"exact 4x upscale: Lanczos + gentle luma sharpening "
            f"{width}x{height} -> {output_width}x{output_height}"
        )
    else:
        status(
            f"selected region {width}x{height} -> virtual 4K base "
            f"{base_width}x{base_height} -> 4x {output_width}x{output_height}; "
            "Lanczos + gentle luma sharpening"
        )
    progress(progress_start)
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    _active_process = process
    last_reported = progress_start
    try:
        while process.poll() is None:
            written = output_raw.stat().st_size if output_raw.is_file() else 0
            measured = progress_start + (progress_end - progress_start) * min(
                1.0, written / expected_bytes
            )
            if measured >= last_reported + 0.25:
                progress(measured)
                last_reported = measured
            time.sleep(0.2)
        _, stderr = process.communicate()
    except BaseException:
        stop_process(process)
        raise
    finally:
        _active_process = None
    if process.returncode != 0:
        raise RuntimeError(summarize_tool_error(stderr) or f"FFmpeg scale exit {process.returncode}")
    actual_bytes = output_raw.stat().st_size if output_raw.is_file() else 0
    if actual_bytes != expected_bytes:
        raise RuntimeError(
            f"Invalid RGB48 4x buffer: {actual_bytes} bytes, expected {expected_bytes}"
        )
    progress(progress_end)
    return output_width, output_height


def roundtrip_ssim(
    ffmpeg: Path,
    source_raw: Path,
    output_raw: Path,
    width: int,
    height: int,
    output_width: int,
    output_height: int,
) -> float:
    status("verifying structural similarity against exact source frame")
    progress(86)
    _, stderr = run_capture(
        [
            str(ffmpeg),
            "-hide_banner",
            "-nostdin",
            "-v",
            "info",
            "-f",
            "rawvideo",
            "-pixel_format",
            "rgb48le",
            "-video_size",
            f"{output_width}x{output_height}",
            "-i",
            str(output_raw),
            "-f",
            "rawvideo",
            "-pixel_format",
            "rgb48le",
            "-video_size",
            f"{width}x{height}",
            "-i",
            str(source_raw),
            "-filter_complex",
            f"[0:v]scale={width}:{height}:flags=area,format=gbrp16le[a];"
            "[1:v]format=gbrp16le[b];[a][b]ssim",
            "-f",
            "null",
            "-",
        ]
    )
    match = re.search(r"All:([0-9]+(?:\.[0-9]+)?)", stderr)
    if match is None:
        raise RuntimeError("ffmpeg did not report final SSIM")
    value = float(match.group(1))
    shortest_edge = min(width, height)
    minimum = (
        MINIMUM_LARGE_FRAME_SSIM
        if shortest_edge >= 720
        else 0.960
        if shortest_edge >= 256
        else 0.900
    )
    if not math.isfinite(value) or value < minimum:
        raise RuntimeError(
            f"Fidelity gate rejected frame: SSIM {value:.6f} < {minimum:.3f}"
        )
    status(f"fidelity gate passed: round-trip SSIM {value:.6f} >= {minimum:.3f}")
    progress(89)
    return value


def encode_png16(
    ffmpeg: Path,
    ffprobe: Path,
    raw_input: Path,
    output: Path,
    width: int,
    height: int,
) -> Path:
    output.parent.mkdir(parents=True, exist_ok=True)
    partial = output.with_name(f".{output.stem}.partial{output.suffix}")
    partial.unlink(missing_ok=True)
    status("encoding lossless RGB48 PNG")
    progress(90)
    run_capture(
        [
            str(ffmpeg),
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-nostdin",
            "-f",
            "rawvideo",
            "-pixel_format",
            "rgb48le",
            "-video_size",
            f"{width}x{height}",
            "-i",
            str(raw_input),
            "-frames:v",
            "1",
            "-compression_level",
            "4",
            "-pix_fmt",
            "rgb48be",
            str(partial),
        ]
    )
    progress(97)
    actual_width, actual_height, pixel_format = probe_image(ffprobe, partial)
    if (actual_width, actual_height) != (width, height):
        raise RuntimeError(
            f"Unexpected PNG size: {actual_width}x{actual_height}, expected {width}x{height}"
        )
    if pixel_format not in {"rgb48be", "rgb48le"}:
        raise RuntimeError(f"PNG is not RGB48: {pixel_format}")
    progress(99)
    return partial


def arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Adaptive multi-frame, source-locked 4x enlargement with RGB48 transport "
            "and central-frame fidelity gate"
        )
    )
    parser.add_argument("--input-frame")
    parser.add_argument("--input-video")
    parser.add_argument("--time", type=float, default=0.0)
    parser.add_argument("--output", required=True)
    parser.add_argument("--ffmpeg", default="/opt/homebrew/bin/ffmpeg")
    parser.add_argument("--ffprobe", default="/opt/homebrew/bin/ffprobe")
    parser.add_argument("--rotation", type=int, default=0)
    parser.add_argument("--crop-x", type=int)
    parser.add_argument("--crop-y", type=int)
    parser.add_argument("--crop-width", type=int)
    parser.add_argument("--crop-height", type=int)
    parser.add_argument("--target-base-width", type=int)
    parser.add_argument(
        "--stored-frame",
        action="store_true",
        help=(
            "the input frame is the video's stored frame as mpv writes it: not turned by the "
            "file's rotation mark, pixels made square; neighbours are decoded the same way"
        ),
    )
    parser.add_argument(
        "--neighbour-color-matrix",
        choices=["bt709", "bt601", "bt470", "smpte170m", "smpte240m", "fcc", "bt2020"],
        help="YCbCr matrix the player decoded the central frame with",
    )
    parser.add_argument("--neighbour-color-range", choices=["limited", "full"])
    parser.add_argument(
        "--candidate-pool",
        "--frame-count",
        "--frames",
        dest="candidate_pool",
        type=int,
        default=DEFAULT_CANDIDATE_POOL,
    )
    parser.add_argument("--temporal-radius", type=float, default=DEFAULT_TEMPORAL_RADIUS)
    parser.add_argument("--prealign-limit", type=int, default=DEFAULT_PREALIGN_LIMIT)
    parser.add_argument("--max-selected", type=int, default=DEFAULT_MAX_SELECTED)
    return parser.parse_args()


def main() -> int:
    args = arguments()
    if args.input_frame is None and args.input_video is None:
        raise ValueError("provide --input-frame, --input-video, or both")
    if args.rotation % 90 != 0:
        raise ValueError("--rotation must be a multiple of 90°")
    if args.candidate_pool < 9 or args.candidate_pool > 241:
        raise ValueError("--candidate-pool must be between 9 and 241")
    if not math.isfinite(args.temporal_radius) or not 0.25 <= args.temporal_radius <= 5.0:
        raise ValueError("--temporal-radius must be between 0.25 and 5.0 seconds")
    if args.prealign_limit < 4 or args.prealign_limit > 241:
        raise ValueError("--prealign-limit must be between 4 and 241")
    if args.max_selected < 2 or args.max_selected > 64:
        raise ValueError("--max-selected must be between 2 and 64")
    effective_prealign_limit = min(args.prealign_limit, args.candidate_pool)
    effective_max_selected = min(args.max_selected, effective_prealign_limit)
    crop_values = [args.crop_x, args.crop_y, args.crop_width, args.crop_height]
    if any(value is not None for value in crop_values) and not all(
        value is not None for value in crop_values
    ):
        raise ValueError(
            "--crop-x, --crop-y, --crop-width, and --crop-height must be passed together"
        )
    crop = (
        SourceCrop(
            x=args.crop_x,
            y=args.crop_y,
            width=args.crop_width,
            height=args.crop_height,
        )
        if all(value is not None for value in crop_values)
        else None
    )
    if args.target_base_width is not None and crop is None:
        raise ValueError("--target-base-width requires all crop parameters")
    if args.target_base_width is not None and args.target_base_width <= 0:
        raise ValueError("--target-base-width must be positive")
    ffmpeg = Path(args.ffmpeg).expanduser()
    ffprobe = Path(args.ffprobe).expanduser()
    output = Path(args.output).expanduser()
    if not ffmpeg.is_file() or not ffprobe.is_file():
        raise FileNotFoundError("ffmpeg/ffprobe not found")
    source_frame = Path(args.input_frame).expanduser() if args.input_frame else None
    input_video = Path(args.input_video).expanduser() if args.input_video else None
    if source_frame is not None and not source_frame.is_file():
        raise FileNotFoundError(f"Source frame not found: {source_frame}")
    if input_video is not None and not input_video.is_file():
        raise FileNotFoundError(f"Video file not found: {input_video}")
    if args.stored_frame and source_frame is None:
        raise ValueError("--stored-frame requires --input-frame")
    preparation = NeighbourPreparation(
        color_matrix=args.neighbour_color_matrix,
        color_range=args.neighbour_color_range,
    )
    if args.stored_frame:
        assert source_frame is not None
        frame_width, frame_height, _ = probe_image(ffprobe, source_frame)
        preparation = NeighbourPreparation(
            autorotate=False,
            frame_size=(frame_width, frame_height),
            color_matrix=args.neighbour_color_matrix,
            color_range=args.neighbour_color_range,
        )

    output.parent.mkdir(parents=True, exist_ok=True)
    partial = output.with_name(f".{output.stem}.partial{output.suffix}")
    partial.unlink(missing_ok=True)
    progress(0)
    with tempfile.TemporaryDirectory(prefix="webmplayer-source-locked-") as temporary:
        root = Path(temporary)
        viewer_rotation = args.rotation % 360
        neighbor_rotation = viewer_rotation
        if input_video is not None and source_frame is None:
            decoded = root / "exact-source-frame.png"
            extract_video_frame(ffmpeg, input_video, max(0.0, args.time), viewer_rotation, decoded)
            source_frame = decoded
            viewer_rotation = 0
        assert source_frame is not None
        source_raw = root / "source-rgb48le.raw"
        width, height = decode_source_raw(
            ffmpeg, ffprobe, source_frame, viewer_rotation, crop, source_raw
        )
        if args.target_base_width is None:
            output_width, output_height = width * SCALE, height * SCALE
        else:
            base_height = max(
                1,
                (height * args.target_base_width + width // 2) // width,
            )
            output_width = args.target_base_width * SCALE
            output_height = base_height * SCALE
        candidate_workspace = (
            width * height * 6 * effective_max_selected
            if input_video is not None
            else 0
        )
        expected_workspace = (
            width * height * 6 * 3
            + output_width * output_height * 6 * 2
            + candidate_workspace
            + 256 * 1024 * 1024
        )
        free_workspace = shutil.disk_usage(root).free
        free_destination = shutil.disk_usage(output.parent).free
        if min(free_workspace, free_destination) < expected_workspace + 512 * 1024 * 1024:
            raise RuntimeError(
                "Insufficient free disk space for atomic RGB48 4x output: "
                f"need at least {(expected_workspace + 512 * 1024 * 1024) / 1024**3:.2f} GB"
            )
        processing_raw = source_raw
        temporal_metrics = no_temporal_metrics(args.candidate_pool)
        if input_video is not None:
            processing_raw, temporal_metrics = adaptive_temporal_restore(
                ffmpeg,
                ffprobe,
                input_video,
                max(0.0, args.time),
                neighbor_rotation,
                crop,
                source_raw,
                width,
                height,
                root,
                args.candidate_pool,
                args.temporal_radius,
                effective_prealign_limit,
                effective_max_selected,
                preparation,
            )
        else:
            status("no neighbor video provided; running single-frame source-locked 4x")
            progress(58)
        output_raw = root / "source-locked-rgb48le.raw"
        output_width, output_height = scale_source_locked(
            ffmpeg,
            processing_raw,
            output_raw,
            width,
            height,
            args.target_base_width,
        )
        similarity = roundtrip_ssim(
            ffmpeg,
            processing_raw,
            output_raw,
            width,
            height,
            output_width,
            output_height,
        )
        encoded = encode_png16(
            ffmpeg, ffprobe, output_raw, output, output_width, output_height
        )
        encoded.replace(output)
        progress(100)
        emit_metrics(temporal_metrics)
        status(
            f"done: {output_width}x{output_height}, RGB48 PNG; "
            f"source_locked=true; temporal_applied={str(temporal_metrics['temporalApplied']).lower()}; "
            f"candidates={temporal_metrics['decodedCandidates']}; "
            f"accepted={temporal_metrics['acceptedCandidates']}; "
            f"luma_sharpen={LUMA_SHARPEN_AMOUNT:.2f}; "
            f"roundtrip_ssim={similarity:.6f}"
        )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        print("ERROR: stopped by user", file=sys.stderr, flush=True)
        raise SystemExit(130)
    except Exception as error:
        # One "ERROR:" line per line of the cause: the player shows these lines first.
        for line in str(error).splitlines() or [type(error).__name__]:
            print(f"ERROR: {line}", file=sys.stderr, flush=True)
        raise SystemExit(1)
