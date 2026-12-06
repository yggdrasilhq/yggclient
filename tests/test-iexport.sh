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
printf '%s' "${INFISICAL_TOKEN:-}" > "$state_dir/infisical_token_env.log"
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

# --- Test 1: Fresh exchange wins over stale INFISICAL_TOKEN, and credentials stay out of argv/logs ---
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
assert_not_contains "$out1" "fresh-example-token" "case1 access token must not appear in stdout"
assert_not_contains "$out1" "example-secret-value" "case1 client secret must not appear in stdout"
inf_args1="$(cat "$S1/infisical_args.log")"
inf_env1="$(cat "$S1/infisical_token_env.log")"
assert_not_contains "$inf_args1" "fresh-example-token" "case1 access token must not appear in infisical argv"
assert_not_contains "$inf_args1" "stale-inherited-token" "case1 stale token must not appear in infisical argv"
assert_not_contains "$inf_args1" "example-secret-value" "case1 client secret must not appear in infisical argv"
assert_not_contains "$inf_args1" "--token" "case1 --token flag must not be passed to infisical"
if [ "$inf_env1" != "fresh-example-token" ]; then
  echo "FAIL: case1 expected INFISICAL_TOKEN=fresh-example-token in infisical env, got '$inf_env1'" >&2
  exit 1
fi

curl_argv1="$(cat "$S1/curl_argv.log")"
curl_stdin1="$(cat "$S1/curl_stdin.log")"
assert_not_contains "$curl_argv1" "example-secret-value" "case1 client secret must not appear in curl argv"
assert_not_contains "$curl_argv1" "fresh-example-token" "case1 access token must not appear in curl argv"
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
inf_env3="$(cat "$S3/infisical_token_env.log")"
assert_not_contains "$inf_args3" "fresh-example-token" "case3 access token must not appear in infisical argv"
if [ "$inf_env3" != "fresh-example-token" ]; then
  echo "FAIL: case3 python3 fallback expected INFISICAL_TOKEN=fresh-example-token in env, got '$inf_env3'" >&2
  exit 1
fi

# --- Test 4: Total failure gives universal-auth exchange failed error and exits 1 ---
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
assert_contains "$err4" "iexport Error: universal-auth exchange failed (check INFISICAL_CLIENT_ID/SECRET)." "case4 prints exchange-failure error"
assert_not_contains "$err4" "example-secret-value" "case4 client secret must not appear in error logs"
if [ "$(cat "$S4/curl_count")" != "3" ]; then
  echo "FAIL: case4 expected 3 curl attempts, got $(cat "$S4/curl_count")" >&2
  exit 1
fi

# --- Test 5: Missing both token and client credentials gives missing-credentials error ---
S5="$(run_case case5)"
set +e
err5=$(
  PATH="$FAKE_BIN:$PATH" \
  IEXPORT_TEST_STATE="$S5" \
  INFISICAL_PROJECT_ID="example-project-id" \
  INFISICAL_API_URL="https://secrets.example.invalid" \
  INFISICAL_CLIENT_ID="" \
  INFISICAL_CLIENT_SECRET="" \
  INFISICAL_TOKEN="" \
  bash "$IEXPORT" 2>&1 >/dev/null
)
rc5=$?
set -e
if [ "$rc5" -ne 1 ]; then
  echo "FAIL: case5 expected exit 1, got $rc5" >&2
  exit 1
fi
assert_contains "$err5" "iexport Error: set INFISICAL_TOKEN or INFISICAL_CLIENT_ID+INFISICAL_CLIENT_SECRET." "case5 prints missing-credentials error"

# --- Test 6: Special characters (quotes, backslashes, newlines) in credentials encode to valid JSON ---
special_id=$'id-"quote"\\slash\nnewline'
special_secret=$'sec-"quote"\\slash\nnewline'

S6_jq="$(run_case case6_jq)"
PATH="$FAKE_BIN:$PATH" \
IEXPORT_TEST_STATE="$S6_jq" \
FAKE_CURL_FAIL_UNTIL=0 \
INFISICAL_PROJECT_ID="example-project-id" \
INFISICAL_API_URL="https://secrets.example.invalid" \
INFISICAL_CLIENT_ID="$special_id" \
INFISICAL_CLIENT_SECRET="$special_secret" \
bash "$IEXPORT" >/dev/null

EXPECT_ID="$special_id" EXPECT_SECRET="$special_secret" python3 -c '
import json, os, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
assert data["clientId"] == os.environ["EXPECT_ID"], f"clientId mismatch: {data!r}"
assert data["clientSecret"] == os.environ["EXPECT_SECRET"], f"clientSecret mismatch: {data!r}"
' "$S6_jq/curl_stdin.log"
assert_not_contains "$(cat "$S6_jq/curl_argv.log")" "$special_secret" "case6_jq special secret must not appear in curl argv"

S6_py="$(run_case case6_py)"
PATH="$NOJQ_BIN" \
IEXPORT_TEST_STATE="$S6_py" \
FAKE_CURL_FAIL_UNTIL=0 \
INFISICAL_PROJECT_ID="example-project-id" \
INFISICAL_API_URL="https://secrets.example.invalid" \
INFISICAL_CLIENT_ID="$special_id" \
INFISICAL_CLIENT_SECRET="$special_secret" \
bash "$IEXPORT" >/dev/null

EXPECT_ID="$special_id" EXPECT_SECRET="$special_secret" python3 -c '
import json, os, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
assert data["clientId"] == os.environ["EXPECT_ID"], f"clientId mismatch: {data!r}"
assert data["clientSecret"] == os.environ["EXPECT_SECRET"], f"clientSecret mismatch: {data!r}"
' "$S6_py/curl_stdin.log"
assert_not_contains "$(cat "$S6_py/curl_argv.log")" "$special_secret" "case6_py special secret must not appear in curl argv"

echo "PASS: all iexport tests passed"
