"""
Run the spatial matching on synthetic data and draw a map.

Everything here is made up: two fake campuses and randomly scattered
"voters". No real people, places, or voter file needed.

    pip install -r requirements.txt
    python examples/demo.py
"""

from pathlib import Path
import sys

import geopandas as gpd
import numpy as np
import pandas as pd
from shapely.geometry import Point, Polygon

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from campus_precincts import find_in_buffer, find_on_campus, voters_to_points  # noqa: E402

rng = np.random.default_rng(42)
OUT = Path(__file__).parent / "output"
OUT.mkdir(exist_ok=True)

# --- two fake campuses, drawn in meters (EPSG:5070) then converted to lat/long
def blob(cx, cy, r, n=12, wobble=0.25):
    """An irregular polygon, roughly campus-shaped."""
    angles = np.linspace(0, 2 * np.pi, n, endpoint=False)
    radii = r * (1 + rng.uniform(-wobble, wobble, n))
    return Polygon(zip(cx + radii * np.cos(angles), cy + radii * np.sin(angles)))

# arbitrary spot in the middle of the lower 48
cx, cy = 300_000, 1_700_000
campuses = gpd.GeoDataFrame(
    {
        "UNIQUEID": [1, 2],
        "NAME": ["Example State University", "Sample Community College"],
        "TOT_ENROLL": [31000, 4200],
    },
    geometry=[blob(cx, cy, 900), blob(cx + 3500, cy + 1200, 350)],
    crs="EPSG:5070",
).to_crs("EPSG:4326")

# --- fake voters: dense near the big campus, sparse everywhere else
n_near, n_far = 1500, 2500
near = rng.normal(0, 1300, size=(n_near, 2)) + [cx, cy]
far = rng.uniform(-6000, 9000, size=(n_far, 2)) + [cx, cy]
xy = np.vstack([near, far])
pts = gpd.GeoSeries([Point(x, y) for x, y in xy], crs="EPSG:5070").to_crs("EPSG:4326")

voters = pd.DataFrame(
    {
        "voter_id": [f"V{i:05d}" for i in range(len(pts))],
        "reg_latitude": pts.y.values,
        "reg_longitude": pts.x.values,
        "age": rng.integers(18, 30, len(pts)),
    }
)

# --- the two passes
points = voters_to_points(voters)
on_campus = find_on_campus(points, campuses)
buffer = find_in_buffer(points, campuses, radius_miles=1.5)

# a voter inside a campus is also inside its circle; keep the 'On Campus' row
# (the SQL in sql/02 does the same thing at scale)
combined = (
    pd.concat([on_campus, buffer], ignore_index=True)
    .assign(_order=lambda d: (d.precinct_status != "On Campus").astype(int))
    .sort_values("_order")
    .drop_duplicates(["voter_id", "UNIQUEID"])
    .drop(columns="_order")
)

print(f"{len(voters):,} synthetic voters\n")
print(
    combined.groupby(["NAME", "precinct_status"])
    .size()
    .unstack(fill_value=0)
    .to_string()
)

# --- map
try:
    import matplotlib.pyplot as plt
except ImportError:
    sys.exit("\n(install matplotlib to draw the map)")

campuses_m = campuses.to_crs("EPSG:5070")
circles = campuses_m.geometry.centroid.buffer(1.5 * 1609.344)
pts_m = points.to_crs("EPSG:5070")
status = (
    combined.drop_duplicates("voter_id")
    .set_index("voter_id")["precinct_status"]
    .reindex(voters.voter_id)
    .fillna("Neither")
    .values
)

fig, ax = plt.subplots(figsize=(8, 7))
colors = {"Neither": "#cfcfcf", "Buffer": "#e89f3c", "On Campus": "#2a6fdb"}
for label in ["Neither", "Buffer", "On Campus"]:
    m = status == label
    pts_m[m].plot(ax=ax, markersize=4, color=colors[label], label=label)
circles.boundary.plot(ax=ax, color="#e89f3c", linestyle="--", linewidth=1)
campuses_m.boundary.plot(ax=ax, color="#1b1b1b", linewidth=1.5)
ax.set_title("Synthetic voters matched to campus (solid) and 1.5 mi buffer (dashed)")
ax.legend(loc="lower right", markerscale=3)
ax.set_axis_off()
fig.tight_layout()
fig.savefig(OUT / "demo_map.png", dpi=150)
print(f"\nmap saved to {OUT / 'demo_map.png'}")
