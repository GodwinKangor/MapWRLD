# Reproducible one-wall demo (no phone needed)

McNutt Hall, west front: `osm:way/261793901/wall/2674282718-2674282725` (19.26 m × 14.98 m, Blender
panel `west-01`, reference photo `references/walls/wall-01.jpg`). The captures are **synthetic**: a
known facade rendered through a pinhole camera. They exercise the whole loop with ground truth, and real
phone captures replace them one for one.

```sh
# 1. API with a local store
export FIELD_DATA_DIR=/tmp/mwrld-demo/store FIELD_SIGNING_SECRET=$(python3 -c "import secrets;print(secrets.token_urlsafe(40))")
export FIELD_PUBLIC_URL=http://localhost:3124
npm run field:token -- device "demo phone"     # note the token
npm run field:token -- worker "demo worker"    # note the token
npx next dev -p 3124 &

# 2. Four captures: overview with corners + tape measurement, oblique detail (no corners),
#    close LiDAR detail with two windows annotated, overview partly behind a 'tree'
python3 field-worker/demo/make_demo_captures.py /tmp/mwrld-demo/captures

# 3. "Phone": download the package, open a session, upload, then poll for the result
cd field-worker
python3 -m mwrld_field.phone_sim --api http://localhost:3124 --token <device token> \
  --building mcnutt-hall-261793901 --captures /tmp/mwrld-demo/captures/0* --wait --save-preview /tmp/mwrld-demo/preview.jpg &

# 4. Mac worker: one job, including Blender
cat > /tmp/mwrld-demo/worker.env <<EOF
FIELD_API_URL=http://localhost:3124
FIELD_WORKER_TOKEN=<worker token>
FIELD_WORKER_DIR=/tmp/mwrld-demo/worker
BLENDER_PATH=/Applications/Blender.app/Contents/MacOS/Blender
FIELD_BLEND_FILE=$PWD/../public/models/dartmouth-energy-twin/dartmouth-energy-twin.blend
FIELD_OUT_BLEND=/tmp/mwrld-demo/blend/dartmouth-energy-twin.facades.blend
EOF
python3 -m mwrld_field.worker --once --env /tmp/mwrld-demo/worker.env
```

Expected:
- The phone's status moves `uploaded → processing → processed`. Four uploads coalesce into one job.
- Coverage shows 100% photographed and about 99.8% usable.
- `surface-details.json` lists `window-001` and `window-002` at about −0.25 m (`inset`), plus relief-segmentation recesses.
- Open `/tmp/mwrld-demo/blend/dartmouth-energy-twin.facades.blend` in Blender: collection "MWRLD Facade
  Textures" contains `mwrld_facade__way_261793901_wall_2674282718-2674282725`, with metadata in its custom properties.

Review half the wall, which triggers a rebuild:
```sh
curl -X POST -H "Authorization: Bearer <device token>" -H "Content-Type: application/json" \
  -d '{"buildingId":"mcnutt-hall-261793901","surfaceId":"osm:way/261793901/wall/2674282718-2674282725","regions":[{"polygon":[[0,0],[9.6,0],[9.6,14.98],[0,14.98]]}]}' \
  http://localhost:3124/api/field/surfaces/review
python3 -m mwrld_field.worker --once --env /tmp/mwrld-demo/worker.env    # reviewed ≈ 50 %
```

With the real phone, use the same steps, but replace step 2–3 with the app (server URL `http://<mac-LAN-IP>:3124`,
start Next with `-H 0.0.0.0`, set `FIELD_PUBLIC_URL` to the LAN address).
