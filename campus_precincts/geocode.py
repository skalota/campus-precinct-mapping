"""
Fallback for campuses the polygon pass misses.

Some campuses come back with no precincts at all. Usually the shape is fine:
the school is rural or commuter-only and nobody is registered close to it.
For those, we geocode the school's street address with the free US Census
geocoder and run the buffer pass again around that point with a wider radius.

Caution: some listed addresses are P.O. boxes or administrative offices away
from the campus itself, so spot-check the results on a map.
"""

from __future__ import annotations

import time

import geopandas as gpd
import pandas as pd
import requests

CENSUS_URL = "https://geocoding.geo.census.gov/geocoder/locations/address"


def geocode_census(
    address: str, city: str, state: str, zip5: str, timeout: int = 30
) -> tuple[float | None, float | None]:
    """Return (lat, lon) for a US street address, or (None, None) if no match."""
    params = {
        "street": str(address),
        "city": str(city),
        "state": str(state),
        "zip": str(zip5),
        "benchmark": "Public_AR_Current",
        "format": "json",
    }
    r = requests.get(CENSUS_URL, params=params, timeout=timeout)
    r.raise_for_status()
    matches = r.json().get("result", {}).get("addressMatches", [])
    if not matches:
        return None, None
    coords = matches[0]["coordinates"]
    return coords.get("y"), coords.get("x")


def geocode_schools(
    schools: pd.DataFrame,
    address_cols: tuple[str, str, str, str] = ("ADDRESS", "CITY", "STATE", "ZIP"),
    pause_s: float = 0.1,
) -> gpd.GeoDataFrame:
    """Geocode each school's address and return the ones that matched as points."""
    schools = schools.copy()
    lats, lons = [], []
    for _, row in schools.iterrows():
        lat, lon = geocode_census(*(row[c] for c in address_cols))
        lats.append(lat)
        lons.append(lon)
        time.sleep(pause_s)  # be polite to a free public API

    schools["latitude"] = lats
    schools["longitude"] = lons
    schools = schools.dropna(subset=["latitude", "longitude"])
    return gpd.GeoDataFrame(
        schools,
        geometry=gpd.points_from_xy(schools["longitude"], schools["latitude"]),
        crs="EPSG:4326",
    )
