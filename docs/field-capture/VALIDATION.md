# Field capture: validation results and limitations (2026-11-26)

Each claim is tagged with how it was established:
- **[tested]**: automated test or measured run on this Mac.
- **[synthetic]**: measured against ground truth on rendered facades. This shows the maths is right; it says nothing about real-facade accuracy.
- **[implemented, untested]**: code written, not yet exercised.
- **[hardware-dependent]**: needs the iPhone or real field conditions.

## What runs end to end today

The full one-wall loop ran on this M2, on localhost, with a simulated phone (`phone_sim.py`, the same API calls
as the app) and synthetic captures of McNutt's west front **[tested]**:

phone package download → session → 4 captures registered and uploaded (signed PUT) → completion verified
by size and SHA-256 → **one** coalesced job → worker claim → pipeline → Blender bridge on the real campus
`.blend` → results uploaded → phone status `processed` with signed links to the coverage preview, details
JSON, relief preview and Blender render.

| Stage (M2, localhost, 4 captures of 2016×1512 px, wall 19.26×14.98 m at 100 px/m) | First run | With corner consensus |
|---|---|---|
| upload 4 captures (~2.4 MB) | 1.4 s | — |
| claim / download + hash check | 0.08 s / 0.7 s | 0.04 s / 0.4 s |
| pipeline | 12.7 s | 25.5 s |
| Blender (open 15 MB campus file, apply, render, save) | 9.6 s | 8.9 s |
| result upload | 1.2 s | 3.4 s |
| last upload → phone sees `processed` | 27.7 s | — |

Network latency between a phone on cellular or campus Wi-Fi and a Vercel deployment is **not measured**
[hardware-dependent]. Real 12 MP photos will cost more per source than these 3 MP renders.

## Geometry and identity

- **[tested]** OSM-derived walls for McNutt map onto the Blender footprint with **0.000 m corner error** at all
  16 wall endpoints. All 8 walls are `matched` to existing panel IDs, and an OSM entrance node's collinear split is merged.
- **[tested]** Frames: right-handed S frame for both footprint windings, outward normals, round trips
  C↔S, S↔T, G↔C (`tests/test_geometry.py`, 10 tests).
- **[tested]** Orientation: a portrait capture (native landscape pixels + EXIF 6) produces an upright,
  unmirrored texture (asymmetric "F" marker test). The phone's display↔native mapping round-trips in all
  8 EXIF orientations, and portrait semantics are pinned (`PixelGridTests`).
- **[tested]** The Blender preview shows the marker top-left and reading correctly from outside.
- **Finding:** the integrated McNutt shell has **inward-facing wall normals** (recorded as
  `meshNormals: "inward"` in the registry). The facade planes the bridge adds face outward. Fixing the shell
  is a separate modelling task.
- **Finding:** Blender's side-ordered wall IDs are not reliable identities: the west-facing 6.2 m wall is `south-02`.

## Projection accuracy [synthetic]

Fiducials at known wall positions, measured in the output texture:

| Case | Error |
|---|---|
| exact corners, 100 px/m | median **0.8 mm** |
| exact corners, 50 px/m | median 2.1 mm |
| corners with 4 px hand-tap noise, one photo | median < 60 mm (test bound); about 21 mm measured with 3 px noise |
| automatic feature alignment against an exactly aligned reference | 0.9 mm |
| two hand-cornered overviews, independent taps (before consensus) | **33–50 mm** disagreement between photos |
| same, with corner consensus | **1.0–2.6 mm** disagreement; tape check error 17.4 mm → **1.2 mm** over 14.35 m |

The consensus step pools every photo's taps through feature registration. It's what makes hand-tapped
corners usable, and its per-point tap spread is reported in `provenance.json → cornerConsensus.tapSpreadMm`.
All of this is on perfect pinhole renders: no lens distortion, motion blur, lighting change, or real parallax from depth.

## Relief (inset/extrude) [synthetic]

Ray-traced LiDAR-style depth with window bays recessed 0.25 m. Annotated windows measure **−0.25 m
± 0.02 m** → `recess` / `inset`. Relief segmentation finds unannotated recesses. Without depth, features are
`unmeasured` and Blender does nothing. Real LiDAR noise, range limits (about 5 m) and grazing angles are not modelled
[hardware-dependent]. Facade-scale relief accuracy is **not validated**.

## Where each photo was taken

- **[tested]** The JPEG the app writes carries EXIF GPS (lat/lon with correct hemispheres, accuracy, UTC
  timestamp, heading), read back with ImageIO (`LocationTests`). The same data is in `capture.json`.
- **[synthetic]** The worker reads both, checks they agree, and places the camera on campus and relative to
  the wall: 21.0 m in front, square-on, recovered exactly. A photo whose GPS falls inside the footprint is
  flagged `behind-wall` (`tests/test_location.py`).
- **[hardware-dependent]** Real GPS beside buildings is typically metres off and can be much worse next to tall
  walls. Position identifies and sanity-checks the capture spot; it is **not** used for alignment. The heading
  is Core Location's device heading (top edge, portrait); whether it matches the back camera's direction
  when the phone is held upright still needs checking on the device. AVFoundation stills get GPS through a
  metadata customizer (no re-encoding), also unverified on device.

## Real photos: Wentworth Hall

See [WENTWORTH-PHOTO-TEST.md](WENTWORTH-PHOTO-TEST.md). Six ordinary iPhone photos produced textures for all
four walls, aligned by single-view metrology (`mwrld_field/metric.py`) from assistant-picked corners.
- Two-photo walls agree to about 1 cm median.
- Facades are symmetric to 2.5–7.5 cm.
- The photos measure an eave 0.66 m higher than the model, and a footprint ratio 7 % off OSM (which side is wrong needs one tape measurement).

Sanborn House's west front ([SANBORN-PHOTO-TEST.md](SANBORN-PHOTO-TEST.md)) is two planes: a wing and a pavilion
projecting 0.40 m. It was measured by two-view reconstruction because a single view is degenerate for that case.
- The three photos agree to 6–17 mm.
- The pavilion height agrees with an independent single-photo measurement to 1.4 %.

South Fayerweather ([SOUTH-FAYERWEATHER-PHOTO-TEST.md](SOUTH-FAYERWEATHER-PHOTO-TEST.md)): one photo's pose textured 4 of the
5 south-front surfaces, including a canted bay.
- Eave: 15.3 m, against the model's 20 m placeholder.
- Bay: OSM's bay is about 3 m too narrow.
- The east-wall attempt failed its self-check and was dropped.

## Coverage accounting [tested]

- Obstruction-masked areas are never counted as photographed and get zero alpha.
- Unseen areas are `missing`.
- A second viewpoint reduces obstructed-only area by more than 4×.
- `reviewed` coverage exists only inside approved regions: 49.7% after reviewing the left half in the live run.
- Percentages partition the surface (photographed + obstructed-only + missing = 100%).

## Coordinator [tested]

16 tests (`lib/field/fs-repo.test.ts`) plus the live run cover:
- Idempotent sessions; expired sessions refused until renewed.
- Retried registration returns the existing capture; same ID with new bytes → 409; identical bytes under a
  new ID → stored and flagged `duplicateOf`, not reprocessed.
- Partial uploads stay `registered`; repeated completion queues nothing.
- Coalescing (many photos → one job; a mid-run photo → exactly one follow-up run that includes it).
- Expired leases requeued; a stale worker's late finish is rejected (`lease-lost`).
- Progress renews leases; failure after 3 attempts marks captures failed.
- Retryable vs permanent failures; review survives the rebuild it triggers.
- 4 concurrent claims lease exactly one job.
- Auth: missing, fake and wrong-role tokens → 401. Tokens stored only as hashes.

Not yet exercised end to end: killing a worker mid-job against the live server (covered by unit tests on
lease expiry with a 120 s lease).

## iOS app

- **[tested]** Builds with Xcode 26.6 for the iOS 26.1 simulator with no code warnings. 7 unit tests pass
  (orientation mapping, schema compatibility with the worker and server, persistence across a simulated kill
  mid-upload). In the simulator the app downloaded McNutt's package from the local API and drew the plan:
  footprint, outward normals, persistent surfaces with their Blender panels.
- **[hardware-dependent, untested]**:
  - ARKit tracking, high-resolution frame capture and LiDAR scene depth on the iPhone 15 Pro.
  - Whether the scene depth from the live frame lines up with the high-resolution still (the pipeline assumes
    the same field of view; to be checked on device).
  - AVFoundation LiDAR photos with calibration (distortion tables).
  - **Switching between the AR and AVFoundation modes.** The app never runs both, but switching speed and
    reliability are unverified.
  - Signing to the device; corner dragging and annotation on real photos; uploads over cellular.
- The FocusDepth focus sweep is **not ported** (schema slot `focus-sweep` reserved). Its close-range focus
  calibration and monocular depth are not used for anything building-scale.

## Not implemented yet (next milestones)

- **AR→building alignment:** `arToBuilding` stays empty. Corners currently do the job.
- **Coverage guidance in the viewfinder.** Today the phone gets the server's preview with missing areas hatched.
- **Automatic obstruction detection.** Masks are manual only.
- **Roof processing.** Roof surfaces are registered but not processed.
- **Pitched roof planes and non-planar surfaces** (columns, porticos) as separate surfaces.
- **Background URLSession uploads.** Uploads resume on next launch.
- **Multi-band blending.** It's a feathered weighted blend today.
- **A review UI for features.** Today you set `status: reviewed` in the JSON or via a future endpoint.
- **Supabase path:** migration and repository are written to mirror the tested file store, but haven't run
  against a project [implemented, untested].
