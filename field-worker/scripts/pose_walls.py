"""Camera pose from one photo, then textures for every footprint wall that photo sees.

    python3 field-worker/scripts/pose_walls.py data/field-photos/2026-11-campus/<building>-pose.json OUT_DIR

Per photo:
  1. Vanishing points (LSD lines on a wall region) + EXIF focal length -> the reference wall's
     horizontal and vertical directions in camera coordinates.
  2. Anchors tie image points to OSM footprint nodes at a known height (plinth top) or at a named
     unknown height shared between anchors (e.g. "eave"). Distances between nodes set the scale.
     Solved as parallel planes (mwrld_field/metric.solve_parallel_planes), so nodes off the
     reference wall's line (a bay, the far end of another wall) are handled exactly.
  3. The pose then gives a homography for any wall of the footprint: alignment points are generated
     for every wall that faces the camera and lands in the frame.
Heights solved in earlier photos (e.g. "eave") become known constants for later photos.
Nothing is written to the registry or the model; measured heights are a proposal.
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
from mwrld_field.geometry import Georeference  # noqa: E402
from mwrld_field.metric import (  # noqa: E402
    detect_segments, fit_vanishing_point, intrinsics_from_35mm, orientation_from_vanishing_points, solve_parallel_planes,
)
from mwrld_field.pipeline import SurfaceJob, run_surface_job  # noqa: E402


def line_vp(lines):
    (a, b), (c, d) = lines
    return np.cross(np.cross([*a, 1], [*b, 1]), np.cross([*c, 1], [*d, 1]))


def main(cfg_path: Path, out: Path) -> None:
    cfg = json.loads(cfg_path.read_text())
    registry = json.loads((ROOT / cfg["registry"]).read_text())
    gr = registry["frame"]["georeference"]
    geo = Georeference(gr["originLongitude"], gr["originLatitude"], gr["longitudePerMeter"], gr["latitudePerMeter"])
    osm = json.loads((ROOT / registry["sources"]["osm"]["file"]).read_text())
    nodes = {e["id"]: np.array(geo.to_campus(e["lon"], e["lat"])) for e in osm["elements"] if e["type"] == "node"}
    walls = {s["surfaceId"]: s for s in registry["surfaces"] if s["kind"] == "wall"}
    plinth = cfg["datum"]["plinthTopV"]
    known: dict[str, float] = {}
    report = {"schema": "mwrld.photo-wall-measurements/v1", "buildingId": cfg["buildingId"], "method": "single-photo pose (vanishing points + footprint nodes)",
              "scaleAssumption": "OSM footprint node positions", "photos": {}}
    per_wall: dict[str, list[tuple[str, list]]] = {}
    photo_meta = {}

    for ph in cfg["photos"]:
        path = ROOT / cfg["imageDir"] / f"{ph['photo']}.jpg"
        gray = cv2.imread(str(path), cv2.IMREAD_GRAYSCALE | cv2.IMREAD_IGNORE_ORIENTATION)
        h, w = gray.shape
        k = intrinsics_from_35mm(ph["focal35mm"], w, h)
        ref = walls[ph["referenceWall"]]
        o = np.array(ref["frame"]["origin"][:2])
        ua = np.array(ref["frame"]["uAxis"][:2])
        na = np.array(ref["frame"]["normal"][:2])
        mask = np.zeros(gray.shape, np.uint8)
        cv2.fillPoly(mask, [np.array(ph["mask"], np.int32)], 255)
        seg = detect_segments(gray, mask)
        vu, inu, rmsu = fit_vanishing_point(seg, line_vp(ph["horizontalSeeds"]))
        vv, inv_, rmsv = fit_vanishing_point(seg, line_vp(ph["verticalSeeds"]))
        r1, r2, n, ortho = orientation_from_vanishing_points(k, vu, vv, ph["up"][0], ph["up"][1], tuple(ph["uIncreasesToward"]))
        anchors = []
        for a in ph["anchors"]:
            p = nodes[a["node"]] - o
            z = a["z"]
            if isinstance(z, str) and z in known:
                z = known[z]
            anchors.append({"name": a["name"], "image": a["image"], "u": float(p @ ua), "v": z, "offset": float(p @ na)})
        sol = solve_parallel_planes(k, r1, r2, anchors)
        for name, value in sol.values.items():
            known.setdefault(name, value)
        # campus point -> image
        def project(xyz, sol=sol, k=k, o=o, ua=ua, na=na):
            d = np.asarray(xyz[:2]) - o
            cam = sol.t + (d @ ua) * sol.r1 + xyz[2] * sol.r2 + (d @ na) * sol.n
            return cam, k @ cam
        cam_centre = None
        rot = np.c_[sol.r1, sol.r2, sol.n]  # columns: ref axes (u, up, n) in camera coords
        c_ref = -rot.T @ sol.t               # camera centre in (u, up, n) of the reference wall
        cam_centre = o + c_ref[0] * ua + c_ref[2] * na
        gps = read_exif_gps(path) or {}
        gps_xy = geo.to_campus(gps["longitude"], gps["latitude"]) if gps else None
        report["photos"][ph["photo"]] = {
            "referenceWall": ph["referenceWall"], "segments": int(len(seg)), "horizontalInliers": int(inu.sum()), "verticalInliers": int(inv_.sum()),
            "vanishingRmsDeg": [round(rmsu, 3), round(rmsv, 3)], "vanishingOrthogonalityDeg": round(ortho, 3),
            "solved": {k_: round(v_, 3) for k_, v_ in sol.values.items()}, "anchorResidualPx": {k_: round(v_, 1) for k_, v_ in sol.residual_px.items()},
            "cameraCampusXY": [round(float(v_), 2) for v_ in cam_centre], "cameraHeightM": round(float(c_ref[1]), 2),
            "cameraVsGpsM": round(float(np.hypot(*(cam_centre - np.array(gps_xy)))), 2) if gps_xy else None,
            "gpsAccuracyM": gps.get("horizontalErrorM")}
        photo_meta[ph["photo"]] = (path, k, (w, h), gps, ph)
        # every wall facing this camera
        for sid, wall in walls.items():
            if sid in cfg.get("skipWalls", []):
                continue
            wo, wu, wn = (np.array(wall["frame"][key]) for key in ("origin", "uAxis", "normal"))
            if (cam_centre - wo[:2]) @ wn[:2] <= 0.3:  # camera must be in front of the wall
                continue
            pts = []
            for uu in np.linspace(0, wall["widthM"], 6):
                for vv in np.linspace(plinth, cfg["wallTop"] if isinstance(cfg["wallTop"], float) else known[cfg["wallTop"]], 5):
                    p = wo[:2] + uu * wu[:2]
                    cam, px = project((p[0], p[1], vv))
                    if cam[2] <= 0.5:
                        continue
                    x, y = px[:2] / px[2]
                    if 5 <= x < w - 5 and 5 <= y < h - 5:
                        pts.append((f"pose-{uu:.2f}-{vv:.2f}", (float(x), float(y)), (float(uu), float(vv))))
            if len(pts) >= 4:
                per_wall.setdefault(sid, []).append((ph["photo"], pts))
        print(ph["photo"], json.dumps(report["photos"][ph["photo"]]))

    top = cfg["wallTop"] if isinstance(cfg["wallTop"], float) else known[cfg["wallTop"]]
    report["measured"] = {"eaveAbovePlinthTopM": round(top - plinth, 3), "eaveV": round(top, 3),
                          "modelWallHeightM": next(iter(walls.values()))["heightM"]}
    measured = {}
    for sid in per_wall:
        s = copy.deepcopy(walls[sid])
        s["modelHeightM"], s["heightM"] = s["heightM"], round(top, 3)
        s["corners"] = {"bottom-left": [0, 0], "bottom-right": [s["widthM"], 0], "top-right": [s["widthM"], s["heightM"]], "top-left": [0, s["heightM"]]}
        s["measuredFromPhotos"] = {"method": "single-photo pose", "status": "proposed (not applied to the model)"}
        measured[sid] = s
    folders: dict[str, Path] = {}
    alignment: dict[str, dict] = {}
    for sid, items in per_wall.items():
        for photo, pts in items:
            alignment.setdefault(photo, {})[sid] = pts
    for photo, al in alignment.items():
        path, k, (w, h), gps, ph = photo_meta[photo]
        folder = out / "captures" / photo
        folder.mkdir(parents=True, exist_ok=True)
        data = path.read_bytes()
        (folder / "image.jpg").write_bytes(data)
        sids = sorted(al)
        doc = {
            "schema": SCHEMA_CAPTURE, "captureId": str(uuid.UUID(hashlib.sha256(data).hexdigest()[:32])), "sessionId": cfg["batchId"],
            "buildingId": cfg["buildingId"], "surfaceIds": sids, "primarySurfaceId": ph["referenceWall"] if ph["referenceWall"] in sids else sids[0],
            "kind": "overview", "createdAt": ph.get("takenAt", "unknown"),
            "device": {"model": cfg.get("device", "unknown"), "app": "iPhone Camera (imported)", "importedBy": "field-worker/scripts/pose_walls.py"},
            "image": {"file": "image.jpg", "sha256": hashlib.sha256(data).hexdigest(), "width": w, "height": h, "exifOrientation": 1,
                      "format": "jpeg", "pixelGrid": "native-sensor", "derivedFrom": f"{photo}.HEIC (sips, no rotation)"},
            "camera": {"source": "exif", "intrinsics": {"fx": k[0, 0], "fy": k[1, 1], "cx": k[0, 2], "cy": k[1, 2], "referenceWidth": w, "referenceHeight": h},
                       "distortion": None},
            "alignment": {sid: {"method": "manual-corners", "provenance": "single-photo pose from vanishing points + assistant-picked footprint corners; NOT human-confirmed",
                                "points": [{"label": lab, "image": list(xy), "surface": list(uv)} for lab, xy, uv in pts]} for sid, pts in al.items()},
            "annotations": [], "measurements": [],
        }
        if gps:
            doc["location"] = {"latitude": gps["latitude"], "longitude": gps["longitude"], "horizontalAccuracyM": gps.get("horizontalErrorM", 0.0),
                               "trueHeadingDeg": gps.get("imgDirectionDeg"), "source": "image EXIF GPS (iPhone camera app)"}
        (folder / "capture.json").write_text(json.dumps(doc, indent=2))
        folders[photo] = folder
    report["walls"] = {}
    for sid, items in per_wall.items():
        dirs = [folders[p] for p, _ in items]
        res = run_surface_job(SurfaceJob(measured[sid], dirs, out / "walls" / sid.split("/wall/")[1], pixels_per_meter=cfg.get("pixelsPerMeter", 50),
                                         georeference=gr))
        cons = json.loads((res.out_dir / "provenance.json").read_text()).get("consistency", {}).get("pairs")
        report["walls"][sid] = {"facing": measured[sid]["facing"], "widthM": round(measured[sid]["widthM"], 3), "heightM": measured[sid]["heightM"],
                                "photos": [d.name for d in dirs], "coverage": res.coverage.get("percent", res.coverage),
                                "rejected": [r.get("reason") for r in res.rejected], "consistency": cons}
        print(sid.split("/wall/")[1], measured[sid]["facing"], [d.name for d in dirs], res.coverage.get("percent"), cons)
    (out / "surfaces.measured.json").write_text(json.dumps({**registry, "surfaces": list(measured.values()),
                                                            "note": "photo-measured proposal; the persistent registry is unchanged"}, indent=2))
    (out / "measurements.json").write_text(json.dumps(report, indent=2))
    print(json.dumps(report["measured"]))


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
