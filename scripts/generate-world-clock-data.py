#!/usr/bin/env -S uv run --no-project --python-preference only-managed python
# Offline map-data and city-catalog payload generator for WorldClockMapPayload.swift and
# WorldClockCatalogData.swift from Public Domain Natural Earth 110m land polygons,
# scripts/world-clock-cities.txt, and macOS /usr/share/zoneinfo/zone.tab metadata.
#
# Usage:
#   scripts/generate-world-clock-data.py --fetch
#   scripts/generate-world-clock-data.py --land-geojson <path> [--zone-tab <path>]
#   scripts/generate-world-clock-data.py --catalog-only [--zone-tab <path>]
#
# Environment: uses Python >= 3.11 stdlib only; --fetch downloads pinned Natural Earth
# v5.1.2 over HTTPS with timeout=30 and strict SHA-256 verification before writing.
# Exit: 0 when files generate cleanly; 1 on validation/network/IO errors; 2 on CLI errors.

from __future__ import annotations

import argparse
import base64
import datetime
import hashlib
import json
import math
import os
import re
import ssl
import stat
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zoneinfo
from dataclasses import dataclass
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
MAX_TEXT_INPUT_BYTES = 1 * 1024 * 1024
COORD_SCALE = 100
BASE64_WRAP_COLS = 100
DEFAULT_ZONE_TAB = Path("/usr/share/zoneinfo/zone.tab")
DEFAULT_CITIES_TABLE = Path(__file__).resolve().with_name("world-clock-cities.txt")
SLUG_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
COUNTRY_CODE_RE = re.compile(r"^[A-Z]{2}$")
ISO6709_RE = re.compile(r"^([+-])(\d{2})(\d{2})(\d{2})?([+-])(\d{3})(\d{2})(\d{2})?$")
MAX_SLUG_LENGTH = 64
CITY_TABLE_FIELD_COUNT = 8
FORBIDDEN_FIELD_CHARS = frozenset('"\\\n\r')
MIN_LATITUDE = -90.0
MAX_LATITUDE = 90.0
MIN_LONGITUDE = -180.0
MAX_LONGITUDE = 180.0

# Explicit links for legacy macOS TimeZone identifiers missing from zone.tab and UTC/GMT/Etc zones.
LEGACY_TIMEZONE_LINKS: dict[str, str] = {
    "America/Godthab": "America/Nuuk",
    "America/Montreal": "America/Toronto",
    "America/Nipigon": "America/Toronto",
    "America/Pangnirtung": "America/Iqaluit",
    "America/Rainy_River": "America/Winnipeg",
    "America/Santa_Isabel": "America/Tijuana",
    "America/Shiprock": "America/Denver",
    "America/Thunder_Bay": "America/Toronto",
    "America/Yellowknife": "America/Edmonton",
    "Antarctica/South_Pole": "Pacific/Auckland",
    "Asia/Calcutta": "Asia/Kolkata",
    "Asia/Choibalsan": "Asia/Ulaanbaatar",
    "Asia/Chongqing": "Asia/Shanghai",
    "Asia/Harbin": "Asia/Shanghai",
    "Asia/Kashgar": "Asia/Urumqi",
    "Asia/Katmandu": "Asia/Kathmandu",
    "Asia/Rangoon": "Asia/Yangon",
    "Asia/Tel_Aviv": "Asia/Jerusalem",
    "Australia/Currie": "Australia/Hobart",
    "Europe/Kiev": "Europe/Kyiv",
    "Europe/Uzhgorod": "Europe/Kyiv",
    "Europe/Zaporozhye": "Europe/Kyiv",
    "Pacific/Enderbury": "Pacific/Kanton",
    "Pacific/Johnston": "Pacific/Honolulu",
    "Pacific/Ponape": "Pacific/Pohnpei",
    "Pacific/Truk": "Pacific/Chuuk",
    "GMT": "Atlantic/Reykjavik",
    "UTC": "Atlantic/Reykjavik",
    "Etc/UTC": "Atlantic/Reykjavik",
    "Etc/GMT": "Atlantic/Reykjavik",
    "Etc/GMT+0": "Atlantic/Reykjavik",
    "Etc/GMT-0": "Atlantic/Reykjavik",
    "Etc/GMT0": "Atlantic/Reykjavik",
    "Etc/Greenwich": "Atlantic/Reykjavik",
    "Etc/Universal": "Atlantic/Reykjavik",
    "Etc/Zulu": "Atlantic/Reykjavik",
    "Etc/GMT+12": "Pacific/Pago_Pago",
    "Etc/GMT+11": "Pacific/Pago_Pago",
    "Etc/GMT+10": "Pacific/Honolulu",
    "Etc/GMT+9": "Pacific/Gambier",
    "Etc/GMT+8": "Pacific/Pitcairn",
    "Etc/GMT+7": "America/Phoenix",
    "Etc/GMT+6": "America/Guatemala",
    "Etc/GMT+5": "America/Lima",
    "Etc/GMT+4": "America/Caracas",
    "Etc/GMT+3": "America/Argentina/Buenos_Aires",
    "Etc/GMT+2": "America/Noronha",
    "Etc/GMT+1": "Atlantic/Cape_Verde",
    "Etc/GMT-1": "Africa/Lagos",
    "Etc/GMT-2": "Africa/Johannesburg",
    "Etc/GMT-3": "Europe/Istanbul",
    "Etc/GMT-4": "Asia/Dubai",
    "Etc/GMT-5": "Asia/Karachi",
    "Etc/GMT-6": "Asia/Dhaka",
    "Etc/GMT-7": "Asia/Bangkok",
    "Etc/GMT-8": "Asia/Singapore",
    "Etc/GMT-9": "Asia/Tokyo",
    "Etc/GMT-10": "Pacific/Port_Moresby",
    "Etc/GMT-11": "Pacific/Noumea",
    "Etc/GMT-12": "Pacific/Tarawa",
    "Etc/GMT-13": "Pacific/Apia",
    "Etc/GMT-14": "Pacific/Kiritimati",
}

MAP_PAYLOAD_SWIFT_TEMPLATE = '''// Offline Natural Earth 110m land polygon payload emitted by scripts/generate-world-clock-data.py.
// Source: Public Domain Natural Earth v5.1.2 (ne_110m_land.geojson), quantized to 0.01 deg.

nonisolated extension WorldClockMapData {
    /// Base64-encoded zigzag delta varints at 0.01 deg resolution (`__RING_COUNT__` rings, `__VERTEX_COUNT__` vertices).
    static let packedPolygons: StaticString = """
__PACKED_BODY__
    """
}
'''

CATALOG_DATA_SWIFT_TEMPLATE = '''// Offline world clock city catalog payload and IANA fallback table emitted by scripts/generate-world-clock-data.py.
// Timezone fallback metadata derives from Public Domain tzdb zone.tab.

nonisolated extension WorldClockCatalog {
    /// Packed table of __CITY_COUNT__ curated cities followed by __FALLBACK_COUNT__ `#IANA` fallback rows, decoded once lazily.
    static let packedCatalog: StaticString = """
__PACKED_CATALOG__
    """
}
'''


@dataclass(frozen=True, slots=True)
class CityRecord:
    """Validated curated world clock city ready for Swift catalog packing."""

    id: str
    name: str
    country: str
    country_code: str
    iana: str
    lat: float
    lon: float
    aliases: str


@dataclass(frozen=True, slots=True)
class ZoneTabEntry:
    """Parsed tzdb zone.tab record providing country code and coordinates."""

    country_code: str
    lat: float
    lon: float
    iana: str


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


def _read_bounded_regular_file(path: Path, max_bytes: int, label: str) -> bytes:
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


def _read_local_geojson(path: Path) -> bytes:
    return _read_bounded_regular_file(path, MAX_GEOJSON_BYTES, "GeoJSON")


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


def _parse_iso6709(coord: str) -> tuple[float, float]:
    match = ISO6709_RE.match(coord)
    if not match:
        raise ValueError(f"invalid ISO 6709 coordinate in zone.tab: {coord}")
    lat_sign = 1.0 if match.group(1) == "+" else -1.0
    lat_deg = int(match.group(2))
    lat_min = int(match.group(3))
    lat_sec = int(match.group(4) or 0)
    lon_sign = 1.0 if match.group(5) == "+" else -1.0
    lon_deg = int(match.group(6))
    lon_min = int(match.group(7))
    lon_sec = int(match.group(8) or 0)
    lat = lat_sign * (lat_deg + lat_min / 60.0 + lat_sec / 3600.0)
    lon = lon_sign * (lon_deg + lon_min / 60.0 + lon_sec / 3600.0)
    return lat, lon


def _load_zone_tab(zone_tab_path: Path) -> list[ZoneTabEntry]:
    raw_bytes = _read_bounded_regular_file(
        zone_tab_path, MAX_TEXT_INPUT_BYTES, "zone.tab"
    )
    entries: list[ZoneTabEntry] = []
    for raw_line in raw_bytes.decode("utf-8").splitlines():
        if not raw_line or raw_line.startswith("#"):
            continue
        cols = raw_line.split("\t")
        if len(cols) < 3:
            continue
        lat, lon = _parse_iso6709(cols[1])
        entries.append(
            ZoneTabEntry(country_code=cols[0], lat=lat, lon=lon, iana=cols[2])
        )
    return entries


def _validate_city_row(raw_line: str, seen_ids: set[str]) -> CityRecord:
    """Validate one city row fail-closed before Swift catalog code generation."""
    parts = raw_line.strip().split("|")
    if len(parts) != CITY_TABLE_FIELD_COUNT:
        raise ValueError(f"malformed city table row: {raw_line}")
    cid, name, country, cc, iana, lat_s, lon_s, aliases = parts
    lat, lon = float(lat_s), float(lon_s)
    if len(cid) > MAX_SLUG_LENGTH or not SLUG_RE.match(cid):
        raise ValueError(f"invalid city slug: {cid}")
    if cid in seen_ids:
        raise ValueError(f"duplicate city slug: {cid}")
    seen_ids.add(cid)
    if any(not FORBIDDEN_FIELD_CHARS.isdisjoint(val) for val in parts):
        raise ValueError(f"forbidden quote/escape character in city {cid}")
    if not COUNTRY_CODE_RE.match(cc):
        raise ValueError(f"invalid ISO alpha-2 code on {cid}: {cc}")
    if not (
        MIN_LATITUDE <= lat <= MAX_LATITUDE and MIN_LONGITUDE <= lon <= MAX_LONGITUDE
    ):
        raise ValueError(f"out-of-range coordinates on {cid}: ({lat}, {lon})")
    zoneinfo.ZoneInfo(iana)
    return CityRecord(cid, name, country, cc, iana, lat, lon, aliases)


def _validate_cities(cities_table_path: Path) -> list[CityRecord]:
    """Load and validate every curated city record before generating Swift code."""
    raw_bytes = _read_bounded_regular_file(
        cities_table_path, MAX_TEXT_INPUT_BYTES, "cities table"
    )
    seen_ids: set[str] = set()
    cities: list[CityRecord] = []
    for raw_line in raw_bytes.decode("utf-8").splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        cities.append(_validate_city_row(stripped, seen_ids))
    return cities


def _haversine_km(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    r_km = 6371.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2.0 * r_km * math.asin(min(1.0, math.sqrt(a)))


def _offset_pair(iana: str) -> tuple[int, int]:
    tz = zoneinfo.ZoneInfo(iana)
    jan = datetime.datetime(2026, 1, 15, 12, 0, tzinfo=datetime.UTC)
    jul = datetime.datetime(2026, 7, 15, 12, 0, tzinfo=datetime.UTC)
    return int(tz.utcoffset(jan).total_seconds()), int(
        tz.utcoffset(jul).total_seconds()
    )


def _pick_best_fallback_city(
    iana: str,
    zone_entry: ZoneTabEntry | None,
    cities: list[CityRecord],
    city_offsets: list[tuple[int, int]],
    canonical_by_iana: dict[str, int],
) -> int:
    if iana in canonical_by_iana:
        return canonical_by_iana[iana]
    target_offsets = _offset_pair(iana)

    def score(idx: int) -> tuple[int, int, int, int, float, int]:
        city = cities[idx]
        c_off = city_offsets[idx]
        exact_pair = 0 if c_off == target_offsets else 1
        exact_winter = 0 if c_off[0] == target_offsets[0] else 1
        std_diff = abs(c_off[0] - target_offsets[0]) + abs(c_off[1] - target_offsets[1])
        same_country = (
            0 if (zone_entry and city.country_code == zone_entry.country_code) else 1
        )
        dist = (
            _haversine_km(zone_entry.lat, zone_entry.lon, city.lat, city.lon)
            if zone_entry
            else 0.0
        )
        return (exact_pair, exact_winter, std_diff, same_country, dist, idx)

    return min(range(len(cities)), key=score)


def _build_iana_fallbacks(
    cities: list[CityRecord], zone_entries: list[ZoneTabEntry]
) -> list[tuple[str, int]]:
    canonical_by_iana: dict[str, int] = {}
    for idx, city in enumerate(cities):
        canonical_by_iana.setdefault(city.iana, idx)

    city_offsets = [_offset_pair(city.iana) for city in cities]
    by_iana = {entry.iana: entry for entry in zone_entries}
    all_zones = sorted(set(by_iana) | set(LEGACY_TIMEZONE_LINKS))
    fallbacks: list[tuple[str, int]] = []
    for iana in all_zones:
        if iana in canonical_by_iana:
            continue
        link_target = LEGACY_TIMEZONE_LINKS.get(iana)
        if link_target and link_target in canonical_by_iana:
            fallbacks.append((iana, canonical_by_iana[link_target]))
            continue
        resolved_target = link_target or iana
        city_idx = _pick_best_fallback_city(
            resolved_target,
            by_iana.get(resolved_target),
            cities,
            city_offsets,
            canonical_by_iana,
        )
        fallbacks.append((iana, city_idx))
    return fallbacks


def _render_map_payload_swift(
    b64_payload: str, ring_count: int, vertex_count: int
) -> str:
    wrapped = [
        b64_payload[idx : idx + BASE64_WRAP_COLS]
        for idx in range(0, len(b64_payload), BASE64_WRAP_COLS)
    ]
    body = "\\\n".join(f"    {line}" for line in wrapped)
    return (
        MAP_PAYLOAD_SWIFT_TEMPLATE.replace("__RING_COUNT__", str(ring_count))
        .replace("__VERTEX_COUNT__", str(vertex_count))
        .replace("__PACKED_BODY__", body)
    )


def _pack_catalog_payload(
    cities: list[CityRecord], fallbacks: list[tuple[str, int]]
) -> str:
    lines: list[str] = []
    for c in cities:
        lat_q = round(c.lat * COORD_SCALE)
        lon_q = round(c.lon * COORD_SCALE)
        lines.append(
            f"{c.id}|{c.name}|{c.country}|{c.country_code}|{c.iana}|{lat_q}|{lon_q}|{c.aliases}"
        )
    lines.append("#IANA")
    for iana, city_idx in fallbacks:
        lines.append(f"{iana}|{city_idx}")
    return "\n".join(lines)


def _render_catalog_data_swift(
    cities: list[CityRecord], fallbacks: list[tuple[str, int]]
) -> str:
    payload = _pack_catalog_payload(cities, fallbacks)
    indented = "\n".join(f"    {line}" for line in payload.splitlines())
    return (
        CATALOG_DATA_SWIFT_TEMPLATE.replace("__CITY_COUNT__", str(len(cities)))
        .replace("__FALLBACK_COUNT__", str(len(fallbacks)))
        .replace("__PACKED_CATALOG__", indented)
    )


def _parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Generate WorldClockMapPayload.swift and WorldClockCatalogData.swift."
    )
    source_group = parser.add_mutually_exclusive_group(required=True)
    source_group.add_argument(
        "--fetch",
        action="store_true",
        help="Download pinned Natural Earth 110m v5.1.2 GeoJSON over HTTPS and verify SHA-256.",
    )
    source_group.add_argument(
        "--land-geojson",
        type=Path,
        help="Path to a local Natural Earth ne_110m_land.geojson file.",
    )
    source_group.add_argument(
        "--catalog-only",
        action="store_true",
        help="Regenerate only WorldClockCatalogData.swift without reading Natural Earth polygons.",
    )
    parser.add_argument(
        "--zone-tab",
        type=Path,
        default=DEFAULT_ZONE_TAB,
        help="Path to zone.tab (default: /usr/share/zoneinfo/zone.tab).",
    )
    parser.add_argument(
        "--cities-table",
        type=Path,
        default=DEFAULT_CITIES_TABLE,
        help="Path to pipe-delimited curated cities table.",
    )
    return parser.parse_args(argv)


def _write_atomic(target: Path, content: str) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp_path: str | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=target.parent,
            prefix=f".{target.stem}.",
            suffix=".tmp",
            delete=False,
        ) as handle:
            tmp_path = handle.name
            handle.write(content)
            handle.flush()
            os.fchmod(handle.fileno(), 0o644)
        os.replace(tmp_path, target)
    except Exception:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
        raise


def main(argv: list[str]) -> int:
    args = _parse_args(argv)
    repo_root = Path(__file__).resolve().parent.parent
    out_dir = repo_root / "Sources" / "SweetMX" / "WorldClock"
    try:
        cities = _validate_cities(args.cities_table)
        zone_entries = _load_zone_tab(args.zone_tab)
        fallbacks = _build_iana_fallbacks(cities, zone_entries)
        catalog_data_swift = _render_catalog_data_swift(cities, fallbacks)

        if not args.catalog_only:
            geojson_bytes = (
                _fetch_natural_earth_bytes(NATURAL_EARTH_URL)
                if args.fetch
                else _read_local_geojson(args.land_geojson)
            )
            rings = _extract_land_rings(geojson_bytes)
            b64_payload = _encode_rings_base64(rings)
            vertex_count = sum(len(ring) for ring in rings)
            map_payload_swift = _render_map_payload_swift(
                b64_payload, len(rings), vertex_count
            )
            _write_atomic(out_dir / "WorldClockCatalogData.swift", catalog_data_swift)
            _write_atomic(out_dir / "WorldClockMapPayload.swift", map_payload_swift)
            print(
                f"Generated WorldClockMapPayload.swift ({len(b64_payload)} B packed, {len(rings)} rings) "
                f"and WorldClockCatalogData.swift ({len(cities)} cities, {len(fallbacks)} IANA fallbacks)"
            )
        else:
            _write_atomic(out_dir / "WorldClockCatalogData.swift", catalog_data_swift)
            print(
                f"Generated WorldClockCatalogData.swift ({len(cities)} cities, {len(fallbacks)} IANA fallbacks)"
            )
    except (OSError, ValueError, RuntimeError, json.JSONDecodeError) as exc:
        print(f"generate-world-clock-data: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
