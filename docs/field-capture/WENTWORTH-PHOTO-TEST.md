# Photo test: Wentworth Hall from six ordinary iPhone photos (2026-11-29)

The first real-photo run of the facade pipeline. The six photos are the `2026-11-campus` batch
(`data/field-photos/2026-11-campus/`), taken with the iPhone Camera app (iPhone 16, ultrawide).
That means no LiDAR, no AR pose, no lens calibration tables, and no corners tapped in the field app.

Tags as in [VALIDATION.md](VALIDATION.md): **[measured]** = computed from these photos with a
stated self-check; **[assumption]**; **[not validated]**.

![Rectified elevations](img/wentworth-elevations.jpg)

## What was produced

| Wall (persistent ID `osm:way/48784528/wall/…`) | Photos | Photographed | Usable | Overlap agreement |
|---|---|---|---|---|
| east `619030715-619030714` | IMG_8663 | 100 % | 99.4 % | single photo |
| north `619030714-619030713` | IMG_8664 + 8665 | 100 % | 94.8 % | median 11 mm, p90 35 mm |
| west `619030713-619030716` | IMG_8666 | 100 % | 90.2 % | single photo |
| south `619030716-619030715` | IMG_8667 + 8668 | 100 % | 93.1 % | median 10 mm, p90 27 mm |

Reviewed coverage is 0 %: nobody has approved any region yet.

- **Textures:** rectified wall textures at 60 px/m, with coverage, provenance and photo locations in the standard job outputs.
- **Blender:** all four textures were applied to a **copy** of the campus model,
  `.field-data/wentworth-test/run1/wentworth.facades.blend`. The building mesh hash is unchanged.
- **Data files:**
  - Surface registry: `data/field-surfaces/wentworth-hall-48784528.surfaces.json`. All 4 OSM walls match the Blender panels with 0.000 m corner error.
  - Picks: `data/field-photos/2026-11-campus/wentworth-walls.json`.
  - Measurements: `data/field-photos/2026-11-campus/wentworth-measurements.json`.
- **Reproduce:** `python3 field-worker/scripts/photo_walls.py data/field-photos/2026-11-campus/wentworth-walls.json OUT`.
  It needs the HEICs converted to native-grid JPEGs in `.field-data/wentworth-test/jpg/` (`sips -s format jpeg`, no rotation).

![Photo facades on the model shell](img/wentworth-facades-render.jpg)

## How the photos were aligned without tapped corners

New module `field-worker/mwrld_field/metric.py` (single-view metrology), with 7 tests on synthetic cameras in `tests/test_metric.py`.

1. **Whole wall in view (end walls).** Four wall corners give a homography up to the wall's
   unknown height. With the focal length from EXIF, the plane's axes must be perpendicular and
   equally scaled, which fixes width/height.
2. **One end of a long wall in view.** The script detects about 4,000 line segments on the wall (OpenCV LSD) and fits two vanishing points:
   - horizontal: brick courses, shutter slats, sills;
   - vertical: shutter and window edges.

   With the focal length these give the wall's orientation. The corner edge (plinth top and eave) then gives position and scale.
3. **Opposite-end photos of the same wall** are rectified independently and matched by SIFT in their overlap.
   A constant offset between them is (true length − assumed length).

The corner points were **picked by the assistant** on 1:1 zoomed crops. They are not human-confirmed.
For the long walls, the alignment points in `capture.json` are generated from the recovered plane.
Each capture's `alignment.provenance` says this.

## Measurements

The photos determine **ratios**. One reference length sets metres, and here it is the OSM width of
the end walls (17.33 m) **[assumption]**. Under the alternative assumption below, every length scales by 0.934.

| Quantity | From photos | Model / OSM | Self-checks |
|---|---|---|---|
| Plinth top → eave | **10.47 m** (east 10.49, west 10.45) | — | recovered plane axes at 89.9° / 89.7° (ideal 90°) |
| Eave above the v = 0 datum | 10.77 m | wall height 10.11 m (LiDAR estimate minus roof) | |
| Long walls | **24.63 m** (north 24.65, south 24.60) | OSM 23.00 m | opposite-end photos agree to ±2–4 cm (MAD), no scale or tilt drift (< 0.5 cm/m) |
| Long / short ratio | **1.421** | OSM 1.327 | same on both long walls |
| Roof pitch (gable rake) | ≈ 29.7° (27.4°, 29.6°) | modelling rules: height ratio 0.3 | |
| Visible plinth | 0.19–0.51 m (ground slopes) | — | |

### Independent checks

- **Symmetry:** all four facades are symmetric about their centres to within **2.5–7.5 cm** in
  the rectified textures. On the long walls each half comes from a different photo anchored at
  the opposite corner, so a wrong length or a bad corner pick would push the axis off-centre.
- **Same standing point:**
  - 8664/8665 were taken from one spot, and their independently recovered camera positions agree to 0.1 m (12.2/12.1 m along, 8.4/8.3 m out).
  - 8667/8668 agree to within 0.1 m (12.9 m along, 7.3 m out).
- **GPS:** recovered camera positions are 2.7–7.0 m from each photo's EXIF GPS (stated accuracy ±3.5–6.5 m).
- **Lens:** the plinth line is straight to 1.4 px RMS over 3,400 px, so iPhone's in-camera distortion
  correction leaves nothing measurable. Varying the focal length from 12.5 to 15 mm moves the length
  discrepancy only between 1.53 and 1.83 m, and perpendicularity is best at the EXIF value of 14 mm.

### The open question: which OSM dimension is wrong

The photos say the footprint is about 7 % longer relative to its width than OSM has it. They cannot say which side is wrong:

- **A:** the end walls are right (17.33 m). Then the long walls are 24.6 m and the eave is 10.8 m above ground.
- **B:** the long walls are right (23.00 m). Then the end walls are 16.2 m and the eave is 10.1 m.

The 2 m LiDAR nDSM (p25 10.89 m, median 11.63 m, p90 12.87 m) does not fit a 29.7° gable at any
width, so it cannot arbitrate here **[not validated]**.

**One tape or laser measurement settles it.** Any horizontal distance on the wall works, such as
the length of an end wall along the plinth or a door width. Everything else then follows from the photos.

## What this test did not do

- **Model geometry:** nothing was changed. The registry, the `.blend`, the footprint, and the wall height all stay as they were.
  The measured surfaces are written to the run folder as a proposal (`surfaces.measured.json`).
- **Window trim:** the existing modelled trim does not line up with the photographed windows (see
  `img/wentworth-facades-on-model.jpg`). Rebuilding it from the rectified elevations is the next modelling step, after review.
- **Relief:** there is no relief. With no depth data, every feature's relief is `unmeasured`, and nothing is inset or extruded.
- **Pediments:** the gable triangles and the long walls' central pediments above the eave are not part of any surface yet.
- **Other buildings:** the other 8 buildings in the batch were not processed. Sanborn's front (3 overlapping views) is the next good candidate.
