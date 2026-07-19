from __future__ import annotations

import csv

import pytest

from zip_geo.pipeline import (
    build_state_zip_geography,
    ratio_total_warnings,
    validate_outputs,
)
from zip_geo.state_config import resolve_state
from zip_geo.zip_centroids import (
    build_centroid_rows,
    choose_representative_rows,
    fetch_hud_zip_tract_rows,
    weighted_zip_centroid,
)


class FakeResponse:
    def __init__(self, payload, status_code=200, text=""):
        self.payload = payload
        self.status_code = status_code
        self.text = text
        self.headers = {"Content-Type": "application/json"}

    def json(self):
        return self.payload


class SequenceSession:
    def __init__(self, *responses):
        self.responses = list(responses)
        self.calls = []

    def get(self, url, **kwargs):
        self.calls.append((url, kwargs))
        if not self.responses:
            raise AssertionError(f"Unexpected HTTP request: {url} {kwargs}")
        return self.responses.pop(0)


def _row(zip_code="75001", county="48113", county_name="Dallas County", ratio="1", city="ADDISON"):
    return {
        "zip": zip_code, "geoid": county, "res_ratio": ratio,
        "bus_ratio": ratio, "oth_ratio": "", "tot_ratio": ratio,
        "city": city, "state": "TX", "year": "2025", "quarter": "4",
        "crosswalk_type": "zip-county", "input": "TX",
        "county_geoid": county, "county_name": county_name,
    }


def test_representative_uses_highest_total_ratio():
    rows = [
        _row(county="48085", county_name="Collin County", ratio="0.4"),
        _row(county="48113", county_name="Dallas County", ratio="0.6"),
    ]
    assert choose_representative_rows(rows)["75001"]["county_geoid"] == "48113"


def test_representative_tie_breaks_by_geoid_then_name():
    rows = [
        _row(county="48113", county_name="Dallas County", ratio="0.5"),
        _row(county="48085", county_name="Collin County", ratio="0.5"),
    ]
    assert choose_representative_rows(rows)["75001"]["county_geoid"] == "48085"


def test_ratio_total_validation_tolerance():
    assert ratio_total_warnings([_row(ratio="0.995")]) == []
    assert ratio_total_warnings([_row(ratio="1.005")]) == []
    assert ratio_total_warnings([_row(ratio="0.8")]) == ["75001"]


def test_coordinate_priority_prefers_uszips_without_network():
    rows = [_row()]
    eligible = {"75001": {"latitude": 32.9, "longitude": -96.8, "population": "10", "density": "2"}}
    output = build_centroid_rows(
        resolve_state("TX"), rows, eligible, "secret", 12, None, None, SequenceSession()
    )
    assert len(output) == 1
    assert output[0]["centroid_source"] == "uszips"


def test_hud_type_one_is_state_driven_and_period_consistent():
    session = SequenceSession(FakeResponse({"data": {"results": [
        {"zip": "75001", "geoid": "48113000100", "tot_ratio": "1"}
    ]}}))
    result = fetch_hud_zip_tract_rows(
        resolve_state("Texas"), {"75001"}, "secret", 12, 2025, 4, session
    )
    assert "75001" in result
    assert session.calls[0][1]["params"] == {
        "type": 1, "query": "TX", "year": 2025, "quarter": 4
    }


def test_weighted_centroid_uses_tot_ratio_and_caches_tracts():
    session = SequenceSession(
        FakeResponse({"features": [{"attributes": {"CENTLAT": "30", "CENTLON": "-100"}}]}),
        FakeResponse({"features": [{"attributes": {"CENTLAT": "40", "CENTLON": "-90"}}]}),
    )
    rows = [
        {"geoid": "48113000100", "tot_ratio": "0.75", "res_ratio": "0.1"},
        {"geoid": "48113000200", "tot_ratio": "0.25", "res_ratio": "0.9"},
    ]
    cache = {}
    assert weighted_zip_centroid("75001", rows, 12, session, cache) == (32.5, -97.5)
    assert weighted_zip_centroid("75001", rows, 12, session, cache) == (32.5, -97.5)
    assert len(session.calls) == 2


def test_county_centroid_is_final_fallback():
    session = SequenceSession(
        FakeResponse({"data": {"results": []}}),
        FakeResponse({"features": [{"attributes": {
            "GEOID": "48113", "INTPTLAT": "32.8", "INTPTLON": "-96.8"
        }}]}),
    )
    eligible = {"75001": {"latitude": None, "longitude": None, "population": "10", "density": "2"}}
    output = build_centroid_rows(
        resolve_state("TX"), [_row()], eligible, "secret", 12, None, None, session
    )
    assert output[0]["centroid_source"] == "county_centroid_fallback"
    assert "STATE='48'" in session.calls[1][1]["params"]["where"]


def test_unresolved_coordinates_identify_zip():
    session = SequenceSession(
        FakeResponse({"data": {"results": []}}),
        FakeResponse({"features": []}),
    )
    eligible = {"75001": {"latitude": None, "longitude": None, "population": "10", "density": "2"}}
    with pytest.raises(RuntimeError, match="75001"):
        build_centroid_rows(
            resolve_state("TX"), [_row()], eligible, "secret", 12, None, None, session
        )


def test_validation_requires_one_centroid_per_adjusted_zip():
    with pytest.raises(RuntimeError, match="exactly match"):
        validate_outputs(
            resolve_state("TX"), [_row()], [_row()], {"75001"}, []
        )


def _write_uszips(path):
    with path.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(
            handle,
            fieldnames=["zip", "state_id", "zcta", "population", "density", "lat", "lng"],
        )
        writer.writeheader()
        writer.writerow({
            "zip": "10001", "state_id": "NY", "zcta": "TRUE",
            "population": "20000", "density": "1000", "lat": "40.75", "lng": "-73.99",
        })


def test_end_to_end_writes_dynamic_multiword_state_outputs(tmp_path):
    uszips = tmp_path / "uszips.csv"
    _write_uszips(uszips)
    census = FakeResponse([
        ["NAME", "state", "county"],
        ["New York County, New York", "36", "061"],
    ])
    hud = FakeResponse({"data": {
        "year": 2025, "quarter": 4, "crosswalk_type": "zip-county", "input": "NY",
        "results": [{
            "zip": "10001", "geoid": "36061", "res_ratio": "1",
            "bus_ratio": "1", "tot_ratio": "1", "city": "NEW YORK", "state": "NY",
        }],
    }})
    output_dir = tmp_path / "output"
    summary = build_state_zip_geography(
        "New York", uszips, output_dir, hud_token="secret",
        year=2025, quarter=4, session=SequenceSession(census, hud),
    )
    assert summary.raw_path.name == "new_york_zip_county_crosswalk.csv"
    assert summary.adjusted_path.name == "new_york_zip_county_crosswalk_adjusted.csv"
    assert summary.centroid_path.name == "new_york_zip_centroids.csv"
    assert summary.centroid_rows == 1
    assert all(path.is_file() for path in (
        summary.raw_path, summary.adjusted_path, summary.centroid_path
    ))
