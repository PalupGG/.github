#!/usr/bin/env bash
# Fixture harness for the D1 id resolve step inlined in fleet-worker-code.yml (issue #115).
#
# The SHIPPED bytes run here — the step's `run:` block is extracted from the workflow, never
# copied — under a stubbed PATH: a `curl` that answers the Cloudflare API from a fixture, and
# a workdir whose wrangler config maps the probed name to a placeholder id. That config is the
# whole defect: wrangler resolves a database NAME through it, asks the API for the PLACEHOLDER
# id and dies 7404 while the real database exists (chat run 47661707379).
#
#   T1  the shadowing config        — the step returns the real id, from ONE by-name request
#                                     that never mentions the placeholder
#   T2  no row with that name       — fail closed, naming the founder provisioning step
#   T3  .success == false           — fail closed as an auth/API refusal, errors printed
#   T4  a successful, unusable id   — fail closed as a malformed answer
#   T5  a non-JSON body             — fail closed as a malformed answer
#   T6  the shipped step resolves nothing through wrangler any more
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/fleet-worker-code.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# The step's run: block, dedented by ten spaces (the runner-preflight convention, #112).
STEP="$WORK/step.sh"
awk '
  /^      - name: Resolve the D1 id/ { f=1; next }
  f && /^      - name: /            { exit }
  f && /^        run: \|$/          { b=1; next }
  b && /^$/                         { print ""; next }
  b && /^          /                { sub(/^          /, ""); print; next }
  b                                 { exit }
' "$WF" > "$STEP"

# A FAKE PATH ALONE: npx and wrangler are absent from it on purpose, so a step that still
# resolves the name through wrangler cannot pass by finding the runner's copy.
BIN="$WORK/bin"; mkdir -p "$BIN"
for u in sh jq grep head cat cp; do ln -s "$(command -v "$u")" "$BIN/$u"; done
cat > "$BIN/curl" <<'SHIM'
#!/bin/sh
# Records the request and serves ${D1_STUB_FIXTURE} to the file named by -o.
echo "$*" >> "${CURL_LOG:?}"
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --data-urlencode|-H|--max-time) shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$out" ] && cp "$D1_STUB_FIXTURE" "$out"
exit "${D1_STUB_RC:-0}"
SHIM
chmod +x "$BIN/curl"

# The caller's checkout: a wrangler config that maps the probed name to a placeholder id,
# exactly chat's committed shape ("chat" -> "chat-index-local").
CHECKOUT="$WORK/checkout"; mkdir -p "$CHECKOUT"
cat > "$CHECKOUT/wrangler.jsonc" <<'JSONC'
{
  "name": "chat",
  "d1_databases": [
    { "binding": "DB", "database_name": "chat", "database_id": "chat-index-local" }
  ]
}
JSONC

REAL_ID=0e3a75b9-77f4-4ebc-adbc-f0ea25903f43
cat > "$WORK/ok.json" <<JSON
{"success":true,"errors":[],"messages":[],"result":[
  {"uuid":"11111111-2222-4333-8444-555555555555","name":"identity"},
  {"uuid":"$REAL_ID","name":"chat"}],"result_info":{"count":2}}
JSON
cat > "$WORK/missing.json" <<'JSON'
{"success":true,"errors":[],"messages":[],
 "result":[{"uuid":"11111111-2222-4333-8444-555555555555","name":"identity"}],"result_info":{"count":1}}
JSON
cat > "$WORK/denied.json" <<'JSON'
{"success":false,"errors":[{"code":10000,"message":"Authentication error"}],"messages":[],"result":null}
JSON
cat > "$WORK/no-uuid.json" <<'JSON'
{"success":true,"errors":[],"messages":[],"result":[{"name":"chat","uuid":null}],"result_info":{"count":1}}
JSON
printf 'not json at all\n' > "$WORK/garbage.json"

run() { # <fixture> — the shipped step against the fake PATH alone, in the caller's checkout
  ( cd "$CHECKOUT" &&
    PATH="$BIN" CURL_LOG="$WORK/curl.log" D1_STUB_FIXTURE="$WORK/$1" \
      RUNNER_TEMP="$WORK" GITHUB_ENV="$WORK/github_env" D1=chat \
      CLOUDFLARE_ACCOUNT_ID=acct CLOUDFLARE_API_TOKEN=stub-token \
      sh "$STEP" ) > "$WORK/out" 2>&1
  echo $? > "$WORK/rc"
}

if [ ! -s "$STEP" ]; then
  echo "FAIL: no 'Resolve the D1 id' run: block could be extracted from fleet-worker-code.yml"
  echo "d1-resolve: passed=0 failed=1"
  exit 1
fi

# T1 — the shadowing config: the real id comes back, and the request was BY NAME.
: > "$WORK/curl.log"; rm -f "$WORK/github_env"; run ok.json; rc=$(cat "$WORK/rc")
if [ "$rc" -ne 0 ]; then
  bad "T1 shadowing config: exit $rc"; cat "$WORK/out"
elif [ "$(cat "$WORK/github_env" 2>/dev/null)" != "DB_ID=$REAL_ID" ]; then
  bad "T1 shadowing config: GITHUB_ENV is '$(cat "$WORK/github_env" 2>/dev/null)', expected 'DB_ID=$REAL_ID'"; cat "$WORK/out"
elif ! grep -q "d1/database" "$WORK/curl.log" || ! grep -q "name=chat" "$WORK/curl.log"; then
  bad "T1 shadowing config: the request was not by name: $(cat "$WORK/curl.log")"
elif grep -q "chat-index-local" "$WORK/curl.log"; then
  bad "T1 shadowing config: the placeholder id was sent to the API: $(cat "$WORK/curl.log")"
elif [ "$(wc -l < "$WORK/curl.log")" -ne 1 ]; then
  bad "T1 shadowing config: $(wc -l < "$WORK/curl.log") requests, expected 1"
else
  ok "T1 shadowing config: one by-name request, real id $REAL_ID"
fi

# T2 — the account has no database of that name: fail closed, name the founder step.
run missing.json; rc=$(cat "$WORK/rc")
if [ "$rc" -ne 1 ]; then
  bad "T2 missing database: exit $rc, expected 1"; cat "$WORK/out"
elif ! grep -q "^::error::no 'chat' D1 database" "$WORK/out"; then
  bad "T2 missing database: no '::error::no ... D1 database' line"; cat "$WORK/out"
elif ! grep -q "jurisdiction" "$WORK/out"; then
  bad "T2 missing database: the message does not name the EU provisioning step"; cat "$WORK/out"
else
  ok "T2 missing database: exit 1 naming the founder provisioning step"
fi

# T3 — the API refused (revoked token, wrong account): its own message, the API errors shown.
run denied.json; rc=$(cat "$WORK/rc")
if [ "$rc" -ne 1 ]; then
  bad "T3 API refusal: exit $rc, expected 1"; cat "$WORK/out"
elif ! grep -q "^::error::.*auth or API failure" "$WORK/out"; then
  bad "T3 API refusal: no auth/API-failure line"; cat "$WORK/out"
elif ! grep -q "10000.*Authentication error" "$WORK/out"; then
  bad "T3 API refusal: the API's own errors are not printed"; cat "$WORK/out"
elif grep -q "jurisdiction" "$WORK/out"; then
  bad "T3 API refusal: an auth failure was reported as a missing database"; cat "$WORK/out"
else
  ok "T3 API refusal: exit 1, the API errors printed, not called a missing database"
fi

# T4 — success, but the row carries no id: a malformed answer, never an empty DB_ID.
run no-uuid.json; rc=$(cat "$WORK/rc")
if [ "$rc" -ne 1 ]; then
  bad "T4 unusable id: exit $rc, expected 1"; cat "$WORK/out"
elif ! grep -q "^::error::.*malformed" "$WORK/out"; then
  bad "T4 unusable id: no malformed-answer line"; cat "$WORK/out"
else
  ok "T4 unusable id: exit 1 as a malformed answer"
fi

# T5 — a body that is not JSON at all (a proxy error page): still a malformed answer.
run garbage.json; rc=$(cat "$WORK/rc")
if [ "$rc" -ne 1 ]; then
  bad "T5 non-JSON body: exit $rc, expected 1"; cat "$WORK/out"
elif ! grep -q "^::error::.*malformed" "$WORK/out"; then
  bad "T5 non-JSON body: no malformed-answer line"; cat "$WORK/out"
else
  ok "T5 non-JSON body: exit 1 as a malformed answer"
fi

# T6 — the defect itself: nothing in the shipped step resolves a name through wrangler.
if grep -q "d1 info" "$STEP"; then
  bad "T6 the shipped step still runs 'wrangler d1 info' — it reads the caller's config"
elif ! grep -q "api.cloudflare.com" "$STEP"; then
  bad "T6 the shipped step names no Cloudflare API endpoint"
else
  ok "T6 the shipped step resolves by name through the API, no wrangler"
fi

echo "d1-resolve: passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
