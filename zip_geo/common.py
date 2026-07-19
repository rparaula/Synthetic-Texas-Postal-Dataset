"""Shared parsing and HTTP response helpers."""

from __future__ import annotations

import re
from typing import Any

import requests

_ZIP_RE = re.compile(r"^\d{1,5}$")


def normalize_zip(value: object) -> str:
    """Return a five-digit ZIP, or an empty string for an invalid value."""

    text = str(value or "").strip()
    return text.zfill(5) if _ZIP_RE.fullmatch(text) else ""


def optional_float(value: object) -> float | None:
    """Parse a populated numeric value, returning None only when it is blank."""

    text = str(value or "").strip()
    return None if not text else float(text)


def response_preview(response: requests.Response, limit: int = 300) -> str:
    """Return a compact, bounded response excerpt safe for diagnostics."""

    return " ".join((response.text or "").split())[:limit]


def parse_json_response(response: requests.Response, source_name: str) -> Any:
    """Decode an HTTP JSON response with contextual diagnostics."""

    try:
        return response.json()
    except ValueError as exc:
        content_type = response.headers.get("Content-Type", "unknown")
        raise RuntimeError(
            f"{source_name} returned invalid JSON (status {response.status_code}, "
            f"content-type: {content_type}). Response preview: "
            f"{response_preview(response)!r}"
        ) from exc


def validate_coordinates(latitude: float, longitude: float, context: str) -> None:
    """Raise when a latitude/longitude pair is outside geographic bounds."""

    if not -90 <= latitude <= 90 or not -180 <= longitude <= 180:
        raise ValueError(
            f"Invalid coordinates for {context}: latitude={latitude}, "
            f"longitude={longitude}"
        )
