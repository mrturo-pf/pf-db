-- Contribution caps check (IMP-052). Raises on the first problem; silent when the table is right.
-- Run against a database where db/02_seed_base.sql was applied (scripts/check_contribution_caps.sh).
--
-- Yearly update: add the new row to db/02_seed_base.sql AND to the expected list below, typed from the
-- official resolution (never copy it from the seed), and extend the last closed row. Debt: the selection
-- rule in the last query copies pf-svc-income payroll_repository_shared.py (valid_from <= date and
-- valid_to is null or >= date); if that rule changes, update this copy.
DO $check$
DECLARE
    bad TEXT;
BEGIN
    CREATE TEMP TABLE expected_caps (
        cap_type contribution_cap_type, valid_from DATE, valid_to DATE, value_uf NUMERIC
    ) ON COMMIT DROP;
    INSERT INTO expected_caps VALUES
        ('pension_health'::contribution_cap_type, DATE '2018-01-01', DATE '2018-12-31', 78.3000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2019-01-01', DATE '2019-01-31', 79.3000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2019-02-01', DATE '2019-12-31', 79.2000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2020-01-01', DATE '2020-12-31', 80.2000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2021-01-01', DATE '2021-01-31', 81.7000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2021-02-01', DATE '2021-12-31', 81.6000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2022-01-01', DATE '2022-12-31', 81.6000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2023-01-01', DATE '2023-12-31', 81.6000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2024-01-01', DATE '2024-12-31', 84.3000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2025-01-01', DATE '2025-12-31', 87.8000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2026-01-01', DATE '2026-01-31', 89.9000::NUMERIC),
        ('pension_health'::contribution_cap_type, DATE '2026-02-01', DATE '2026-12-31', 90.0000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2018-01-01', DATE '2018-12-31', 117.5000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2019-01-01', DATE '2019-01-31', 119.0000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2019-02-01', DATE '2019-12-31', 118.9000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2020-01-01', DATE '2020-01-31', 120.3000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2020-02-01', DATE '2020-12-31', 120.4000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2021-01-01', DATE '2021-01-31', 122.7000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2021-02-01', DATE '2021-12-31', 122.6000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2022-01-01', DATE '2022-12-31', 122.6000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2023-01-01', DATE '2023-12-31', 122.6000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2024-01-01', DATE '2024-12-31', 126.6000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2025-01-01', DATE '2025-01-31', 131.8000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2025-02-01', DATE '2025-12-31', 131.9000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2026-01-01', DATE '2026-01-31', 135.1000::NUMERIC),
        ('unemployment'::contribution_cap_type, DATE '2026-02-01', DATE '2026-12-31', 135.2000::NUMERIC);

    -- 1. each type has rows, starting on the coverage start (2018-01-01)
    FOR bad IN
        SELECT t::TEXT FROM unnest(enum_range(NULL::contribution_cap_type)) AS t
        WHERE NOT EXISTS (SELECT 1 FROM "INC_CNTRB_CAP" c WHERE c.cap_type = t)
    LOOP
        RAISE EXCEPTION 'caps: type % has no rows', bad;
    END LOOP;
    FOR bad IN
        SELECT cap_type::TEXT FROM "INC_CNTRB_CAP" GROUP BY cap_type HAVING MIN(valid_from) <> DATE '2018-01-01'
    LOOP
        RAISE EXCEPTION 'caps: type % does not start on 2018-01-01', bad;
    END LOOP;

    -- 2. ranges are well formed and closed (no open row: the last row fails closed on purpose)
    FOR bad IN
        SELECT cap_type::TEXT || ' ' || valid_from FROM "INC_CNTRB_CAP" WHERE valid_to IS NULL OR valid_to < valid_from
    LOOP
        RAISE EXCEPTION 'caps: open or inverted range at %', bad;
    END LOOP;

    -- 3. consecutive ranges are contiguous (no gap, no overlap)
    FOR bad IN
        SELECT cap_type::TEXT || ' ' || valid_to || ' -> ' || next_from
        FROM (
            SELECT cap_type, valid_to,
                   LEAD(valid_from) OVER (PARTITION BY cap_type ORDER BY valid_from) AS next_from
            FROM "INC_CNTRB_CAP"
        ) r
        WHERE next_from IS NOT NULL AND next_from <> valid_to + 1
    LOOP
        RAISE EXCEPTION 'caps: gap or overlap at %', bad;
    END LOOP;

    -- 4. exactly the expected rows (count, then both ends of every range with the selection rule)
    IF (SELECT COUNT(*) FROM "INC_CNTRB_CAP") <> (SELECT COUNT(*) FROM expected_caps) THEN
        RAISE EXCEPTION 'caps: % rows, % expected',
            (SELECT COUNT(*) FROM "INC_CNTRB_CAP"), (SELECT COUNT(*) FROM expected_caps);
    END IF;
    FOR bad IN
        SELECT e.cap_type::TEXT || ' ' || d::DATE || ' expected ' || e.value_uf
        FROM expected_caps e
        CROSS JOIN LATERAL (VALUES (e.valid_from), (e.valid_to)) AS dates(d)
        WHERE (
            SELECT COUNT(*) FROM "INC_CNTRB_CAP" c
            WHERE c.cap_type = e.cap_type AND c.valid_from <= dates.d
              AND (c.valid_to IS NULL OR c.valid_to >= dates.d) AND c.value_uf = e.value_uf
        ) <> 1
    LOOP
        RAISE EXCEPTION 'caps: wrong value at %', bad;
    END LOOP;
END
$check$;
