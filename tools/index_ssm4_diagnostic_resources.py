"""Verify the inventory of DTM, DTC and StatusInfo resources against the local installation."""
import argparse
import csv
import hashlib
import io
from pathlib import Path
import re
import sys


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
REGIONS = ("AP", "CSA", "EU", "JP", "ME", "NA")
KINDS = ("DTM", "DTC", "StatusInfo")
ENTRY = re.compile(r"([0-9a-f]{64})  SUBARU/(AP|CSA|EU|JP|ME|NA)/DB/([0-9]+)_(DTM|DTC|StatusInfo)\.xml")


def inventory(installation, report):
    manifest = {}
    for line in installation.with_suffix(".sha256").read_text(encoding="utf-8").splitlines():
        match = ENTRY.fullmatch(line)
        if match:
            digest, region, family, kind = match.groups()
            manifest[region, int(family), kind] = digest
    if not manifest:
        raise ValueError("No diagnostic resources found in the installation manifest")
    with (report / "modules.csv").open(encoding="utf-8", newline="") as source:
        modules = {int(row["family"]): row for row in csv.DictReader(source)}
    families = set(modules) | {family for _, family, _ in manifest}
    for region in REGIONS:
        region_db = installation / "SUBARU" / region / "DB"
        expected = {f"{family}_{kind}.xml" for reg, family, kind in manifest if reg == region}
        observed = {p.name for p in region_db.iterdir()
                    if p.is_file() and re.fullmatch(r"[0-9]+_(DTM|DTC|StatusInfo)\.xml", p.name)}
        if observed != expected:
            raise ValueError(f"Diagnostic resource names differ from the manifest in {region_db}")
    for family in sorted(families):
        module = modules.get(family, {})
        for kind in KINDS:
            copies = {}
            name = f"{family}_{kind}.xml"
            for region in REGIONS:
                path = installation / "SUBARU" / region / "DB" / name
                digest = manifest.get((region, family, kind))
                if path.is_file() != (digest is not None):
                    raise ValueError(f"Manifest and installation disagree for {path}")
                if digest is not None:
                    data = path.read_bytes()
                    if hashlib.sha256(data).hexdigest() != digest:
                        raise ValueError(f"SHA-256 mismatch for {path}")
                    copies[region] = data
            present = "NA" in copies
            na = copies.get("NA")
            yield {
                "family": family, "in_saved_project": int(family in modules),
                "system": module.get("system", ""), "ssmid": module.get("ssmid", ""),
                "resource": kind, "na_path_from_install_root": f"SUBARU/NA/DB/{name}",
                "na_present": int(present), "na_bytes": len(na) if present else "",
                "na_sha256": manifest.get(("NA", family, kind), ""),
                "regions_present": " ".join(copies),
                "regions_identical_to_na": " ".join(r for r, data in copies.items() if present and data == na),
                "regions_different_from_na": " ".join(r for r, data in copies.items() if present and data != na),
                "distinct_contents_across_regions": len(set(copies.values())),
            }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--install", type=Path, required=True, help="Your local installation root, beside its .sha256 manifest")
    parser.add_argument("--report-dir", type=Path, required=True, help="Directory containing modules.csv and the optional comparison index")
    parser.add_argument("--check", action="store_true", help="compare the regenerated CSV with the checked-in index")
    args = parser.parse_args()
    try:
        rows = list(inventory(args.install, args.report_dir))
        output = io.StringIO(newline="")
        writer = csv.DictWriter(output, rows[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
        content = output.getvalue()
        if args.check:
            if (args.report_dir / "ordinary-resources.csv").read_bytes() != content.encode("utf-8"):
                raise ValueError("Diagnostic resource index differs")
            print(f"Verified {len(rows)} family/resource rows")
        else:
            sys.stdout.write(content)
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()
