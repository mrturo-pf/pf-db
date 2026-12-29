-- ============================================================
-- Real / production-like seed data.
-- Applied via: make seed-real  (runs seed-base first)
-- ============================================================

-- ============================================================
-- 0. Owner
-- Every owned row below is written for one EXISTING "USR_USER", chosen by
-- the psql variable seed_owner_uid (its identity_uid); the seed never
-- creates a user. Run it with ON_ERROR_STOP and --single-transaction
-- (make seed-real does), e.g.:
--   psql -v ON_ERROR_STOP=1 --single-transaction -v seed_owner_uid=<uid> -f db/04_seed_real.sql
-- A missing, empty or unknown owner, or a seeded employer name / template id
-- that already belongs to another user, raises before any write.
-- ============================================================
\set ON_ERROR_STOP on
\if :{?seed_owner_uid}
\else
    \set seed_owner_uid ''
\endif
SELECT EXISTS (
    SELECT 1 FROM "USR_USER" WHERE identity_uid = :'seed_owner_uid' AND :'seed_owner_uid' <> ''
) AS seed_owner_ok \gset
\if :seed_owner_ok
\else
    DO $$ BEGIN RAISE EXCEPTION 'seed_owner_uid is missing, empty or unknown: no USR_USER with that identity_uid exists'; END $$;
\endif
SELECT id AS seed_owner_id FROM "USR_USER" WHERE identity_uid = :'seed_owner_uid' \gset

-- INC_EMPLOYER.name and INC_PAY_PDF_TEMPLATE.template_id are globally unique:
-- refuse (echoing no value) instead of silently skipping another user's row.
SELECT EXISTS (
    SELECT 1 FROM "INC_EMPLOYER"
    WHERE name IN ('DALT-CONSULTORES', 'CLINICA-ALEMANA', 'WALMART-CHILE')
      AND "USER_ID" <> :seed_owner_id
) AS seed_employer_clash \gset
\if :seed_employer_clash
    DO $$ BEGIN RAISE EXCEPTION 'seed refused: a seeded employer name already belongs to another user'; END $$;
\endif
SELECT EXISTS (
    SELECT 1 FROM "INC_PAY_PDF_TEMPLATE"
    WHERE template_id = 'walmart-chile-v1' AND "USER_ID" <> :seed_owner_id
) AS seed_template_clash \gset
\if :seed_template_clash
    DO $$ BEGIN RAISE EXCEPTION 'seed refused: a seeded template id already belongs to another user'; END $$;
\endif

-- ============================================================
-- 1. Pension plans — one plan per AFP with real commission rates
-- ============================================================
INSERT INTO "INC_PENS_PLAN" ("USER_ID", institution_id, valid_from, valid_to, additional_rate)
SELECT :seed_owner_id, pi.id, DATE '2024-11-01', NULL, 0.0116
FROM "INC_PENS_INST" pi
WHERE pi.code = 'AFP_PLANVITAL'
  AND NOT EXISTS (
      SELECT 1
      FROM "INC_PENS_PLAN" pp
      WHERE pp."USER_ID"      = :seed_owner_id
        AND pp.institution_id = pi.id
        AND pp.valid_from     = DATE '2024-11-01'
  );

-- ============================================================
-- 2. Health plans
-- ============================================================
-- One-time correction: a prior version of this file inserted an
-- open-ended 'Base' tier at 2024-11-01/5.42 UF, keyed for idempotency on
-- (valid_from, plan_name). The health-additional-uf-mismatch investigation
-- later corrected that same row (Neon id 8 at the time) via UPDATE ...
-- SET valid_from = '2026-03-01' instead of DELETE+INSERT (see
-- pf-svc-income/docs/investigations/health-additional-uf-mismatch.md,
-- Session 4). That silently broke this file's NOT-EXISTS idempotency
-- check: once the real row's valid_from moved away from '2024-11-01',
-- any later deploy re-running this file with the old VALUES list found
-- no conflict and re-inserted the stale, already-fixed-away value --
-- which then double-counts against the correct time-versioned tier below
-- for every period from 2024-11 onward (get_health_plans_overlapping_month()
-- deliberately returns every overlapping plan, so two 'Base' rows both
-- contribute). This DELETE is idempotent and safe to keep permanently.
DELETE FROM "INC_HLTH_PLAN"
WHERE "USER_ID" = :seed_owner_id
  AND plan_name = 'Base'
  AND valid_from = '2024-11-01'
  AND valid_to IS NULL
  AND contracted_uf = 5.42;

INSERT INTO "INC_HLTH_PLAN" ("USER_ID", institution_id, valid_from, valid_to, plan_name, contracted_uf)
SELECT :seed_owner_id, hi.id, entry.valid_from, entry.valid_to, entry.plan_name, entry.contracted_uf
FROM "INC_HLTH_INST" hi
CROSS JOIN (VALUES
    (DATE '2025-02-25', DATE '2025-02-28', 'Base',        4.94::NUMERIC(10,4)),
    (DATE '2025-03-01', DATE '2025-07-31', 'Base',        4.94::NUMERIC(10,4)),
    (DATE '2025-08-01', DATE '2025-12-31', 'Base',        5.19::NUMERIC(10,4)),
    (DATE '2026-01-01', DATE '2026-02-28', 'Base',        5.30::NUMERIC(10,4)),
    (DATE '2026-03-01', DATE '2026-05-31', 'Base',        5.42::NUMERIC(10,4)),
    (DATE '2026-06-01', NULL::DATE,        'Base',        5.53::NUMERIC(10,4)),
    (DATE '2024-11-01', NULL::DATE,        'GES',         0.91::NUMERIC(10,4)),
    (DATE '2024-11-01', NULL::DATE,        'Adicionales', 0.79::NUMERIC(10,4))
) AS entry(valid_from, valid_to, plan_name, contracted_uf)
WHERE hi.code = 'ESENCIAL'
  AND NOT EXISTS (
      SELECT 1
      FROM "INC_HLTH_PLAN" hp
      WHERE hp."USER_ID"      = :seed_owner_id
        AND hp.institution_id = hi.id
        AND hp.valid_from     = entry.valid_from
        AND COALESCE(hp.plan_name, '') = entry.plan_name
  );

-- ============================================================
-- 4. Employers
-- ============================================================

INSERT INTO "INC_EMPLOYER" (
    "USER_ID",
    name,
    tax_id,
    country_code,
    payment_date_rule,
    payment_month_offset,
    payment_day_of_month,
    payment_business_day_offset,
    payment_calendar_day_offset,
    payment_effective_on_processing_next_day,
    payment_fixed_day_roll,
    first_increase_period_year,
    first_increase_period_month,
    increase_frequency
) VALUES
    (
        :seed_owner_id,
        'DALT-CONSULTORES',
        '52.005.257-7',
        'CL',
        'last_business_day_of_month',
        0,
        NULL,
        0,
        0,
        FALSE,
        'previous_business_day',
        NULL,
        NULL,
        NULL
    ),
    (
        :seed_owner_id,
        'CLINICA-ALEMANA',
        '77.413.290-2',
        'CL',
        'calendar_days_before_end_of_month',
        0,
        NULL,
        0,
        7,
        TRUE,
        'previous_business_day',
        NULL,
        NULL,
        6
    ),
    (
        :seed_owner_id,
        'WALMART-CHILE',
        '76.042.014-K',
        'CL',
        'last_business_day_of_month',
        0,
        NULL,
        1,
        0,
        TRUE,
        'previous_business_day',
        2026,
        5,
        NULL
    )
ON CONFLICT (name) DO UPDATE
SET
    tax_id = EXCLUDED.tax_id,
    country_code = EXCLUDED.country_code,
    payment_date_rule = EXCLUDED.payment_date_rule,
    payment_month_offset = EXCLUDED.payment_month_offset,
    payment_day_of_month = EXCLUDED.payment_day_of_month,
    payment_business_day_offset = EXCLUDED.payment_business_day_offset,
    payment_calendar_day_offset = EXCLUDED.payment_calendar_day_offset,
    payment_effective_on_processing_next_day = EXCLUDED.payment_effective_on_processing_next_day,
    payment_fixed_day_roll = EXCLUDED.payment_fixed_day_roll
WHERE "INC_EMPLOYER"."USER_ID" = EXCLUDED."USER_ID";

-- Employment history is stored separately from employer configuration.
INSERT INTO "INC_EMP_CONT" ("USER_ID", employer_id, started_at, ended_at, is_indefinite, position)
SELECT :seed_owner_id, e.id, entry.started_at, NULL, TRUE, NULL
FROM "INC_EMPLOYER" e
JOIN (VALUES
    ('DALT-CONSULTORES', DATE '2016-07-18'),
    ('CLINICA-ALEMANA', DATE '2018-04-03'),
    ('WALMART-CHILE', DATE '2024-11-18')
) AS entry(name, started_at) ON entry.name = e.name
WHERE e."USER_ID" = :seed_owner_id
  AND NOT EXISTS (
    SELECT 1
    FROM "INC_EMP_CONT" c
    WHERE c."USER_ID" = :seed_owner_id
      AND c.employer_id = e.id
      AND c.started_at = entry.started_at
);

-- ============================================================
-- 5. Complementary insurance providers
-- ============================================================
INSERT INTO "INC_COMP_PROV" (name) VALUES
    ('METLIFE')
ON CONFLICT (name) DO NOTHING;

-- ============================================================
-- 6. Complementary insurance plans
-- ============================================================
INSERT INTO "INC_COMP_PLAN" (
    "USER_ID",
    provider_id,
    name,
    cost_type,
    cost_value,
    cost_currency,
    valid_from,
    valid_to
)
SELECT
    :seed_owner_id,
    p.id,
    entry.name,
    entry.cost_type::complementary_insurance_cost_type,
    entry.cost_value,
    entry.cost_currency,
    entry.valid_from,
    entry.valid_to
FROM "INC_COMP_PROV" p
CROSS JOIN (VALUES
    ('SEGURO DENTAL - PLAN AVANZADO',    'fixed_uf', 0.19::NUMERIC(12,4), 'UF', DATE '2025-02-01', NULL::DATE),
    ('SEGURO DE SALUD - PLAN DESTACADO', 'fixed_uf', 0.25::NUMERIC(12,4), 'UF', DATE '2025-01-01', DATE '2025-01-01'),
    ('SEGURO DE SALUD - PLAN DESTACADO', 'fixed_uf', 0.83::NUMERIC(12,4), 'UF', DATE '2025-02-01', NULL::DATE),
    ('SEGURO CATASTROFICO - PLAN AVANZADO', 'fixed_uf', 0.13::NUMERIC(12,4), 'UF', DATE '2025-02-01', NULL::DATE)
) AS entry(name, cost_type, cost_value, cost_currency, valid_from, valid_to)
WHERE p.name = 'METLIFE'
  AND NOT EXISTS (
      SELECT 1
      FROM "INC_COMP_PLAN" cp
      WHERE cp."USER_ID"   = :seed_owner_id
        AND cp.provider_id = p.id
        AND cp.name        = entry.name
        AND cp.valid_from  = entry.valid_from
  );

-- ============================================================
-- 7. PDF payslip templates
-- ============================================================
-- Migrates the one real template that used to live only as a git-tracked
-- JSON file (pf-svc-income's former
-- infrastructure/pdf_import/templates/walmart-chile/v1.json, now deleted --
-- see pf-svc-income/docs/proposals/pdf-template-management-plan.md).
-- This keeps a fresh `make seed-real` bootstrapped with the real template
-- with no manual POST /payroll/templates call required to reach parity.
-- No employer_name column (removed in migration 0012) -- employer_id is
-- required and always resolves the display name from INC_EMPLOYER.name at
-- read time. See alembic/versions/0012_pdf_template_employer_id_required.py.
INSERT INTO "INC_PAY_PDF_TEMPLATE" (
    "USER_ID", template_id, employer_id, employer_match_pattern, version, is_active
)
SELECT
    :seed_owner_id,
    'walmart-chile-v1',
    e.id,
    '(?i)walmart-chile|walmart\s+chile',
    1,
    TRUE
FROM "INC_EMPLOYER" e
WHERE e.name = 'WALMART-CHILE'
  AND e."USER_ID" = :seed_owner_id
ON CONFLICT (template_id) DO UPDATE
SET
    employer_id             = EXCLUDED.employer_id,
    employer_match_pattern  = EXCLUDED.employer_match_pattern,
    version                 = EXCLUDED.version,
    is_active               = EXCLUDED.is_active,
    updated_at              = NOW()
WHERE "INC_PAY_PDF_TEMPLATE"."USER_ID" = EXCLUDED."USER_ID";

-- Fields are fully replaced (delete+insert) rather than individually
-- upserted -- no natural per-field unique key exists, and this mirrors the
-- same delete-then-reinsert convention pf-svc-income's own import_rows()
-- already uses for INC_PAY_ITEM rows (see spreadsheet-export-plan.md's
-- Correction 2). Safe here: this is seed data, re-run idempotently, not a
-- live request path.
DELETE FROM "INC_PAY_PDF_TEMPLATE_FIELD"
WHERE template_id = (
    SELECT id FROM "INC_PAY_PDF_TEMPLATE"
    WHERE template_id = 'walmart-chile-v1' AND "USER_ID" = :seed_owner_id
);

-- kind is not inserted here (no longer a column -- see migration 0010): it
-- is always resolved from INC_PAY_CONCEPT.kind at read time, via concept_id.
-- concept_id (not concept_code) since migration 0011 -- the VALUES literal
-- below still spells out the human-readable code; the JOIN to INC_PAY_CONCEPT
-- resolves it to the real surrogate id the column actually stores.
INSERT INTO "INC_PAY_PDF_TEMPLATE_FIELD" (
    template_id, pdf_label_pattern, concept_id, confidence
)
SELECT t.id, f.pdf_label_pattern, c.id, f.confidence
FROM "INC_PAY_PDF_TEMPLATE" t
CROSS JOIN (VALUES
    ('(?i)^SUELDO$',                                   'SALARY_BASE',                           0.90),
    ('(?i)GRATIFICACION\s+LEGAL',                      'LEGAL_GRATUITY',                        0.90),
    ('(?i)ASIGNACI[OÓ]N\s+TRAB\.?\s+H[IÍ]BRIDO',       'TELEWORK_REFUND',                       0.60),
    ('(?i)APORTE\s+SEGURO\s+DE\s+SALUD',               'HEALTH_INSURANCE_EMPLOYER_CONTRIBUTION',0.75),
    ('(?i)^IMPUESTO$',                                 'INCOME_TAX',                            0.90),
    ('(?i)COT\.\s*SEG\.\s*CES\.',                      'UNEMPLOYMENT_INSURANCE',                0.90),
    ('(?i)ESENCIAL\s+LEGAL',                           'HEALTH_BASE',                           0.60),
    ('(?i)COMISI[OÓ]N\s+AFP',                          'PENSION_ADDITIONAL',                    0.90),
    ('(?i)FONDO\s+RETIRO\s+AFP',                       'PENSION_BASE',                          0.60),
    ('(?i)ESENCIAL\s+ADICIONAL',                       'HEALTH_ADDITIONAL_UF',                  0.60),
    ('(?i)SEGURO\s+(DENTAL|DE\s+SALUD|CATASTR[OÓ]FICO)','HEALTH_INSURANCE',                     0.90),
    ('(?i)^AGUINALDO',                                 'HOLIDAY_BONUS',                         0.85),
    ('(?i)ANTICIPO\s+AGUINALDO',                       'HOLIDAY_BONUS_ADVANCE',                 0.90),
    ('(?i)BONO\s+POR\s+DISPONIBILIDAD',                'AVAILABILITY_BONUS',                    0.90),
    ('(?i)REAJUSTE\s+GRATI\.?\s*MENSUAL',              'LEGAL_GRATUITY_ADJUSTMENT',             0.85),
    ('(?i)INCENTIVO\s+VACACIONES',                     'VACATION_INCENTIVE',                    0.90),
    ('(?i)ANTICIPO\s+BONO\s+VACACIONES',               'VACATION_BONUS_ADVANCE',                0.90),
    ('(?i)DSCTO\s+LICEN[\s-]*AUSEN\s+MES\s+ANT',       'PRIOR_MONTH_LEAVE_ABSENCE_DISCOUNT',    0.85),
    ('(?i)DIF\.?\s*SUELDO\s+MES\s+ANTERIOR',           'PRIOR_SALARY_DIFFERENCE',               0.85),
    ('(?i)^CCAF\s+.*VIGENTE$',                         'CCAF_LOAN',                             0.90)
) AS f(pdf_label_pattern, concept_code, confidence)
JOIN "INC_PAY_CONCEPT" c ON c.code = f.concept_code
WHERE t.template_id = 'walmart-chile-v1'
  AND t."USER_ID" = :seed_owner_id;