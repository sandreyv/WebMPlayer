#!/usr/bin/env python3
"""Deterministic checks for adaptive central-frame-owned temporal fusion."""

from __future__ import annotations

import tempfile
from pathlib import Path

import cv2
import numpy as np

from adaptive_multi_frame_fusion import (
    CandidateAnalysis,
    FusionAccumulator,
    PreviewCandidate,
    select_candidates,
)


def rgb16(image: np.ndarray) -> np.ndarray:
    return np.clip(np.rint(image * 65535.0), 0, 65535).astype(np.uint16)


def write_rgb16(path: Path, image: np.ndarray) -> None:
    if not cv2.imwrite(str(path), image[:, :, ::-1]):
        raise RuntimeError(f"failed to write {path}")


def synthetic_clean(width: int = 144, height: int = 104) -> np.ndarray:
    y, x = np.mgrid[0:height, 0:width].astype(np.float32)
    base = 0.30 + 0.18 * np.sin(x * 0.23) + 0.15 * np.cos(y * 0.19)
    rings = 0.11 * np.sin(np.sqrt((x - 71) ** 2 + (y - 49) ** 2) * 0.42)
    checker = (((x // 7 + y // 6) % 2) * 0.10).astype(np.float32)
    red = np.clip(base + rings + checker, 0.02, 0.98)
    green = np.clip(base * 0.82 + 0.11 + checker * 0.55, 0.02, 0.98)
    blue = np.clip(0.78 - base * 0.43 + rings * 0.5, 0.02, 0.98)
    return np.stack([red, green, blue], axis=2)


def shifted(image: np.ndarray, dx: float, dy: float) -> np.ndarray:
    return cv2.warpAffine(
        image,
        np.array([[1.0, 0.0, dx], [0.0, 1.0, dy]], dtype=np.float32),
        (image.shape[1], image.shape[0]),
        flags=cv2.INTER_CUBIC,
        borderMode=cv2.BORDER_REFLECT101,
    )


def manual_analysis(
    path: Path,
    confidence: np.ndarray,
    index: int,
) -> CandidateAnalysis:
    height, width = confidence.shape
    return CandidateAnalysis(
        candidate=PreviewCandidate(path=path, timestamp=float(index), delta=float(index)),
        flow_to_candidate=np.zeros((height, width, 2), dtype=np.float32),
        confidence=confidence.astype(np.float32),
        score=1.0,
        coverage=float(np.mean(confidence > 0)),
        mean_confidence=float(np.mean(confidence)),
        scene_distance=0.0,
        mean_residual=0.0,
        mean_forward_backward_error=0.0,
    )


def check_subpixel_gain(root: Path) -> None:
    rng = np.random.default_rng(20260722)
    clean = synthetic_clean()
    central_float = np.clip(clean + rng.normal(0.0, 0.035, clean.shape), 0.0, 1.0)
    central = rgb16(central_float)
    shifts = [(-1.2, 0.4), (-0.65, -0.55), (0.55, 0.35), (1.15, -0.4), (0.25, 0.8), (-0.3, -0.85)]
    previews: list[PreviewCandidate] = []
    full_by_path: dict[Path, np.ndarray] = {}
    for index, (dx, dy) in enumerate(shifts, start=1):
        candidate_float = np.clip(
            shifted(clean, dx, dy) + rng.normal(0.0, 0.012, clean.shape),
            0.0,
            1.0,
        )
        candidate = rgb16(candidate_float)
        path = root / f"gain-{index}.png"
        write_rgb16(path, candidate)
        previews.append(PreviewCandidate(path=path, timestamp=index / 24, delta=index / 24))
        full_by_path[path] = candidate
    selected, selection = select_candidates(
        central,
        previews,
        prealign_limit=len(previews),
        max_selected=len(previews),
    )
    if selection.selected_candidates < 2:
        raise RuntimeError(f"subpixel fixture selected only {selection.selected_candidates} candidates")
    accumulator = FusionAccumulator(central, len(selected))
    for analysis in selected:
        accumulator.add(full_by_path[analysis.candidate.path], analysis)
    fused, metrics = accumulator.finish()
    border = 8
    target = clean[border:-border, border:-border]
    central_error = float(
        np.mean(np.square(central_float[border:-border, border:-border] - target))
    )
    fused_error = float(
        np.mean(
            np.square(
                fused[border:-border, border:-border].astype(np.float32) / 65535.0
                - target
            )
        )
    )
    if not metrics.temporal_applied:
        raise RuntimeError("subpixel fixture unexpectedly fell back to the center")
    if fused_error >= central_error * 0.97:
        raise RuntimeError(
            f"temporal fusion did not improve synthetic error: {central_error:.8f} -> {fused_error:.8f}"
        )


def check_motion_fallback_and_adaptive_counts(root: Path) -> None:
    central = rgb16(synthetic_clean(96, 72))
    height, width = central.shape[:2]
    confidence = np.ones((height, width), dtype=np.float32)
    accumulator = FusionAccumulator(central, 3)
    motion_rect = (slice(22, 50), slice(34, 67))
    for index in range(3):
        candidate = central.copy()
        candidate[motion_rect] = np.array([65535, 0, 65535], dtype=np.uint16)
        local_confidence = confidence.copy()
        if index == 0:
            local_confidence[:, width // 2 :] = 0.0
        analysis = manual_analysis(root / f"manual-{index}.png", local_confidence, index + 1)
        accumulator.add(candidate, analysis)
    if np.unique(accumulator.accepted_count).size < 2:
        raise RuntimeError("per-pixel accepted counts did not adapt to confidence masks")
    fused, metrics = accumulator.finish()
    if not np.array_equal(fused[motion_rect], central[motion_rect]):
        raise RuntimeError("moving/inconsistent rectangle did not fall back exactly to center")
    if metrics.median_accepted_per_pixel <= 0:
        raise RuntimeError("static compatible area did not receive temporal support")


def check_all_rejected_is_bit_exact(root: Path) -> None:
    central = rgb16(synthetic_clean(80, 56))
    candidate = np.full_like(central, 65535)
    confidence = np.ones(central.shape[:2], dtype=np.float32)
    accumulator = FusionAccumulator(central, 1)
    accumulator.add(candidate, manual_analysis(root / "reject.png", confidence, 1))
    fused, metrics = accumulator.finish()
    if metrics.temporal_applied or not np.array_equal(fused, central):
        raise RuntimeError("all-rejected fixture was not a bit-exact central fallback")


def check_scene_cut_rejection(root: Path) -> None:
    central = rgb16(synthetic_clean(112, 80) * 0.45)
    scene = np.full_like(central, 65535)
    path = root / "scene-cut.png"
    write_rgb16(path, scene)
    selected, metrics = select_candidates(
        central,
        [PreviewCandidate(path=path, timestamp=1.0, delta=1.0)],
        prealign_limit=1,
        max_selected=1,
    )
    if selected or metrics.scene_compatible_candidates != 0:
        raise RuntimeError("scene-cut candidate was not rejected")


def main() -> int:
    cv2.setNumThreads(1)
    cv2.ocl.setUseOpenCL(False)
    with tempfile.TemporaryDirectory(prefix="webmplayer-adaptive-fusion-test-") as temporary:
        root = Path(temporary)
        check_subpixel_gain(root)
        check_motion_fallback_and_adaptive_counts(root)
        check_all_rejected_is_bit_exact(root)
        check_scene_cut_rejection(root)
    print("Adaptive multi-frame fusion checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

