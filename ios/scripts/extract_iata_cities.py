#!/usr/bin/env python3
"""Extract compact IATA -> city_codes mapping from src/triptych/data/places.tsv.

Outputs ios/TriptychCore/Resources/iata_cities.tsv with two tab-separated columns:
  iata\tcity_codes
matching src/triptych/places.py:same_city(a, b) semantics exactly.
"""

from __future__ import annotations

import csv
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "src" / "triptych" / "data" / "places.tsv"
DST = ROOT / "ios" / "TriptychCore" / "Resources" / "iata_cities.tsv"


def main() -> None:
    DST.parent.mkdir(parents=True, exist_ok=True)
    rows: list[tuple[str, str]] = []
    with SRC.open(encoding="utf-8", newline="") as f:
        for row in csv.DictReader(f, delimiter="\t"):
            iata = (row.get("iata") or "").strip().upper()
            city_codes = ",".join(
                c.strip().upper()
                for c in (row.get("city_codes") or "").split(",")
                if c.strip()
            )
            if iata and city_codes:
                rows.append((iata, city_codes))
    rows.sort()
    with DST.open("w", encoding="utf-8", newline="\n") as out:
        for iata, city_codes in rows:
            out.write(f"{iata}\t{city_codes}\n")
    print(f"Wrote {len(rows)} IATA entries to {DST} ({DST.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
