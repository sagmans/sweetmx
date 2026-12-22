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
import datetime
import json
import math
import os
import re
import sys
import tempfile
import zoneinfo
from dataclasses import dataclass
from pathlib import Path

from world_clock_land_map import (
    COORD_SCALE,
    build_map_payload_swift,
    read_bounded_regular_file,
)

MAX_TEXT_INPUT_BYTES = 1 * 1024 * 1024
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
    raw_bytes = read_bounded_regular_file(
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
    raw_bytes = read_bounded_regular_file(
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


def _offset_seconds(tz: zoneinfo.ZoneInfo, moment: datetime.datetime) -> int:
    offset = tz.utcoffset(moment)
    if offset is None:
        raise ValueError(
            f"timezone {tz.key} has no UTC offset for {moment.isoformat()}"
        )
    return int(offset.total_seconds())


def _offset_pair(iana: str) -> tuple[int, int]:
    tz = zoneinfo.ZoneInfo(iana)
    jan = datetime.datetime(2026, 1, 15, 12, 0, tzinfo=datetime.UTC)
    jul = datetime.datetime(2026, 7, 15, 12, 0, tzinfo=datetime.UTC)
    return _offset_seconds(tz, jan), _offset_seconds(tz, jul)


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
            map_payload_swift, packed_bytes, ring_count = build_map_payload_swift(
                fetch=args.fetch, land_geojson=args.land_geojson
            )
            _write_atomic(out_dir / "WorldClockCatalogData.swift", catalog_data_swift)
            _write_atomic(out_dir / "WorldClockMapPayload.swift", map_payload_swift)
            print(
                f"Generated WorldClockMapPayload.swift ({packed_bytes} B packed, {ring_count} rings) "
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
