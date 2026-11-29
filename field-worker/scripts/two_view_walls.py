"""Walls that are not one plane (a projecting pavilion + a wing), from two ordinary photos.

    python3 field-worker/scripts/two_view_walls.py data/field-photos/2026-11-campus/sanborn-walls.json OUT_DIR

One photo is not enough here: with the pavilion's forward offset unknown, a single view can trade
that offset against scale (tested: the solve is degenerate). Two photos taken a step apart are:

  1. SIFT matches -> essential matrix (EXIF focal length) -> relative pose -> triangulated points
     (metric up to one global scale, in units of the camera baseline).
  2. RANSAC planes are fitted separately to the wing and the pavilion points (image regions given in
     the config); their common normal is the wall normal, their offset is the projection depth.
  3. Picked image points on the wall's outer corners and the joint are intersected with their plane.
     The vertical comes from the joint edge; the distance between the outer corners is set to the
     OSM wall length (the scale assumption). Eave heights come from the eave picks.
  4. Both photos get exact plane->image homographies for each part from the shared reconstruction;
     extra photos join through the pipeline's feature alignment.

Each part becomes a sub-surface `<wallId>/part/<name>`, offset along the wall normal. Nothing is
written to the persistent registry or the model; the output is a proposal.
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
from mwrld_field.metric import intrinsics_from_35mm, rectangle_aspect  # noqa: E402
from mwrld_field.pipeline import SurfaceJob, run_surface_job  # noqa: E402

RNG = np.random.default_rng(0)


def load(cfg, name, f35):
    path = ROOT / cfg["imageDir"] / f"{name}.jpg"
    gray = cv2.imread(str(path), cv2.IMREAD_GRAYSCALE | cv2.IMREAD_IGNORE_ORIENTATION)
    return path, gray, intrinsics_from_35mm(f35, gray.shape[1], gray.shape[0])


def two_view(ga, ka, gb, kb, scale=0.5):
    sift = cv2.SIFT_create(12000)
    a = cv2.resize(ga, None, fx=scale, fy=scale, interpolation=cv2.INTER_AREA)
    b = cv2.resize(gb, None, fx=scale, fy=scale, interpolation=cv2.INTER_AREA)
    kpa, da = sift.detectAndCompute(a, None)
    kpb, db = sift.detectAndCompute(b, None)
    m = [x for x, y in cv2.BFMatcher().knnMatch(da, db, k=2) if x.distance < 0.7 * y.distance]
    pa = np.float64([kpa[x.queryIdx].pt for x in m]) / scale
    pb = np.float64([kpb[x.trainIdx].pt for x in m]) / scale
    na = cv2.undistortPoints(pa[:, None], ka, None)[:, 0]
    nb = cv2.undistortPoints(pb[:, None], kb, None)[:, 0]
    e, inl = cv2.findEssentialMat(na, nb, np.eye(3), cv2.RANSAC, 0.999, 1.0 / ka[0, 0])
    _, r, t, inl2 = cv2.recoverPose(e, na, nb, np.eye(3), mask=inl.copy())
    good = inl2.ravel() > 0
    x = cv2.triangulatePoints(np.c_[np.eye(3), np.zeros(3)], np.c_[r, t], na[good].T, nb[good].T)
    x = (x[:3] / x[3]).T
    proj = (ka @ x.T).T
    rep = np.hypot(*(proj[:, :2] / proj[:, 2:] - pa[good]).T)
    return x, pa[good], r, t.ravel(), {"matches": len(m), "inliers": int(good.sum()), "reprojMedianPx": round(float(np.median(rep)), 3),
                                        "rotationDeg": round(float(np.degrees(np.linalg.norm(cv2.Rodrigues(r)[0]))), 2)}


def ransac_plane(p, thr):
    best = None
    for _ in range(3000):
        s = p[RNG.choice(len(p), 3, replace=False)]
        n = np.cross(s[1] - s[0], s[2] - s[0])
        if np.linalg.norm(n) < 1e-12:
            continue
        n /= np.linalg.norm(n)
        inl = np.abs(p @ n - n @ s[0]) < thr
        if best is None or inl.sum() > best.sum():
            best = inl
    c = p[best].mean(0)
    n = np.linalg.svd(p[best] - c)[2][-1]
    d = -n @ c
    if d < 0:
        n, d = -n, -d
    return n, d, best  # n.X + d = 0, n points toward the camera


def main(cfg_path: Path, out: Path) -> None:
    cfg = json.loads(cfg_path.read_text())
    registry = json.loads((ROOT / cfg["registry"]).read_text())
    surfaces = {s["surfaceId"]: s for s in registry["surfaces"]}
    report = {"schema": "mwrld.photo-wall-measurements/v1", "buildingId": cfg["buildingId"], "method": "two-view reconstruction",
              "scaleAssumption": "OSM length of each wall between its outer corners", "walls": {}}
    measured, capture_dirs = {}, {}
    for wall in cfg["walls"]:
        sid, osm = wall["surfaceId"], surfaces[wall["surfaceId"]]
        a, b = wall["reference"], wall["second"]
        pa_path, ga, ka = load(cfg, a["photo"], a["focal35mm"])
        pb_path, gb, kb = load(cfg, b["photo"], b["focal35mm"])
        x, pts, r, t, tv = two_view(ga, ka, gb, kb)
        planes, thr = {}, wall.get("planeThreshold", 0.012) * float(np.median(np.linalg.norm(x, axis=1)))
        for part in wall["parts"]:
            (x0, x1), (y0, y1) = part["imageX"], wall["imageY"]
            sel = (pts[:, 0] >= x0) & (pts[:, 0] < x1) & (pts[:, 1] >= y0) & (pts[:, 1] < y1)
            n, d, inl = ransac_plane(x[sel], thr)
            planes[part["name"]] = (n, d, int(inl.sum()), int(sel.sum()), float(np.std(x[sel][inl] @ n + d)))
        normals = [p[0] for p in planes.values()]
        nc = np.sum(normals, axis=0)
        nc /= np.linalg.norm(nc)
        kinv = np.linalg.inv(ka)

        def hit(name, part):
            ray = kinv @ np.array([*a["points"][name], 1.0])
            n, d = planes[part][:2]
            return ray * (-d / (n @ ray))

        jp, jt = hit("jointPlinth", wall["jointPart"]), hit("jointTop", wall["jointPart"])
        up = jt - jp
        up -= (up @ nc) * nc
        up /= np.linalg.norm(up)
        ud = np.cross(up, nc)  # u right seen from outside: up x out
        c0, cw = hit("cornerU0", wall["cornerU0Part"]), hit("cornerUW", wall["cornerUWPart"])
        if (cw - c0) @ ud < 0:
            ud = -ud
        s = osm["widthM"] / float((cw - c0) @ ud)  # metres per baseline unit
        plinth = cfg["datum"]["plinthTopV"]
        origin = c0 + ((jp - c0) @ up) * up - plinth / s * up  # u = 0 at the u0 corner, v = plinth at the joint plinth
        coords = lambda p: (float((p - origin) @ ud * s), float((p - origin) @ up * s), float((p - origin) @ nc * s))  # noqa: E731
        # offset of each part's plane along the common normal, relative to the u0 part (median of its inlier points)
        offsets = {}
        for part in wall["parts"]:
            sel_pts = x[(pts[:, 0] >= part["imageX"][0]) & (pts[:, 0] < part["imageX"][1]) & (pts[:, 1] >= wall["imageY"][0]) & (pts[:, 1] < wall["imageY"][1])]
            n, d = planes[part["name"]][:2]
            on = sel_pts[np.abs(sel_pts @ n + d) < thr]
            offsets[part["name"]] = float(np.median((on - origin) @ nc) * s)
        base = offsets[wall["cornerU0Part"]]
        offsets = {k: round(v - base, 3) for k, v in offsets.items()}
        uj = coords(jp)[0]
        eaves = {name: coords(hit(pt, wall[f"{pt}Part"]))[1] for name, pt in wall["eavePoints"].items()}
        # independent check: the pavilion face as a single-photo rectangle in the third photo, if picked
        check = None
        if "rectangleCheck" in wall:
            rc = wall["rectangleCheck"]
            _, gc, kc = load(cfg, rc["photo"], rc["focal35mm"])
            m = rectangle_aspect([rc["corners"][c] for c in ("top-left", "top-right", "bottom-right", "bottom-left")], kc)
            part_w = osm["widthM"] - uj if rc["part"] == wall["cornerUWPart"] else uj
            check = {"photo": rc["photo"], "part": rc["part"], "widthOverHeight": round(m.aspect, 4), "axesDeg": round(m.orthogonality_deg, 2),
                     "impliedPlinthToEaveM": round(part_w / m.aspect, 3), "twoViewPlinthToEaveM": round(eaves[rc["part"]] - plinth, 3)}
        rep = {"twoView": {**tv, "baselineM": round(float(np.linalg.norm(t) * s), 3)},
               "planes": {k: {"inliers": v[2], "points": v[3], "rmsM": round(v[4] * s, 3)} for k, v in planes.items()},
               "planeAngleDeg": round(float(np.degrees(np.arccos(min(1.0, abs(normals[0] @ normals[-1]))))), 2),
               "metresPerBaselineUnit": round(s, 4), "jointU": round(uj, 3), "offsetsM": offsets,
               "eaveVM": {k: round(v, 3) for k, v in eaves.items()}, "rectangleCheck": check}
        report["walls"][sid] = rep
        print(sid, json.dumps(rep, indent=1))

        # sub-surfaces + captures
        part_ranges = {wall["cornerU0Part"]: (0.0, uj), wall["cornerUWPart"]: (uj, osm["widthM"])}
        cams = {a["photo"]: (np.eye(3), np.zeros(3), ka, pa_path, a), b["photo"]: (r, t, kb, pb_path, b)}
        for name, (u0, u1) in part_ranges.items():
            sub = copy.deepcopy(osm)
            sub["surfaceId"] = f"{sid}/part/{name}"
            o = np.array(osm["frame"]["origin"]) + u0 * np.array(osm["frame"]["uAxis"]) + offsets[name] * np.array(osm["frame"]["normal"])
            sub["frame"]["origin"] = o.tolist()
            sub["widthM"], sub["heightM"] = round(u1 - u0, 4), round(eaves[name], 3)
            sub["corners"] = {"bottom-left": [0, 0], "bottom-right": [sub["widthM"], 0], "top-right": [sub["widthM"], sub["heightM"]], "top-left": [0, sub["heightM"]]}
            sub["partOf"], sub["uRangeOnWall"], sub["offsetM"] = sid, [round(u0, 3), round(u1, 3)], offsets[name]
            if "blender" in sub:  # each part gets its own facade object (the parent's name would be replaced)
                sub["blender"]["facadeObject"] = f"{sub['blender']['facadeObject']}__{name}"
            sub["measuredFromPhotos"] = {"method": "two-view", "scaleAssumption": report["scaleAssumption"], "status": "proposed (not applied to the model)"}
            measured[sub["surfaceId"]] = sub
            for photo, (rc_, tc, kc, path, meta) in cams.items():
                pts_out = []
                for uu in np.linspace(0, sub["widthM"], 7):
                    for vv in np.linspace(plinth, sub["heightM"], 4):
                        world = origin + ((u0 + uu) * ud + vv * up + offsets[name] * nc) / s
                        cam = rc_ @ world + tc
                        if cam[2] <= 0:
                            continue
                        px = kc @ cam
                        xy = px[:2] / px[2]
                        if 5 <= xy[0] < meta.get("width", 4032) - 5 and 5 <= xy[1] < meta.get("height", 3024) - 5:
                            pts_out.append((f"tv-{uu:.2f}-{vv:.2f}", xy, (uu, vv)))
                if len(pts_out) >= 4:
                    capture_dirs.setdefault(photo, {"path": path, "k": kc, "meta": meta, "alignment": {}})["alignment"][sub["surfaceId"]] = pts_out
        for extra in wall.get("extras", []):
            path, ge, ke = load(cfg, extra["photo"], extra["focal35mm"])
            entry = capture_dirs.setdefault(extra["photo"], {"path": path, "k": ke, "meta": extra, "alignment": {}})
            entry.setdefault("featureOnly", []).extend(s_ for s_ in measured if s_.startswith(sid + "/part/"))

    jobs: dict[str, list[Path]] = {}
    for photo, entry in capture_dirs.items():
        folder = out / "captures" / photo
        folder.mkdir(parents=True, exist_ok=True)
        data = entry["path"].read_bytes()
        (folder / "image.jpg").write_bytes(data)
        gray = cv2.imread(str(entry["path"]), cv2.IMREAD_GRAYSCALE | cv2.IMREAD_IGNORE_ORIENTATION)
        h, w = gray.shape
        k = entry["k"]
        gps = read_exif_gps(entry["path"]) or {}
        sids = sorted(set(entry["alignment"]) | set(entry.get("featureOnly", [])))
        doc = {
            "schema": SCHEMA_CAPTURE, "captureId": str(uuid.UUID(hashlib.sha256(data).hexdigest()[:32])), "sessionId": cfg["batchId"],
            "buildingId": cfg["buildingId"], "surfaceIds": sids, "primarySurfaceId": sids[0], "kind": "overview",
            "createdAt": entry["meta"].get("takenAt", "unknown"),
            "device": {"model": cfg.get("device", "unknown"), "app": "iPhone Camera (imported)", "importedBy": "field-worker/scripts/two_view_walls.py"},
            "image": {"file": "image.jpg", "sha256": hashlib.sha256(data).hexdigest(), "width": w, "height": h, "exifOrientation": 1,
                      "format": "jpeg", "pixelGrid": "native-sensor", "derivedFrom": f"{photo}.HEIC (sips, no rotation)"},
            "camera": {"source": "exif", "intrinsics": {"fx": k[0, 0], "fy": k[1, 1], "cx": k[0, 2], "cy": k[1, 2], "referenceWidth": w, "referenceHeight": h},
                       "distortion": None},
            "alignment": {sid_: {"method": "manual-corners", "provenance": "two-view reconstruction + assistant-picked corner/joint points; NOT human-confirmed",
                                  "points": [{"label": lab, "image": [float(px[0]), float(px[1])], "surface": [float(uv[0]), float(uv[1])]} for lab, px, uv in pts]}
                          for sid_, pts in entry["alignment"].items()},
            "annotations": [], "measurements": [],
        }
        if gps:
            doc["location"] = {"latitude": gps["latitude"], "longitude": gps["longitude"], "horizontalAccuracyM": gps.get("horizontalErrorM", 0.0),
                               "trueHeadingDeg": gps.get("imgDirectionDeg"), "source": "image EXIF GPS (iPhone camera app)"}
        (folder / "capture.json").write_text(json.dumps(doc, indent=2))
        for sid_ in sids:
            jobs.setdefault(sid_, []).append(folder)
    for sid_, dirs in jobs.items():
        res = run_surface_job(SurfaceJob(measured[sid_], dirs, out / "walls" / sid_.split("/wall/")[1].replace("/", "__"),
                                         pixels_per_meter=cfg.get("pixelsPerMeter", 60), georeference=registry["frame"]["georeference"]))
        cons = json.loads((res.out_dir / "provenance.json").read_text()).get("consistency", {}).get("pairs")
        report["walls"][measured[sid_]["partOf"]].setdefault("parts", {})[sid_.split("/part/")[1]] = {
            "widthM": measured[sid_]["widthM"], "heightM": measured[sid_]["heightM"], "offsetM": measured[sid_]["offsetM"],
            "photos": [d.name for d in dirs], "coverage": res.coverage.get("percent", res.coverage), "rejected": res.rejected, "consistency": cons,
            "out": str(res.out_dir.relative_to(out))}
        print(sid_, [d.name for d in dirs], res.coverage.get("percent"), "rejected", [r_.get("reason") for r_ in res.rejected], "consistency", cons)
    (out / "surfaces.measured.json").write_text(json.dumps({**registry, "surfaces": list(measured.values()),
                                                            "note": "photo-measured proposal; the persistent registry is unchanged"}, indent=2))
    (out / "measurements.json").write_text(json.dumps(report, indent=2))


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
