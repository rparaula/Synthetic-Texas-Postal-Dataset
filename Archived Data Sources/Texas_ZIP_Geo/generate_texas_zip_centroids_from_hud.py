#!/usr/bin/env python3
"""Deprecated Texas compatibility entry point for the generalized pipeline."""

from __future__ import annotations

import sys
from pathlib import Path

REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
if str(REPOSITORY_ROOT) not in sys.path:
    sys.path.insert(0, str(REPOSITORY_ROOT))

from build_state_zip_geography import main  # noqa: E402


if __name__ == "__main__":
    print(
        "Deprecation warning: use 'python build_state_zip_geography.py Texas'. "
        "This wrapper now runs the complete three-output workflow.",
        file=sys.stderr,
    )
    raise SystemExit(main(default_state="Texas"))
