#!/usr/bin/env bash
# IMP-044 acceptance (criterion 5): db/04_seed_real.sql is owner-aware, atomic and re-runnable.
#
# Usage (from anywhere; needs psql, alembic and python3 on PATH and a LOCAL disposable server):
#   tests/acceptance/seed_real_owner.sh                      # the acceptance run
#   tests/acceptance/seed_real_owner.sh negative-host        # owner only: non-loopback host refuses
#   tests/acceptance/seed_real_owner.sh negative-preexisting # owner only: pre-existing scratch name refuses
#
# Contract assumed for the seed (step C3 implements it): the psql variable seed_owner_uid holds the
# identity_uid of an EXISTING "USR_USER"; the seed runs under psql --single-transaction, writes
# "USER_ID" on every owned-table insert, scopes its conflict, NOT EXISTS and DELETE clauses to that
# owner, and refuses (non-zero exit, a message naming seed_owner_uid and saying it is missing or
# unknown) before any write when the variable is missing, empty or unknown.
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
    scratch="pf_accept_seed_pre_$(date +%s)_$$"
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
scratch="${PF_ACCEPT_SCRATCH_DB:-pf_accept_seed_$(date +%s)_$$_$RANDOM}"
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

OWNER_UID=seed-owner-uid-0001
OTHER_UID=seed-other-uid-0002
# Owned tables that carry "USER_ID" at head (INC_PAY_CONCEPT is a global catalog since 0029).
OWNED=(INC_EMPLOYER INC_EMP_CONT INC_PENS_PLAN INC_HLTH_PLAN INC_COMP_PLAN INC_PAYROLL
    INC_PAY_PRD_HLTH INC_PAY_PRD_COMP INC_PAY_ITEM INC_PAY_PDF_TEMPLATE)
# The owned tables the seed inserts into (the other four are not seeded).
SEEDED=(INC_EMPLOYER INC_EMP_CONT INC_PENS_PLAN INC_HLTH_PLAN INC_COMP_PLAN INC_PAY_PDF_TEMPLATE)

# "table|row count|md5" for the owned tables plus the template fields, optionally limited to the rows
# of one user. mode business: no created_at, updated_at, and template fields keyed by
# (template_id, pdf_label_pattern, concept_id, confidence) without the surrogate id (Amendment 3).
# mode strict: every column, ids included.
dg() {
    local mode=$1 uid=${2-} t expr fexpr own="" fown="" sql="" sep=""
    if [ "$mode" = business ]; then
        expr="to_jsonb(x) - 'created_at' - 'updated_at'"
        fexpr="jsonb_build_array(f.template_id, f.pdf_label_pattern, f.concept_id, f.confidence)"
    else
        expr="to_jsonb(x)"
        fexpr="to_jsonb(f)"
    fi
    if [ -n "$uid" ]; then
        own="WHERE x.\"USER_ID\" = (SELECT id FROM \"USR_USER\" WHERE identity_uid = '$uid')"
        fown="WHERE t.\"USER_ID\" = (SELECT id FROM \"USR_USER\" WHERE identity_uid = '$uid')"
    fi
    for t in "${OWNED[@]}"; do
        sql+="$sep SELECT '$t' AS k, count(*) AS n, COALESCE(md5(string_agg(j::text, E'\\n' ORDER BY j::text)), '') AS d FROM (SELECT $expr AS j FROM \"$t\" x $own) s"
        sep=" UNION ALL"
    done
    sql+="$sep SELECT 'INC_PAY_PDF_TEMPLATE_FIELD', count(*), COALESCE(md5(string_agg(j::text, E'\\n' ORDER BY j::text)), '') FROM (SELECT $fexpr AS j FROM \"INC_PAY_PDF_TEMPLATE_FIELD\" f JOIN \"INC_PAY_PDF_TEMPLATE\" t ON t.id = f.template_id $fown) s"
    work -At -F '|' -c "SELECT * FROM ($sql) z ORDER BY 1"
}
count_of() { awk -F'|' -v k="$2" '$1 == k { print $2 }' <<<"$1"; }
seed_run() { set +e; OUT=$(work --single-transaction -v ON_ERROR_STOP=1 "$@" -f db/04_seed_real.sql 2>&1); RC=$?; set -e; return 0; }
expect_refusal() { # label, then the psql -v arguments
    local label=$1
    shift
    local all_before all_after
    all_before=$(dg strict)
    seed_run "$@"
    [ "$RC" -ne 0 ] || fail "$label: the seed exited 0 (it must refuse)"
    # One line must name the variable and say why; psql echoes the literal :'seed_owner_uid' on a syntax error, which is not enough.
    grep -Eiq 'seed_owner_uid.*(missing|not set|unknown|does not exist|no such|not found)|(missing|not set|unknown|does not exist|no such|not found).*seed_owner_uid' <<<"$OUT" \
        || fail "$label: no explicit refusal message naming seed_owner_uid: $(tail -n 8 <<<"$OUT")"
    all_after=$(dg strict)
    [ "$all_before" = "$all_after" ] || fail "$label: rows changed although the seed refused"
    ok "$label refused (exit $RC), nothing written"
}

# --- schema at head, base seed, two synthetic users ----------------------------------------------
assert_scratch
set +e; OUT=$(alembic upgrade head 2>&1); RC=$?; set -e
[ "$RC" -eq 0 ] || fail "alembic upgrade head failed: $(tail -n 15 <<<"$OUT")"
work -f db/02_seed_base.sql >/dev/null
work -f - <<'SQL'
INSERT INTO "USR_USER" (identity_uid, email, display_name) VALUES
    ('seed-owner-uid-0001', 'seed-owner@example.invalid', 'Seed Owner'),
    ('seed-other-uid-0002', 'seed-other@example.invalid', 'Seed Other');
SELECT id AS oid FROM "USR_USER" WHERE identity_uid = 'seed-other-uid-0002' \gset
-- The second user owns a pension plan on the same key the seed uses, a health plan matching the
-- seed's DELETE predicate, and its own employer, contract and template with fields.
INSERT INTO "INC_PENS_PLAN" ("USER_ID", institution_id, valid_from, additional_rate)
    SELECT :oid, id, DATE '2024-11-01', 0.0100 FROM "INC_PENS_INST" WHERE code = 'AFP_PLANVITAL';
INSERT INTO "INC_HLTH_PLAN" ("USER_ID", institution_id, valid_from, valid_to, plan_name, contracted_uf)
    SELECT :oid, id, DATE '2024-11-01', NULL, 'Base', 5.42 FROM "INC_HLTH_INST" WHERE code = 'ESENCIAL';
INSERT INTO "INC_EMPLOYER" ("USER_ID", name) VALUES (:oid, 'SEED-OTHER-EMPLOYER');
SELECT id AS eid FROM "INC_EMPLOYER" WHERE name = 'SEED-OTHER-EMPLOYER' \gset
INSERT INTO "INC_EMP_CONT" ("USER_ID", employer_id, started_at, is_indefinite)
    VALUES (:oid, :eid, DATE '2020-01-01', TRUE);
INSERT INTO "INC_PAY_PDF_TEMPLATE" ("USER_ID", template_id, employer_id, employer_match_pattern)
    VALUES (:oid, 'seed-other-template-v1', :eid, 'seed-other');
INSERT INTO "INC_PAY_PDF_TEMPLATE_FIELD" (template_id, pdf_label_pattern, concept_id, confidence)
    SELECT t.id, f.pat, c.id, f.conf
    FROM "INC_PAY_PDF_TEMPLATE" t
    CROSS JOIN (VALUES ('^OTHER-A$', 'SALARY_BASE', 0.90), ('^OTHER-B$', 'CCAF_LOAN', 0.80)) AS f(pat, code, conf)
    JOIN "INC_PAY_CONCEPT" c ON c.code = f.code
    WHERE t.template_id = 'seed-other-template-v1';
SQL
other_base=$(dg strict "$OTHER_UID")
[ "$(count_of "$other_base" INC_HLTH_PLAN)" -gt 0 ] && [ "$(count_of "$other_base" INC_PAY_PDF_TEMPLATE_FIELD)" -gt 0 ] \
    || fail "the second user's fixtures are missing (health plan or template fields)"
owner_empty=$(dg strict "$OWNER_UID")
[ -z "$(awk -F'|' '$2 + 0 != 0 { print $1 }' <<<"$owner_empty")" ] || fail "the owner has rows before the first load"
ok "schema at head, base seed and two synthetic users loaded"

# --- refusals: missing, empty and unknown owner (exit code and message, nothing written) --------
assert_scratch
expect_refusal "missing owner variable"
expect_refusal "empty owner variable" -v seed_owner_uid=
expect_refusal "unknown owner" -v seed_owner_uid=seed-no-such-uid-9999

# --- first load -------------------------------------------------------------------------------
assert_scratch
seed_run -v "seed_owner_uid=$OWNER_UID"
[ "$RC" -eq 0 ] || fail "the seed failed for an existing owner: $(tail -n 15 <<<"$OUT")"
owner_strict=$(dg strict "$OWNER_UID")
for t in "${SEEDED[@]}" INC_PAY_PDF_TEMPLATE_FIELD; do
    [ "$(count_of "$owner_strict" "$t")" -gt 0 ] || fail "owner has zero rows in $t after the load"
done
[ "$(dg strict "$OTHER_UID")" = "$other_base" ] || fail "the second user's rows changed after the first load (ids included)"
owner_first=$(dg business "$OWNER_UID")
ok "first load: non-zero owner rows in every seeded table, second user's rows byte-equal"

# --- re-run: business-column digest unchanged (Amendment 3) --------------------------------------
seed_run -v "seed_owner_uid=$OWNER_UID"
[ "$RC" -eq 0 ] || fail "the second seed run failed: $(tail -n 15 <<<"$OUT")"
owner_second=$(dg business "$OWNER_UID")
[ "$owner_first" = "$owner_second" ] || fail "the owner's business-column digest changed on re-run"
[ "$(dg strict "$OTHER_UID")" = "$other_base" ] || fail "the second user's rows changed after the re-run (ids included)"
ok "re-run: owner business digest unchanged, second user's rows byte-equal"

echo "PASS: seed owner ($scratch)"
