"""
Spatial matching of voters to college campuses.

Two passes, each producing one row per (voter, campus) match:

1. On campus: the voter's registration point falls inside the campus polygon.
2. Buffer: the voter's registration point falls inside a circle of
   `radius_miles` drawn around the campus's center.

A voter can match more than one campus, and can show up in both passes for
the same campus. Precinct-level de-duplication and the final "On Campus" /
"Buffer" assignment happen in SQL (see ../sql), where it is cheap to do across
the whole country.
"""

from __future__ import annotations

from typing import Callable, Iterable

import geopandas as gpd
import pandas as pd
from shapely.validation import make_valid

# Lat/long as stored on the voter file.
GEOGRAPHIC_CRS = "EPSG:4326"

# CONUS Albers Equal Area. Units are meters, so circles drawn here are real
# circles with a real radius. Drawing a "1.5 mile" buffer in EPSG:4326 would
# give a squashed oval whose size depends on latitude.
# Note: 5070 is built for the lower 48; AK and HI are distorted. For those,
# swap in EPSG:3338 (Alaska) or a UTM zone for Hawaii.
PROJECTED_CRS = "EPSG:5070"

METERS_PER_MILE = 1609.344


def load_campus_shapes(path: str) -> gpd.GeoDataFrame:
    """Load campus boundary polygons and repair any invalid geometry.

    Shapefile and GeoJSON exports often contain self-intersecting polygons.
    `make_valid` redraws them so spatial joins don't silently drop campuses.
    """
    campuses = gpd.read_file(path)
    if campuses.crs is None:
        campuses = campuses.set_crs(GEOGRAPHIC_CRS)
    campuses["geometry"] = campuses.geometry.apply(make_valid)
    return campuses


def voters_to_points(
    voters: pd.DataFrame,
    lat_col: str = "reg_latitude",
    lon_col: str = "reg_longitude",
) -> gpd.GeoDataFrame:
    """Turn a plain voter DataFrame into a GeoDataFrame of points."""
    return gpd.GeoDataFrame(
        voters,
        geometry=gpd.points_from_xy(voters[lon_col], voters[lat_col]),
        crs=GEOGRAPHIC_CRS,
    )


def find_on_campus(
    voters: gpd.GeoDataFrame, campuses: gpd.GeoDataFrame
) -> pd.DataFrame:
    """Voters whose registration point is inside a campus polygon.

    Returns one row per (voter, campus) match, geometry dropped so the
    result can be written straight to a warehouse table.
    """
    if voters.crs != campuses.crs:
        voters = voters.to_crs(campuses.crs)

    matched = gpd.sjoin(voters, campuses, how="inner", predicate="within")
    matched = pd.DataFrame(matched.drop(columns=["geometry", "index_right"]))
    matched["precinct_status"] = "On Campus"
    return matched


def find_in_buffer(
    voters: gpd.GeoDataFrame,
    campuses: gpd.GeoDataFrame,
    radius_miles: float,
) -> pd.DataFrame:
    """Voters within `radius_miles` of each campus's center.

    `campuses` can hold polygons (the centroid is used as the center) or
    points, e.g. geocoded addresses for schools whose polygon is missing.
    """
    radius_m = radius_miles * METERS_PER_MILE

    # Reproject *before* taking centroids: a centroid computed in lat/long
    # is slightly off, and the buffer has to be drawn in meters anyway.
    centers = campuses.to_crs(PROJECTED_CRS).copy()
    centers["geometry"] = centers.geometry.centroid.buffer(radius_m)

    voters_m = voters.to_crs(PROJECTED_CRS)
    matched = gpd.sjoin(voters_m, centers, how="inner", predicate="within")
    matched = pd.DataFrame(matched.drop(columns=["geometry", "index_right"]))
    matched["precinct_status"] = "Buffer"
    return matched


def run_in_chunks(
    load_chunk: Callable[[str], pd.DataFrame],
    chunks: Iterable[str],
    campuses: gpd.GeoDataFrame,
    radius_miles: float,
) -> tuple[pd.DataFrame, pd.DataFrame]:
    """Run both passes one chunk of voters at a time.

    The national youth voter file is too big to hold in memory next to
    ~5,700 campus polygons, so voters are pulled one chunk (e.g. one state)
    at a time. `load_chunk(chunk)` should return a DataFrame with
    reg_latitude / reg_longitude columns for that chunk.
    """
    on_campus_parts, buffer_parts = [], []
    for chunk in chunks:
        points = voters_to_points(load_chunk(chunk))
        on_campus_parts.append(find_on_campus(points, campuses))
        buffer_parts.append(find_in_buffer(points, campuses, radius_miles))
        del points  # let the chunk go before loading the next one

    return (
        pd.concat(on_campus_parts, ignore_index=True),
        pd.concat(buffer_parts, ignore_index=True),
    )
