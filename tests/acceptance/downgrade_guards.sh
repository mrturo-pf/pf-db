#!/usr/bin/env bash
# IMP-044 acceptance (criteria 1-3): the 0026 and 0027 downgrades refuse when they would destroy
# data, a refusal changes nothing, and the clean path reaches 0025 and comes back to 0030.
#
# Usage (from anywhere; needs psql, alembic and python3 on PATH and a LOCAL disposable server):
#   tests/acceptance/downgrade_guards.sh                      # the acceptance run
#   tests/acceptance/downgrade_guards.sh negative-host        # owner only: non-loopback host refuses
#   tests/acceptance/downgrade_guards.sh negative-preexisting # owner only: pre-existing scratch name refuses
#
# Connection (its own variables; PG* and DATABASE_URL are never read as the target):
#   PF_ACCEPT_PGHOST (default 127.0.0.1), PF_ACCEPT_PGPORT (5432), PF_ACCEPT_PGUSER (postgres, needs
#   CREATEDB), PF_ACCEPT_ADMIN_DB (postgres), PF_ACCEPT_SCRATCH_DB (test hook for the negative case).
#   The server credential comes from the usual libpq mechanisms (a password file or the environment).
#
# Safety: a uniquely named scratch database is created with a plain CREATE DATABASE (an existing
# name refuses) and only that database is dropped on exit. It fails, never skips, when psql,
# alembic or the server is missing. Synthetic values only.
set -euo pipefail

SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
cd "$(dirname "$0")/../.."
MODE="${1:-run}"

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# --- environment: never inherit the target; refuse redirection ----------------------------------
for v in PGSERVICE PGHOSTADDR; do
    [ -z "${!v-}" ] || fail "$v is set; refusing (it can redirect the connection away from the checked host)"
done
unset PGHOST PGPORT PGUSER PGDATABASE PGOPTIONS PGSERVICEFILE DATABASE_URL

HOST="${PF_ACCEPT_PGHOST:-127.0.0.1}"
PORT="${PF_ACCEPT_PGPORT:-5432}"
DBUSER="${PF_ACCEPT_PGUSER:-postgres}"
ADMIN_DB="${PF_ACCEPT_ADMIN_DB:-postgres}"
case "$HOST" in
    localhost | 127.0.0.1 | ::1) ;;
    *) fail "refusing: host '$HOST' is not localhost, 127.0.0.1 or ::1" ;;
esac
[[ "$PORT" =~ ^[0-9]+$ ]] || fail "refusing: port '$PORT' is not numeric"
[[ "$DBUSER" =~ ^[A-Za-z0-9_]+$ ]] || fail "refusing: user '$DBUSER' has unexpected characters"
[[ "$ADMIN_DB" =~ ^[A-Za-z0-9_]+$ ]] || fail "refusing: admin database '$ADMIN_DB' has unexpected characters"

for tool in psql alembic python3; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool not found on PATH (this check never skips)"
done

admin() { psql -X -q -w -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U "$DBUSER" -d "$ADMIN_DB" "$@"; }
admin -At -c 'SELECT 1' >/dev/null 2>&1 || fail "server at $HOST:$PORT is not reachable with the given user (this check never skips)"

scratch=""
created=0
cleanup() {
    local rc=$?
    if [ "$created" = 1 ]; then
        admin -c "DROP DATABASE \"$scratch\" WITH (FORCE)" >/dev/null 2>&1 \
            || { echo "ERROR: could not drop the scratch database $scratch (created by this run); it is an orphan, drop it manually" >&2; [ "$rc" -ne 0 ] || rc=1; }
    fi
    exit "$rc"
}
trap cleanup EXIT

# --- negative cases (owner runs them; local disposable server only) -----------------------------
if [ "$MODE" = negative-host ]; then
    for bad in 192.0.2.1 example.invalid 0.0.0.0; do
        set +e; out=$(PF_ACCEPT_PGHOST="$bad" bash "$SELF" run 2>&1); rc=$?; set -e
        [ "$rc" -ne 0 ] || fail "host '$bad' did not make the script exit non-zero"
        grep -Fq "is not localhost, 127.0.0.1 or ::1" <<<"$out" || fail "host '$bad': refusal message missing: $out"
        ok "host '$bad' refused (exit $rc)"
    done
    for redirect in PGSERVICE PGHOSTADDR; do
        set +e; out=$(env "$redirect=x" bash "$SELF" run 2>&1); rc=$?; set -e
        [ "$rc" -ne 0 ] || fail "$redirect set did not make the script exit non-zero"
        grep -Fq "$redirect is set; refusing" <<<"$out" || fail "$redirect: refusal message missing: $out"
        ok "$redirect refused (exit $rc)"
    done
    echo "PASS: negative-host"
    exit 0
fi
if [ "$MODE" = negative-preexisting ]; then
    scratch="pf_accept_dg_pre_$(date +%s)_$$"
    admin -c "CREATE DATABASE \"$scratch\""
    created=1 # the trap drops this one database, which this function created
    set +e; out=$(PF_ACCEPT_SCRATCH_DB="$scratch" bash "$SELF" run 2>&1); rc=$?; set -e
    [ "$rc" -ne 0 ] || fail "a pre-existing scratch name did not make the script exit non-zero"
    grep -Fq "already exists" <<<"$out" || fail "refusal message missing: $out"
    still=$(admin -At -c "SELECT count(*) FROM pg_database WHERE datname = '$scratch'")
    [ "$still" = 1 ] || fail "the pre-existing database was dropped by the refused run"
    ok "pre-existing scratch name refused (exit $rc) and left untouched"
    echo "PASS: negative-preexisting"
    exit 0
fi
[ "$MODE" = run ] || fail "unknown mode '$MODE' (use run, negative-host or negative-preexisting)"

# --- scratch database --------------------------------------------------------------------------
scratch="${PF_ACCEPT_SCRATCH_DB:-pf_accept_dg_$(date +%s)_$$_$RANDOM}"
[[ "$scratch" =~ ^pf_accept_[a-z0-9_]{1,50}$ ]] || fail "refusing: scratch name '$scratch' must match pf_accept_[a-z0-9_]+"
exists=$(admin -At -c "SELECT 1 FROM pg_database WHERE datname = '$scratch'")
[ -z "$exists" ] || fail "refusing: database '$scratch' already exists (it is never dropped or reused)"
admin -c "CREATE DATABASE \"$scratch\""
created=1

url_host="$HOST"
case "$HOST" in *:*) url_host="[$HOST]" ;; esac
export DATABASE_URL="postgresql+asyncpg://${DBUSER}@${url_host}:${PORT}/${scratch}"
# The effective host and database of the Alembic connection, read back from the URL it will use.
eff=$(python3 -I -c 'import os, urllib.parse as u; p = u.urlparse(os.environ["DATABASE_URL"]); print(p.hostname, p.path.lstrip("/"))')
case "${eff%% *}" in
    localhost | 127.0.0.1 | ::1) ;;
    *) fail "refusing: the Alembic connection host '${eff%% *}' is not localhost, 127.0.0.1 or ::1" ;;
esac
[ "${eff#* }" = "$scratch" ] || fail "refusing: the Alembic URL names '${eff#* }', not '$scratch'"

work() { psql -X -q -w -v ON_ERROR_STOP=1 -h "$HOST" -p "$PORT" -U "$DBUSER" -d "$scratch" "$@"; }
assert_scratch() {
    local got
    got=$(work -At -c 'SELECT current_database()')
    [ "$got" = "$scratch" ] || fail "the server reports database '$got', expected '$scratch'; refusing to continue"
}
run_alembic() { set +e; OUT=$(alembic "$@" 2>&1); RC=$?; set -e; return 0; }
rev() { work -At -c 'SELECT version_num FROM alembic_version'; } # a fresh connection each call
current_is() { alembic current 2>/dev/null | grep -Eq "^$1( \(head\))?\$"; }

OWNED=(INC_EMPLOYER INC_EMP_CONT INC_PENS_PLAN INC_HLTH_PLAN INC_COMP_PLAN INC_PAY_CONCEPT INC_PAYROLL
    INC_PAY_PRD_HLTH INC_PAY_PRD_COMP INC_PAY_ITEM INC_PAY_PDF_TEMPLATE)
USR=(USR_USER USR_REGISTRATION_ALLOWLIST USR_WORKSPACE USR_WORKSPACE_MEMBER USR_WORKSPACE_INVITATION
    USR_IDENTITY_ACTION_OUTBOX)

# "table|row count|md5 of every row" for each table given.
digest() {
    local t sql="" sep=""
    for t in "$@"; do
        sql+="$sep SELECT '$t' AS k, count(*) AS n, COALESCE(md5(string_agg(x::text, E'\\n' ORDER BY x::text)), '') AS d FROM \"$t\" x"
        sep=" UNION ALL"
    done
    work -At -F '|' -c "SELECT k, n, d FROM ($sql) s ORDER BY k"
}
zero_tables() { awk -F'|' '$2 + 0 == 0 { print $1 }' <<<"$1"; }

# --- build the schema at head and the synthetic fixtures --------------------------------------
assert_scratch
run_alembic upgrade head
[ "$RC" -eq 0 ] || fail "alembic upgrade head failed: $(tail -n 15 <<<"$OUT")"
[ "$(rev)" = 0030 ] || fail "expected revision 0030 after upgrade, got '$(rev)'"
work -f db/02_seed_base.sql >/dev/null
work -f - <<'SQL'
INSERT INTO "USR_USER" (identity_uid, email, display_name) VALUES
    ('accept-uid-0001', 'accept-a@example.invalid', 'Accept A'),
    ('accept-uid-0002', 'accept-b@example.invalid', 'Accept B');
INSERT INTO "USR_REGISTRATION_ALLOWLIST" (normalized_email) VALUES
    ('accept-a@example.invalid'), ('accept-b@example.invalid');
SELECT id AS uid FROM "USR_USER" WHERE identity_uid = 'accept-uid-0001' \gset
INSERT INTO "USR_WORKSPACE" (name, created_by) VALUES ('Accept Workspace', :uid);
SELECT id AS wid FROM "USR_WORKSPACE" WHERE name = 'Accept Workspace' \gset
INSERT INTO "USR_WORKSPACE_MEMBER" (workspace_id, user_id, is_administrator)
    SELECT :wid, id, identity_uid = 'accept-uid-0001' FROM "USR_USER";
INSERT INTO "USR_WORKSPACE_INVITATION"
    (workspace_id, invited_by, normalized_email, token_digest, status, expires_at) VALUES
    (:wid, :uid, 'invitee-1@example.invalid', 'accept-token-0001', 'PENDING', now() + interval '7 days'),
    (:wid, :uid, 'invitee-2@example.invalid', 'accept-token-0002', 'REVOKED', now() + interval '7 days');
INSERT INTO "USR_IDENTITY_ACTION_OUTBOX" (user_id, action_type, idempotency_key)
    VALUES (:uid, 'DISABLE_IDENTITY', 'accept-outbox-0001');

INSERT INTO "INC_EMPLOYER" ("USER_ID", name) VALUES (:uid, 'ACCEPT-EMPLOYER');
SELECT id AS eid FROM "INC_EMPLOYER" WHERE name = 'ACCEPT-EMPLOYER' \gset
INSERT INTO "INC_EMP_CONT" ("USER_ID", employer_id, started_at, is_indefinite)
    VALUES (:uid, :eid, DATE '2020-01-01', TRUE);
INSERT INTO "INC_PENS_PLAN" ("USER_ID", institution_id, valid_from, additional_rate)
    SELECT :uid, id, DATE '2020-01-01', 0.0100 FROM "INC_PENS_INST" WHERE code = 'AFP_PLANVITAL';
INSERT INTO "INC_HLTH_PLAN" ("USER_ID", institution_id, valid_from, plan_name, contracted_uf)
    SELECT :uid, id, DATE '2020-01-01', 'Accept Plan', 1 FROM "INC_HLTH_INST" WHERE code = 'ESENCIAL';
INSERT INTO "INC_COMP_PROV" (name) VALUES ('ACCEPT-PROVIDER');
INSERT INTO "INC_COMP_PLAN" ("USER_ID", provider_id, name, cost_type, cost_value, cost_currency, valid_from)
    SELECT :uid, id, 'Accept Plan', 'fixed_clp'::complementary_insurance_cost_type, 1, 'CLP', DATE '2020-01-01'
    FROM "INC_COMP_PROV" WHERE name = 'ACCEPT-PROVIDER';
INSERT INTO "INC_PAYROLL" ("USER_ID", employer_id, accrual_year, accrual_month, payment_date, pension_plan_id)
    SELECT :uid, :eid, 2020, 1, DATE '2020-01-31', id FROM "INC_PENS_PLAN" WHERE "USER_ID" = :uid;
INSERT INTO "INC_PAY_PRD_HLTH" ("USER_ID", payroll_id, health_plan_id)
    SELECT :uid, p.id, h.id FROM "INC_PAYROLL" p CROSS JOIN "INC_HLTH_PLAN" h
    WHERE p."USER_ID" = :uid AND h."USER_ID" = :uid;
INSERT INTO "INC_PAY_PRD_COMP" ("USER_ID", payroll_id, complementary_insurance_plan_id)
    SELECT :uid, p.id, c.id FROM "INC_PAYROLL" p CROSS JOIN "INC_COMP_PLAN" c
    WHERE p."USER_ID" = :uid AND c."USER_ID" = :uid;
INSERT INTO "INC_PAY_ITEM" ("USER_ID", payroll_id, concept_id, amount_clp)
    SELECT :uid, p.id, c.id, 1000 FROM "INC_PAYROLL" p CROSS JOIN "INC_PAY_CONCEPT" c
    WHERE p."USER_ID" = :uid AND c.code = 'SALARY_BASE';
INSERT INTO "INC_PAY_PDF_TEMPLATE" ("USER_ID", template_id, employer_id, employer_match_pattern)
    VALUES (:uid, 'accept-template-v1', :eid, 'accept-employer');
INSERT INTO "INC_PAY_PDF_TEMPLATE_FIELD" (template_id, pdf_label_pattern, concept_id, confidence)
    SELECT t.id, '^ACCEPT$', c.id, 0.90 FROM "INC_PAY_PDF_TEMPLATE" t CROSS JOIN "INC_PAY_CONCEPT" c
    WHERE t.template_id = 'accept-template-v1' AND c.code = 'SALARY_BASE';
SQL
dups=$(work -At -c 'SELECT count(*) FROM (SELECT 1 FROM "USR_WORKSPACE_INVITATION" GROUP BY workspace_id, normalized_email HAVING count(*) > 1) d')
[ "$dups" = 0 ] || fail "invitation fixtures contain $dups duplicate (workspace, email) pair(s)"
ok "fixtures loaded at 0030; invitation fixtures have no duplicates"

# --- criterion 1: downgrade below 0027 with non-null USER_ID refuses, changes nothing -----------
before=$(digest "${OWNED[@]}" "${USR[@]}")
[ -z "$(zero_tables "$before")" ] || fail "fixture tables with zero rows before the refusal: $(zero_tables "$before")"
assert_scratch
run_alembic downgrade 0025
[ "$RC" -ne 0 ] || fail "downgrade below 0027 with data exited 0 (no guard)"
grep -Fq "Cannot downgrade 0027" <<<"$OUT" || fail "message does not name 0027: $(tail -n 8 <<<"$OUT")"
grep -Fq "no rows were changed" <<<"$OUT" || fail "message lacks 'no rows were changed': $(tail -n 8 <<<"$OUT")"
after=$(digest "${OWNED[@]}" "${USR[@]}")
[ "$before" = "$after" ] || fail "row digests changed after the 0027 refusal"
[ "$(rev)" = 0030 ] || fail "revision is '$(rev)' after the 0027 refusal, expected 0030"
ok "0027 refused (exit $RC), digests unchanged, revision 0030 on a fresh connection"

# --- criterion 2: downgrade below 0026 with USR_* rows refuses -----------------------------------
assert_scratch
work -c 'DELETE FROM "INC_PAY_PDF_TEMPLATE_FIELD"; DELETE FROM "INC_PAY_PDF_TEMPLATE"; DELETE FROM "INC_PAY_ITEM";
         DELETE FROM "INC_PAY_PRD_COMP"; DELETE FROM "INC_PAY_PRD_HLTH"; DELETE FROM "INC_PAYROLL";
         DELETE FROM "INC_COMP_PLAN"; DELETE FROM "INC_HLTH_PLAN"; DELETE FROM "INC_PENS_PLAN";
         DELETE FROM "INC_EMP_CONT"; DELETE FROM "INC_EMPLOYER"'
before=$(digest "${OWNED[@]}" "${USR[@]}")
usr_zero=$(zero_tables "$(digest "${USR[@]}")")
[ -z "$usr_zero" ] || fail "USR_* tables with zero rows before the 0026 refusal: $usr_zero"
run_alembic downgrade 0025
[ "$RC" -ne 0 ] || fail "downgrade below 0026 with USR_* rows exited 0 (no guard)"
grep -Fq "Cannot downgrade 0026" <<<"$OUT" || fail "message does not name 0026: $(tail -n 8 <<<"$OUT")"
grep -Fq "no rows were changed" <<<"$OUT" || fail "message lacks 'no rows were changed': $(tail -n 8 <<<"$OUT")"
after=$(digest "${OWNED[@]}" "${USR[@]}")
[ "$before" = "$after" ] || fail "row digests changed after the 0026 refusal"
[ "$(rev)" = 0030 ] || fail "revision is '$(rev)' after BOTH refusals, expected 0030"
ok "0026 refused (exit $RC), digests unchanged, revision still 0030 after both refusals"

# --- criterion 3: with no such rows both downgrades reach 0025, and upgrade returns to 0030 ------
assert_scratch
work -c 'DELETE FROM "USR_IDENTITY_ACTION_OUTBOX"; DELETE FROM "USR_WORKSPACE_INVITATION";
         DELETE FROM "USR_WORKSPACE_MEMBER"; DELETE FROM "USR_WORKSPACE";
         DELETE FROM "USR_REGISTRATION_ALLOWLIST"; DELETE FROM "USR_USER"'
run_alembic downgrade 0025
[ "$RC" -eq 0 ] || fail "clean downgrade to 0025 failed: $(tail -n 15 <<<"$OUT")"
current_is 0025 || fail "alembic current does not report 0025 after the clean downgrade"
[ "$(rev)" = 0025 ] || fail "alembic_version is '$(rev)', expected 0025"
run_alembic upgrade head
[ "$RC" -eq 0 ] || fail "alembic upgrade head after the clean downgrade failed: $(tail -n 15 <<<"$OUT")"
current_is 0030 || fail "alembic current does not report 0030 after upgrade head"
[ "$(rev)" = 0030 ] || fail "alembic_version is '$(rev)', expected 0030"
ok "clean path reached 0025 and upgrade head reached 0030"

echo "PASS: downgrade guards ($scratch)"
