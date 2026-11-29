# MapWRLD field capture

Photograph a building's walls on the iPhone, process them on the home Mac into aligned facade textures with
coverage, provenance and inset/extrude evidence, and apply them to the Blender model. Progress and previews go back to the phone.

| Read | For |
|---|---|
| [SPEC.md](SPEC.md) | frames, persistent surface IDs, capture/result formats, coverage definitions, `surface-details.json` |
| [SETUP.md](SETUP.md) | API (Vercel + Supabase or local), iPhone build and signing, Mac worker and Blender, env vars |
| [DEMO.md](DEMO.md) | reproducible one-wall run without a phone |
| [VALIDATION.md](VALIDATION.md) | what is tested, synthetic, untested, or hardware-dependent; measured numbers |

Code map:
- `ios/MapWRLDCapture/`: SwiftUI app (ARKit and AVFoundation capture, offline queue)
- `app/api/field/*`, `lib/field/*`: coordinator API, state rules, stores
- `supabase/migrations/202611260001_field_capture.sql`: production tables and functions
- `field-worker/mwrld_field/`: pipeline (`capture`, `undistort`, `rectify`, `compose`, `relief`, `pipeline`), `worker`, `phone_sim`, `synthetic`
- `scripts/blender/blender-build-surface-registry.py`, `blender-apply-facade-texture.py`: Blender bridge
- `data/field-surfaces/`: surface registries (persistent IDs ↔ OSM ↔ Blender)

`npm run field:test` runs the coordinator and pipeline tests. iOS tests: see SETUP.md.
