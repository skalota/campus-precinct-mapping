-- Step 1: pull registered 18-29 year olds with a geocoded registration address.
--
-- Run once per chunk of states (@states) to keep the Python side within memory:
-- the full national list next to ~5,700 campus polygons is too big for one pass.
--
-- precinct_id is a BYTES column. pandas mangles raw bytes on the round trip,
-- so it travels through Python as a hex string and is converted back with
-- FROM_HEX() in step 2.

WITH voters AS (
  SELECT
    vf.voter_id,
    vf.reg_latitude,
    vf.reg_longitude,
    vf.precinct_id,
    -- age is missing for some records; fall back to the best available DOB
    COALESCE(
      vf.age,
      DATE_DIFF(CURRENT_DATE(), COALESCE(vf.dob_state_file, vf.dob_vendor), YEAR)
    ) AS age
  FROM `{project}.{voter_dataset}.voter_file` AS vf
  WHERE vf.reg_state IN UNNEST(@states)
    AND vf.registration_status = 'Registered'
    AND vf.reg_latitude IS NOT NULL
)

SELECT
  voter_id,
  reg_latitude,
  reg_longitude,
  age,
  TO_HEX(precinct_id) AS precinct_id_hex
FROM voters
WHERE age BETWEEN 18 AND 29;
