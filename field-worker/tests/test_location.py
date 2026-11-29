"""Every photo records where it was taken: capture.json + the image file's EXIF GPS, placed on campus and checked."""
import json
from pathlib import Path

import pytest

from mwrld_field.capture import load_capture, read_exif_gps
from mwrld_field.pipeline import SurfaceJob, run_surface_job
from mwrld_field.synthetic import Camera, make_facade, write_capture

ROOT = Path(__file__).resolve().parents[2]
REGISTRY = json.loads((ROOT / "data/field-surfaces/mcnutt-hall-261793901.surfaces.json").read_text())
SURFACE = next(s for s in REGISTRY["surfaces"] if s["surfaceId"].endswith("2674282718-2674282725"))
GEO = REGISTRY["frame"]["georeference"]
PLACE = {"surface": SURFACE, "georeference": GEO, "accuracyM": 4.0}


@pytest.fixture(scope="module")
def facade():
    return make_facade(SURFACE["widthM"], SURFACE["heightM"])


def front(facade):
    return Camera((facade.width_m / 2, facade.height_m / 2, 21.0), (facade.width_m / 2, facade.height_m / 2, 0))


def run(tmp_path, captures):
    run_surface_job(SurfaceJob(SURFACE, captures, tmp_path / "out", pixels_per_meter=40, georeference=GEO))
    return json.loads((tmp_path / "out" / "provenance.json").read_text())["captureLocations"]


def test_image_file_and_capture_json_both_record_the_spot(tmp_path, facade):
    c = write_capture(tmp_path / "c1", facade, front(facade), SURFACE["surfaceId"], "b", "s", seed=1, place=PLACE)
    capture = load_capture(c)  # hash and schema still valid after embedding GPS
    exif = read_exif_gps(capture.image_path)
    assert exif["longitude"] < 0 and 43.6 < exif["latitude"] < 43.8   # Hanover, west of Greenwich
    assert exif["latitude"] == pytest.approx(capture.location["latitude"], abs=1e-7)
    assert exif["longitude"] == pytest.approx(capture.location["longitude"], abs=1e-7)


def test_position_is_placed_relative_to_the_wall(tmp_path, facade):
    c = write_capture(tmp_path / "c1", facade, front(facade), SURFACE["surfaceId"], "b", "s", seed=1, place=PLACE)
    (loc,) = run(tmp_path, [c])
    assert loc["status"] == "outside-wall" and loc["exifMatchesCaptureJson"]
    u, n = loc["surfaceUN"]
    assert u == pytest.approx(facade.width_m / 2, abs=0.05) and n == pytest.approx(21.0, abs=0.05)
    assert loc["distanceToWallM"] == pytest.approx(21.0, abs=0.05)
    assert abs(loc["headingVsWallDeg"]) < 1.0   # camera faces the wall square-on
    # campus position is west of the wall (it faces west), i.e. smaller x
    assert loc["campusXY"][0] < SURFACE["frame"]["origin"][0]


def test_photo_tagged_to_the_wrong_wall_is_flagged(tmp_path, facade):
    # standing 15 m INSIDE the footprint (n < 0): impossible for a photo of this wall's outside
    cam = Camera((facade.width_m / 2, facade.height_m / 2, -15.0), (facade.width_m / 2, facade.height_m / 2, -30.0))
    write_capture(tmp_path / "ref", facade, front(facade), SURFACE["surfaceId"], "b", "s", seed=1)
    bad = write_capture(tmp_path / "bad", facade, front(facade), SURFACE["surfaceId"], "b", "s", seed=2, place={**PLACE})
    raw = json.loads((bad / "capture.json").read_text())
    from mwrld_field.synthetic import _location_for
    raw["location"] = _location_for(cam, PLACE)
    (bad / "capture.json").write_text(json.dumps(raw))
    locations = {l["captureId"]: l for l in run(tmp_path, [tmp_path / "ref", bad])}
    flagged = locations[raw["captureId"]]
    assert flagged["status"] == "behind-wall"
    assert flagged["exifMatchesCaptureJson"] is False   # file tags and capture.json disagree: also surfaced


def test_photo_without_location_is_reported_not_guessed(tmp_path, facade):
    c = write_capture(tmp_path / "c1", facade, front(facade), SURFACE["surfaceId"], "b", "s", seed=1)
    (loc,) = run(tmp_path, [c])
    assert loc["status"] == "no-location" and loc["exifGps"] is None
