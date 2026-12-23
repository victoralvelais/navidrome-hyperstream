"""Rebuild the bundled Bandcamp extension and its pinned catalog entry."""

import argparse
import hashlib
import io
import json
from pathlib import Path
from zipfile import ZIP_STORED, ZipFile, ZipInfo


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify the archive and catalog without writing")
    args = parser.parse_args()
    host = Path(__file__).resolve().parents[1] / "apps/client/packages/external_host"
    source = host / "extensions/bandcamp"
    assets = host / "assets"
    manifest = json.loads((source / "manifest.json").read_text(encoding="utf-8"))
    archive = assets / "bandcamp.sflx"
    buffer = io.BytesIO()
    with ZipFile(buffer, "w", compression=ZIP_STORED) as package:
        for name in ("manifest.json", "index.js"):
            # Fixed timestamp, permissions and line endings give identical packages
            # from Windows, macOS and Linux checkouts.
            entry = ZipInfo(name, (1980, 1, 1, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            package.writestr(entry, (source / name).read_text(encoding="utf-8"))

    catalog_file = assets / "catalog.json"
    catalog = json.loads(catalog_file.read_text(encoding="utf-8"))
    archive_bytes = buffer.getvalue()
    entry = {
        "id": manifest["name"],
        "display_name": manifest["displayName"],
        "version": manifest["version"],
        "download_url": "asset:packages/external_host/assets/bandcamp.sflx",
        "sha256": hashlib.sha256(archive_bytes).hexdigest(),
        "audio": True,
    }
    if args.check:
        if not archive.is_file() or archive.read_bytes() != archive_bytes or entry not in catalog:
            raise SystemExit("Bandcamp package or catalog is out of date. Run tools/package_bandcamp.py.")
        return
    archive.write_bytes(archive_bytes)
    for index, existing in enumerate(catalog):
        if existing["id"] == entry["id"]:
            catalog[index] = entry
            break
    else:
        catalog.append(entry)
    catalog_file.write_text(json.dumps(catalog, indent=2) + "\n", encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()
