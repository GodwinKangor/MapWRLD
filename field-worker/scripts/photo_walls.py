"""Turn ordinary building photos (no LiDAR, no AR pose) into wall captures and rectified textures.

    python3 field-worker/scripts/photo_walls.py data/field-photos/2026-11-campus/wentworth-walls.json OUT_DIR

The picks file names, per photo, the wall it shows (persistent surface ID) and the few image
points a person (or, for this test, the assistant) located:
  - "rectangle" photos (a whole wall in view): its four corners at plinth top and eave;
  - "vanishing-points" photos (one end of a long wall in view): the corner edge at plinth top and
    eave, a rough wall mask, and two rough horizontal and vertical lines to seed the vanishing points.

Measurement chain (single-view metrology, see mwrld_field/metric.py):
  1. A fully visible wall of known width gives plinth-to-eave height from its true aspect ratio.
  2. Long walls: vanishing points + intrinsics give the wall's orientation; the corner edge with
     the height from (1) gives position and scale.
  3. Two photos anchored at opposite ends of the same wall are rectified independently; the
     constant offset between their textures is (true length - assumed length).
Only ratios are observed. One reference dimension (`scaleFrom`) sets metres; it is an assumption.
"""
from __future__ import annotations

import copy
import hashlib
import json
import sys
import uuid
from pathlib import Path

import cv2
import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "field-worker"))
from mwrld_field.capture import SCHEMA_CAPTURE, read_exif_gps  # noqa: E402
from mwrld_field.metric import (  # noqa: E402
    detect_segments, fit_vanishing_point, intrinsics_from_35mm, map_point, plane_from_vanishing_points, rectangle_aspect,
)
from mwrld_field.pipeline import SurfaceJob, run_surface_job  # noqa: E402

TEX_PPM = 50  # px/m for the cross-check rectifications


def native(pt, photo, native_size):
    """Upright (display) pixel -> stored native pixel for the photo's EXIF orientation."""
    x, y = pt
    w, h = native_size
    o = photo["exifOrientation"]
    if o == 1:
        return (x, y)
    if o == 6:  # stored rotated: display X,Y <- native (Y, h-1-X)
        return (y, h - 1 - x)
    raise ValueError(f"orientation {o} not handled")


def load_photo(cfg, photo):
    path = ROOT / cfg["imageDir"] / f"{photo['photo']}.jpg"
    image = cv2.imread(str(path), cv2.IMREAD_COLOR | cv2.IMREAD_IGNORE_ORIENTATION)
    h, w = image.shape[:2]
    return path, image, (w, h), intrinsics_from_35mm(photo["focal35mm"], w, h)


def vp_pose(photo, image, size, k, width_m, datum):
    gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
    nat = lambda p: native(p, photo, size)  # noqa: E731
    mask = np.zeros(gray.shape, np.uint8)
    cv2.fillPoly(mask, [np.array([nat(p) for p in photo["wallMask"]], np.int32)], 255)
    seg = detect_segments(gray, mask)

    def seed(lines):
        (a, b), (c, d) = [[nat(p) for p in line] for line in lines]
        return np.cross(np.cross([*a, 1], [*b, 1]), np.cross([*c, 1], [*d, 1]))

    vu, inu, rmsu = fit_vanishing_point(seg, seed(photo["horizontalSeeds"]))
    vv, inv_, rmsv = fit_vanishing_point(seg, seed(photo["verticalSeeds"]))
    u = 0.0 if photo["corner"] == "left" else width_m
    anchors = [(nat(photo["cornerPlinthTop"]), (u, datum["plinthTopV"])), (nat(photo["cornerEave"]), (u, datum["eaveV"]))]
    pose = plane_from_vanishing_points(k, vu, vv, anchors, tuple(photo["uIncreasesToward"]))
    return pose, {"segments": int(len(seg)), "horizontalInliers": int(inu.sum()), "horizontalRmsDeg": round(rmsu, 3),
                  "verticalInliers": int(inv_.sum()), "verticalRmsDeg": round(rmsv, 3),
                  "vanishingOrthogonalityDeg": round(pose.orthogonality_deg, 3), "anchorResidualPx": round(pose.corner_residual_px, 2),
                  "cameraDistanceM": round(float(np.linalg.norm(pose.t)), 2)}


def rectify(image, h_surface_to_image, width_m, height_m, ppm=TEX_PPM):
    t = np.array([[ppm, 0, 0], [0, -ppm, height_m * ppm], [0, 0, 1.0]])
    m = t @ np.linalg.inv(h_surface_to_image)
    size = (int(width_m * ppm), int(height_m * ppm))
    return cv2.warpPerspective(image, m, size, flags=cv2.INTER_AREA), cv2.warpPerspective(
        np.full(image.shape[:2], 255, np.uint8), m, size)


def pair_offset(a, b, width_m, height_m):
    """Median (du, dv) in metres of b's texture relative to a's, from SIFT matches in the overlap."""
    (wa, va), (wb, vb) = rectify(*a, width_m, height_m), rectify(*b, width_m, height_m)
    both = ((va > 0) & (vb > 0)).astype(np.uint8) * 255
    sift = cv2.SIFT_create(4000)
    ka, da = sift.detectAndCompute(cv2.cvtColor(wa, cv2.COLOR_BGR2GRAY), both)
    kb, db = sift.detectAndCompute(cv2.cvtColor(wb, cv2.COLOR_BGR2GRAY), both)
    good = [m for m, n in cv2.BFMatcher().knnMatch(da, db, k=2) if m.distance < 0.75 * n.distance]
    d = np.array([np.subtract(kb[g.trainIdx].pt, ka[g.queryIdx].pt) for g in good]) / TEX_PPM
    d[:, 1] *= -1  # texture rows run down; v runs up
    med = np.median(d, axis=0)
    d = d[np.linalg.norm(d - med, axis=1) < 0.15]
    mad = 1.4826 * np.median(np.abs(d - np.median(d, axis=0)), axis=0)
    return {"duM": round(float(np.median(d[:, 0])), 4), "dvM": round(float(np.median(d[:, 1])), 4),
            "madM": [round(float(x), 4) for x in mad], "matches": int(len(d)), "overlapFraction": round(float(both.mean() / 255), 3)}


def capture_doc(cfg, photo, path, size, k, surface, points, method_note):
    data = path.read_bytes()
    meta = photo.get("location") or {}
    gps = read_exif_gps(path) or {}
    location = None
    if gps:
        location = {"latitude": gps["latitude"], "longitude": gps["longitude"],
                    "horizontalAccuracyM": gps.get("horizontalErrorM", meta.get("horizontalErrorM", 0.0)),
                    "trueHeadingDeg": gps.get("imgDirectionDeg"), "source": "image EXIF GPS (iPhone camera app)"}
    w, h = size
    return {
        "schema": SCHEMA_CAPTURE,
        "captureId": str(uuid.UUID(hashlib.sha256(data).hexdigest()[:32])),  # stable: derived from the bytes
        "sessionId": cfg["batchId"], "buildingId": cfg["buildingId"], "surfaceIds": [surface["surfaceId"]],
        "primarySurfaceId": surface["surfaceId"], "kind": "overview", "createdAt": photo.get("takenAt", "unknown"),
        "device": {"model": cfg.get("device", "unknown"), "app": "iPhone Camera (imported)", "importedBy": "field-worker/scripts/photo_walls.py"},
        "image": {"file": "image.jpg", "sha256": hashlib.sha256(data).hexdigest(), "width": w, "height": h,
                  "exifOrientation": photo["exifOrientation"], "format": "jpeg", "pixelGrid": "native-sensor",
                  "derivedFrom": f"{photo['photo']}.HEIC (sips, no rotation, quality 92)"},
        "camera": {"source": "exif", "intrinsics": {"fx": k[0, 0], "fy": k[1, 1], "cx": k[0, 2], "cy": k[1, 2],
                                                     "referenceWidth": w, "referenceHeight": h,
                                                     "from": f"FocalLenIn35mmFilm={photo['focal35mm']}, principal point assumed centred"},
                   "distortion": None, "distortionNote": "iPhone output is distortion-corrected; residual checked by line straightness"},
        **({"location": location} if location else {}),
        "alignment": {surface["surfaceId"]: {"method": "manual-corners", "provenance": method_note, "points": [
            {"label": label, "image": [float(x), float(y)], "surface": [float(u), float(v)]} for label, (x, y), (u, v) in points]}},
        "annotations": [], "measurements": [],
    }


def main(picks_path: Path, out: Path) -> None:
    cfg = json.loads(picks_path.read_text())
    registry = json.loads((ROOT / cfg["registry"]).read_text())
    surfaces = {s["surfaceId"]: s for s in registry["surfaces"]}
    datum = {"plinthTopV": cfg["datum"]["plinthTopV"]}
    report = {"schema": "mwrld.photo-wall-measurements/v1", "buildingId": cfg["buildingId"], "picks": str(picks_path),
              "scaleAssumption": cfg["scaleFrom"], "photos": {}, "walls": {}}

    # 1. heights from fully visible walls (their OSM width is the scale reference)
    heights = []
    for photo in [p for p in cfg["photos"] if p["method"] == "rectangle"]:
        path, image, size, k = load_photo(cfg, photo)
        quad = [native(photo["corners"][c], photo, size) for c in ("top-left", "top-right", "bottom-right", "bottom-left")]
        m = rectangle_aspect(quad, k)
        width = surfaces[photo["surfaceId"]]["widthM"]
        heights.append(width / m.aspect)
        report["photos"][photo["photo"]] = {"surfaceId": photo["surfaceId"], "method": "rectangle",
                                            "plinthToEaveM": round(width / m.aspect, 3),
                                            "recoveredAxesAngleDeg": round(m.orthogonality_deg, 2)}
    wall_h = float(np.mean(heights))
    datum["eaveV"] = round(datum["plinthTopV"] + wall_h, 3)
    report["datum"] = {**datum, "plinthToEaveM": round(wall_h, 3), "spreadM": round(float(np.ptp(heights)), 3),
                       "note": "v = 0 is plinthTopV below the plinth top (median visible plinth); ground varies 0.2-0.5 m"}

    # 2-3. long walls: poses at the OSM length, then the length that makes opposite-end photos agree
    vp_photos = [p for p in cfg["photos"] if p["method"] == "vanishing-points"]
    loaded = {p["photo"]: load_photo(cfg, p) for p in vp_photos}
    lengths = {}
    for sid in sorted({p["surfaceId"] for p in vp_photos}):
        pair = [p for p in vp_photos if p["surfaceId"] == sid]
        osm_w = surfaces[sid]["widthM"]
        if len(pair) == 2 and {p["corner"] for p in pair} == {"left", "right"}:
            left, right = sorted(pair, key=lambda p: p["corner"] != "left")
            poses = {p["photo"]: vp_pose(p, loaded[p["photo"]][1], loaded[p["photo"]][2], loaded[p["photo"]][3], osm_w, datum)[0]
                     for p in (left, right)}
            off = pair_offset((loaded[right["photo"]][1], poses[right["photo"]].h_surface_to_image),
                              (loaded[left["photo"]][1], poses[left["photo"]].h_surface_to_image), osm_w, datum["eaveV"])
            lengths[sid] = {"osmM": osm_w, "photoM": round(osm_w + off["duM"], 3), "pairCheck": off}
    if lengths:  # a rectangle: opposite long walls should agree; use their mean for both
        mean_len = float(np.mean([v["photoM"] for v in lengths.values()]))
    for sid, v in lengths.items():
        v["usedM"] = round(mean_len, 3)
    report["longWalls"] = lengths

    # 4. captures + per-wall jobs
    measured = {}
    for sid in sorted({p["surfaceId"] for p in cfg["photos"]}):
        s = copy.deepcopy(surfaces[sid])
        s["osmWidthM"], s["modelHeightM"] = s["widthM"], s["heightM"]
        s["widthM"] = lengths[sid]["usedM"] if sid in lengths else s["widthM"]
        s["heightM"] = datum["eaveV"]
        s["corners"] = {"bottom-left": [0, 0], "bottom-right": [s["widthM"], 0], "top-right": [s["widthM"], s["heightM"]], "top-left": [0, s["heightM"]]}
        s["measuredFromPhotos"] = {"scaleAssumption": cfg["scaleFrom"], "status": "proposed (not applied to the model)"}
        measured[sid] = s
    capture_dirs: dict[str, list[Path]] = {}
    for photo in cfg["photos"]:
        sid = photo["surfaceId"]
        s = measured[sid]
        path, image, size, k = loaded.get(photo["photo"]) or load_photo(cfg, photo)
        if photo["method"] == "rectangle":
            labels_uv = {"top-left": (0, datum["eaveV"]), "top-right": (s["widthM"], datum["eaveV"]),
                         "bottom-right": (s["widthM"], datum["plinthTopV"]), "bottom-left": (0, datum["plinthTopV"])}
            points = [(lab, native(photo["corners"][lab], photo, size), uv) for lab, uv in labels_uv.items()]
            note = "assistant-picked wall corners (plinth top, underside of eave) on zoomed crops; NOT human-confirmed"
        else:
            pose, stats = vp_pose(photo, image, size, k, s["widthM"], datum)
            report["photos"][photo["photo"]] = {"surfaceId": sid, "method": "vanishing-points", "corner": photo["corner"], **stats}
            points = []
            for u in np.linspace(0, s["widthM"], 9):
                for v in (datum["plinthTopV"], datum["plinthTopV"] + wall_h / 2, datum["eaveV"]):
                    x, y = map_point(pose.h_surface_to_image, (u, v))
                    if 5 <= x < size[0] - 5 and 5 <= y < size[1] - 5:
                        points.append((f"vp-{u:.2f}-{v:.2f}", (x, y), (float(u), float(v))))
            note = ("single-view metrology: vanishing points (LSD lines) + EXIF focal length + assistant-picked corner edge; "
                    "points are generated from the recovered plane, NOT human-confirmed")
        folder = out / "captures" / photo["photo"]
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "image.jpg").write_bytes(path.read_bytes())
        (folder / "capture.json").write_text(json.dumps(capture_doc(cfg, photo, path, size, k, s, points, note), indent=2))
        capture_dirs.setdefault(sid, []).append(folder)

    for sid, dirs in capture_dirs.items():
        result = run_surface_job(SurfaceJob(measured[sid], dirs, out / "walls" / sid.split("/wall/")[1], pixels_per_meter=cfg.get("pixelsPerMeter", 60),
                                            georeference=registry["frame"]["georeference"]))
        report["walls"][sid] = {"facing": measured[sid]["facing"], "widthM": measured[sid]["widthM"], "osmWidthM": measured[sid]["osmWidthM"],
                                "heightM": measured[sid]["heightM"], "modelHeightM": measured[sid]["modelHeightM"],
                                "photos": [d.name for d in dirs], "coverage": result.coverage.get("percent", result.coverage),
                                "rejected": result.rejected, "out": str(result.out_dir.relative_to(out))}
    (out / "surfaces.measured.json").write_text(json.dumps({**registry, "surfaces": list(measured.values()),
                                                            "note": "photo-measured proposal; the persistent registry is unchanged"}, indent=2))
    (out / "measurements.json").write_text(json.dumps(report, indent=2))
    print(json.dumps({k: report[k] for k in ("datum", "longWalls")}, indent=1))
    for sid, w in report["walls"].items():
        print(sid, w["facing"], f"{w['widthM']:.2f} x {w['heightM']:.2f} m", w["photos"], "coverage", w["coverage"], "rejected", len(w["rejected"]))


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
