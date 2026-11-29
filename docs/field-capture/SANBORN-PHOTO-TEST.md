# Photo test: Sanborn House west front, a wall that is not one plane (2026-11-29)

This test follows [WENTWORTH-PHOTO-TEST.md](WENTWORTH-PHOTO-TEST.md). Sanborn's west front is a three-bay wing (north)
plus a taller pedimented pavilion (south) that **projects forward of the wing**. The OSM footprint
draws the whole front as one straight 22.24 m wall, so a single-plane rectification would smear the joint.

![West front, rectified](img/sanborn-west-elevation.jpg)

## Method

[`field-worker/scripts/two_view_walls.py`](../../field-worker/scripts/two_view_walls.py) reads its config from `data/field-photos/2026-11-campus/sanborn-walls.json`.

- **Why one photo isn't enough:** with the pavilion's forward offset unknown, one view can trade that
  offset against scale, so the solve is degenerate. `solve_parallel_planes` in `metric.py` shows this.
  It is exact on synthetic data when the geometry is constrained, and it failed on this photo for exactly that reason.
- **Two views:** IMG_8642 and IMG_8641 were taken about 0.5 m apart, with an 8.5° turn.
  - SIFT matching and the essential matrix (EXIF focal length) give 1,544 consistent matches at 0.26 px reprojection error.
  - Triangulating those matches gives 3D points, correct up to one overall scale.
- **Planes:** RANSAC fits a plane to the wing points and another to the pavilion points. The two planes come out 1.6° apart.
- **Picks:**
  - the outer corners at the eave, intersected with their own planes;
  - the joint edge, which gives the vertical and the plinth datum (v = 0.30 m).
- **Scale:** the distance between the outer corners is set to the OSM 22.24 m **[assumption]**.
- **Photos:** both photos get exact per-plane homographies. IMG_8643 joins through feature alignment.
- **Output:** the wall becomes two sub-surfaces, `…/wall/2685963787-2685963792/part/wing` and `…/part/pavilion`,
  written to the run folder as a proposal. The persistent registry is unchanged.

## Results

| Part | Width | Forward of wing | Plinth top → eave | Coverage (photographed / usable) | Photo-to-photo agreement (median) |
|---|---|---|---|---|---|
| wing | 9.11 m | 0 | 9.96 m | 99.0 % / 97.7 % | 6–17 mm |
| pavilion | 13.13 m | **0.40 m** | **12.50 m** | 100 % / 98.8 % | 9–10 mm |

- **Independent check on height:** IMG_8641 shows all four corners of the pavilion face, so the single-photo rectangle
  method applies. It gives width/height = 1.065, with the recovered axes at 89.3° (ideal 90°). With the two-view width
  that is **12.33 m** against 12.50 m from the two-view, a 1.4 % difference.
- **Projection depth:** the 0.40 m is the difference between the two fitted planes. Each plane fits to about
  5 cm RMS, and the planes are 1.6° apart, so treat it as about ±0.15 m **[measured, coarse]**.
- **Comparison with the model:** the existing model has one wall height for the whole building, 11.36 m (a LiDAR
  estimate). The photos say the wing is lower (about 10.3 m to the eave above v = 0) and the pavilion is higher
  (about 12.8 m). Neither the model nor OSM has the pavilion's projection.

![West front on the model](img/sanborn-west-on-model.jpg)

The textures went onto a copy of the model, `.field-data/sanborn-test/run1/sanborn.facades.blend`, as two
offset planes. The building mesh is unchanged.

## Limitations

- **Cornices** project well forward of the wall. In a view from below they rectify lower than they really are,
  which shows at the top of the pavilion texture. They need their own geometry, not a texture.
- **Obstruction:** the parking sign at the joint isn't masked as an obstruction, so it is painted into the wing texture.
- **Pavilion returns:** the pavilion's short side faces (0.40 m) are not surfaces yet.
- **South front:** not done.
  - IMG_8645 is a **cropped edit** (3125 × 3021). Its principal point is unknown, and its EXIF focal length still
    describes the full frame, so it can't be measured.
  - Hedges hide the plinth in IMG_8644.
  - An uncropped original of IMG_8645, or another photo of the south front from a step to the side, would allow
    the same two-view method.
- **Other walls:** the north wing, the east portico (IMG_8640, IMG_8646, single views) and the courtyard
  (IMG_8638, IMG_8639) are not processed.
- **Scale:** as at Wentworth, all metres rest on one OSM length. One tape measurement would replace that assumption.
