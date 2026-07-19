"""End-to-end orchestration and output validation."""

from __future__ import annotations

import csv
import os
import tempfile
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable, Sequence

import requests

from .common import optional_float
from .state_config import StateConfig, resolve_state
from .zip_centroids import CENTROID_FIELDS, build_centroid_rows
from .zip_county_crosswalk import (
    CROSSWALK_FIELDS,
    adjusted_crosswalk,
    fetch_county_names,
    fetch_hud_zip_county_rows,
    read_eligible_uszips,
)


@dataclass(frozen=True, slots=True)
class BuildSummary:
    """Counts and paths produced by a successful state build."""

    state: StateConfig
    raw_path: Path
    adjusted_path: Path
    centroid_path: Path
    raw_rows: int
    adjusted_rows: int
    centroid_rows: int
    ratio_warning_zips: tuple[str, ...]


def ratio_total_warnings(rows: Iterable[dict[str, str]]) -> list[str]:
    """Return ZIPs whose populated total-address ratios do not approximate one."""

    totals: dict[str, float] = defaultdict(float)
    populated: set[str] = set()
    for row in rows:
        raw = row.get("tot_ratio", "")
        try:
            value = optional_float(raw)
        except ValueError as exc:
            raise ValueError(
                f"Invalid tot_ratio {raw!r} for ZIP {row.get('zip', '')}."
            ) from exc
        if value is not None:
            totals[row["zip"]] += value
            populated.add(row["zip"])
        for field in ("res_ratio", "bus_ratio", "oth_ratio"):
            try:
                optional_float(row.get(field, ""))
            except ValueError as exc:
                raise ValueError(
                    f"Invalid {field} {row.get(field)!r} for ZIP {row.get('zip', '')}."
                ) from exc
    return sorted(
        zip_code for zip_code in populated
        if not 0.995 <= totals[zip_code] <= 1.005
    )


def validate_outputs(
    state: StateConfig,
    raw_rows: list[dict[str, str]],
    adjusted_rows: list[dict[str, str]],
    eligible_zips: set[str],
    centroid_rows: list[dict[str, str]],
) -> list[str]:
    """Enforce state, ZIP-set, ratio, uniqueness, and coordinate invariants."""

    for row in raw_rows:
        row_state = row.get("state", "")
        if row_state and row_state != state.abbreviation:
            raise RuntimeError(
                f"State mismatch for ZIP {row['zip']}: {row_state!r}, expected {state.abbreviation}."
            )
        geoid = row.get("county_geoid", "")
        if len(geoid) != 5 or not geoid.isdigit() or not geoid.startswith(state.fips):
            raise RuntimeError(
                f"County GEOID mismatch for ZIP {row['zip']}: {geoid!r}, "
                f"expected prefix {state.fips}."
            )
    raw_zips = {row["zip"] for row in raw_rows}
    adjusted_zips = {row["zip"] for row in adjusted_rows}
    centroid_zips = [row["zip"] for row in centroid_rows]
    if not adjusted_zips <= raw_zips:
        raise RuntimeError("Adjusted ZIPs are not a subset of raw crosswalk ZIPs.")
    if not adjusted_zips <= eligible_zips:
        raise RuntimeError("Adjusted ZIPs are not a subset of eligible uszips ZCTAs.")
    if set(centroid_zips) != adjusted_zips:
        raise RuntimeError("Centroid ZIPs do not exactly match adjusted crosswalk ZIPs.")
    if len(centroid_zips) != len(set(centroid_zips)):
        raise RuntimeError("Centroid output contains duplicate ZIP rows.")
    for row in centroid_rows:
        latitude = float(row["latitude"])
        longitude = float(row["longitude"])
        if not -90 <= latitude <= 90 or not -180 <= longitude <= 180:
            raise RuntimeError(f"Invalid final coordinates for ZIP {row['zip']}.")
    return ratio_total_warnings(raw_rows)


def _write_csv(path: Path, fields: Sequence[str], rows: Iterable[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary_name = ""
    try:
        with tempfile.NamedTemporaryFile(
            "w", newline="", encoding="utf-8", dir=path.parent,
            prefix=f".{path.name}.", suffix=".tmp", delete=False,
        ) as handle:
            temporary_name = handle.name
            writer = csv.DictWriter(handle, fieldnames=fields)
            writer.writeheader()
            writer.writerows(rows)
        Path(temporary_name).replace(path)
    finally:
        if temporary_name and Path(temporary_name).exists():
            Path(temporary_name).unlink()


def build_state_zip_geography(
    state: StateConfig | str,
    uszips_path: Path,
    output_dir: Path,
    hud_token: str | None = None,
    census_key: str | None = None,
    year: int | None = None,
    quarter: int | None = None,
    timeout: float = 120,
    session: requests.Session | None = None,
) -> BuildSummary:
    """Build raw, adjusted, and centroid CSVs for a selected state."""

    config = resolve_state(state) if isinstance(state, str) else state
    token = hud_token if hud_token is not None else os.getenv("HUD_API_TOKEN", "")
    key = census_key if census_key is not None else os.getenv("CENSUS_API_KEY", "")
    if not token:
        raise RuntimeError("Missing HUD API token. Pass --hud-token or set HUD_API_TOKEN.")
    if timeout <= 0:
        raise ValueError("HTTP timeout must be greater than zero.")
    if quarter is not None and quarter not in {1, 2, 3, 4}:
        raise ValueError("HUD quarter must be one of 1, 2, 3, or 4.")
    if year is not None and year < 2000:
        raise ValueError("HUD year must be 2000 or later.")

    owned_session = session is None
    http = session or requests.Session()
    try:
        eligible = read_eligible_uszips(Path(uszips_path), config)
        county_names = fetch_county_names(config, timeout, key, http)
        raw = fetch_hud_zip_county_rows(
            config, token, timeout, year, quarter, county_names, http
        )
        adjusted = adjusted_crosswalk(raw, set(eligible))
        centroids = build_centroid_rows(
            config, adjusted, eligible, token, timeout, year, quarter, http
        )
        ratio_warnings = validate_outputs(
            config, raw, adjusted, set(eligible), centroids
        )
    finally:
        if owned_session:
            http.close()

    output_dir = Path(output_dir)
    raw_path = output_dir / f"{config.slug}_zip_county_crosswalk.csv"
    adjusted_path = output_dir / f"{config.slug}_zip_county_crosswalk_adjusted.csv"
    centroid_path = output_dir / f"{config.slug}_zip_centroids.csv"
    _write_csv(raw_path, CROSSWALK_FIELDS, raw)
    _write_csv(adjusted_path, CROSSWALK_FIELDS, adjusted)
    _write_csv(centroid_path, CENTROID_FIELDS, centroids)

    if ratio_warnings:
        preview = ", ".join(ratio_warnings[:20])
        suffix = " ..." if len(ratio_warnings) > 20 else ""
        print(
            f"Warning: {len(ratio_warnings)} ZIP(s) have populated tot_ratio sums "
            f"outside 0.995-1.005: {preview}{suffix}"
        )
    print(f"Saved {len(raw):,} raw ZIP-county rows to {raw_path}")
    print(f"Saved {len(adjusted):,} adjusted ZIP-county rows to {adjusted_path}")
    print(f"Saved {len(centroids):,} ZIP centroid rows to {centroid_path}")
    return BuildSummary(
        state=config,
        raw_path=raw_path,
        adjusted_path=adjusted_path,
        centroid_path=centroid_path,
        raw_rows=len(raw),
        adjusted_rows=len(adjusted),
        centroid_rows=len(centroids),
        ratio_warning_zips=tuple(ratio_warnings),
    )
