"""Retrieve and transform state ZIP-to-county crosswalk data."""

from __future__ import annotations

import csv
import re
from pathlib import Path
from typing import Iterable

import requests

from .common import normalize_zip, parse_json_response, response_preview
from .state_config import StateConfig

HUD_BASE_URL = "https://www.huduser.gov/hudapi/public/usps"
CENSUS_COUNTY_URL = "https://api.census.gov/data/2020/dec/pl"
TIGER_COUNTY_URL = (
    "https://tigerweb.geo.census.gov/arcgis/rest/services/"
    "TIGERweb/State_County/MapServer/1/query"
)

CROSSWALK_FIELDS = (
    "zip", "geoid", "res_ratio", "bus_ratio", "oth_ratio", "tot_ratio",
    "city", "state", "year", "quarter", "crosswalk_type", "input",
    "county_geoid", "county_name",
)
USZIPS_REQUIRED_FIELDS = {
    "zip", "state_id", "zcta", "population", "density", "lat", "lng"
}


class GeographyMismatchError(RuntimeError):
    """Raised when an API returns geography outside the requested state."""


def normalize_county_name(name: object, state: StateConfig) -> str:
    """Remove only a Census name's trailing state portion."""

    text = str(name or "").strip()
    suffix = f", {state.name}"
    return text[: -len(suffix)].strip() if text.endswith(suffix) else text


def _ensure_county_geoid(geoid: object, state: StateConfig) -> str:
    text = str(geoid or "").strip()
    if not re.fullmatch(r"\d{5}", text):
        raise RuntimeError(f"Invalid county GEOID returned for {state.name}: {text!r}")
    if not text.startswith(state.fips):
        raise GeographyMismatchError(
            f"County GEOID {text} does not belong to {state.name} "
            f"(expected FIPS prefix {state.fips})."
        )
    return text


def fetch_county_names_from_tiger(
    state: StateConfig,
    timeout: float,
    session: requests.Session,
) -> dict[str, str]:
    """Load official county-equivalent names from TIGERweb."""

    params = {"where": f"STATE='{state.fips}'", "outFields": "GEOID,NAME", "f": "json"}
    try:
        response = session.get(TIGER_COUNTY_URL, params=params, timeout=timeout)
    except requests.RequestException as exc:
        raise RuntimeError(f"TIGERweb county lookup failed for {state.name}: {exc}") from exc
    if response.status_code != 200:
        raise RuntimeError(
            f"TIGERweb county lookup failed for {state.name} "
            f"(status {response.status_code}). Response preview: {response_preview(response)!r}"
        )
    payload = parse_json_response(response, "TIGERweb county API")
    features = payload.get("features") if isinstance(payload, dict) else None
    if not isinstance(features, list):
        raise RuntimeError("Unexpected TIGERweb county response shape: missing features list.")
    county_names: dict[str, str] = {}
    for feature in features:
        attrs = feature.get("attributes") if isinstance(feature, dict) else None
        if not isinstance(attrs, dict):
            continue
        geoid = _ensure_county_geoid(attrs.get("GEOID"), state)
        name = normalize_county_name(attrs.get("NAME"), state)
        if name:
            county_names[geoid] = name
    if not county_names:
        raise RuntimeError(f"TIGERweb returned no county names for {state.name}.")
    return county_names


def fetch_county_names(
    state: StateConfig,
    timeout: float,
    census_key: str,
    session: requests.Session,
) -> dict[str, str]:
    """Load Census county names, falling back to TIGERweb when necessary."""

    params = {"get": "NAME", "for": "county:*", "in": f"state:{state.fips}"}
    if census_key:
        params["key"] = census_key
    census_problem = ""
    try:
        response = session.get(CENSUS_COUNTY_URL, params=params, timeout=timeout)
        if response.status_code == 200:
            payload = parse_json_response(response, "Census county API")
            if not isinstance(payload, list) or len(payload) < 2:
                raise RuntimeError("Unexpected Census county response shape.")
            county_names: dict[str, str] = {}
            for row in payload[1:]:
                if not isinstance(row, list) or len(row) < 3:
                    continue
                name, state_fips, county_fips = map(str, row[:3])
                if state_fips != state.fips:
                    raise GeographyMismatchError(
                        f"Census returned state FIPS {state_fips} while requesting "
                        f"{state.name} ({state.fips})."
                    )
                geoid = _ensure_county_geoid(state_fips + county_fips, state)
                county_names[geoid] = normalize_county_name(name, state)
            if county_names:
                return county_names
            census_problem = "Census returned no county rows"
        else:
            census_problem = f"Census status {response.status_code}"
    except GeographyMismatchError:
        raise
    except (requests.RequestException, RuntimeError, ValueError) as exc:
        census_problem = str(exc)

    print(
        f"Warning: Census county lookup failed for {state.name} ({census_problem}); "
        "falling back to TIGERweb."
    )
    try:
        return fetch_county_names_from_tiger(state, timeout, session)
    except RuntimeError as exc:
        raise RuntimeError(
            f"Both county-name services failed for {state.name}. "
            f"Census: {census_problem}. TIGERweb: {exc}"
        ) from exc


def _hud_blocks(payload: object, context: str) -> list[dict]:
    if not isinstance(payload, dict):
        raise RuntimeError(f"Unexpected HUD {context} response: top level is not an object.")
    data = payload.get("data")
    if isinstance(data, dict):
        return [data]
    if isinstance(data, list):
        return [block for block in data if isinstance(block, dict)]
    raise RuntimeError(
        f"Unexpected HUD {context} response: data is {type(data).__name__}."
    )


def fetch_hud_zip_county_rows(
    state: StateConfig,
    token: str,
    timeout: float,
    year: int | None,
    quarter: int | None,
    county_names: dict[str, str],
    session: requests.Session,
) -> list[dict[str, str]]:
    """Request HUD type-2 relationships for one state."""

    params: dict[str, object] = {"type": 2, "query": state.abbreviation}
    if year is not None:
        params["year"] = year
    if quarter is not None:
        params["quarter"] = quarter
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/json"}
    try:
        response = session.get(HUD_BASE_URL, params=params, headers=headers, timeout=timeout)
    except requests.RequestException as exc:
        raise RuntimeError(f"HUD ZIP-county request failed for {state.name}: {exc}") from exc
    if response.status_code != 200:
        raise RuntimeError(
            f"HUD ZIP-county request failed for {state.name} "
            f"(status {response.status_code}). Response preview: {response_preview(response)!r}"
        )
    blocks = _hud_blocks(parse_json_response(response, "HUD ZIP-county API"), "ZIP-county")
    rows: list[dict[str, str]] = []
    for block in blocks:
        results = block.get("results", [])
        if not isinstance(results, list):
            raise RuntimeError("Unexpected HUD ZIP-county response: results is not a list.")
        for result in results:
            if not isinstance(result, dict):
                continue
            zip_code = normalize_zip(result.get("zip"))
            if not zip_code:
                raise RuntimeError(f"HUD returned an invalid ZIP: {result.get('zip')!r}")
            raw_geoid = str(result.get("county") or result.get("geoid") or "").strip()
            match = re.search(r"\d{5}", raw_geoid)
            county_geoid = _ensure_county_geoid(match.group(0) if match else "", state)
            row_state = str(result.get("state") or "").strip().upper()
            if row_state and row_state != state.abbreviation:
                raise RuntimeError(
                    f"HUD returned state {row_state!r} while requesting {state.abbreviation}."
                )
            if county_geoid not in county_names:
                raise RuntimeError(f"No county name found for GEOID {county_geoid}.")
            rows.append({
                "zip": zip_code,
                "geoid": str(result.get("geoid") or county_geoid).strip(),
                "res_ratio": str(result.get("res_ratio") or "").strip(),
                "bus_ratio": str(result.get("bus_ratio") or "").strip(),
                "oth_ratio": str(result.get("oth_ratio") or "").strip(),
                "tot_ratio": str(result.get("tot_ratio") or "").strip(),
                "city": str(result.get("city") or "").strip(),
                "state": row_state,
                "year": str(block.get("year") or "").strip(),
                "quarter": str(block.get("quarter") or "").strip(),
                "crosswalk_type": str(block.get("crosswalk_type") or "zip-county").strip(),
                "input": str(block.get("input") or block.get("query") or state.abbreviation).strip(),
                "county_geoid": county_geoid,
                "county_name": county_names[county_geoid],
            })
    if not rows:
        raise RuntimeError(f"HUD returned an empty ZIP-county crosswalk for {state.name}.")
    unique = {tuple(row[field] for field in CROSSWALK_FIELDS): row for row in rows}
    return sorted(unique.values(), key=lambda row: (row["zip"], row["county_geoid"], row["city"]))


def read_eligible_uszips(path: Path, state: StateConfig) -> dict[str, dict[str, object]]:
    """Read valid ZCTA rows with population and density for one state."""

    if not path.is_file():
        raise FileNotFoundError(f"Missing uszips input file: {path}")
    eligible: dict[str, dict[str, object]] = {}
    with path.open("r", newline="", encoding="utf-8-sig") as handle:
        reader = csv.DictReader(handle)
        missing = sorted(USZIPS_REQUIRED_FIELDS - set(reader.fieldnames or ()))
        if missing:
            raise ValueError(f"Missing required columns in {path}: {', '.join(missing)}")
        for row in reader:
            if str(row.get("state_id") or "").strip().upper() != state.abbreviation:
                continue
            zip_code = normalize_zip(row.get("zip"))
            if not zip_code or str(row.get("zcta") or "").strip().casefold() not in {"true", "1", "yes", "y"}:
                continue
            population = str(row.get("population") or "").strip()
            density = str(row.get("density") or "").strip()
            if not population or not density:
                continue
            try:
                float(population)
                float(density)
                latitude = float(row["lat"]) if str(row.get("lat") or "").strip() else None
                longitude = float(row["lng"]) if str(row.get("lng") or "").strip() else None
            except ValueError as exc:
                raise ValueError(f"Invalid numeric uszips value for ZIP {zip_code}.") from exc
            if (latitude is None) != (longitude is None):
                latitude = longitude = None
            if latitude is not None and not (-90 <= latitude <= 90 and -180 <= longitude <= 180):
                raise ValueError(f"Out-of-range uszips coordinates for ZIP {zip_code}.")
            eligible[zip_code] = {
                "latitude": latitude, "longitude": longitude,
                "population": population, "density": density,
            }
    if not eligible:
        raise RuntimeError(f"No eligible ZCTAs found in {path} for {state.name}.")
    return eligible


def adjusted_crosswalk(
    raw_rows: Iterable[dict[str, str]], eligible_zips: set[str]
) -> list[dict[str, str]]:
    """Retain every raw relationship belonging to an eligible ZCTA."""

    rows = [row for row in raw_rows if row["zip"] in eligible_zips]
    if not rows:
        raise RuntimeError("The adjusted ZIP-county crosswalk is empty.")
    return rows
