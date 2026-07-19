#!/usr/bin/env python3
"""Command-line entry point for the reusable state ZIP geography pipeline."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
from typing import Sequence

from zip_geo.pipeline import build_state_zip_geography
from zip_geo.state_config import resolve_state

REPOSITORY_ROOT = Path(__file__).resolve().parent
DEFAULT_USZIPS = REPOSITORY_ROOT / "Archived Data Sources" / "Texas_ZIP_Geo" / "uszips.csv"


def build_parser(default_state: str | None = None) -> argparse.ArgumentParser:
    """Create the command-line parser, optionally defaulting a legacy state."""

    parser = argparse.ArgumentParser(
        description="Build ZIP-county and ZIP-centroid geography datasets for a U.S. state."
    )
    parser.add_argument(
        "state", nargs="?" if default_state else None, default=default_state,
        help="Full state name or two-letter USPS abbreviation",
    )
    parser.add_argument("--uszips", type=Path, default=DEFAULT_USZIPS)
    parser.add_argument(
        "--output-dir", type=Path, default=None,
        help="Output directory (default: output/<state_slug>)",
    )
    parser.add_argument("--hud-token", default=os.getenv("HUD_API_TOKEN", ""))
    parser.add_argument("--census-key", default=os.getenv("CENSUS_API_KEY", ""))
    parser.add_argument("--year", type=int, default=None)
    parser.add_argument("--quarter", type=int, choices=(1, 2, 3, 4), default=None)
    parser.add_argument("--timeout", type=float, default=120)
    return parser


def main(argv: Sequence[str] | None = None, default_state: str | None = None) -> int:
    """Parse CLI arguments and execute the complete pipeline."""

    parser = build_parser(default_state)
    args = parser.parse_args(argv)
    try:
        state = resolve_state(args.state)
        output_dir = args.output_dir or REPOSITORY_ROOT / "output" / state.slug
        build_state_zip_geography(
            state=state,
            uszips_path=args.uszips,
            output_dir=output_dir,
            hud_token=args.hud_token,
            census_key=args.census_key,
            year=args.year,
            quarter=args.quarter,
            timeout=args.timeout,
        )
    except (FileNotFoundError, RuntimeError, ValueError) as exc:
        parser.exit(1, f"error: {exc}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
