# Field capture: frames, identities and file formats

The executable definitions are `field-worker/mwrld_field/geometry.py` (frames, IDs) and
`lib/field/state.ts` (states); this document explains them. Tests that pin each rule are named inline.

## Coordinate frames

| Frame | Units | Axes | Origin | Defined in |
|---|---|---|---|---|
| **G** geographic | degrees | WGS84 longitude, latitude | — | OSM |
| **C** campus / Blender | metres | x east, y north, z up | campus georeference origin (`public/models/dartmouth-campus/terrain/campus-terrain.json`); **z = 0 at the building's own base**, not terrain | `Georeference` |
| GLB / Three.js | metres | (x, z_up, −y) of C | same | existing scene code |
| **S** surface (one wall) | metres | u right along the wall **as seen from outside**, v up, n outward; u × v = n | wall's bottom-left corner seen from outside | `WallSurface` |
| **T** texture | pixels | column right, **row 0 = top of wall** | top-left texel | `surface_to_texture` |
| **I** image | pixels | the stored image's **native sensor grid**; EXIF orientation *not* applied | top-left stored pixel | `capture.py` |
| **A** AR session | metres | ARKit world (gravity-aligned, arbitrary origin/heading) | per session | iOS `ARCapture` |

- G → C is linear: `x = (lon − lon0) / longitudePerMeter`, `y = (lat − lat0) / latitudePerMeter`
  (the calibrated campus export is linear at campus scale). Tested: `test_georeference_round_trip_and_scale`.
- C ↔ S: `C = origin + u·uAxis + v·(0,0,1) + n·normal`. Tested: `test_surface_campus_round_trip`,
  `test_surface_frame_is_right_handed_and_unmirrored_from_outside` (both windings).
- S ↔ T: `col = u·ppm − 0.5`, `row = (H − v)·ppm − 0.5` (pixel centres). Tested: `test_texture_rows_run_top_down_and_round_trip`.
- I → T: one 3×3 homography per photo per surface (manual corners, feature matching, or consensus; see
  *Alignment*). It is exact only on the plane; recesses and projections show up as source disagreement and in the relief map.
- **A is not aligned to C.** Camera pose is recorded in its AR session frame with `pose.frame = "arkit-session:<uuid>"`;
  `arToBuilding` stays empty until an explicit alignment step computes it (not yet implemented). Milestone 1
  aligns photos to walls with manual corners, which needs no pose.
- Blender: the bridge writes UV (0,0) at S (0,0) and UV (1,1) at (width, height). Blender loads images
  bottom-up, so T row 0 is the top of the wall and the texture appears upright and unmirrored from outside.

## Persistent surface IDs

```
osm:way/<wayId>/wall/<firstNode>-<lastNode>     e.g. osm:way/261793901/wall/2674282718-2674282725
osm:way/<wayId>/roof/main
```

- Walls come from the **OSM footprint**. Node order is the S-frame u direction, so the ID also fixes
  which end is "left seen from outside". Consecutive edges turning less than 3° are one wall; OSM inserts
  entrance nodes on straight facades. The full `nodeChain` is kept.
- IDs do not depend on mesh vertex or triangle indices, or on Blender's `mwrld_wall_id` values (`south-01` etc.).
  Those come from bounding-box side classification plus ordering. They change when meshes are rebuilt
  and can be wrong: McNutt's west-facing 6.2 m wall is `south-02`.
- `data/field-surfaces/<buildingId>.surfaces.json` (schema `mwrld.surfaces/v1`) maps each ID to its frame,
  size, and Blender link: object name, existing `panelIds`, corner match error, `meshNormals`, and
  `mappingStatus` (`matched` / `needs-review`). Built by `scripts/blender/blender-build-surface-registry.py`
  (reads the .blend, never writes it). Building ID = the app's `Building.id` (`mcnutt-hall-261793901`).
- If OSM edits a footprint, rebuild the registry. Unchanged edges keep their IDs, and a split edge gets new IDs.
  The registry `digest` changes so stale packages can be detected.

## Capture package (`capture.json`, schema `mwrld.capture/v1`)

Written by the iOS app (`CaptureDocument`), validated by `field-worker/mwrld_field/capture.py`.

| Field | Content |
|---|---|
| `captureId` | client UUID: **idempotency key** for uploads |
| `sessionId`, `buildingId`, `surfaceIds[]`, `primarySurfaceId` | one photo may cover several surfaces |
| `kind` | `overview` · `detail` · `focus-sweep` (reserved; the FocusDepth sweep is not ported) |
| `image` | `file`, `sha256`, `width`/`height` (**stored** pixels), `exifOrientation` 1–8, `pixelGrid: native-sensor` |
| `camera` | `source` (`arkit` / `avfoundation-lidar`), `intrinsics` {fx, fy, cx, cy, referenceWidth/Height}, `distortion` (Apple LUTs, base64 float32) or null, exposure, ISO, focal length, f-number, raw EXIF strings |
| `pose` | AR session frame, 4×4 camera→world row-major, tracking state/reason, timestamp (AR captures only) |
| `location` | where the photo was taken: WGS84 `latitude`/`longitude`, `horizontalAccuracyM`, MSL and ellipsoidal altitude with `verticalAccuracyM`, fix time and age, true/magnetic heading with accuracy, `precise` (iOS precise-location permission). Sampled at the shutter; omitted if there is no fix newer than 30 s. **Also written into the image file's EXIF GPS tags** (lat/lon, HPositioningError, altitude, UTC date/time, ImgDirection), so the file alone says where it was taken |
| `depth` | `file` (float32 LE metres), `confidenceFile` (uint8 0/1/2, ARKit), size, source, timestamp |
| `alignment[surfaceId]` | `points[]`: `{label, image:[x,y] (native px), surface:[u,v] (S metres)}`. 4+ points; corners or landmarks |
| `annotations[]` | `{id, surfaceId, kind, label, polygon (native px)}`; kinds: obstruction, window, door, trim, recess, projection, note |
| `measurements[]` | `{id, surfaceId, valueM, uncertaintyM, endpoints (native px), method}`; independent tape/laser dimensions |

Originals are never modified. The server verifies size (and SHA-256 where the store can). The worker
re-verifies SHA-256 on download and again in validation.

## Processing outputs (per surface job)

| File | Meaning |
|---|---|
| `texture.png` | RGBA in T. Alpha 255 = usable, 96 = photographed but below quality gates, 0 = not observed |
| `coverage.png` | label per texel: 0 missing, 1 obstructed-only, 2 photographed, 3 usable, 4 reviewed |
| `coverage.json` | percentages + definitions + gates (below) |
| `source-index.png` | winning source per texel (255 = none); indices refer to `provenance.json → sources` |
| `alignment-sigma-mm.png` | uint16, 0.1 mm units: heuristic alignment σ of the winning source (65535 = none) |
| `disagreement.png` | weighted luma std-dev between overlapping sources (255 = fewer than 2) |
| `preview.jpg` | phone preview: magenta hatch = missing, orange hatch = obstructed-only, dimmed = below gates |
| `relief.npz`, `relief-preview.png` | 10 cm grid of LiDAR relief (offset from the wall plane, m) and sample counts |
| `surface-details.json` | architectural features with inset/extrude evidence (below) |
| `provenance.json` → `captureLocations` | per photo: GPS, campus x/y, wall-frame (u, n), distance to the wall, heading relative to the wall, EXIF-vs-capture.json agreement, and a check: `outside-wall`, `within-gps-error-of-wall`, `behind-wall` (inside the footprint: likely tagged to the wrong surface), `far-from-wall`, `no-location` |
| `provenance.json` | every source: image hash, lens correction, alignment method + homography + residuals, stats; rejected captures with reasons; tape checks; pairwise consistency; corner consensus; timings |

### Coverage definitions

Percentages are texel counts over the full surface rectangle (width × height at the job's px/m).

- **photographed**: inside at least one photo's frame and not under that photo's obstruction mask.
- **usable**: photographed by at least one photo that passes every gate. Gates: obliquity (min/max stretch of the
  projection) ≥ 0.34 (about 70° from frontal), ≥ 0.5 source px per texel, exposure weight ≥ 0.5 (no clipping),
  alignment σ ≤ 6 texels.
- **reviewed**: usable and inside a region a person approved (`POST /api/field/surfaces/review`).
- **obstructed-only**: inside a frame but masked as foreground in every view. Counted as **not observed**.
- **missing**: no photo covers it.
- **synthetic**: always 0. No fill is generated; any future AI fill must be a separate layer, labelled, and excluded.

The gates and the σ are **heuristics** for ranking and flagging. They are not calibrated accuracy.

## `surface-details.json` (schema `mwrld.facade-details/v1`): what to inset and extrude

```json
{
  "surfaceId": "osm:way/261793901/wall/2674282718-2674282725",
  "frame": "S: u right along the wall seen from outside, v up, n outward; metres from the bottom-left corner",
  "offsetConvention": "offsetM < 0 = recessed into the wall (inset); > 0 = projecting (extrude)",
  "features": [{
    "featureId": "window-001", "kind": "window", "status": "proposed",
    "boundsM": {"u0": 2.18, "v0": 1.2, "u1": 3.68, "v1": 3.6},
    "relief": {"status": "measured", "method": "lidar-plane-residual", "offsetM": -0.25, "uncertaintyM": 0.0,
               "direction": "recess", "samplesInside": 3100, "samplesAround": 4200, "medianRangeM": 3.8},
    "blender": {"operation": "inset", "depthM": 0.25, "appliesOnlyWhen": "status == reviewed"},
    "evidence": [{"captureId": "…", "annotationId": "…"}], "source": "phone-annotation"
  }],
  "reliefGrid": {"file": "relief.npz", "cellM": 0.1, "validCellFraction": 0.08, "planeFits": [...]}
}
```

- **How relief is measured:** each LiDAR frame's dominant plane is fitted by RANSAC inside the wall region.
  Every high-confidence sample within 5 m gets a signed distance from it. A feature's offset is the median
  inside its box minus the median of a 25 cm ring around it, so it's relative to the wall immediately
  around the feature. This works in each frame's own camera coordinates, so no AR-to-building alignment is needed.
- Features come from phone annotations (`source: phone-annotation`) or from connected relief regions beyond
  ±6 cm (`source: relief-segmentation`).
- `|offset| < max(3 cm, 2·uncertainty)` is reported as `flush`. Without depth, relief is `unmeasured` and the
  Blender operation is `none`. Nothing is inferred from a single photo.
- Status flow: `proposed` → `reviewed` (or `rejected`). Blender builds geometry only for `reviewed`. Proposed
  features appear as hidden wireframe boxes for inspection.
- `uncertaintyM` covers sample spread only. It excludes LiDAR bias and is not validated against tape measurements.

## States

**Capture** (phone-only first): `captured` (saved on phone) → `uploading` → server `registered` →
`uploaded` → `processing` → `processed` | `failed` → `reviewed`. A rebuild returns reviewed captures to
`reviewed` (`reviewedAt` survives).

**Job**: `queued` → `leased` (worker, lease token, 120 s, renewed by progress) → `succeeded` | `failed`.
- An expired lease is requeued. It fails after 3 attempts.
- A stale lease token cannot report progress or finish (`409`), so a restarted worker never overwrites newer work.
- **Coalescing:** at most one queued job per surface. A capture arriving mid-run sets `rerunRequested`, so
  exactly one follow-up job runs.
- Exact-duplicate bytes under a new capture ID are stored and flagged `duplicateOf`, but not reprocessed.
- The same capture ID with different bytes is rejected (`409`).

Tested in `lib/field/fs-repo.test.ts`.
