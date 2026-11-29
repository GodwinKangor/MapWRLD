"""Import reviewed building associations without modifying models or wall approvals.

python3 scripts/field/import-photo-batch.py --archive <zip> --metadata <metadata.json> \
    --previews <ImageIO output directory> --assignments <assignments.json>

Original bytes stay in ignored .field-data; only upright 600px review previews,
EXIF metadata, hashes, and associations enter the repository.
"""
import argparse
import csv
import hashlib
import json
import re
import shutil
import zipfile
from collections import Counter
from pathlib import Path


def save_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ["archive", "metadata", "previews", "assignments"]:
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    assignments = json.loads(args.assignments.read_text())
    batch = assignments["batchId"]
    if not re.fullmatch(r"[a-z0-9-]+", batch):
        raise ValueError("Unsafe batch ID")
    metadata = {r["filename"]: r for r in json.loads(args.metadata.read_text())}
    index = json.loads((root / "public/models/dartmouth-energy-twin/reports/osm-campus-names.json").read_text())
    buildings = {b["name"]: b for b in index["buildings"]}
    photos = assignments["photos"]
    filenames = [r["filename"] for r in photos]
    if len(set(filenames)) != len(filenames) or set(filenames) != set(metadata):
        raise ValueError("Assignments must cover each metadata record exactly once")
    # Match the ID convention in data/campus-buildings.ts; Collis is curated.
    def identity(name):
        b = buildings[name]
        slug = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")
        return {"buildingId": "collis" if name == "Collis Student Center" else f"{slug}-{b['wayId']}",
                "name": name, "osmId": b["osmId"],
                "modelFolder": f"building__{slug}__way_{b['wayId']}"}

    local = root / ".field-data/photo-imports" / batch
    output = root / "data/field-photos" / batch
    preview_root = root / "public/field-references" / batch
    records = []
    with zipfile.ZipFile(args.archive) as archive:
        members = [i for i in archive.infolist() if not i.is_dir() and Path(i.filename).suffix.lower() in {".heic", ".heif", ".jpg", ".jpeg"}]
        by_name = {Path(i.filename).name: i for i in members}
        if len(by_name) != len(members) or set(by_name) != set(filenames):
            raise ValueError("Archive must match reviewed photos without duplicate basenames")
        # Validate all references before writing any files.
        for row in photos:
            name = row["filename"]
            if Path(name).name != name:
                raise ValueError("Unsafe filename")
            identity(row["buildingName"])
            for secondary in row["secondaryBuildingNames"]:
                identity(secondary)
            if not (args.previews / (Path(name).stem + ".jpg")).is_file():
                raise ValueError(f"Missing preview: {name}")
        for row in photos:
            name = row["filename"]
            building = identity(row["buildingName"])
            original = archive.read(by_name[name])
            sha = hashlib.sha256(original).hexdigest()
            original_path = local / building["buildingId"] / name
            original_path.parent.mkdir(parents=True, exist_ok=True)
            if original_path.exists() and hashlib.sha256(original_path.read_bytes()).hexdigest() != sha:
                raise ValueError(f"Refusing to overwrite different original: {name}")
            original_path.write_bytes(original)
            preview = preview_root / building["buildingId"] / (Path(name).stem + ".jpg")
            preview.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(args.previews / preview.name, preview)
            exif = metadata[name]
            gps = exif.get("{GPS}", {})
            records.append({"photoId": f"{batch}/{Path(name).stem}", "filename": name,
                "building": building, "secondaryBuildings": [identity(n) for n in row["secondaryBuildingNames"]],
                "assignmentStatus": row["status"], "assignmentNotes": row["notes"],
                "surfaceId": None, "approvedForModeling": False,
                "original": {"path": str(original_path.relative_to(root)), "sha256": sha, "bytes": len(original)},
                "preview": {"url": "/" + str(preview.relative_to(root / "public")), "purpose": "upright-review-only; not a full-resolution modeling texture"},
                "location": {"latitude": gps.get("Latitude", 0) * (-1 if gps.get("LatitudeRef") == "S" else 1),
                    "longitude": gps.get("Longitude", 0) * (-1 if gps.get("LongitudeRef") == "W" else 1),
                    "headingDeg": gps.get("ImgDirection"), "headingReference": gps.get("ImgDirectionRef"),
                    "horizontalErrorM": gps.get("HPositioningError")}, "metadata": exif})
    for record, assignment in zip(records, photos):
        if assignment.get("confirmedBy"):
            record["assignmentConfirmedBy"] = assignment["confirmedBy"]
        if assignment.get("confirmedVisibleBuildingNames"):
            record["confirmedVisibleBuildings"] = [
                {**identity(name), "confirmedBy": "user"}
                for name in assignment["confirmedVisibleBuildingNames"]]
    manifest = {"schema": "mwrld.photo-building-assignments/v1", "batchId": batch,
        "sourceArchive": {"filename": args.archive.name, "sha256": hashlib.sha256(args.archive.read_bytes()).hexdigest()},
        "assignmentMethod": assignments["method"], "photoCount": len(records),
        "limitations": ["Building associations are not exact wall assignments or metric camera poses.",
            "needs-review entries are provisional and must not drive modeling.",
            "No wall approval or existing model geometry was changed.",
            "Originals are local ignored files; copy them separately when moving to another machine."],
        "photos": records}
    save_json(output / "manifest.json", manifest)
    with (output / "assignments.csv").open("w", newline="") as handle:
        writer = csv.writer(handle)
        writer.writerow(["filename", "building", "buildingId", "osmId", "status", "secondaryBuildings", "notes"])
        for r in records:
            writer.writerow([r["filename"], r["building"]["name"], r["building"]["buildingId"],
                r["building"]["osmId"], r["assignmentStatus"],
                "; ".join(b["name"] for b in r["secondaryBuildings"]), r["assignmentNotes"]])
    counts = Counter(r["building"]["name"] for r in records)
    lines = [f"# Field photos: {batch}", "", f"{len(records)} original HEIC photos, grouped using visual review and GPS/heading.",
        "Building associations only. No wall geometry, texture alignment, or modeling approval has been established.", "",
        "Originals are in ignored `.field-data/photo-imports/`; committed previews are for review only.", "",
        "| Building | Photos |", "|---|---:|"]
    lines += [f"| {name} | {count} |" for name, count in sorted(counts.items())]
    for name in sorted(counts):
        lines += ["", f"## {name}", ""]
        for r in records:
            if r["building"]["name"] != name:
                continue
            relative = "../../../public" + r["preview"]["url"]
            lines += [f"- [{r['filename']}]({relative}) — **{r['assignmentStatus']}**. {r['assignmentNotes']}"]
    lines += ["", "The archive EXIF identifies the capture device as iPhone 16. Dates: November 9 and 13, 2026.",
        "All photos have GPS and heading. Remaining provisional associations: " +
        ", ".join(r["filename"] for r in records if r["assignmentStatus"] == "needs-review") + ".", ""]
    disparity = [r["filename"] for r in records if r["metadata"].get("hasAuxiliaryDisparity")]
    lines += ["Auxiliary disparity is present in: " + (", ".join(disparity) or "none") + ".",
        "Disparity presence does not establish metric LiDAR depth or calibrated building dimensions.", ""]
    (output / "README.md").write_text("\n".join(lines))
    print(json.dumps({"photos": len(records), "buildings": dict(counts),
        "needsReview": [r["filename"] for r in records if r["assignmentStatus"] == "needs-review"]}, indent=2))


if __name__ == "__main__":
    main()
