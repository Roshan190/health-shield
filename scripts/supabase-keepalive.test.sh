#!/usr/bin/env bash
# Local checks for scripts/supabase-keepalive.sh. No network. No real keys.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
script="${root}/scripts/supabase-keepalive.sh"
url="https://yodcqlkkmqssellzketa.supabase.co"

b64url() {
  printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='
}

jwt_with_role() {
  local header payload
  header="$(b64url '{"alg":"none","typ":"JWT"}')"
  payload="$(b64url "$1")"
  printf '%s.%s.sig' "$header" "$payload"
}

anon_key="$(jwt_with_role '{"role":"anon"}')"
service_key="$(jwt_with_role '{"role":"service_role"}')"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mock="${tmp}/curl"
cat >"$mock" <<'EOF'
#!/usr/bin/env bash
mode_file="${KEEPALIVE_MOCK_MODE_FILE:?}"
mode="$(cat "$mode_file")"
outfile=""
prev=""
target=""
for arg in "$@"; do
  if [[ "$prev" == "-o" ]]; then
    outfile="$arg"
  fi
  if [[ "$arg" == https://* ]]; then
    target="$arg"
  fi
  prev="$arg"
done
calls="${KEEPALIVE_MOCK_CALLS:?}"
printf '%s\n' "$target" >>"$calls"
case "$mode" in
  ok | oknl)
    local_nl=""
    if [[ "$mode" == "oknl" ]]; then
      local_nl=$'\n'
    fi
    if [[ "$target" == *"/rpc/touch_ops_keepalive" ]]; then
      printf '%s' "\"2026-12-08T02:17:00.123+00:00\"${local_nl}" >"$outfile"
      printf '%s' "200"
      exit 0
    fi
    if [[ "$target" == *"/ops_keepalive?"* ]]; then
      printf '%s' "[{\"touched_at\":\"2026-12-08T02:17:00.123+00:00\"}]${local_nl}" >"$outfile"
      printf '%s' "200"
      exit 0
    fi
    ;;
  leak)
    printf '%s' '{"code":"42501","message":"PATIENT_NAME_SHOULD_NOT_LEAK","hint":"PATIENT_NAME_SHOULD_NOT_LEAK"}' >"$outfile"
    printf '%s' "401"
    exit 0
    ;;
  missing)
    printf '%s' '{"code":"PGRST202","message":"PATIENT_NAME_SHOULD_NOT_LEAK"}' >"$outfile"
    printf '%s' "404"
    exit 0
    ;;
esac
printf '%s' '{"code":"XX000"}' >"$outfile"
printf '%s' "500"
EOF
chmod +x "$mock"

mode_file="${tmp}/mode"
calls="${tmp}/calls"
: >"$calls"

run_ping() {
  SUPABASE_URL="$url" \
    SUPABASE_ANON_KEY="$1" \
    SUPABASE_KEEPALIVE_CURL="$mock" \
    KEEPALIVE_MOCK_MODE_FILE="$mode_file" \
    KEEPALIVE_MOCK_CALLS="$calls" \
    bash "$script"
}

assert_fail() {
  local name="$1"
  local output="$2"
  local needle="$3"
  if printf '%s' "$output" | grep -q "PATIENT_NAME_SHOULD_NOT_LEAK"; then
    echo "FAIL ${name}: response body leaked" >&2
    exit 1
  fi
  if printf '%s' "$output" | grep -q "$anon_key"; then
    echo "FAIL ${name}: anon key leaked" >&2
    exit 1
  fi
  if printf '%s' "$output" | grep -q "$service_key"; then
    echo "FAIL ${name}: service key leaked" >&2
    exit 1
  fi
  if ! printf '%s' "$output" | grep -q "$needle"; then
    echo "FAIL ${name}: expected '${needle}' in:" >&2
    printf '%s\n' "$output" >&2
    exit 1
  fi
  echo "ok ${name}"
}

echo ok >"$mode_file"
out="$(run_ping "$anon_key")"
if [[ "$out" != "keepalive ok touched_at=2026-12-08T02:17:00.123+00:00" ]]; then
  echo "FAIL success output: $out" >&2
  exit 1
fi
if [[ "$(wc -l <"$calls")" -ne 2 ]]; then
  echo "FAIL expected 2 requests, got $(wc -l <"$calls")" >&2
  exit 1
fi
echo "ok success"

echo oknl >"$mode_file"
: >"$calls"
out="$(run_ping "$anon_key")"
if [[ "$out" != "keepalive ok touched_at=2026-12-08T02:17:00.123+00:00" ]]; then
  echo "FAIL trailing newline output: $out" >&2
  exit 1
fi
echo "ok trailing newline"

: >"$calls"
set +e
out="$(run_ping "$service_key" 2>&1)"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "FAIL service_role key was accepted" >&2
  exit 1
fi
if [[ -s "$calls" ]]; then
  echo "FAIL service_role key was sent on the wire" >&2
  exit 1
fi
assert_fail "reject service_role" "$out" "service_role"

: >"$calls"
set +e
out="$(SUPABASE_URL="$url" SUPABASE_ANON_KEY="sb_secret_not_a_real_key" SUPABASE_KEEPALIVE_CURL="$mock" KEEPALIVE_MOCK_MODE_FILE="$mode_file" KEEPALIVE_MOCK_CALLS="$calls" bash "$script" 2>&1)"
status=$?
set -e
if [[ "$status" -eq 0 || -s "$calls" ]]; then
  echo "FAIL sb_secret key was accepted or sent" >&2
  exit 1
fi
assert_fail "reject sb_secret" "$out" "secret key"

echo leak >"$mode_file"
: >"$calls"
set +e
out="$(run_ping "$anon_key" 2>&1)"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "FAIL leak fixture was treated as success" >&2
  exit 1
fi
assert_fail "hide unexpected body" "$out" "error code: 42501"

echo missing >"$mode_file"
: >"$calls"
set +e
out="$(run_ping "$anon_key" 2>&1)"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "FAIL missing function was treated as success" >&2
  exit 1
fi
assert_fail "missing function hint" "$out" "20261208120000_ops_keepalive.sql"

set +e
out="$(SUPABASE_URL="https://example.com" SUPABASE_ANON_KEY="$anon_key" bash "$script" 2>&1)"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "FAIL bad URL was accepted" >&2
  exit 1
fi
assert_fail "reject bad url" "$out" "SUPABASE_URL must look like"

set +e
out="$(SUPABASE_URL="$url" bash "$script" 2>&1)"
status=$?
set -e
if [[ "$status" -eq 0 ]]; then
  echo "FAIL missing key was accepted" >&2
  exit 1
fi
assert_fail "missing key" "$out" "SUPABASE_ANON_KEY"

echo ok >"$mode_file"
: >"$calls"
publishable_out="$(
  SUPABASE_URL="$url" \
    SUPABASE_ANON_KEY="sb_publishable_test_only_not_real" \
    SUPABASE_KEEPALIVE_CURL="$mock" \
    KEEPALIVE_MOCK_MODE_FILE="$mode_file" \
    KEEPALIVE_MOCK_CALLS="$calls" \
    bash "$script"
)"
if [[ "$publishable_out" != "keepalive ok touched_at=2026-12-08T02:17:00.123+00:00" ]]; then
  echo "FAIL publishable key: $publishable_out" >&2
  exit 1
fi
echo "ok publishable key"

echo "all keepalive tests passed"
