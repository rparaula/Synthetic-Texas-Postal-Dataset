from __future__ import annotations

import csv
from pathlib import Path

import pytest

from zip_geo.common import normalize_zip
from zip_geo.state_config import resolve_state
from zip_geo.zip_county_crosswalk import (
    adjusted_crosswalk,
    fetch_county_names,
    fetch_county_names_from_tiger,
    fetch_hud_zip_county_rows,
    normalize_county_name,
    read_eligible_uszips,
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
        return self.responses.pop(0)


@pytest.mark.parametrize(
    ("raw", "expected"),
    [
        ("Los Angeles County, California", "Los Angeles County"),
        ("Orleans Parish, Louisiana", "Orleans Parish"),
        ("Alexandria city, Virginia", "Alexandria city"),
        ("Baltimore County, Maryland", "Baltimore County"),
        ("Baltimore city, Maryland", "Baltimore city"),
    ],
)
def test_county_equivalent_name_normalization(raw, expected):
    state_name = raw.rsplit(", ", 1)[-1]
    assert normalize_county_name(raw, resolve_state(state_name)) == expected


@pytest.mark.parametrize(
    ("raw", "expected"), [("1", "00001"), ("00601", "00601"), ("12345", "12345")]
)
def test_zip_normalization(raw, expected):
    assert normalize_zip(raw) == expected


@pytest.mark.parametrize("raw", ["", "123456", "12-34", "abc"])
def test_invalid_zip_normalization(raw):
    assert normalize_zip(raw) == ""


def test_dynamic_census_state_filtering():
    session = SequenceSession(FakeResponse([
        ["NAME", "state", "county"],
        ["Los Angeles County, California", "06", "037"],
    ]))
    names = fetch_county_names(resolve_state("CA"), 12, "", session)
    assert names == {"06037": "Los Angeles County"}
    assert session.calls[0][1]["params"]["in"] == "state:06"


def test_census_rejects_wrong_state_without_fallback():
    session = SequenceSession(FakeResponse([
        ["NAME", "state", "county"],
        ["Anderson County, Texas", "48", "001"],
    ]))
    with pytest.raises(RuntimeError, match="while requesting California"):
        fetch_county_names(resolve_state("CA"), 12, "", session)
    assert len(session.calls) == 1


def test_dynamic_tiger_state_filtering_and_fallback():
    session = SequenceSession(
        FakeResponse({}, status_code=500),
        FakeResponse({"features": [{"attributes": {"GEOID": "22071", "NAME": "Orleans Parish"}}]}),
    )
    names = fetch_county_names(resolve_state("Louisiana"), 12, "", session)
    assert names == {"22071": "Orleans Parish"}
    assert session.calls[1][1]["params"]["where"] == "STATE='22'"


def test_tiger_rejects_wrong_state_geoid():
    session = SequenceSession(FakeResponse({
        "features": [{"attributes": {"GEOID": "48001", "NAME": "Anderson County"}}]
    }))
    with pytest.raises(RuntimeError, match="does not belong"):
        fetch_county_names_from_tiger(resolve_state("California"), 12, session)


def _write_uszips(path: Path, rows: list[dict[str, str]]) -> None:
    fields = ["zip", "state_id", "zcta", "population", "density", "lat", "lng"]
    with path.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=fields)
        writer.writeheader()
        writer.writerows(rows)


def test_uszips_filters_state_and_eligibility_rules(tmp_path):
    path = tmp_path / "uszips.csv"
    _write_uszips(path, [
        {"zip": "75001", "state_id": "TX", "zcta": "TRUE", "population": "10", "density": "2", "lat": "32", "lng": "-96"},
        {"zip": "90001", "state_id": "CA", "zcta": "TRUE", "population": "10", "density": "2", "lat": "33", "lng": "-118"},
        {"zip": "75002", "state_id": "TX", "zcta": "FALSE", "population": "10", "density": "2", "lat": "", "lng": ""},
        {"zip": "75003", "state_id": "TX", "zcta": "TRUE", "population": "", "density": "2", "lat": "", "lng": ""},
        {"zip": "75004", "state_id": "TX", "zcta": "TRUE", "population": "10", "density": "", "lat": "", "lng": ""},
    ])
    assert set(read_eligible_uszips(path, resolve_state("TX"))) == {"75001"}


def test_uszips_reports_all_missing_required_columns(tmp_path):
    path = tmp_path / "uszips.csv"
    path.write_text("zip,state_id\n75001,TX\n", encoding="utf-8")
    with pytest.raises(ValueError) as error:
        read_eligible_uszips(path, resolve_state("TX"))
    assert "density" in str(error.value) and "zcta" in str(error.value)


def test_hud_type_two_preserves_multi_county_rows_and_period():
    payload = {"data": {"year": 2025, "quarter": 4, "results": [
        {"zip": "123", "geoid": "48001", "tot_ratio": "0.6", "city": "A", "state": "TX"},
        {"zip": "123", "geoid": "48003", "tot_ratio": "0.4", "city": "A", "state": "TX"},
    ]}}
    session = SequenceSession(FakeResponse(payload))
    rows = fetch_hud_zip_county_rows(
        resolve_state("TX"), "secret", 12, 2025, 4,
        {"48001": "Anderson County", "48003": "Andrews County"}, session,
    )
    assert len(rows) == 2 and {row["county_geoid"] for row in rows} == {"48001", "48003"}
    assert session.calls[0][1]["params"] == {"type": 2, "query": "TX", "year": 2025, "quarter": 4}


def test_hud_rejects_wrong_state_county_geoid():
    payload = {"data": {"results": [{"zip": "90001", "geoid": "48001", "state": "CA"}]}}
    session = SequenceSession(FakeResponse(payload))
    with pytest.raises(RuntimeError, match="does not belong"):
        fetch_hud_zip_county_rows(
            resolve_state("CA"), "secret", 12, None, None,
            {"48001": "Wrong"}, session,
        )


def test_adjusted_crosswalk_preserves_all_overlap_rows():
    rows = [
        {"zip": "75001", "county_geoid": "48113"},
        {"zip": "75001", "county_geoid": "48085"},
        {"zip": "99999", "county_geoid": "48001"},
    ]
    adjusted = adjusted_crosswalk(rows, {"75001"})
    assert len(adjusted) == 2
