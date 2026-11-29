# Photo test: South Fayerweather Hall south front, from one photo (2026-11-29)

This is the third real-photo test; see [WENTWORTH](WENTWORTH-PHOTO-TEST.md) and [SANBORN](SANBORN-PHOTO-TEST.md).
The new idea: **recover the camera pose once, then texture every footprint wall that photo sees**,
including a canted bay, from a single photo (IMG_8727).

![South front, rectified](img/south-fayerweather-south-elevation.jpg)

## Method

[`field-worker/scripts/pose_walls.py`](../../field-worker/scripts/pose_walls.py) reads its config from `data/field-photos/2026-11-campus/south-fayerweather-pose.json`.

1. **Wall directions:** vanishing points from 1,910 line segments on the facade give the wall's horizontal and vertical directions.
   The two directions come out 89.8° apart (ideal 90°).
2. **Anchors:** image points are tied to OSM footprint nodes:
   - the southwest corner at the eave, plus a second point lower on the same corner edge;
   - the southeast corner at the eave and at the plinth.

   The eave height is one shared unknown. The 27.19 m between the two corner nodes sets the scale **[assumption: OSM]**.
3. **All walls from one pose:** the pose gives a homography for every footprint wall that faces the camera.
   Each wall is then processed by the standard pipeline.

The corners were picked by the assistant on zoomed crops and are not human-confirmed.

## Results

| Quantity | From the photo | Model / OSM |
|---|---|---|
| Plinth top → eave | **15.3 m** | the model is a plain **20 m** placeholder box (`mwrld_wall_height_m` = 20) |
| South walls textured | left 10.21 m, bay SW side 1.45 m, bay front 3.88 m, right 10.33 m | OSM geometry |
| Coverage of those 4 surfaces | 100 % photographed, 95–96 % usable | |
| Bay SE side | not visible from this viewpoint (0 %, honestly missing) | |
| **Bay width at its base** | **≈ 9.8 m**, from u ≈ 8.6 m to u ≈ 18.4 m along the front | OSM 6.65 m (u 10.21 to 16.86) |

The bay finding comes from the rectified textures. The main walls are measured correctly: their windows are square
and their rows are level. But each main-wall texture contains part of the bay's angled sides, about 1.6 m on the west
and 1.5 m on the east. The junction between the bay and the main wall lies on the main plane, so its position along
the wall reads straight off the texture.

**OSM's bay is too narrow.** Its depth was not measured.

### Self-checks

- **Anchors:** residuals are 5–19 px. The southwest anchors are the weaker pair.
- **Camera position:** the recovered camera is 10.1 m from the photo's GPS, against a stated accuracy of ±4.7 m.
  That is looser than at Wentworth (2.7–7.0 m), so treat this pose as less certain.
- **Single view:** with one photo there is no overlap check between photos.

![On the model](img/south-fayerweather-on-model.jpg)

The textures were applied to a copy of the model, `.field-data/sfay-test/run1/sfay.facades.blend`. The building mesh is unchanged.

## What did not work

- **IMG_8725 (east wall)** was attempted and dropped:
  - Only the southeast corner edge is visible, and its eave corner is hidden behind the cornice's projecting return.
  - The eave point reconstructed from the eave line disagreed with the corner by 40–53 px, and the east-wall texture came out empty.
  - The attempt is kept in the config under `rejectedAttempts`.
- **IMG_8726** is a near-duplicate of IMG_8725, taken 4 s later from the same GPS spot.
- **Not attempted:**
  - IMG_8714 and IMG_8728 (west side, behind a glass pavilion and a terrace);
  - IMG_8724 (connector, still `needs-review`).
- **Blender panel mapping:** there is none. This building's model has no per-wall panel tags, so the registry marks every wall `needs-review`.
  The facade planes don't depend on that mapping.
