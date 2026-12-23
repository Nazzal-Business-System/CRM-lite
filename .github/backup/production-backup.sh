#!/usr/bin/env bash
# Production-only connection policy. No private identities enter this container.
set +x
set -Eeuo pipefail
umask 077
fail() { printf '%s\n' "::error::$1" >&2; exit 1; }

[[ "${DATABASE_URL:-}" =~ ^postgres(ql)?:// && "$DATABASE_URL" != *'#'* ]] \
  || fail 'Configure a PostgreSQL URI for the dedicated backup role. Connection details suppressed.'
ca_bundle="${BACKUP_CA_BUNDLE:-/crm-trust/roots.pem}"
# The path is appended to a URI: only unambiguous absolute container paths.
[[ "$ca_bundle" =~ ^/[A-Za-z0-9_./-]+$ && -s "$ca_bundle" && -r "$ca_bundle" ]] \
  || fail 'The production CA trust bundle is missing or invalid.'

# libpq uses the last occurrence. Never trust weaker SSL or owner-role defaults
# embedded in the configured URI. Disable GSS encryption so TLS is mandatory.
separator='?'
[[ "$DATABASE_URL" != *'?'* ]] || separator='&'
export DATABASE_URL="${DATABASE_URL}${separator}sslmode=verify-full&sslrootcert=${ca_bundle}&gssencmode=disable&user=crm_backup&dbname=neondb&connect_timeout=15&ssl_min_protocol_version=TLSv1.2"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec bash "$script_dir/backup.sh"
