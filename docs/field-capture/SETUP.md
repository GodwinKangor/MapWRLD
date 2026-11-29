# Field capture: setup

Three pieces: the **API** (the existing Next.js app, deployed on Vercel), the **iPhone app**, and the
**Mac worker** with Blender. The phone and the Mac both make outbound HTTPS requests to the API. Nothing
connects into the Mac, and Blender is never exposed to the network.

```
iPhone ──HTTPS──▶ Next.js API (Vercel) ◀──HTTPS (poll)── Mac worker ──subprocess──▶ Blender (background)
   │                    │                                    │
   └── signed PUT ─────▶ private storage (Supabase) ◀── signed GET/PUT ──┘
```

## 1. API and storage

### Production (Vercel + Supabase): implemented, **not yet run against a live project**
1. Create a Supabase project. Apply `supabase/migrations/202611260001_field_capture.sql`, which creates the
   tables, the SQL functions and the private `field-captures` bucket.
2. In Vercel project settings, set `FIELD_STORE=supabase`, `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY`.
   The service key is server-only: never prefix it with `NEXT_PUBLIC_`.
3. Deploy. The field routes live under `/api/field/*`. Surface registries in `data/field-surfaces` are traced
   into the functions (`next.config.ts`).
4. Issue tokens (each prints once; only its SHA-256 hash is stored):
   ```sh
   FIELD_STORE=supabase SUPABASE_URL=… SUPABASE_SERVICE_ROLE_KEY=… npm run field:token -- device "My iPhone"
   FIELD_STORE=supabase SUPABASE_URL=… SUPABASE_SERVICE_ROLE_KEY=… npm run field:token -- worker "Home M2"
   ```
   To revoke a token, set `revoked = true` on its row.

### Local (development and the demo): tested
```sh
export FIELD_DATA_DIR=.field-data
export FIELD_SIGNING_SECRET=$(python3 -c "import secrets;print(secrets.token_urlsafe(40))")
export FIELD_PUBLIC_URL=http://<mac-LAN-IP>:3000     # the address the phone uses for signed uploads
npm run field:token -- device "My iPhone"
npm run field:token -- worker "Home M2"
npx next dev -H 0.0.0.0 -p 3000
```
The local store refuses to start on Vercel. Its blobs and database live under `.field-data/` (git-ignored).

## 2. iPhone app (`ios/MapWRLDCapture`)

Requirements: Xcode 16 or later (built with Xcode 26.6), iOS 17 or later. ARKit is required; LiDAR is needed for depth (iPhone 15 Pro has it).

1. `open ios/MapWRLDCapture/MapWRLDCapture.xcodeproj`.
2. Target **MapWRLDCapture → Signing & Capabilities**. The team is preset to `W6DFPKVP8X` (from FocusDepth);
   change it if needed. Bundle ID: `org.mapwrld.capture`. Pick your iPhone and press Run. On the phone,
   trust the developer certificate under Settings → General → VPN & Device Management.
3. In the app's **Settings**, enter the server URL (the Vercel URL, or `http://<mac-LAN-IP>:3000`
   locally) and paste the device token. The token is stored in the Keychain on this device only, and
   nothing secret is compiled into the app.
4. Download a building (e.g. `mcnutt-hall-261793901`) while online. It then works offline.

From the command line (macOS's active developer directory points at the Command Line Tools, so set `DEVELOPER_DIR`):
```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd ios/MapWRLDCapture
xcodebuild test -scheme MapWRLDCapture -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.1'
```

## 3. Mac worker and Blender (`field-worker/`)

Checked on this Mac: M2, 16 GB RAM, macOS 26.2, Python 3.12.7 with OpenCV 4.11 / NumPy 1.26, Blender 5.2 LTS.

```sh
cd field-worker
python3 -m pip install -r requirements.txt     # opencv-python, numpy, requests, pytest
cp .env.example .env                           # fill in FIELD_API_URL, FIELD_WORKER_TOKEN, paths
python3 -m pytest -q                           # 25 tests
scripts/run-worker.sh                          # runs under caffeinate
```

- **Processing defaults (from memory):** 1 cm texels (100 px/m), capped so a texture stays under
  ~1.5 M texels per GB of RAM (24 M max). On 16 GB that's the full 100 px/m for any campus wall. One job
  runs at a time. The worker refuses to claim work below `FIELD_MIN_FREE_GB` (default 2 GB) free disk.
  This Mac was at 0.4 GB free at the start of this work.
- **Blender:** the first job opens `FIELD_BLEND_FILE` read-only. Results accumulate in `FIELD_OUT_BLEND`
  (default `~/MapWRLD-facades/…facades.blend`) next to a `facade-textures/` folder. Your source model is
  never overwritten. Open the facades file to see the textured walls (collection "MWRLD Facade Textures")
  and detail proposals.
- **Keep it running:** leave the MacBook on power with the lid **open** (closing it sleeps the Mac unless
  it's in clamshell mode with an external display), on a network that stays connected. `run-worker.sh`
  wraps the worker in `caffeinate -is`. To start at login and restart after crashes, edit and install
  `scripts/org.mapwrld.field-worker.plist` (instructions inside). If the Mac sleeps mid-job, the lease
  expires and the job is requeued automatically. Results from the stale run are discarded.

## 4. Adding another building

```sh
curl -s -A "mapwrld-surface-registry/0.1" --data-urlencode 'data=[out:json];way(<WAY>);out body;>;out skel qt;' \
  https://overpass-api.de/api/interpreter -o data/field-surfaces/osm/way-<WAY>.json
npm run field:registry -- --building-id <app-building-id> --osm data/field-surfaces/osm/way-<WAY>.json \
  --out data/field-surfaces/<app-building-id>.surfaces.json
```
Check that every wall reports `matched` with a corner error under about 0.1 m before capturing.

## Environment variables

| Where | Variable | Purpose |
|---|---|---|
| Vercel | `FIELD_STORE=supabase`, `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY` | production coordinator |
| local API | `FIELD_DATA_DIR`, `FIELD_SIGNING_SECRET` (32+ chars), `FIELD_PUBLIC_URL` | file store and signed URLs |
| worker `.env` | `FIELD_API_URL`, `FIELD_WORKER_TOKEN`, `FIELD_WORKER_DIR`, `BLENDER_PATH`, `FIELD_BLEND_FILE`, `FIELD_OUT_BLEND`, `FIELD_MIN_FREE_GB` | see `field-worker/.env.example` |
| phone | server URL + device token entered in Settings | nothing in the app binary |

Examples without secrets: `.env.example` (root) and `field-worker/.env.example`.
