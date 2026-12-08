#!/usr/bin/env bash
# D-042. Hit Postgres through PostgREST so a free-plan Supabase project
# registers database activity. Writes now() onto the singleton ops_keepalive
# row, then reads that timestamp back. Refuses service-role keys. Never prints
# the key or an unexpected response body (that body could be private data if
# the URL or the query were ever pointed at a vault table).

set -euo pipefail

TIMESTAMP_RE='[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}[^"]*'

LAST_STATUS=""
LAST_BODY=""

keepalive_curl() {
  if [[ -n "${SUPABASE_KEEPALIVE_CURL:-}" ]]; then
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
      echo "SUPABASE_KEEPALIVE_CURL must not be set in GitHub Actions." >&2
      exit 1
    fi
    "$SUPABASE_KEEPALIVE_CURL" "$@"
    return
  fi
  command curl --proto '=https' --tlsv1.2 --max-redirs 0 --silent --show-error --max-time 30 "$@"
}

die() {
  echo "$1" >&2
  exit 1
}

b64url_decode() {
  local payload="$1"
  local mod=$((${#payload} % 4))
  if [[ "$mod" -eq 1 ]]; then
    return 1
  fi
  if [[ "$mod" -eq 2 ]]; then
    payload="${payload}=="
  elif [[ "$mod" -eq 3 ]]; then
    payload="${payload}="
  fi
  printf '%s' "$payload" | tr '_-' '/+' | base64 -d 2>/dev/null
}

# anon JWT or sb_publishable_*. Reject service_role and sb_secret_* before any request.
assert_anon_or_publishable_key() {
  local key="$1"
  if [[ "$key" == sb_secret_* ]]; then
    die "SUPABASE_ANON_KEY looks like a secret key. Use the anon or publishable key, never service_role."
  fi
  if [[ "$key" == sb_publishable_* ]]; then
    return 0
  fi
  local payload json role
  payload="$(printf '%s' "$key" | cut -d. -f2)"
  if [[ -z "$payload" || "$payload" == "$key" ]]; then
    die "SUPABASE_ANON_KEY is not an anon JWT or a publishable key. Do not use the service_role key."
  fi
  json="$(b64url_decode "$payload" || true)"
  if [[ ! "$json" =~ \"role\"[[:space:]]*:[[:space:]]*\"([a-z_]+)\" ]]; then
    die "SUPABASE_ANON_KEY is not an anon JWT or a publishable key. Do not use the service_role key."
  fi
  role="${BASH_REMATCH[1]}"
  if [[ "$role" != "anon" ]]; then
    die "SUPABASE_ANON_KEY has role '${role}'. Use the anon or publishable key, never service_role."
  fi
}

print_error_code() {
  if [[ "$LAST_BODY" =~ \"code\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9]+)\" ]]; then
    local code="${BASH_REMATCH[1]}"
    echo "error code: ${code}" >&2
    case "$code" in
      PGRST202 | PGRST205)
        echo "Apply supabase/migrations/20261208120000_ops_keepalive.sql on project yodcqlkkmqssellzketa, then run this again." >&2
        ;;
      42501)
        echo "This key cannot use ops_keepalive. Apply the migration grants, and use the anon or publishable key." >&2
        ;;
      PGRST301)
        echo "The API key was rejected. Set GitHub secret SUPABASE_ANON_KEY to the anon or publishable key." >&2
        ;;
    esac
  elif [[ "$LAST_STATUS" == "401" ]]; then
    echo "The API key was rejected. Set GitHub secret SUPABASE_ANON_KEY to the anon or publishable key." >&2
  fi
}

fail_response() {
  echo "$1 failed (HTTP ${LAST_STATUS})." >&2
  print_error_code
  exit 1
}

request() {
  local method="$1"
  local url="$2"
  local data="${3-}"
  local tmp
  tmp="$(mktemp)"
  local status
  if [[ -n "$data" ]]; then
    status="$(
      keepalive_curl -o "$tmp" -w "%{http_code}" -X "$method" "$url" \
        -H "apikey: ${SUPABASE_ANON_KEY}" \
        -H "Authorization: Bearer ${SUPABASE_ANON_KEY}" \
        -H "Accept: application/json" \
        -H "Content-Type: application/json" \
        -H "Cache-Control: no-cache" \
        --data-binary "$data"
    )" || {
      rm -f "$tmp"
      die "$method request failed before an HTTP status (network or TLS)."
    }
  else
    status="$(
      keepalive_curl -o "$tmp" -w "%{http_code}" -X "$method" "$url" \
        -H "apikey: ${SUPABASE_ANON_KEY}" \
        -H "Authorization: Bearer ${SUPABASE_ANON_KEY}" \
        -H "Accept: application/json" \
        -H "Cache-Control: no-cache"
    )" || {
      rm -f "$tmp"
      die "$method request failed before an HTTP status (network or TLS)."
    }
  fi
  LAST_STATUS="$status"
  LAST_BODY="$(cat "$tmp")"
  rm -f "$tmp"
  # PostgREST sometimes ends the body with a newline. The success checks are anchored.
  LAST_BODY="${LAST_BODY%"${LAST_BODY##*[![:space:]]}"}"
}

main() {
  if [[ -z "${SUPABASE_URL:-}" || -z "${SUPABASE_ANON_KEY:-}" ]]; then
    die "Missing SUPABASE_URL or SUPABASE_ANON_KEY. In GitHub: Settings → Secrets and variables → Actions → secret SUPABASE_ANON_KEY (anon or publishable key, never service_role)."
  fi

  local base="${SUPABASE_URL%/}"
  if [[ ! "$base" =~ ^https://[a-z0-9]{20}\.supabase\.co$ ]]; then
    die "SUPABASE_URL must look like https://<project-ref>.supabase.co"
  fi

  if [[ "$SUPABASE_ANON_KEY" =~ [[:space:]] ]]; then
    die "SUPABASE_ANON_KEY must be a single token with no spaces or newlines."
  fi
  assert_anon_or_publishable_key "$SUPABASE_ANON_KEY"

  request POST "${base}/rest/v1/rpc/touch_ops_keepalive" "{}"
  if [[ "$LAST_STATUS" != "200" ]] || [[ ! "$LAST_BODY" =~ ^\"${TIMESTAMP_RE}\"$ ]]; then
    fail_response "touch_ops_keepalive"
  fi

  request GET "${base}/rest/v1/ops_keepalive?select=touched_at&id=eq.1"
  if [[ "$LAST_STATUS" != "200" ]] || [[ ! "$LAST_BODY" =~ ^\[\{[[:space:]]*\"touched_at\"[[:space:]]*:[[:space:]]*\"(${TIMESTAMP_RE})\"[[:space:]]*\}\]$ ]]; then
    fail_response "read ops_keepalive"
  fi

  echo "keepalive ok touched_at=${BASH_REMATCH[1]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main
fi
