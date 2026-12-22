# Natural Earth land-polygon download, quantization, and base64 Swift payload encoder
# used by scripts/generate-world-clock-data.py.
# Keeps geojson network/IO guards and binary polygon encoding separate from city catalog logic.

from __future__ import annotations

import base64
import hashlib
import json
import os
import ssl
import stat
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

NATURAL_EARTH_URL = (
    "https://raw.githubusercontent.com/nvkelso/natural-earth-vector/"
    "v5.1.2/geojson/ne_110m_land.geojson"
)
NATURAL_EARTH_SHA256 = (
    "9e0729ee253ca7d7a5c4ae9395fb1902264c5377c52e224d13dd85010e2835d9"
)
FETCH_TIMEOUT_SECONDS = 30
MAX_GEOJSON_BYTES = 8 * 1024 * 1024
COORD_SCALE = 100
BASE64_WRAP_COLS = 100

MAP_PAYLOAD_SWIFT_TEMPLATE = '''// Offline Natural Earth 110m land polygon payload emitted by scripts/generate-world-clock-data.py.
// Source: Public Domain Natural Earth v5.1.2 (ne_110m_land.geojson), quantized to 0.01 deg.

nonisolated extension WorldClockMapData {
    /// Base64-encoded zigzag delta varints at 0.01 deg resolution (`__RING_COUNT__` rings, `__VERTEX_COUNT__` vertices).
    static let packedPolygons: StaticString = """
__PACKED_BODY__
    """
}
'''


def _zigzag(value: int) -> int:
    return (value << 1) ^ (value >> 63)


def _append_uvarint(buffer: bytearray, value: int) -> None:
    while value >= 0x80:
        buffer.append((value & 0x7F) | 0x80)
        value >>= 7
    buffer.append(value)


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(
            req.full_url,
            code,
            f"refusing HTTP redirect to {newurl}",
            headers,
            fp,
        )


def read_bounded_regular_file(path: Path, max_bytes: int, label: str) -> bytes:
    """Read regular non-symlink files up to max_bytes without blocking on special files."""
    if path.is_symlink():
        raise ValueError(f"refusing symlinked {label} path: {path}")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = os.open(path, flags)
    try:
        file_stat = os.fstat(fd)
        if not stat.S_ISREG(file_stat.st_mode):
            raise ValueError(f"refusing non-regular {label} path: {path}")
        if file_stat.st_size > max_bytes:
            raise ValueError(f"{label} exceeds {max_bytes} bytes: {path}")
        chunks: list[bytes] = []
        remaining = max_bytes + 1
        while remaining > 0:
            chunk = os.read(fd, min(65_536, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        data = b"".join(chunks)
    finally:
        os.close(fd)
    if len(data) > max_bytes:
        raise ValueError(f"{label} exceeds {max_bytes} bytes: {path}")
    return data


def _fetch_natural_earth_bytes(url: str) -> bytes:
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme.lower() != "https":
        raise ValueError(f"refusing non-HTTPS Natural Earth URL: {url}")
    request = urllib.request.Request(
        url,
        headers={"User-Agent": "SweetMX-WorldClock-Generator/1.0"},
    )
    context = ssl.create_default_context()
    opener = urllib.request.build_opener(
        _NoRedirectHandler(), urllib.request.HTTPSHandler(context=context)
    )
    try:
        with opener.open(request, timeout=FETCH_TIMEOUT_SECONDS) as response:
            payload = response.read(MAX_GEOJSON_BYTES + 1)
    except (OSError, urllib.error.URLError) as exc:
        raise RuntimeError(f"failed downloading {url}: {exc}") from exc
    if len(payload) > MAX_GEOJSON_BYTES:
        raise ValueError(f"downloaded payload exceeds {MAX_GEOJSON_BYTES} bytes")
    digest = hashlib.sha256(payload).hexdigest()
    if digest != NATURAL_EARTH_SHA256:
        raise ValueError(
            f"SHA-256 mismatch: expected {NATURAL_EARTH_SHA256}, got {digest}"
        )
    return payload


def _quantize_ring(raw_ring: list[list[float]]) -> list[tuple[int, int]]:
    points = (
        raw_ring[:-1] if len(raw_ring) > 1 and raw_ring[0] == raw_ring[-1] else raw_ring
    )
    quantized: list[tuple[int, int]] = []
    for coord in points:
        lon = max(-180.0, min(180.0, float(coord[0])))
        lat = max(-90.0, min(90.0, float(coord[1])))
        item = (round(lon * COORD_SCALE), round(lat * COORD_SCALE))
        if not quantized or item != quantized[-1]:
            quantized.append(item)
    if len(quantized) > 1 and quantized[-1] == quantized[0]:
        quantized.pop()
    return quantized


def _extract_land_rings(geojson_bytes: bytes) -> list[list[tuple[int, int]]]:
    doc = json.loads(geojson_bytes.decode("utf-8"))
    features = doc.get("features")
    if not isinstance(features, list) or not features:
        raise ValueError("GeoJSON contains no features")
    rings: list[list[tuple[int, int]]] = []
    for feature in features:
        geom = feature.get("geometry") or {}
        gtype = geom.get("type")
        coords = geom.get("coordinates") or []
        polygons = (
            [coords]
            if gtype == "Polygon"
            else coords
            if gtype == "MultiPolygon"
            else []
        )
        for polygon in polygons:
            for raw_ring in polygon:
                ring = _quantize_ring(raw_ring)
                if len(ring) >= 3:
                    rings.append(ring)
    if not rings:
        raise ValueError("GeoJSON produced no valid polygon rings")
    return rings


def _encode_rings_base64(rings: list[list[tuple[int, int]]]) -> str:
    buffer = bytearray()
    _append_uvarint(buffer, len(rings))
    for ring in rings:
        _append_uvarint(buffer, len(ring))
        prev_lon = 0
        prev_lat = 0
        for lon_q, lat_q in ring:
            _append_uvarint(buffer, _zigzag(lon_q - prev_lon))
            _append_uvarint(buffer, _zigzag(lat_q - prev_lat))
            prev_lon = lon_q
            prev_lat = lat_q
    return base64.b64encode(bytes(buffer)).decode("ascii")


def build_map_payload_swift(
    *, fetch: bool, land_geojson: Path | None
) -> tuple[str, int, int]:
    """Load Natural Earth GeoJSON and render packed WorldClockMapPayload.swift content."""
    if fetch:
        geojson_bytes = _fetch_natural_earth_bytes(NATURAL_EARTH_URL)
    else:
        if land_geojson is None:
            raise ValueError("--land-geojson path is required when not fetching")
        geojson_bytes = read_bounded_regular_file(
            land_geojson, MAX_GEOJSON_BYTES, "GeoJSON"
        )
    rings = _extract_land_rings(geojson_bytes)
    b64_payload = _encode_rings_base64(rings)
    vertex_count = sum(len(ring) for ring in rings)
    wrapped = [
        b64_payload[idx : idx + BASE64_WRAP_COLS]
        for idx in range(0, len(b64_payload), BASE64_WRAP_COLS)
    ]
    body = "\\\n".join(f"    {line}" for line in wrapped)
    content = (
        MAP_PAYLOAD_SWIFT_TEMPLATE.replace("__RING_COUNT__", str(len(rings)))
        .replace("__VERTEX_COUNT__", str(vertex_count))
        .replace("__PACKED_BODY__", body)
    )
    return content, len(b64_payload), len(rings)
