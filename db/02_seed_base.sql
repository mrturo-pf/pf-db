-- ============================================================
-- Base seed data — safe for all environments.
-- Applied via: make seed-base
--
-- This file is the authoritative source for all catalog rows.
-- After upserting, rows NOT present in this file are deleted.
-- If a FK-dependent child row references a to-be-deleted row,
-- the entire transaction rolls back with a clear error.
-- ============================================================
BEGIN;

-- ============================================================
-- 1. Currencies and index units
-- ============================================================
INSERT INTO "REF_RATE_UNIT" (code, name, is_fiat, unit_kind) VALUES
    ('CLP', 'Peso chileno',              TRUE,  'currency'),
    ('USD', 'US Dollar',                 TRUE,  'currency'),
    ('EUR', 'Euro',                      TRUE,  'currency'),
    ('UF',  'Unidad de Fomento',         FALSE, 'index_unit'),
    ('UTM', 'Unidad Tributaria Mensual', FALSE, 'index_unit')
ON CONFLICT (code) DO UPDATE
SET
    name      = EXCLUDED.name,
    is_fiat   = EXCLUDED.is_fiat,
    unit_kind = EXCLUDED.unit_kind;

DELETE FROM "REF_RATE_UNIT" WHERE code NOT IN ('CLP', 'USD', 'EUR', 'UF', 'UTM');

-- ============================================================
-- 2. Pension institutions
-- ============================================================
INSERT INTO "INC_PENS_INST" (code, name, mandatory_rate, is_active) VALUES
    ('AFP_CAPITAL',  'AFP Capital',  0.10, FALSE),
    ('AFP_CUPRUM',   'AFP Cuprum',   0.10, FALSE),
    ('AFP_HABITAT',  'AFP Habitat',  0.10, FALSE),
    ('AFP_MODELO',   'AFP Modelo',   0.10, FALSE),
    ('AFP_PLANVITAL','AFP PlanVital',0.10, TRUE),
    ('AFP_PROVIDA',  'AFP ProVida',  0.10, FALSE),
    ('AFP_UNO',      'AFP Uno',      0.10, FALSE)
ON CONFLICT (code) DO UPDATE
SET
    name           = EXCLUDED.name,
    mandatory_rate = EXCLUDED.mandatory_rate,
    is_active      = EXCLUDED.is_active;

DELETE FROM "INC_PENS_INST" WHERE code NOT IN (
    'AFP_CAPITAL', 'AFP_CUPRUM', 'AFP_HABITAT', 'AFP_MODELO',
    'AFP_PLANVITAL', 'AFP_PROVIDA', 'AFP_UNO'
);

-- ============================================================
-- 3. Health institutions
-- ============================================================
INSERT INTO "INC_HLTH_INST" (code, name, kind, mandatory_rate, is_active) VALUES
    ('FONASA',       'Fonasa',        'fonasa', 0.07, FALSE),
    ('BANMEDICA',    'Banmedica',     'isapre', 0.07, FALSE),
    ('COLMENA',      'Colmena',       'isapre', 0.07, FALSE),
    ('CONSALUD',     'Consalud',      'isapre', 0.07, FALSE),
    ('CRUZBLANCA',   'CruzBlanca',    'isapre', 0.07, FALSE),
    ('ESENCIAL',     'Esencial',      'isapre', 0.07, TRUE),
    ('NUEVA_MASVIDA','Nueva Masvida', 'isapre', 0.07, FALSE),
    ('VIDA_TRES',    'Vida Tres',     'isapre', 0.07, FALSE)
ON CONFLICT (code) DO UPDATE
SET
    name           = EXCLUDED.name,
    kind           = EXCLUDED.kind,
    mandatory_rate = EXCLUDED.mandatory_rate,
    is_active      = EXCLUDED.is_active;

DELETE FROM "INC_HLTH_INST" WHERE code NOT IN (
    'FONASA', 'BANMEDICA', 'COLMENA', 'CONSALUD',
    'CRUZBLANCA', 'ESENCIAL', 'NUEVA_MASVIDA', 'VIDA_TRES'
);

-- ============================================================
-- 4. Contribution caps
-- ============================================================
-- The only source of INC_CNTRB_CAP rows (no other seed file may insert caps; the
-- caps check fails on it). Owner-approved values of IMP-052 (2026-12-18); the last
-- row of each type is closed on purpose, so a payment date after it fails closed
-- until the next year's row is added here AND to db/checks/contribution_caps.sql.
INSERT INTO "INC_CNTRB_CAP" (cap_type, valid_from, valid_to, value_uf) VALUES
    ('pension_health', DATE '2018-01-01', DATE '2018-12-31', 78.3000),
    ('pension_health', DATE '2019-01-01', DATE '2019-01-31', 79.3000),
    ('pension_health', DATE '2019-02-01', DATE '2019-12-31', 79.2000),
    ('pension_health', DATE '2020-01-01', DATE '2020-12-31', 80.2000),
    ('pension_health', DATE '2021-01-01', DATE '2021-01-31', 81.7000),
    ('pension_health', DATE '2021-02-01', DATE '2021-12-31', 81.6000),
    ('pension_health', DATE '2022-01-01', DATE '2022-12-31', 81.6000),
    ('pension_health', DATE '2023-01-01', DATE '2023-12-31', 81.6000),
    ('pension_health', DATE '2024-01-01', DATE '2024-12-31', 84.3000),
    ('pension_health', DATE '2025-01-01', DATE '2025-12-31', 87.8000),
    ('pension_health', DATE '2026-01-01', DATE '2026-01-31', 89.9000),
    ('pension_health', DATE '2026-02-01', DATE '2026-12-31', 90.0000),
    ('unemployment', DATE '2018-01-01', DATE '2018-12-31', 117.5000),
    ('unemployment', DATE '2019-01-01', DATE '2019-01-31', 119.0000),
    ('unemployment', DATE '2019-02-01', DATE '2019-12-31', 118.9000),
    ('unemployment', DATE '2020-01-01', DATE '2020-01-31', 120.3000),
    ('unemployment', DATE '2020-02-01', DATE '2020-12-31', 120.4000),
    ('unemployment', DATE '2021-01-01', DATE '2021-01-31', 122.7000),
    ('unemployment', DATE '2021-02-01', DATE '2021-12-31', 122.6000),
    ('unemployment', DATE '2022-01-01', DATE '2022-12-31', 122.6000),
    ('unemployment', DATE '2023-01-01', DATE '2023-12-31', 122.6000),
    ('unemployment', DATE '2024-01-01', DATE '2024-12-31', 126.6000),
    ('unemployment', DATE '2025-01-01', DATE '2025-01-31', 131.8000),
    ('unemployment', DATE '2025-02-01', DATE '2025-12-31', 131.9000),
    ('unemployment', DATE '2026-01-01', DATE '2026-01-31', 135.1000),
    ('unemployment', DATE '2026-02-01', DATE '2026-12-31', 135.2000)
ON CONFLICT (cap_type, valid_from) DO UPDATE
SET
    valid_to = EXCLUDED.valid_to,
    value_uf = EXCLUDED.value_uf;

DELETE FROM "INC_CNTRB_CAP"
WHERE (cap_type, valid_from) NOT IN (
    VALUES
           ('pension_health'::contribution_cap_type, DATE '2018-01-01'),
           ('pension_health', DATE '2019-01-01'),
           ('pension_health', DATE '2019-02-01'),
           ('pension_health', DATE '2020-01-01'),
           ('pension_health', DATE '2021-01-01'),
           ('pension_health', DATE '2021-02-01'),
           ('pension_health', DATE '2022-01-01'),
           ('pension_health', DATE '2023-01-01'),
           ('pension_health', DATE '2024-01-01'),
           ('pension_health', DATE '2025-01-01'),
           ('pension_health', DATE '2026-01-01'),
           ('pension_health', DATE '2026-02-01'),
           ('unemployment', DATE '2018-01-01'),
           ('unemployment', DATE '2019-01-01'),
           ('unemployment', DATE '2019-02-01'),
           ('unemployment', DATE '2020-01-01'),
           ('unemployment', DATE '2020-02-01'),
           ('unemployment', DATE '2021-01-01'),
           ('unemployment', DATE '2021-02-01'),
           ('unemployment', DATE '2022-01-01'),
           ('unemployment', DATE '2023-01-01'),
           ('unemployment', DATE '2024-01-01'),
           ('unemployment', DATE '2025-01-01'),
           ('unemployment', DATE '2025-02-01'),
           ('unemployment', DATE '2026-01-01'),
           ('unemployment', DATE '2026-02-01')
);

-- ============================================================
-- 5. Payroll concepts
-- ============================================================
INSERT INTO "INC_PAY_CONCEPT" (code, name, kind, is_taxable) VALUES
    ('SALARY_BASE',                          'Base Salary',                           'income',   TRUE),
    ('LEGAL_GRATUITY',                       'Legal Gratuity',                        'income',   TRUE),
    ('TELEWORK_REFUND',                      'Telework Refund',                       'income',   FALSE),
    ('HEALTH_INSURANCE_EMPLOYER_CONTRIBUTION','Employer Health Insurance Contribution','income',  TRUE),
    ('VACATION_INCENTIVE',                   'Vacation Incentive',                    'income',   TRUE),
    ('HOLIDAY_BONUS',                        'Holiday Bonus',                         'income',   TRUE),
    ('AVAILABILITY_BONUS',                   'Availability Bonus',                    'income',   TRUE),
    ('LEGAL_GRATUITY_ADJUSTMENT',            'Legal Gratuity Adjustment',             'income',   TRUE),
    ('PRIOR_SALARY_DIFFERENCE',              'Prior Salary Difference',               'income',   TRUE),
    ('PENSION_BASE',                         'Mandatory Pension Contribution',         'discount', FALSE),
    ('PENSION_ADDITIONAL',                   'Additional Pension Contribution',        'discount', FALSE),
    ('HEALTH_BASE',                          'Mandatory Health Contribution',          'discount', FALSE),
    ('HEALTH_ADDITIONAL_UF',                 'Additional Health Charge in UF',         'discount', FALSE),
    ('HEALTH_INSURANCE',                     'Health Insurance',                       'discount', FALSE),
    ('VACATION_BONUS_ADVANCE',               'Vacation Bonus Advance',                 'discount', FALSE),
    ('HOLIDAY_BONUS_ADVANCE',                'Holiday Bonus Advance',                  'discount', FALSE),
    ('SALARY_ADVANCE',                       'Salary Advance',                         'discount', FALSE),
    ('PRIOR_MONTH_LEAVE_ABSENCE_DISCOUNT',   'Prior-Month Leave or Absence Discount',  'discount', FALSE),
    ('CCAF_LOAN',                             'CCAF Social Credit / Loan Deduction',    'discount', FALSE),
    ('UNEMPLOYMENT_INSURANCE',               'Employee Unemployment Insurance',        'discount', FALSE),
    ('INCOME_TAX',                           'Monthly Income Tax Withholding',         'discount', FALSE)
ON CONFLICT (code) DO UPDATE
SET
    name       = EXCLUDED.name,
    kind       = EXCLUDED.kind,
    is_taxable = EXCLUDED.is_taxable;

DELETE FROM "INC_PAY_CONCEPT" WHERE code NOT IN (
    'SALARY_BASE', 'LEGAL_GRATUITY', 'TELEWORK_REFUND',
    'HEALTH_INSURANCE_EMPLOYER_CONTRIBUTION', 'VACATION_INCENTIVE',
    'HOLIDAY_BONUS', 'AVAILABILITY_BONUS', 'LEGAL_GRATUITY_ADJUSTMENT',
    'PRIOR_SALARY_DIFFERENCE', 'PENSION_BASE', 'PENSION_ADDITIONAL',
    'HEALTH_BASE', 'HEALTH_ADDITIONAL_UF', 'HEALTH_INSURANCE',
    'VACATION_BONUS_ADVANCE', 'HOLIDAY_BONUS_ADVANCE', 'SALARY_ADVANCE',
    'PRIOR_MONTH_LEAVE_ABSENCE_DISCOUNT', 'CCAF_LOAN', 'UNEMPLOYMENT_INSURANCE',
    'INCOME_TAX'
);

COMMIT;
