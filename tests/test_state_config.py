from __future__ import annotations

import pytest

from zip_geo.state_config import resolve_state


@pytest.mark.parametrize(
    ("value", "abbreviation", "fips", "slug"),
    [
        ("Texas", "TX", "48", "texas"),
        ("New York", "NY", "36", "new_york"),
        ("TX", "TX", "48", "texas"),
        ("ny", "NY", "36", "new_york"),
        ("  new   YORK ", "NY", "36", "new_york"),
    ],
)
def test_state_resolution(value, abbreviation, fips, slug):
    state = resolve_state(value)
    assert (state.abbreviation, state.fips, state.slug) == (abbreviation, fips, slug)


def test_california_preserves_leading_zero_fips():
    assert resolve_state("California").fips == "06"


@pytest.mark.parametrize("value", ["", "Puerto Rico", "ZZ", "Texass"])
def test_invalid_or_unsupported_state(value):
    with pytest.raises(ValueError, match="Unsupported state"):
        resolve_state(value)
