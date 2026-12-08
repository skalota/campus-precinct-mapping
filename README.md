# Campus Precinct Mapping

Which voting precincts are "on campus" for every college in the US?

Youth voter programs organize campus by campus, but elections are counted precinct by precinct, and precinct lines ignore campus lines. To set goals and report results per school, you need a reliable map from **campus → precincts**. Nobody publishes one, so this pipeline builds it from three ingredients:

- **Campus boundary polygons** for ~5,700 US colleges (public dataset)
- **Geocoded registration addresses** for every registered 18–29 year old on a national voter file
- **Precinct IDs** on that voter file

It labels each precinct near a campus as **On Campus** or **Buffer** (near enough to matter, e.g. off-campus student housing) and attaches youth registration, turnout and demographic stats to each one.

![Demo: synthetic voters matched to campus polygons and buffer circles](docs/demo_map.png)

*The demo on synthetic data. Blue voters are inside a campus polygon, orange are inside the 1.5-mile buffer, grey are neither.*

## How it works

```mermaid
flowchart LR
    VF[(Voter file<br/>18–29, registered)] -->|sql/01<br/>one chunk of states at a time| PY
    CS[Campus polygons] --> PY
    subgraph PY [Python · geopandas]
        A[Point-in-polygon<br/>→ On Campus]
        B[Point-in-circle<br/>1.5 mi from center<br/>→ Buffer]
    end
    PY --> S2[sql/02<br/>combine + dedupe<br/>one row per voter × campus]
    S2 --> S3[sql/03<br/>roll up to precincts<br/>apply assignment rules]
    S3 --> OUT[(campus_precincts)]
    S3 -.->|campuses with<br/>no matches| GC[Geocode address<br/>wider radius]
    GC -.-> S2
```

1. **Pull voters** (`sql/01_youth_voters.sql`): registered 18–29 year olds with lat/long, a few states at a time.
2. **Spatial match** (`campus_precincts/spatial.py`)
   - *On campus:* point-in-polygon join of voters against campus shapes.
   - *Buffer:* a circle of fixed radius around each campus's center, then point-in-circle.
3. **Combine** (`sql/02_voters_on_or_near_campus.sql`): one row per voter per campus. When a voter is in both, the On Campus row wins.
4. **Assign precincts** (`sql/03_campus_precincts.sql`): roll up to campus × precinct, pull whole-precinct stats from the voter file, and apply the rules below.
5. **Catch misses** (`campus_precincts/geocode.py`): campuses that matched nothing get their street address geocoded (US Census geocoder) and a wider buffer, and the next run folds them in.

### Assignment rules

| # | Rule | Why |
|---|------|-----|
| 1 | Any voter inside the campus polygon → precinct is **On Campus**, otherwise **Buffer** | The direct geographic signal |
| 2 | More than 60% of the precinct's registered voters are 18–29 → **On Campus** | Precinct lines don't follow campus lines. A 60%+ youth precinct is a dorm precinct in practice, even when its voters sit just outside the polygon |
| 3 | A campus matched only one precinct → it's **On Campus** | Nothing to compare it against |
| 4 | Drop campuses with 250 or fewer students (unknown enrollment is kept) | Too small to organize or report on |
| 5 | A campus with no On Campus precinct promotes its highest-youth-share Buffer precinct | Every school gets an "on campus" number, so reports stay consistent across schools |
| 6 | Drop Buffer precincts where youth are under 22.6% of registered voters | Near campus, but not really a student precinct |

## Design decisions worth calling out

- **Equal-area projection for buffers.** Voter coordinates come in EPSG:4326 (lat/long). A "1.5 mile" circle drawn there is really an oval whose size changes with latitude. Buffers are drawn in EPSG:5070 (CONUS Albers, in meters), and centroids are taken *after* reprojecting.
- **Repairing geometry.** Real campus shapefiles contain self-intersecting polygons that make spatial joins silently drop campuses. `shapely.make_valid` fixes them on load.
- **Chunking for memory.** Tens of millions of voter points against 5,700 polygons won't fit in one in-memory join. `run_in_chunks` processes a few states at a time and concatenates the results.
- **Bytes through pandas.** The precinct ID on the voter file is `BYTES`, which pandas mangles. It travels through Python as a hex string and is turned back into bytes with `FROM_HEX()` in SQL.
- **Business rules live in SQL, not Python.** Python only answers the geometric question: is this point in this shape. Dedupe, precinct roll-ups and business rules run in the warehouse, where they're cheap, easy to read and easy to change.
- **"Missing" campuses usually aren't broken.** At first it looked like bad shapes. Widening the radius around the geocoded address showed most were rural or commuter campuses with no registered voters nearby. Geocoded addresses can also be P.O. boxes off campus, so spot-check those on a map.

## Run the demo

The demo uses synthetic campuses and randomly placed fake voters, so no voter file is needed.

```bash
pip install -r requirements.txt
python examples/demo.py
```

```
4,000 synthetic voters

precinct_status           Buffer  On Campus
NAME
Example State University    1035        386
Sample Community College     361          6
```

## Running it for real

The SQL is written for BigQuery. Replace `{project}`, `{dataset}` and `{voter_dataset}` with your own, and map the generic voter-file columns (`voter_id`, `reg_latitude`, `precinct_id`, `registration_status`, `race`, `voted_2024_general`, …) to your vendor's schema.

```python
from campus_precincts import load_campus_shapes, run_in_chunks

campuses = load_campus_shapes("campus_shapes.geojson")
state_chunks = [...]  # e.g. lists of states sized to your machine's memory

on_campus, buffer = run_in_chunks(
    load_chunk=lambda states: run_query("sql/01_youth_voters.sql", states=states),
    chunks=state_chunks,
    campuses=campuses,
    radius_miles=1.5,
)
# write both back to the warehouse, then run sql/02 and sql/03
```

## About this repo

This is a cleaned-up version of a pipeline I built and run in production on a national voter file. No voter data, campus target lists or internal table names are included. Organization-specific targeting fields have been removed, and the voter-file columns have been renamed to generic names.

**Stack:** Python · geopandas · shapely · BigQuery SQL · US Census Geocoder
