#!/usr/bin/env python3
"""Conservative, non-generative multi-frame fusion for exact video frames.

The central frame owns geometry and every low-confidence pixel. Neighbours may
only contribute after scene, forward/backward flow, photometric and gradient
consistency checks. The module deliberately reconstructs at the central
frame's native grid; enlargement remains the responsibility of the existing
source-locked scaler.
"""

from __future__ import annotations

from dataclasses import dataclass
import math
from pathlib import Path
from typing import Callable, Iterable, Sequence

import cv2
import numpy as np


ANALYSIS_MAX_WIDTH = 720
DEFAULT_PREALIGN_LIMIT = 36
DEFAULT_MAX_SELECTED = 12
SCENE_HISTOGRAM_LIMIT = 0.42
SCENE_MEAN_LUMA_LIMIT = 0.28
MIN_CANDIDATE_COVERAGE = 0.10
MIN_CANDIDATE_CONFIDENCE = 0.10
MIN_PIXEL_NEIGHBOURS = 2
CENTRAL_WEIGHT = 2.75
MAX_NEIGHBOUR_WEIGHT = 0.16


@dataclass(frozen=True)
class PreviewCandidate:
    path: Path
    timestamp: float
    delta: float


@dataclass
class CandidateAnalysis:
    candidate: PreviewCandidate
    flow_to_candidate: np.ndarray
    confidence: np.ndarray
    score: float
    coverage: float
    mean_confidence: float
    scene_distance: float
    mean_residual: float
    mean_forward_backward_error: float


@dataclass(frozen=True)
class SelectionMetrics:
    decoded_candidates: int
    scene_compatible_candidates: int
    aligned_candidates: int
    selected_candidates: int


@dataclass(frozen=True)
class FusionMetrics:
    selected_candidates: int
    accepted_candidates: int
    median_accepted_per_pixel: float
    mean_accepted_per_pixel: float
    fused_pixel_fraction: float
    center_ssim: float
    temporal_applied: bool


def _normalise_gray(image: np.ndarray) -> np.ndarray:
    if image.ndim == 3:
        if image.shape[2] == 4:
            image = image[:, :, :3]
        # OpenCV reads BGR. The grey of the central frame uses BT.709 weights (rgb16_to_gray);
        # with BT.601 weights here a saturated picture did not match itself (scene distance
        # 0.475 against the limit 0.42) and good neighbours were dropped (report 15.12, item 5).
        return rgb16_to_gray(np.ascontiguousarray(image[:, :, ::-1]))
    if image.dtype == np.uint16:
        return image.astype(np.float32) / 65535.0
    if image.dtype == np.uint8:
        return image.astype(np.float32) / 255.0
    result = image.astype(np.float32)
    maximum = float(np.nanmax(result)) if result.size else 1.0
    if maximum > 1.5:
        result /= 65535.0 if maximum > 255.0 else 255.0
    return np.clip(result, 0.0, 1.0)


def rgb16_to_gray(image: np.ndarray) -> np.ndarray:
    if image.ndim != 3 or image.shape[2] != 3:
        raise ValueError("central RGB image must have shape HxWx3")
    if image.dtype == np.uint16:
        rgb = image.astype(np.float32) / 65535.0
    elif image.dtype == np.uint8:
        rgb = image.astype(np.float32) / 255.0
    else:
        rgb = np.clip(image.astype(np.float32), 0.0, 1.0)
    return (
        rgb[:, :, 0] * 0.2126
        + rgb[:, :, 1] * 0.7152
        + rgb[:, :, 2] * 0.0722
    ).astype(np.float32)


def reference_preview(central_rgb: np.ndarray, max_width: int = ANALYSIS_MAX_WIDTH) -> np.ndarray:
    gray = rgb16_to_gray(central_rgb)
    if gray.shape[1] <= max_width:
        return gray
    scale = max_width / gray.shape[1]
    height = max(16, int(round(gray.shape[0] * scale)))
    return cv2.resize(gray, (max_width, height), interpolation=cv2.INTER_AREA)


def load_preview(path: Path, size: tuple[int, int]) -> np.ndarray:
    image = cv2.imread(str(path), cv2.IMREAD_UNCHANGED)
    if image is None:
        raise RuntimeError(f"OpenCV did not read preview: {path}")
    gray = _normalise_gray(image)
    width, height = size
    if gray.shape != (height, width):
        gray = cv2.resize(gray, (width, height), interpolation=cv2.INTER_AREA)
    return gray


def histogram_distance(first: np.ndarray, second: np.ndarray) -> float:
    first_hist, _ = np.histogram(first, bins=64, range=(0.0, 1.0))
    second_hist, _ = np.histogram(second, bins=64, range=(0.0, 1.0))
    first_hist = first_hist.astype(np.float64)
    second_hist = second_hist.astype(np.float64)
    first_hist /= max(1.0, float(first_hist.sum()))
    second_hist /= max(1.0, float(second_hist.sum()))
    overlap = float(np.sqrt(first_hist * second_hist).sum())
    return math.sqrt(max(0.0, 1.0 - min(1.0, overlap)))


def _sharpness(gray: np.ndarray) -> float:
    return float(np.mean(np.abs(cv2.Laplacian(gray, cv2.CV_32F, ksize=3))))


def _cheap_candidate_score(
    reference: np.ndarray,
    candidate: np.ndarray,
    delta: float,
) -> tuple[bool, float, float]:
    scene_distance = histogram_distance(reference, candidate)
    mean_luma_delta = abs(float(reference.mean()) - float(candidate.mean()))
    compatible = (
        scene_distance <= SCENE_HISTOGRAM_LIMIT
        and mean_luma_delta <= SCENE_MEAN_LUMA_LIMIT
    )
    reference_sharpness = max(_sharpness(reference), 1e-5)
    sharpness_ratio = min(2.0, _sharpness(candidate) / reference_sharpness)
    score = scene_distance + mean_luma_delta * 0.35 + abs(delta) * 0.008 - sharpness_ratio * 0.015
    return compatible, score, scene_distance


def _flow_confidence(
    reference: np.ndarray,
    candidate: np.ndarray,
) -> tuple[np.ndarray, np.ndarray, float, float, float]:
    flow = cv2.calcOpticalFlowFarneback(
        reference,
        candidate,
        None,
        0.5,
        4,
        21,
        4,
        7,
        1.5,
        0,
    )
    backward = cv2.calcOpticalFlowFarneback(
        candidate,
        reference,
        None,
        0.5,
        4,
        21,
        4,
        7,
        1.5,
        0,
    )
    height, width = reference.shape
    grid_x, grid_y = np.meshgrid(
        np.arange(width, dtype=np.float32),
        np.arange(height, dtype=np.float32),
    )
    map_x = grid_x + flow[:, :, 0]
    map_y = grid_y + flow[:, :, 1]
    warped = cv2.remap(
        candidate,
        map_x,
        map_y,
        interpolation=cv2.INTER_LINEAR,
        borderMode=cv2.BORDER_REFLECT101,
    )
    backward_x = cv2.remap(
        backward[:, :, 0],
        map_x,
        map_y,
        interpolation=cv2.INTER_LINEAR,
        borderMode=cv2.BORDER_CONSTANT,
        borderValue=1000,
    )
    backward_y = cv2.remap(
        backward[:, :, 1],
        map_x,
        map_y,
        interpolation=cv2.INTER_LINEAR,
        borderMode=cv2.BORDER_CONSTANT,
        borderValue=1000,
    )
    forward_backward = np.sqrt(
        (flow[:, :, 0] + backward_x) ** 2
        + (flow[:, :, 1] + backward_y) ** 2
    )
    residual = np.abs(reference - warped)
    reference_gradient_x = cv2.Sobel(reference, cv2.CV_32F, 1, 0, ksize=3)
    reference_gradient_y = cv2.Sobel(reference, cv2.CV_32F, 0, 1, ksize=3)
    warped_gradient_x = cv2.Sobel(warped, cv2.CV_32F, 1, 0, ksize=3)
    warped_gradient_y = cv2.Sobel(warped, cv2.CV_32F, 0, 1, ksize=3)
    gradient_residual = np.sqrt(
        (reference_gradient_x - warped_gradient_x) ** 2
        + (reference_gradient_y - warped_gradient_y) ** 2
    )
    valid = (
        (map_x >= 1.0)
        & (map_y >= 1.0)
        & (map_x <= width - 2.0)
        & (map_y <= height - 2.0)
    )
    photo_weight = np.exp(-np.square(residual / 0.065))
    flow_weight = np.exp(-np.square(forward_backward / 1.35))
    gradient_weight = np.exp(-np.square(gradient_residual / 0.18))
    confidence = photo_weight * flow_weight * (0.55 + 0.45 * gradient_weight)
    confidence *= valid.astype(np.float32)
    confidence[(residual > 0.16) | (forward_backward > 3.0)] = 0.0
    confidence = cv2.GaussianBlur(confidence.astype(np.float32), (0, 0), 0.65)
    confidence[~valid] = 0.0
    accepted = confidence >= 0.08
    coverage = float(np.mean(accepted))
    mean_confidence = float(np.mean(confidence[accepted])) if np.any(accepted) else 0.0
    mean_residual = float(np.mean(residual[accepted])) if np.any(accepted) else 1.0
    mean_fb = float(np.mean(forward_backward[accepted])) if np.any(accepted) else 1000.0
    return flow.astype(np.float32), confidence.astype(np.float32), coverage, mean_confidence, mean_residual, mean_fb


def select_candidates(
    central_rgb: np.ndarray,
    candidates: Sequence[PreviewCandidate],
    *,
    prealign_limit: int = DEFAULT_PREALIGN_LIMIT,
    max_selected: int = DEFAULT_MAX_SELECTED,
    progress_callback: Callable[[str, int, int], None] | None = None,
) -> tuple[list[CandidateAnalysis], SelectionMetrics]:
    reference = reference_preview(central_rgb)
    target_size = (reference.shape[1], reference.shape[0])
    cheap: list[tuple[float, PreviewCandidate, np.ndarray, float]] = []
    for index, candidate in enumerate(candidates, start=1):
        preview = load_preview(candidate.path, target_size)
        compatible, score, scene_distance = _cheap_candidate_score(
            reference,
            preview,
            candidate.delta,
        )
        if compatible:
            cheap.append((score, candidate, preview, scene_distance))
        if progress_callback is not None:
            progress_callback("scene", index, len(candidates))
    cheap.sort(key=lambda item: item[0])
    finalists = cheap[: max(1, prealign_limit)]
    analyses: list[CandidateAnalysis] = []
    for index, (_, candidate, preview, scene_distance) in enumerate(finalists, start=1):
        flow, confidence, coverage, mean_confidence, mean_residual, mean_fb = _flow_confidence(
            reference,
            preview,
        )
        if progress_callback is not None:
            progress_callback("align", index, len(finalists))
        if coverage < MIN_CANDIDATE_COVERAGE or mean_confidence < MIN_CANDIDATE_CONFIDENCE:
            continue
        score = (
            coverage
            * mean_confidence
            * math.exp(-mean_residual / 0.12)
            * math.exp(-mean_fb / 4.0)
            / (1.0 + abs(candidate.delta) * 0.02)
        )
        analyses.append(
            CandidateAnalysis(
                candidate=candidate,
                flow_to_candidate=flow,
                confidence=confidence,
                score=score,
                coverage=coverage,
                mean_confidence=mean_confidence,
                scene_distance=scene_distance,
                mean_residual=mean_residual,
                mean_forward_backward_error=mean_fb,
            )
        )
    analyses.sort(key=lambda item: item.score, reverse=True)
    selected = analyses[: max(1, max_selected)]
    return selected, SelectionMetrics(
        decoded_candidates=len(candidates),
        scene_compatible_candidates=len(cheap),
        aligned_candidates=len(analyses),
        selected_candidates=len(selected),
    )


def _global_luma_ssim(first: np.ndarray, second: np.ndarray) -> float:
    first_luma = rgb16_to_gray(first).astype(np.float64)
    second_luma = rgb16_to_gray(second).astype(np.float64)
    first_mean = float(first_luma.mean())
    second_mean = float(second_luma.mean())
    first_variance = float(np.mean(np.square(first_luma - first_mean)))
    second_variance = float(np.mean(np.square(second_luma - second_mean)))
    covariance = float(np.mean((first_luma - first_mean) * (second_luma - second_mean)))
    c1 = 0.01**2
    c2 = 0.03**2
    denominator = (
        (first_mean**2 + second_mean**2 + c1)
        * (first_variance + second_variance + c2)
    )
    if denominator <= 0:
        return 1.0
    value = (
        (2 * first_mean * second_mean + c1)
        * (2 * covariance + c2)
    ) / denominator
    return float(max(-1.0, min(1.0, value)))


class FusionAccumulator:
    """Stream full-resolution neighbours while retaining central ownership."""

    def __init__(self, central_rgb: np.ndarray, selected_candidates: int) -> None:
        if central_rgb.dtype != np.uint16:
            raise ValueError("central frame must be uint16 RGB")
        if central_rgb.ndim != 3 or central_rgb.shape[2] != 3:
            raise ValueError("central frame must have shape HxWx3")
        self.central_uint16 = central_rgb
        self.central = central_rgb.astype(np.float32) / 65535.0
        self.central_luma = rgb16_to_gray(central_rgb)
        self.neighbour_sum = np.zeros_like(self.central, dtype=np.float32)
        self.neighbour_weight = np.zeros(self.central.shape[:2], dtype=np.float32)
        self.accepted_count = np.zeros(self.central.shape[:2], dtype=np.uint16)
        self.selected_candidates = selected_candidates
        self.accepted_candidates = 0

    def add(self, candidate_rgb: np.ndarray, analysis: CandidateAnalysis) -> float:
        if candidate_rgb.dtype != np.uint16 or candidate_rgb.shape != self.central_uint16.shape:
            raise ValueError(
                f"candidate shape/dtype {candidate_rgb.shape}/{candidate_rgb.dtype} does not match "
                f"central {self.central_uint16.shape}/{self.central_uint16.dtype}"
            )
        height, width = self.central.shape[:2]
        analysis_height, analysis_width = analysis.confidence.shape
        flow = cv2.resize(
            analysis.flow_to_candidate,
            (width, height),
            interpolation=cv2.INTER_LINEAR,
        ).astype(np.float32)
        flow[:, :, 0] *= width / analysis_width
        flow[:, :, 1] *= height / analysis_height
        confidence = cv2.resize(
            analysis.confidence,
            (width, height),
            interpolation=cv2.INTER_LINEAR,
        ).astype(np.float32)
        grid_x, grid_y = np.meshgrid(
            np.arange(width, dtype=np.float32),
            np.arange(height, dtype=np.float32),
        )
        map_x = grid_x + flow[:, :, 0]
        map_y = grid_y + flow[:, :, 1]
        candidate = candidate_rgb.astype(np.float32) / 65535.0
        warped = cv2.remap(
            candidate,
            map_x,
            map_y,
            interpolation=cv2.INTER_LINEAR,
            borderMode=cv2.BORDER_REFLECT101,
        )
        warped_luma = (
            warped[:, :, 0] * 0.2126
            + warped[:, :, 1] * 0.7152
            + warped[:, :, 2] * 0.0722
        )
        luma_residual = np.abs(self.central_luma - warped_luma)
        colour_residual = np.max(np.abs(self.central - warped), axis=2)
        residual = np.maximum(luma_residual, colour_residual * 0.70)
        gradient_x = cv2.Sobel(self.central_luma, cv2.CV_32F, 1, 0, ksize=3)
        gradient_y = cv2.Sobel(self.central_luma, cv2.CV_32F, 0, 1, ksize=3)
        gradient = np.sqrt(gradient_x**2 + gradient_y**2)
        tolerance = 0.035 + np.minimum(0.055, gradient * 0.18)
        full_photo_weight = np.exp(-np.square(residual / tolerance))
        valid = (
            (map_x >= 1.0)
            & (map_y >= 1.0)
            & (map_x <= width - 2.0)
            & (map_y <= height - 2.0)
        )
        weight = MAX_NEIGHBOUR_WEIGHT * confidence * full_photo_weight
        weight *= valid.astype(np.float32)
        accepted = (weight >= 0.012) & (residual <= 0.14)
        weight[~accepted] = 0.0
        accepted_fraction = float(np.mean(accepted))
        if accepted_fraction >= 0.01:
            self.accepted_candidates += 1
        self.neighbour_sum += warped * weight[:, :, None]
        self.neighbour_weight += weight
        self.accepted_count += accepted.astype(np.uint16)
        return accepted_fraction

    def finish(self) -> tuple[np.ndarray, FusionMetrics]:
        valid = (
            (self.accepted_count >= MIN_PIXEL_NEIGHBOURS)
            & (self.neighbour_weight >= 0.035)
        )
        fused = self.central.copy()
        if np.any(valid):
            blended = (
                self.central * CENTRAL_WEIGHT + self.neighbour_sum
            ) / (CENTRAL_WEIGHT + self.neighbour_weight[:, :, None])
            fused[valid] = blended[valid]
        result = np.clip(np.rint(fused * 65535.0), 0, 65535).astype(np.uint16)
        center_ssim = _global_luma_ssim(self.central_uint16, result)
        temporal_applied = bool(np.any(valid) and self.accepted_candidates > 0)
        if temporal_applied and center_ssim < 0.965:
            result = self.central_uint16.copy()
            valid = np.zeros_like(valid)
            center_ssim = 1.0
            temporal_applied = False
        counts = self.accepted_count[valid]
        median_count = float(np.median(counts)) if counts.size else 0.0
        mean_count = float(np.mean(counts)) if counts.size else 0.0
        metrics = FusionMetrics(
            selected_candidates=self.selected_candidates,
            accepted_candidates=self.accepted_candidates if temporal_applied else 0,
            median_accepted_per_pixel=median_count,
            mean_accepted_per_pixel=mean_count,
            fused_pixel_fraction=float(np.mean(valid)),
            center_ssim=center_ssim,
            temporal_applied=temporal_applied,
        )
        return result, metrics


def fuse_arrays_for_test(
    central_rgb: np.ndarray,
    analysed_candidates: Iterable[tuple[CandidateAnalysis, np.ndarray]],
) -> tuple[np.ndarray, FusionMetrics]:
    pairs = list(analysed_candidates)
    accumulator = FusionAccumulator(central_rgb, len(pairs))
    for analysis, candidate in pairs:
        accumulator.add(candidate, analysis)
    return accumulator.finish()
