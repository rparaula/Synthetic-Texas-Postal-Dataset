# Synthetic Texas Postal Dataset

This repository uses public and research datasets to simulate customer ordering and
middle-mile postal logistics. Its reusable ZIP geography pipeline builds consistent
ZIP-to-county relationships and centroid tables for any of the 50 U.S. states or the
District of Columbia.

## State ZIP geography pipeline

`build_state_zip_geography.py` accepts a full state name or two-letter USPS
abbreviation, case-insensitively. It retrieves the HUD USPS ZIP-to-county crosswalk,
looks up official Census county-equivalent names, filters to eligible Census ZCTAs in
`uszips.csv`, and creates all outputs in one run.

Python 3.10 or newer is required. Install the runtime and test dependencies with:

```powershell
python -m pip install -r requirements.txt
```

HUD requests require an API token. A Census key is optional because county-name
retrieval falls back to TIGERweb.

```powershell
$env:HUD_API_TOKEN = "your-token"
$env:CENSUS_API_KEY = "your-optional-key"
```

Credentials may instead be supplied with `--hud-token` and `--census-key`. They are
never written to output files or intentionally logged.

### Usage

```powershell
python build_state_zip_geography.py Texas
python build_state_zip_geography.py TX
python build_state_zip_geography.py California --output-dir output/california
python build_state_zip_geography.py "New York" --output-dir output/new_york
python build_state_zip_geography.py FL --year 2025 --quarter 4
```

The default input is the repository's existing
`Archived Data Sources/Texas_ZIP_Geo/uszips.csv`. Override it or other settings when
needed:

```powershell
python build_state_zip_geography.py California `
  --uszips "Archived Data Sources/Texas_ZIP_Geo/uszips.csv" `
  --output-dir output/california `
  --timeout 120
```

Run `python build_state_zip_geography.py --help` for all options. If no output
directory is supplied, files are written beneath `output/<state_slug>/`.

### Outputs

For New York, the command writes:

```text
output/new_york/
├── new_york_zip_county_crosswalk.csv
├── new_york_zip_county_crosswalk_adjusted.csv
└── new_york_zip_centroids.csv
```

- The raw crosswalk preserves one row for every HUD ZIP–county relationship,
  including residential, business, other, and total address-allocation ratios. These
  ratios describe where addresses are allocated; they are not land-area overlap.
- The adjusted crosswalk preserves every relationship whose ZIP is a ZCTA for the
  selected state and has population and density in `uszips.csv`. It does not collapse
  multi-county ZIPs.
- The centroid table contains one row per adjusted ZIP. Its representative city and
  county come from the relationship with the highest `tot_ratio`; equal ratios are
  resolved deterministically by county GEOID and name.

Coordinates are selected in this order:

1. `uszips.csv` latitude and longitude (`uszips`)
2. HUD ZIP-to-tract ratios combined with cached Census tract centroids
   (`hud_zip_tract_weighted`)
3. The representative county's TIGERweb internal point
   (`county_centroid_fallback`)

ZIP codes are USPS delivery constructs, while ZCTAs are Census statistical areas.
They are not interchangeable: some HUD ZIPs are excluded because no eligible ZCTA
record exists, and ZCTAs absent from the HUD state crosswalk cannot appear in the
adjusted or centroid output.

The archived Texas CSV files remain historical source artifacts. The old Texas Python
entry points are deprecated wrappers that now invoke this complete pipeline without
maintaining duplicate implementations.

## Testing

The automated suite uses small fixtures and mocked HTTP responses; it does not call
HUD, Census, or TIGERweb services.

```powershell
python -m pytest
python -m py_compile build_state_zip_geography.py zip_geo\*.py
```

Live results can change when HUD or Census publishes a newer crosswalk. Select a HUD
`--year` and `--quarter` when reproducibility across runs is required.
