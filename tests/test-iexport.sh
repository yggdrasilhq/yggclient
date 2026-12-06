#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IEXPORT="$REPO_ROOT/config/usr/local/bin/iexport"

TMPDIR_TEST="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

FAKE_BIN="$TMPDIR_TEST/bin"
mkdir -p "$FAKE_BIN"

cat > "$FAKE_BIN/curl" <<'EOF'
#!/bin/bash
set -euo pipefail
state_dir="${IEXPORT_TEST_STATE:?}"
printf '%s\n' "$*" >> "$state_dir/curl_argv.log"
cat >> "$state_dir/curl_stdin.log"
printf '\n' >> "$state_dir/curl_stdin.log"

count_file="$state_dir/curl_count"
count=0
if [ -f "$count_file" ]; then
  count=$(cat "$count_file")
fi
count=$((count + 1))
printf '%s' "$count" > "$count_file"

fail_until="${FAKE_CURL_FAIL_UNTIL:-0}"
if [ "$count" -le "$fail_until" ]; then
  printf '{"message":"transient error"}\n'
  exit 22
fi

printf '{"accessToken":"fresh-example-token"}\n'
EOF
chmod +x "$FAKE_BIN/curl"

cat > "$FAKE_BIN/infisical" <<'EOF'
#!/bin/bash
set -euo pipefail
state_dir="${IEXPORT_TEST_STATE:?}"
printf '%s\n' "$*" > "$state_dir/infisical_args.log"
printf 'EXAMPLE_SECRET=example-value\n'
EOF
chmod +x "$FAKE_BIN/infisical"

# Build a jq-free PATH directory for testing the python3 fallback.
NOJQ_BIN="$TMPDIR_TEST/nojq_bin"
mkdir -p "$NOJQ_BIN"
ln -s "$FAKE_BIN/curl" "$NOJQ_BIN/curl"
ln -s "$FAKE_BIN/infisical" "$NOJQ_BIN/infisical"
for cmd in bash cat python3 sed grep printenv sleep; do
  cmd_path="$(command -v "$cmd")"
  ln -s "$cmd_path" "$NOJQ_BIN/$cmd"
done

run_case() {
  local name="$1"
  local state_dir="$TMPDIR_TEST/$name"
  mkdir -p "$state_dir"
  printf '%s' "$state_dir"
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="$3"
  if ! printf '%s' "$haystack" | grep -qF -- "$needle"; then
    echo "FAIL: $msg (expected '$needle' in '$haystack')" >&2
    exit 1
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local msg="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    echo "FAIL: $msg (did not expect '$needle' in '$haystack')" >&2
    exit 1
  fi
}

# --- Test 1: Fresh exchange wins over stale INFISICAL_TOKEN, and secret stays out of argv ---
S1="$(run_case case1)"
out1=$(
  PATH="$FAKE_BIN:$PATH" \
  IEXPORT_TEST_STATE="$S1" \
  FAKE_CURL_FAIL_UNTIL=0 \
  INFISICAL_PROJECT_ID="example-project-id" \
  INFISICAL_API_URL="https://secrets.example.invalid" \
  INFISICAL_CLIENT_ID="example-client-id" \
  INFISICAL_CLIENT_SECRET="example-secret-value" \
  INFISICAL_TOKEN="stale-inherited-token" \
  bash "$IEXPORT"
)
assert_contains "$out1" "export EXAMPLE_SECRET=example-value" "case1 exports secret"
inf_args1="$(cat "$S1/infisical_args.log")"
assert_contains "$inf_args1" "--token=fresh-example-token" "case1 fresh token beats stale INFISICAL_TOKEN"
assert_not_contains "$inf_args1" "stale-inherited-token" "case1 stale token must not be used"

curl_argv1="$(cat "$S1/curl_argv.log")"
curl_stdin1="$(cat "$S1/curl_stdin.log")"
assert_not_contains "$curl_argv1" "example-secret-value" "case1 client secret must not appear in curl argv"
assert_contains "$curl_argv1" "--data-binary @-" "case1 curl reads body from stdin"
assert_contains "$curl_stdin1" '"clientSecret":"example-secret-value"' "case1 client secret sent via stdin"

# --- Test 2: Retry transient failures (fail 2 times, succeed on 3rd) ---
S2="$(run_case case2)"
out2=$(
  PATH="$FAKE_BIN:$PATH" \
  IEXPORT_TEST_STATE="$S2" \
  FAKE_CURL_FAIL_UNTIL=2 \
  INFISICAL_PROJECT_ID="example-project-id" \
  INFISICAL_API_URL="https://secrets.example.invalid" \
  INFISICAL_CLIENT_ID="example-client-id" \
  INFISICAL_CLIENT_SECRET="example-secret-value" \
  bash "$IEXPORT"
)
assert_contains "$out2" "export EXAMPLE_SECRET=example-value" "case2 exports secret after retries"
if [ "$(cat "$S2/curl_count")" != "3" ]; then
  echo "FAIL: case2 expected 3 curl attempts, got $(cat "$S2/curl_count")" >&2
  exit 1
fi

# --- Test 3: jq-absent path through python3 ---
S3="$(run_case case3)"
out3=$(
  PATH="$NOJQ_BIN" \
  IEXPORT_TEST_STATE="$S3" \
  FAKE_CURL_FAIL_UNTIL=0 \
  INFISICAL_PROJECT_ID="example-project-id" \
  INFISICAL_API_URL="https://secrets.example.invalid" \
  INFISICAL_CLIENT_ID="example-client-id" \
  INFISICAL_CLIENT_SECRET="example-secret-value" \
  bash "$IEXPORT"
)
assert_contains "$out3" "export EXAMPLE_SECRET=example-value" "case3 python3 fallback succeeds without jq"
inf_args3="$(cat "$S3/infisical_args.log")"
assert_contains "$inf_args3" "--token=fresh-example-token" "case3 python3 fallback extracts accessToken"

# --- Test 4: Total failure gives expected error and exits 1 ---
S4="$(run_case case4)"
set +e
err4=$(
  PATH="$FAKE_BIN:$PATH" \
  IEXPORT_TEST_STATE="$S4" \
  FAKE_CURL_FAIL_UNTIL=99 \
  INFISICAL_PROJECT_ID="example-project-id" \
  INFISICAL_API_URL="https://secrets.example.invalid" \
  INFISICAL_CLIENT_ID="example-client-id" \
  INFISICAL_CLIENT_SECRET="example-secret-value" \
  INFISICAL_TOKEN="stale-inherited-token" \
  bash "$IEXPORT" 2>&1 >/dev/null
)
rc4=$?
set -e
if [ "$rc4" -ne 1 ]; then
  echo "FAIL: case4 expected exit 1, got $rc4" >&2
  exit 1
fi
assert_contains "$err4" "iexport Error: set INFISICAL_TOKEN or INFISICAL_CLIENT_ID+INFISICAL_CLIENT_SECRET." "case4 prints expected error"
if [ "$(cat "$S4/curl_count")" != "3" ]; then
  echo "FAIL: case4 expected 3 curl attempts, got $(cat "$S4/curl_count")" >&2
  exit 1
fi

echo "PASS: all iexport tests passed"
