"""Single-view metrology for ordinary photos (no LiDAR, no AR pose).

A physical rectangle on a wall (e.g. wall corner edge x eave line x plinth line x
another vertical edge) seen in one photo determines a homography up to the
rectangle's unknown width/height. With the camera intrinsics K the plane's two
axes must be orthogonal and equally scaled, which fixes that ratio:

    K^-1 H_unit = lambda [w r1, h r2, t]   =>   w / h = |K^-1 h1| / |K^-1 h2|

The angle between K^-1 h1 and K^-1 h2 should be 90 degrees; how far it is from 90
is a self-check on the picked points and on K.

Coordinates here are any consistent pixel grid (upright or native) as long as K
is expressed in the same grid. Lens distortion is assumed already removed (iPhone
HEIC/JPEG output is distortion-corrected by default; residual distortion is not modelled).
"""
from __future__ import annotations

from dataclasses import dataclass

import cv2
import numpy as np

FULL_FRAME_DIAGONAL_MM = float(np.hypot(36.0, 24.0))  # 43.27 mm


def intrinsics_from_35mm(focal_35mm: float, width: int, height: int) -> np.ndarray:
    """Pinhole K from EXIF FocalLenIn35mmFilm (diagonal-equivalent), principal point at the centre.

    EXIF stores this focal length rounded to a whole millimetre, so f carries up to
    about 0.5 / focal_35mm relative uncertainty (3.6 % at 14 mm). Use `aspect_sensitivity`.
    """
    f = focal_35mm * float(np.hypot(width, height)) / FULL_FRAME_DIAGONAL_MM
    return np.array([[f, 0.0, width / 2.0], [0.0, f, height / 2.0], [0.0, 0.0, 1.0]])


@dataclass
class RectangleMeasurement:
    aspect: float               # physical width / height of the picked rectangle
    orthogonality_deg: float    # angle between the recovered plane axes (90 = consistent)
    scale_ratio_check: float    # 1.0 when aspect is consistent; kept for symmetry with tests
    homography_unit: np.ndarray  # unit square (s right, t up) -> image


def rectangle_aspect(quad: np.ndarray, k: np.ndarray) -> RectangleMeasurement:
    """quad = image points of a physical rectangle in order top-left, top-right, bottom-right, bottom-left
    (as seen from outside the wall). Returns its true width/height ratio."""
    quad = np.asarray(quad, np.float64).reshape(4, 2)
    unit = np.array([[0, 1], [1, 1], [1, 0], [0, 0]], np.float64)  # (s, t), t up
    h = cv2.getPerspectiveTransform(unit.astype(np.float32), quad.astype(np.float32)).astype(np.float64)
    m = np.linalg.inv(k) @ h
    a, b = m[:, 0], m[:, 1]
    cosine = float(a @ b / (np.linalg.norm(a) * np.linalg.norm(b)))
    return RectangleMeasurement(float(np.linalg.norm(a) / np.linalg.norm(b)),
                                float(np.degrees(np.arccos(np.clip(cosine, -1, 1)))), 1.0, h)


def aspect_sensitivity(quad: np.ndarray, k: np.ndarray, rel: float = 0.05) -> float:
    """Largest relative change in aspect when the focal length changes by +-rel."""
    base = rectangle_aspect(quad, k).aspect
    out = 0.0
    for s in (1 - rel, 1 + rel):
        k2 = k.copy()
        k2[0, 0] *= s
        k2[1, 1] *= s
        out = max(out, abs(rectangle_aspect(quad, k2).aspect / base - 1))
    return out


def map_point(h: np.ndarray, xy) -> tuple[float, float]:
    p = h @ np.array([xy[0], xy[1], 1.0])
    return float(p[0] / p[2]), float(p[1] / p[2])


def line_intersection(p1, p2, q1, q2) -> tuple[float, float]:
    """Intersection of line p1-p2 with line q1-q2 (image px)."""
    l1 = np.cross([*p1, 1.0], [*p2, 1.0])
    l2 = np.cross([*q1, 1.0], [*q2, 1.0])
    x = np.cross(l1, l2)
    return float(x[0] / x[2]), float(x[1] / x[2])


# ---------------------------------------------------------------------------
# Vanishing points: wall orientation from its own straight lines
# ---------------------------------------------------------------------------

def detect_segments(gray: np.ndarray, mask: np.ndarray | None = None, min_length: float = 40.0) -> np.ndarray:
    """Line segments (N x 4: x1 y1 x2 y2) from OpenCV's LSD, optionally kept only where the mask is set."""
    lsd = cv2.createLineSegmentDetector()
    lines = lsd.detect(gray)[0]
    if lines is None:
        return np.zeros((0, 4))
    seg = lines.reshape(-1, 4).astype(np.float64)
    seg = seg[np.hypot(seg[:, 2] - seg[:, 0], seg[:, 3] - seg[:, 1]) >= min_length]
    if mask is not None:
        mid = ((seg[:, :2] + seg[:, 2:]) / 2).round().astype(int)
        h, w = mask.shape
        inside = (mid[:, 0] >= 0) & (mid[:, 0] < w) & (mid[:, 1] >= 0) & (mid[:, 1] < h)
        keep = np.zeros(len(seg), bool)
        keep[inside] = mask[mid[inside, 1], mid[inside, 0]] > 0
        seg = seg[keep]
    return seg


def _segment_angle_error(seg: np.ndarray, vp: np.ndarray) -> np.ndarray:
    """Angle (rad) between each segment and the line from its midpoint to the vanishing point (homogeneous)."""
    mid = (seg[:, :2] + seg[:, 2:]) / 2
    d = seg[:, 2:] - seg[:, :2]
    to_vp = vp[:2][None, :] - mid * vp[2]          # works for finite and infinite vps
    cross = d[:, 0] * to_vp[:, 1] - d[:, 1] * to_vp[:, 0]
    dot = d[:, 0] * to_vp[:, 0] + d[:, 1] * to_vp[:, 1]
    return np.abs(np.arctan2(cross, dot + 0.0)) % np.pi


def _fold(angle: np.ndarray) -> np.ndarray:
    return np.minimum(angle, np.pi - angle)


def fit_vanishing_point(seg: np.ndarray, init_vp: np.ndarray, inlier_deg: float = 1.5, iterations: int = 6):
    """Refine a vanishing point from segments that agree with an initial guess.

    Returns (vp homogeneous unit vector, inlier mask, rms angle deg). Least squares on the lines'
    homogeneous coordinates weighted by length, re-selecting inliers each round.
    """
    vp = np.asarray(init_vp, np.float64)
    vp = vp / np.linalg.norm(vp)
    p1 = np.c_[seg[:, :2], np.ones(len(seg))]
    p2 = np.c_[seg[:, 2:], np.ones(len(seg))]
    lines = np.cross(p1, p2)
    lines /= np.linalg.norm(lines[:, :2], axis=1, keepdims=True)
    length = np.hypot(seg[:, 2] - seg[:, 0], seg[:, 3] - seg[:, 1])
    gate = np.radians(8.0)
    for _ in range(iterations):
        err = _fold(_segment_angle_error(seg, vp))
        inl = err < gate
        if inl.sum() < 4:
            break
        a = lines[inl] * length[inl, None]
        # scale-normalise so the x/y and homogeneous parts are comparable
        s = np.diag([1.0, 1.0, 1000.0])
        _, _, vt = np.linalg.svd(a @ np.linalg.inv(s))
        vp = np.linalg.inv(s) @ vt[-1]
        vp /= np.linalg.norm(vp)
        gate = max(np.radians(inlier_deg), gate / 2)
    err = _fold(_segment_angle_error(seg, vp))
    inl = err < np.radians(inlier_deg)
    rms = float(np.degrees(np.sqrt(np.mean(err[inl] ** 2)))) if inl.any() else float("nan")
    return vp, inl, rms


@dataclass
class PlanePose:
    h_surface_to_image: np.ndarray   # (u, v, 1) metres -> image px
    r1: np.ndarray                   # wall u axis in camera coordinates
    r2: np.ndarray                   # wall up axis in camera coordinates
    t: np.ndarray                    # wall origin in camera coordinates (metres)
    orthogonality_deg: float         # angle between r1 and r2 from the two vanishing points (90 = consistent)
    corner_residual_px: float


def plane_from_vanishing_points(k: np.ndarray, vp_u: np.ndarray, vp_v: np.ndarray,
                                anchors: list[tuple[tuple[float, float], tuple[float, float]]],
                                u_direction_hint: tuple[float, float]) -> PlanePose:
    """Metric wall homography from the horizontal (along u) and vertical vanishing points plus 2+ anchors.

    anchors = [((x, y) image px, (u, v) wall metres)], e.g. the corner edge at plinth top and eave.
    u_direction_hint = an image direction in which u increases (fixes the sign of r1).
    r2 is oriented so v increases from the lower anchor toward the upper one.
    """
    kinv = np.linalg.inv(k)
    r1 = kinv @ vp_u
    r1 /= np.linalg.norm(r1)
    r2 = kinv @ vp_v
    r2 /= np.linalg.norm(r2)
    ortho = float(np.degrees(np.arccos(np.clip(abs(r1 @ r2), -1, 1))))
    # orthogonalise symmetrically (split the residual between both axes)
    bis1, bis2 = r1 + r2, r1 - r2
    bis1 /= np.linalg.norm(bis1)
    bis2 /= np.linalg.norm(bis2)
    r1 = (bis1 + bis2) / np.sqrt(2)
    r2 = (bis1 - bis2) / np.sqrt(2)

    def image_dir(r, at):
        x0 = np.array([*at, 1.0])
        ray = kinv @ x0
        p = k @ (ray * 10 + r * 0.01)
        return p[:2] / p[2] - np.asarray(at)

    (lo_img, lo_uv), (hi_img, hi_uv) = sorted(anchors[:2], key=lambda a: a[1][1])
    if image_dir(r2, lo_img) @ (np.asarray(hi_img) - np.asarray(lo_img)) < 0:
        r2 = -r2
    if image_dir(r1, lo_img) @ np.asarray(u_direction_hint, float) < 0:
        r1 = -r1
    # solve t: x ~ K (u r1 + v r2 + t)  ->  [x]_x K t = -[x]_x K (u r1 + v r2)
    rows, rhs = [], []
    for (x, y), (u, v) in anchors:
        xh = np.array([x, y, 1.0])
        cx = np.array([[0, -xh[2], xh[1]], [xh[2], 0, -xh[0]], [-xh[1], xh[0], 0]])
        m = cx @ k
        rows.append(m[:2])
        rhs.append(-(m @ (u * r1 + v * r2))[:2])
    t, *_ = np.linalg.lstsq(np.vstack(rows), np.concatenate(rhs), rcond=None)
    h = k @ np.c_[r1, r2, t]
    res = [np.hypot(*(np.array(map_point(h, uv)) - np.array(xy))) for xy, uv in anchors]
    return PlanePose(h, r1, r2, t, ortho, float(max(res)))


def orientation_from_vanishing_points(k: np.ndarray, vp_u: np.ndarray, vp_v: np.ndarray,
                                      up_from: tuple[float, float], up_to: tuple[float, float],
                                      u_direction_hint: tuple[float, float]):
    """Orthonormal wall axes (r1 along u, r2 up, n = r1 x r2 outward) in camera coordinates.

    up_from -> up_to is an image step that goes up the wall; u_direction_hint is an image direction
    in which u increases. Returns (r1, r2, n, orthogonality_deg before orthogonalising)."""
    kinv = np.linalg.inv(k)
    r1 = kinv @ vp_u
    r1 /= np.linalg.norm(r1)
    r2 = kinv @ vp_v
    r2 /= np.linalg.norm(r2)
    ortho = float(np.degrees(np.arccos(np.clip(abs(r1 @ r2), -1, 1))))
    if r1 @ r2 < 0:
        r2 = -r2
    b1, b2 = r1 + r2, r1 - r2
    b1 /= np.linalg.norm(b1)
    b2 /= np.linalg.norm(b2)
    r1, r2 = (b1 + b2) / np.sqrt(2), (b1 - b2) / np.sqrt(2)

    def image_dir(r, at):
        ray = kinv @ np.array([*at, 1.0])
        p = k @ (ray * 10 + r * 0.01)
        return p[:2] / p[2] - np.asarray(at)

    if image_dir(r2, up_from) @ (np.asarray(up_to) - np.asarray(up_from)) < 0:
        r2 = -r2
    if image_dir(r1, up_from) @ np.asarray(u_direction_hint, float) < 0:
        r1 = -r1
    return r1, r2, np.cross(r1, r2), ortho


@dataclass
class ParallelPlanesSolution:
    t: np.ndarray                    # base plane (offset 0) origin in camera coordinates
    values: dict[str, float]         # solved unknowns (offsets, coordinates)
    residual_px: dict[str, float]    # reprojection error per anchor
    r1: np.ndarray
    r2: np.ndarray
    n: np.ndarray

    def homography(self, offset_m: float, k: np.ndarray) -> np.ndarray:
        """(u, v) on the plane at `offset_m` along the outward normal -> image px."""
        return k @ np.c_[self.r1, self.r2, self.t + offset_m * self.n]


def solve_parallel_planes(k: np.ndarray, r1: np.ndarray, r2: np.ndarray, anchors: list[dict]) -> ParallelPlanesSolution:
    """Wall position (and unknown coordinates) from image points on parallel planes of known orientation.

    Each anchor: {"name", "image": (x, y), "u": float|str, "v": float|str, "offset": float|str}. A string
    names an unknown shared between anchors (e.g. one eave height for both corners of a block, or the
    forward offset of a projecting pavilion). X = t + u r1 + v r2 + offset n must lie on the pixel's
    ray; each anchor contributes two linear equations. Known coordinates (at least one non-zero
    length) set the scale.
    """
    n = np.cross(r1, r2)
    kinv = np.linalg.inv(k)
    names = sorted({a[key] for a in anchors for key in ("u", "v", "offset") if isinstance(a[key], str)})
    index = {name: 3 + i for i, name in enumerate(names)}
    rows, rhs = [], []
    for a in anchors:
        ray = kinv @ np.array([*a["image"], 1.0])
        ray /= np.linalg.norm(ray)
        cx = np.array([[0, -ray[2], ray[1]], [ray[2], 0, -ray[0]], [-ray[1], ray[0], 0]])
        coeff = np.zeros((3, 3 + len(names)))
        coeff[:, :3] = cx
        const = np.zeros(3)
        for key, axis in (("u", r1), ("v", r2), ("offset", n)):
            if isinstance(a[key], str):
                coeff[:, index[a[key]]] += cx @ axis
            else:
                const += float(a[key]) * (cx @ axis)
        rows.append(coeff)
        rhs.append(-const)
    sol, *_ = np.linalg.lstsq(np.vstack(rows), np.concatenate(rhs), rcond=None)
    t = sol[:3]
    values = {name: float(sol[i]) for name, i in index.items()}
    residual = {}
    for a in anchors:
        val = lambda key: values[a[key]] if isinstance(a[key], str) else float(a[key])  # noqa: E731
        x = k @ (t + val("u") * r1 + val("v") * r2 + val("offset") * n)
        residual[a["name"]] = float(np.hypot(*(x[:2] / x[2] - np.asarray(a["image"]))))
    return ParallelPlanesSolution(t, values, residual, r1, r2, n)
