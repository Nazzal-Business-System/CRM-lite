#!/usr/bin/env bash
# Disposable certificates, identities and synthetic data only; --network none.
set +x
set -Eeuo pipefail
umask 077
unset DATABASE_URL PGDATABASE PGSERVICE PGSERVICEFILE PGPASSFILE PGPASSWORD PGOPTIONS
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
work_root="${BACKUP_WORK_ROOT:-/work}"
output_root="${BACKUP_OUTPUT_ROOT:-/encrypted}"
work="$(mktemp -d "$work_root/production-tls-test.XXXXXXXX")"
public_trust="$(mktemp -d "$work_root/production-tls-trust.XXXXXXXX")"
as_postgres() { if [[ "$(id -u)" == 0 ]]; then gosu postgres "$@"; else "$@"; fi; }
run_backup() {
  if [[ "$(id -u)" == 0 ]]; then
    gosu 1001:1001 bash "$script_dir/production-backup.sh"
  else
    bash "$script_dir/production-backup.sh"
  fi
}
stage=initialization
cleanup() {
  result=$?
  if [[ "$result" != 0 ]]; then printf 'FAIL: isolated TLS test stage: %s\n' "$stage" >&2; fi
  as_postgres pg_ctl -D "$work/pgdata" -m immediate stop >/dev/null 2>&1 || true
  rm -f -- "$output_root/${BACKUP_NAME:-unused}" "$output_root/${BACKUP_NAME:-unused}.partial"
  rm -rf -- "$work"
  rm -rf -- "$public_trust"
}
trap cleanup EXIT

# Private test keys exist only in /work tmpfs and are never printed.
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 1 \
  -subj /CN=Disposable-Backup-Test-CA -keyout "$work/ca.key" -out "$work/ca.crt" >"$work/openssl.log" 2>&1
openssl req -newkey rsa:2048 -nodes -sha256 -subj /CN=localhost \
  -keyout "$work/server.key" -out "$work/server.csr" >>"$work/openssl.log" 2>&1
printf '%s\n' 'subjectAltName=DNS:localhost' 'extendedKeyUsage=serverAuth' 'basicConstraints=CA:FALSE' > "$work/server.ext"
openssl x509 -req -sha256 -days 1 -in "$work/server.csr" \
  -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial \
  -extfile "$work/server.ext" -out "$work/server.crt" >>"$work/openssl.log" 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 1 \
  -subj /CN=Unrelated-Disposable-CA -keyout "$work/untrusted.key" -out "$work/untrusted.crt" >>"$work/openssl.log" 2>&1
cp "$work/ca.crt" "$work/untrusted.crt" "$public_trust/"
chmod 755 "$public_trust"
chmod 444 "$public_trust/ca.crt" "$public_trust/untrusted.crt"
if [[ "$(id -u)" == 0 ]]; then
  chown 1001:1001 "$output_root"
  chmod 700 "$output_root"
fi
mkdir "$work/socket"
if [[ "$(id -u)" == 0 ]]; then chown -R postgres:postgres "$work"; fi
as_postgres initdb -D "$work/pgdata" --auth=trust --username=postgres --no-instructions > /dev/null
as_postgres pg_ctl -D "$work/pgdata" -l "$work/postgres.log" \
  -o "-k $work/socket -c listen_addresses=127.0.0.1 -c ssl=on -c ssl_cert_file=$work/server.crt -c ssl_key_file=$work/server.key -c neon.project_id=isolated-project -c neon.branch_id=isolated-branch" \
  -w start > /dev/null
export PGHOST="$work/socket" PGUSER=postgres PGDATABASE=postgres
TEST_PSQL_BINARY="$(command -v psql)"
export TEST_PSQL_BINARY
"$TEST_PSQL_BINARY" -Xq --set=ON_ERROR_STOP=1 --command='CREATE DATABASE neondb' > /dev/null
"$TEST_PSQL_BINARY" -Xq --set=ON_ERROR_STOP=1 --command='CREATE ROLE crm_backup LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS' > /dev/null
"$TEST_PSQL_BINARY" -Xq --dbname=neondb --set=ON_ERROR_STOP=1 \
  --command="CREATE TABLE tls_fixture (id integer PRIMARY KEY, label text NOT NULL); INSERT INTO tls_fixture VALUES (1, 'synthetic TLS backup fixture'); GRANT USAGE ON SCHEMA public TO crm_backup; GRANT SELECT ON ALL TABLES IN SCHEMA public TO crm_backup;" > /dev/null
age-keygen -o "$work/test.identity" 2> /dev/null
BACKUP_AGE_RECIPIENT="$(age-keygen -y "$work/test.identity")"
export BACKUP_AGE_RECIPIENT
export BACKUP_EXPECTED_DATABASE=neondb BACKUP_EXPECTED_NEON_PROJECT=isolated-project BACKUP_EXPECTED_NEON_BRANCH=isolated-branch
export BACKUP_NAME=crm-postgres-20000101T000010Z.dump.age BACKUP_CA_BUNDLE="$public_trust/ca.crt"
# Intentionally weaker settings and wrong role/database: production policy must
# override all of these. No real credentials are used.
export DATABASE_URL='postgresql://postgres:fake-test-password@localhost/postgres?sslmode=disable&sslrootcert=/missing&user=postgres&dbname=postgres'

# Inspect the actual authenticated connection, not just the rewritten URI text.
# Injected into the child production Bash process.
# shellcheck disable=SC2329,SC2317
psql() {
  local uri='' connection_state
  for arg in "$@"; do case "$arg" in --dbname=*) uri="${arg#--dbname=}" ;; esac; done
  if [[ -n "$uri" ]]; then
    connection_state="$("$TEST_PSQL_BINARY" --dbname="$uri" -XAt --no-password --set=ON_ERROR_STOP=1 \
      --command="SELECT current_user || '|' || current_database() || '|' || ssl::text FROM pg_stat_ssl WHERE pid=pg_backend_pid()")" || return 1
    [[ "$connection_state" == 'crm_backup|neondb|true' ]] || return 1
  fi
  "$TEST_PSQL_BINARY" "$@"
}
export -f psql

stage='trusted TLS, enforced backup role and URI overrides'
run_backup > "$work/result.log" 2>&1
[[ -s "$output_root/$BACKUP_NAME" ]]
[[ "$(stat -c %a "$output_root/$BACKUP_NAME")" == 600 ]]
if [[ "$(id -u)" == 0 ]]; then
  [[ "$(stat -c %u:%g "$output_root/$BACKUP_NAME")" == 1001:1001 ]]
  gosu 1001:1001 test ! -r "$work/test.identity"
fi
stage='authenticated decryption and isolated restore'
age --decrypt --identity "$work/test.identity" --output "$work/restored.dump" "$output_root/$BACKUP_NAME" 2> /dev/null
createdb tls_recovered
pg_restore --no-owner --no-privileges --exit-on-error --single-transaction --dbname=tls_recovered "$work/restored.dump" > /dev/null
[[ "$("$TEST_PSQL_BINARY" -XAt --dbname=tls_recovered --command='SELECT label FROM tls_fixture WHERE id=1')" == 'synthetic TLS backup fixture' ]]
rm -f -- "$output_root/$BACKUP_NAME"

stage='URI without an existing query string'
DATABASE_URL='postgresql://postgres@localhost/postgres' run_backup > "$work/result.log" 2>&1
age --decrypt --identity "$work/test.identity" --output /dev/null "$output_root/$BACKUP_NAME" 2> /dev/null
rm -f -- "$output_root/$BACKUP_NAME"

stage='TLS failures must publish nothing'
for failure in missing_ca invalid_uri uri_fragment wrong_hostname untrusted_ca wrong_target; do
  case "$failure" in
    missing_ca) if BACKUP_CA_BUNDLE=/missing run_backup > "$work/result.log" 2>&1; then exit 1; fi ;;
    invalid_uri) if DATABASE_URL='host=localhost user=postgres' run_backup > "$work/result.log" 2>&1; then exit 1; fi ;;
    uri_fragment) if DATABASE_URL='postgresql://crm_backup@localhost/neondb#fragment' run_backup > "$work/result.log" 2>&1; then exit 1; fi ;;
    wrong_hostname) if DATABASE_URL='postgresql://crm_backup@127.0.0.1/neondb' run_backup > "$work/result.log" 2>&1; then exit 1; fi ;;
    untrusted_ca) if BACKUP_CA_BUNDLE="$public_trust/untrusted.crt" run_backup > "$work/result.log" 2>&1; then exit 1; fi ;;
    wrong_target) if BACKUP_EXPECTED_NEON_BRANCH=wrong-branch run_backup > "$work/result.log" 2>&1; then exit 1; fi ;;
  esac
  [[ ! -e "$output_root/$BACKUP_NAME" && ! -e "$output_root/$BACKUP_NAME.partial" ]]
  if grep -q 'fake-test-password\|AGE-SECRET-KEY-\|synthetic TLS backup fixture' "$work/result.log"; then exit 1; fi
done

stage='plaintext-only server must fail closed'
as_postgres pg_ctl -D "$work/pgdata" -m fast stop > /dev/null
as_postgres pg_ctl -D "$work/pgdata" -l "$work/postgres.log" \
  -o "-k $work/socket -c listen_addresses=127.0.0.1 -c ssl=off -c neon.project_id=isolated-project -c neon.branch_id=isolated-branch" \
  -w start > /dev/null
if run_backup > "$work/result.log" 2>&1; then exit 1; fi
[[ ! -e "$output_root/$BACKUP_NAME" && ! -e "$output_root/$BACKUP_NAME.partial" ]]
[[ -z "$(find "$work_root" -maxdepth 1 -type d -name 'crm-backup.*' -print -quit)" ]]
printf '%s\n' 'PASS: enforced TLS and backup role; non-root output mode 600; encrypted synthetic backup restores; missing/untrusted CA, hostname mismatch, wrong target and plaintext-only server fail closed.'
