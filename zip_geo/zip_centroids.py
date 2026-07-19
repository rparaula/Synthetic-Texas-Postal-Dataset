"""Representative ZIP metadata and coordinate fallback generation."""

from __future__ import annotations

from collections import defaultdict

import requests

from .common import normalize_zip, optional_float, parse_json_response, response_preview, validate_coordinates
from .state_config import StateConfig
from .zip_county_crosswalk import HUD_BASE_URL, _hud_blocks

TRACT_CENTROID_URL = (
    "https://tigerweb.geo.census.gov/arcgis/rest/services/"
    "Census2020/Tracts_Blocks/MapServer/0/query"
)
COUNTY_CENTROID_URL = (
    "https://tigerweb.geo.census.gov/arcgis/rest/services/"
    "TIGERweb/State_County/MapServer/1/query"
)

CENTROID_FIELDS = (
    "zip", "latitude", "longitude", "city", "state", "county_geoid",
    "county_name", "population", "density", "centroid_source",
)


def _ratio(row: dict[str, str], field: str) -> float:
    try:
        value = optional_float(row.get(field))
    except ValueError as exc:
        raise ValueError(
            f"Invalid {field} {row.get(field)!r} for ZIP {row.get('zip', '')}."
        ) from exc
    return value if value is not None else 0.0


def choose_representative_rows(rows: list[dict[str, str]]) -> dict[str, dict[str, str]]:
    """Choose each ZIP's highest-ratio county row with deterministic ties."""

    by_zip: dict[str, list[dict[str, str]]] = defaultdict(list)
    for row in rows:
        by_zip[row["zip"]].append(row)
    representatives: dict[str, dict[str, str]] = {}
    for zip_code, zip_rows in by_zip.items():
        representatives[zip_code] = min(
            zip_rows,
            key=lambda row: (
                -_ratio(row, "tot_ratio"), row["county_geoid"],
                row["county_name"], row["city"],
            ),
        )
    return representatives


def fetch_hud_zip_tract_rows(
    state: StateConfig,
    target_zips: set[str],
    token: str,
    timeout: float,
    year: int | None,
    quarter: int | None,
    session: requests.Session,
) -> dict[str, list[dict]]:
    """Request HUD type-1 rows once for a selected state and target ZIP set."""

    if not target_zips:
        return {}
    params: dict[str, object] = {"type": 1, "query": state.abbreviation}
    if year is not None:
        params["year"] = year
    if quarter is not None:
        params["quarter"] = quarter
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/json"}
    try:
        response = session.get(HUD_BASE_URL, params=params, headers=headers, timeout=timeout)
    except requests.RequestException as exc:
        raise RuntimeError(f"HUD ZIP-tract request failed for {state.name}: {exc}") from exc
    if response.status_code != 200:
        raise RuntimeError(
            f"HUD ZIP-tract request failed for {state.name} "
            f"(status {response.status_code}). Response preview: {response_preview(response)!r}"
        )
    blocks = _hud_blocks(parse_json_response(response, "HUD ZIP-tract API"), "ZIP-tract")
    by_zip: dict[str, list[dict]] = defaultdict(list)
    for block in blocks:
        results = block.get("results", [])
        if not isinstance(results, list):
            raise RuntimeError("Unexpected HUD ZIP-tract response: results is not a list.")
        for result in results:
            if not isinstance(result, dict):
                continue
            zip_code = normalize_zip(result.get("zip"))
            if zip_code in target_zips:
                tract_geoid = str(result.get("geoid") or "").strip()
                if len(tract_geoid) != 11 or not tract_geoid.isdigit():
                    continue
                if not tract_geoid.startswith(state.fips):
                    raise RuntimeError(
                        f"Tract GEOID {tract_geoid} does not belong to {state.name}."
                    )
                by_zip[zip_code].append(result)
    return dict(by_zip)


def fetch_tract_centroid(
    tract_geoid: str,
    timeout: float,
    session: requests.Session,
    cache: dict[str, tuple[float, float]],
) -> tuple[float, float]:
    """Fetch and cache a Census tract centroid."""

    if tract_geoid in cache:
        return cache[tract_geoid]
    params = {
        "where": f"GEOID='{tract_geoid}'",
        "outFields": "GEOID,CENTLAT,CENTLON",
        "f": "json",
    }
    try:
        response = session.get(TRACT_CENTROID_URL, params=params, timeout=timeout)
    except requests.RequestException as exc:
        raise RuntimeError(f"Tract centroid request failed for {tract_geoid}: {exc}") from exc
    if response.status_code != 200:
        raise RuntimeError(f"Tract centroid request failed for {tract_geoid} (status {response.status_code}).")
    payload = parse_json_response(response, f"tract centroid API ({tract_geoid})")
    features = payload.get("features") if isinstance(payload, dict) else None
    if not features:
        raise RuntimeError(f"No tract centroid found for GEOID {tract_geoid}.")
    attrs = features[0].get("attributes", {})
    try:
        latitude = float(str(attrs.get("CENTLAT", "")).replace("+", ""))
        longitude = float(str(attrs.get("CENTLON", "")).replace("+", ""))
    except ValueError as exc:
        raise RuntimeError(f"Invalid tract centroid for GEOID {tract_geoid}.") from exc
    validate_coordinates(latitude, longitude, f"tract {tract_geoid}")
    cache[tract_geoid] = (latitude, longitude)
    return cache[tract_geoid]


def weighted_zip_centroid(
    zip_code: str,
    rows: list[dict],
    timeout: float,
    session: requests.Session,
    tract_cache: dict[str, tuple[float, float]],
) -> tuple[float, float]:
    """Calculate a ratio-weighted ZIP centroid from HUD tract relationships."""

    if not rows:
        raise RuntimeError(f"No HUD ZIP-tract rows found for ZIP {zip_code}.")
    try:
        total_weights = [optional_float(row.get("tot_ratio")) or 0.0 for row in rows]
        residential_weights = [optional_float(row.get("res_ratio")) or 0.0 for row in rows]
    except ValueError as exc:
        raise RuntimeError(f"Invalid HUD ZIP-tract ratio for ZIP {zip_code}.") from exc
    if sum(total_weights) > 0:
        weights = total_weights
    elif sum(residential_weights) > 0:
        weights = residential_weights
    else:
        weights = [1.0] * len(rows)
    weighted_latitude = weighted_longitude = weight_sum = 0.0
    for row, weight in zip(rows, weights):
        if weight <= 0:
            continue
        tract_geoid = str(row.get("geoid") or "").strip()
        latitude, longitude = fetch_tract_centroid(
            tract_geoid, timeout, session, tract_cache
        )
        weighted_latitude += latitude * weight
        weighted_longitude += longitude * weight
        weight_sum += weight
    if weight_sum <= 0:
        raise RuntimeError(f"Could not compute a weighted centroid for ZIP {zip_code}.")
    result = weighted_latitude / weight_sum, weighted_longitude / weight_sum
    validate_coordinates(*result, f"ZIP {zip_code}")
    return result


def fetch_county_centroid(
    county_geoid: str,
    state: StateConfig,
    timeout: float,
    session: requests.Session,
    cache: dict[str, tuple[float, float]],
) -> tuple[float, float]:
    """Fetch and cache a representative county's TIGERweb internal point."""

    if county_geoid in cache:
        return cache[county_geoid]
    if not county_geoid.startswith(state.fips):
        raise RuntimeError(f"County GEOID {county_geoid} does not belong to {state.name}.")
    params = {
        "where": f"STATE='{state.fips}' AND GEOID='{county_geoid}'",
        "outFields": "GEOID,INTPTLAT,INTPTLON",
        "f": "json",
    }
    try:
        response = session.get(COUNTY_CENTROID_URL, params=params, timeout=timeout)
    except requests.RequestException as exc:
        raise RuntimeError(f"County centroid request failed for {county_geoid}: {exc}") from exc
    if response.status_code != 200:
        raise RuntimeError(f"County centroid request failed for {county_geoid} (status {response.status_code}).")
    payload = parse_json_response(response, f"county centroid API ({county_geoid})")
    features = payload.get("features") if isinstance(payload, dict) else None
    if not features:
        raise RuntimeError(f"No county centroid found for GEOID {county_geoid}.")
    attrs = features[0].get("attributes", {})
    returned_geoid = str(attrs.get("GEOID") or county_geoid)
    if returned_geoid != county_geoid:
        raise RuntimeError(
            f"TIGERweb returned county GEOID {returned_geoid} while requesting {county_geoid}."
        )
    try:
        latitude = float(str(attrs.get("INTPTLAT", "")).replace("+", ""))
        longitude = float(str(attrs.get("INTPTLON", "")).replace("+", ""))
    except ValueError as exc:
        raise RuntimeError(f"Invalid county centroid for GEOID {county_geoid}.") from exc
    validate_coordinates(latitude, longitude, f"county {county_geoid}")
    cache[county_geoid] = (latitude, longitude)
    return cache[county_geoid]


def build_centroid_rows(
    state: StateConfig,
    adjusted_rows: list[dict[str, str]],
    eligible_uszips: dict[str, dict[str, object]],
    token: str,
    timeout: float,
    year: int | None,
    quarter: int | None,
    session: requests.Session,
) -> list[dict[str, str]]:
    """Build one complete centroid row for every adjusted ZIP."""

    representatives = choose_representative_rows(adjusted_rows)
    missing = {
        zip_code for zip_code in representatives
        if eligible_uszips[zip_code]["latitude"] is None
    }
    hud_rows: dict[str, list[dict]] = {}
    if missing:
        try:
            hud_rows = fetch_hud_zip_tract_rows(
                state, missing, token, timeout, year, quarter, session
            )
        except RuntimeError as exc:
            print(f"Warning: {exc} County centroid fallback will be attempted.")
    tract_cache: dict[str, tuple[float, float]] = {}
    county_cache: dict[str, tuple[float, float]] = {}
    output: list[dict[str, str]] = []
    unresolved: list[str] = []
    for zip_code in sorted(representatives):
        source = "uszips"
        data = eligible_uszips[zip_code]
        latitude = data["latitude"]
        longitude = data["longitude"]
        representative = representatives[zip_code]
        if latitude is None:
            try:
                latitude, longitude = weighted_zip_centroid(
                    zip_code, hud_rows.get(zip_code, []), timeout, session, tract_cache
                )
                source = "hud_zip_tract_weighted"
            except (RuntimeError, ValueError) as exc:
                print(f"Warning: {exc} Falling back to the representative county centroid.")
                try:
                    latitude, longitude = fetch_county_centroid(
                        representative["county_geoid"], state, timeout, session, county_cache
                    )
                    source = "county_centroid_fallback"
                except (RuntimeError, ValueError) as county_exc:
                    print(f"Warning: ZIP {zip_code} coordinate fallback failed: {county_exc}")
                    unresolved.append(zip_code)
                    continue
        validate_coordinates(float(latitude), float(longitude), f"ZIP {zip_code}")
        output.append({
            "zip": zip_code,
            "latitude": f"{float(latitude):.6f}",
            "longitude": f"{float(longitude):.6f}",
            "city": representative["city"],
            "state": representative["state"],
            "county_geoid": representative["county_geoid"],
            "county_name": representative["county_name"],
            "population": str(data["population"]),
            "density": str(data["density"]),
            "centroid_source": source,
        })
    if unresolved:
        raise RuntimeError(
            "Coordinates remain unresolved after all fallbacks for ZIPs: "
            + ", ".join(unresolved)
        )
    return output
