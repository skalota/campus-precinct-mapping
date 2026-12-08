-- Step 2: combine the Python outputs into one row per (voter, campus).
--
-- Inputs, written back from Python:
--   voters_on_campus          voter is inside the campus polygon
--   voters_in_buffer          voter is within the radius of the campus center
--   voters_in_fallback_buffer same, around the geocoded address of campuses
--                             that matched nothing on the first run
--
-- A voter can appear once per campus they match: inside one campus and in
-- the buffer of three others means four rows.
--
-- The fallback table is built from campuses this pipeline *missed* last time,
-- so the first run reads an empty table and a second run fills the gaps.

CREATE OR REPLACE TABLE `{project}.{dataset}.voters_on_or_near_campus` AS (

WITH combined AS (
  SELECT voter_id, age, reg_latitude, reg_longitude, precinct_id_hex,
         'On Campus' AS precinct_status,
         CAST(UNIQUEID AS STRING) AS campus_id, NAME AS campus_name,
         STATE AS campus_state, CAST(TOT_ENROLL AS INT64) AS campus_enrollment
  FROM `{project}.{dataset}.voters_on_campus`

  UNION ALL

  SELECT voter_id, age, reg_latitude, reg_longitude, precinct_id_hex,
         'Buffer', CAST(UNIQUEID AS STRING), NAME, STATE, CAST(TOT_ENROLL AS INT64)
  FROM `{project}.{dataset}.voters_in_buffer`

  UNION ALL

  SELECT voter_id, age, reg_latitude, reg_longitude, precinct_id_hex,
         'Buffer', CAST(UNIQUEID AS STRING), NAME, STATE, CAST(TOT_ENROLL AS INT64)
  FROM `{project}.{dataset}.voters_in_fallback_buffer`
),

-- Anyone inside a campus polygon is also inside that campus's buffer circle.
-- Keep only the 'On Campus' row for each (voter, campus).
deduped AS (
  SELECT *
  FROM combined
  QUALIFY ROW_NUMBER() OVER (
    PARTITION BY voter_id, campus_id
    ORDER BY IF(precinct_status = 'On Campus', 0, 1)
  ) = 1
)

-- campus_political_divisions comes from running each campus through the
-- Google Civic Information API (separate job), so results can be rolled up
-- by the districts the campus itself sits in, not just its precincts.
SELECT
  d.* EXCEPT (precinct_id_hex),
  FROM_HEX(d.precinct_id_hex) AS precinct_id,
  pd.congressional_district AS campus_congressional_district,
  pd.state_house_district   AS campus_state_house_district,
  pd.state_senate_district  AS campus_state_senate_district,
  pd.county_name            AS campus_county
FROM deduped AS d
LEFT JOIN `{project}.{dataset}.campus_political_divisions` AS pd
  ON d.campus_id = CAST(pd.campus_id AS STRING)
);
