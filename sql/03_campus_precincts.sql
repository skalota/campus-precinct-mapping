-- Step 3: roll voters up to precincts and decide each precinct's status per campus.
--
-- Output: one row per (campus, precinct) with status 'On Campus' or 'Buffer'
-- plus youth registration and turnout stats for the whole precinct.
--
-- Assignment rules, in order:
--   1. A precinct with any voter inside the campus polygon is 'On Campus';
--      otherwise it is 'Buffer'.
--   2. A precinct where more than 60% of registered voters are 18-29 is
--      'On Campus' no matter where its voters fall. Precinct lines don't
--      follow campus lines, and a 60%+ youth precinct is a dorm precinct in practice.
--   3. If a campus matched exactly one precinct, that precinct is 'On Campus'.
--   4. Drop campuses with enrollment of 250 or less (unknown enrollment is kept).
--   5. Every campus gets at least one 'On Campus' precinct: if none qualified,
--      the buffer precinct with the highest youth share is promoted.
--      (Debatable for commuter schools with no housing, but it keeps reporting
--      consistent: every campus has an 'on campus' number.)
--   6. Drop 'Buffer' precincts where youth are under 22.6% of registered voters.
--      They are near campus but not meaningfully student precincts.

CREATE OR REPLACE TABLE `{project}.{dataset}.campus_precincts` AS (

WITH campus_precinct_pairs AS (
  -- one row per (campus, precinct); 'On Campus' beats 'Buffer' (rule 1)
  SELECT
    campus_id, campus_name, campus_state,
    IF(campus_enrollment = -999, NULL, campus_enrollment) AS campus_enrollment, -- -999 = unknown in the source data
    campus_congressional_district, campus_state_house_district,
    campus_state_senate_district, campus_county,
    precinct_id,
    precinct_status
  FROM `{project}.{dataset}.voters_on_or_near_campus`
  WHERE precinct_id IS NOT NULL
  QUALIFY ROW_NUMBER() OVER (
    PARTITION BY campus_id, precinct_id
    ORDER BY IF(precinct_status = 'On Campus', 0, 1)
  ) = 1
),

voter_file AS (
  SELECT
    vf.*,
    COALESCE(
      vf.age,
      DATE_DIFF(CURRENT_DATE(), COALESCE(vf.dob_state_file, vf.dob_vendor), YEAR)
    ) AS age_calc
  FROM `{project}.{voter_dataset}.voter_file` AS vf
  WHERE vf.precinct_id IN (SELECT precinct_id FROM campus_precinct_pairs)
),

precinct_stats AS (
  -- whole-precinct stats: everyone in the precinct, not just matched voters
  SELECT
    precinct_id,
    -- a precinct can carry several name spellings / district codes on the file;
    -- pick one so this join stays one-to-one
    ANY_VALUE(precinct_name)          AS precinct_name,
    ANY_VALUE(congressional_district) AS precinct_congressional_district,
    ANY_VALUE(state_house_district)   AS precinct_state_house_district,
    ANY_VALUE(state_senate_district)  AS precinct_state_senate_district,

    COUNT(DISTINCT voter_id) AS total_people,
    COUNT(DISTINCT IF(registration_status = 'Registered', voter_id, NULL)) AS total_registered,
    COUNT(DISTINCT IF(age_calc BETWEEN 18 AND 29, voter_id, NULL)) AS total_18_29,
    COUNT(DISTINCT IF(registration_status = 'Registered' AND age_calc BETWEEN 18 AND 29, voter_id, NULL)) AS registered_18_29,
    COUNT(DISTINCT IF(voted_2024_general AND age_calc BETWEEN 18 AND 29, voter_id, NULL)) AS voted_2024_18_29,

    -- registered 18-29 by modeled race
    COUNT(DISTINCT IF(registration_status = 'Registered' AND age_calc BETWEEN 18 AND 29 AND race = 'W', voter_id, NULL)) AS registered_18_29_white,
    COUNT(DISTINCT IF(registration_status = 'Registered' AND age_calc BETWEEN 18 AND 29 AND race = 'B', voter_id, NULL)) AS registered_18_29_black,
    COUNT(DISTINCT IF(registration_status = 'Registered' AND age_calc BETWEEN 18 AND 29 AND race = 'H', voter_id, NULL)) AS registered_18_29_hispanic,
    COUNT(DISTINCT IF(registration_status = 'Registered' AND age_calc BETWEEN 18 AND 29 AND race = 'A', voter_id, NULL)) AS registered_18_29_aapi,
    COUNT(DISTINCT IF(registration_status = 'Registered' AND age_calc BETWEEN 18 AND 29 AND race = 'N', voter_id, NULL)) AS registered_18_29_native_american,
    COUNT(DISTINCT IF(registration_status = 'Registered' AND age_calc BETWEEN 18 AND 29 AND race = 'M', voter_id, NULL)) AS registered_18_29_multiracial,
    COUNT(DISTINCT IF(registration_status = 'Registered' AND age_calc BETWEEN 18 AND 29 AND race = 'O', voter_id, NULL)) AS registered_18_29_other,
    COUNT(DISTINCT IF(registration_status = 'Registered' AND age_calc BETWEEN 18 AND 29 AND race = 'U', voter_id, NULL)) AS registered_18_29_uncoded
  FROM voter_file
  GROUP BY precinct_id
),

with_stats AS (
  SELECT
    p.* EXCEPT (precinct_status),
    s.* EXCEPT (precinct_id),
    -- kept numeric on purpose: rule 5 sorts on it, and '9.5%' sorts above '45.0%' as text
    SAFE_DIVIDE(s.registered_18_29, s.total_registered) AS youth_share_of_registered,
    SAFE_DIVIDE(s.voted_2024_18_29, s.registered_18_29) AS youth_turnout_2024,
    CASE
      WHEN SAFE_DIVIDE(s.registered_18_29, s.total_registered) > 0.60 THEN 'On Campus'  -- rule 2
      ELSE p.precinct_status
    END AS precinct_status
  FROM campus_precinct_pairs AS p
  LEFT JOIN precinct_stats AS s USING (precinct_id)
),

single_precinct_campuses AS (  -- rule 3
  SELECT campus_id
  FROM with_stats
  GROUP BY campus_id
  HAVING COUNT(*) = 1
),

rule_3 AS (
  SELECT
    w.* REPLACE (
      IF(w.campus_id IN (SELECT campus_id FROM single_precinct_campuses), 'On Campus', w.precinct_status)
        AS precinct_status
    )
  FROM with_stats AS w
),

big_enough AS (  -- rule 4
  SELECT *
  FROM rule_3
  WHERE campus_enrollment IS NULL OR campus_enrollment > 250
),

campuses_without_on_campus AS (  -- rule 5
  SELECT campus_id
  FROM big_enough
  GROUP BY campus_id
  HAVING COUNTIF(precinct_status = 'On Campus') = 0
),

promoted AS (
  SELECT
    b.* REPLACE (
      IF(
        b.campus_id IN (SELECT campus_id FROM campuses_without_on_campus)
          AND ROW_NUMBER() OVER (
                PARTITION BY b.campus_id
                ORDER BY b.youth_share_of_registered DESC, b.registered_18_29 DESC
              ) = 1,
        'On Campus',
        b.precinct_status
      ) AS precinct_status
    )
  FROM big_enough AS b
)

SELECT
  *,
  'automated' AS selection_process,
  CURRENT_TIMESTAMP() AS last_updated
FROM promoted
WHERE NOT (precinct_status = 'Buffer' AND youth_share_of_registered < 0.226)  -- rule 6
);
