#!/usr/bin/env bash
# Fixture harness for fleet-worker-code.yml's artifact-only rule (issue #123).
#
# wrangler re-runs the config's `build.command` on every deploy path (`deploy --dry-run`,
# `versions upload`) in an environment without the caller's stamps, so a build-time value
# stamped into build_command (the version fact's CHAT_COMMIT/CHAT_BUILD_RUN, chat#107) is
# rebuilt OUT of the bundle before it is packed or uploaded — and a Worker that stamps
# build-time values answers them null, indistinguishable from "no wiring".
#
# The SHIPPED bytes run here — the build job's validate step, the release job's strip step
# and the release job's upload step are extracted from the workflow, never copied — under a
# stubbed PATH: an `npx` that records its argv and never runs wrangler, so a step that still
# lets the config's build.command reach wrangler cannot pass by calling the real tool. The
# real-wrangler behaviour (a stripped config: no `[custom build]`, bundling intact) is
# proven separately on the PR.
#
#   T1  the release strip step is the canonical bytes — scripts/strip-build-command.sh, byte-identical (#112 rule)
#   T2  the validate step starts with the canonical bytes, then runs the dry-run against the artifact
#   T3  strip, multi-line JSONC build.command  — command line removed, everything else intact
#   T4  strip, TOML `command =`                — command line removed
#   T5  strip, config with no build section    — untouched (a static-assets bundle passes)
#   T6  strip, same-line JSONC shape           — fails closed, the command stays in the file
#   T7  validate step, end to end under the stub — the shipped bytes strip the config, argv is deploy --dry-run --config
#   T8  upload step with deploy_var            — argv carries --var NAME:<unix seconds>, the version id is parsed
#   T9  upload step without deploy_var         — no --var (a caller that has not adopted the version fact)
#   T10 upload step, malformed deploy_var      — fails closed before wrangler is invoked
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$HERE/../.github/workflows/fleet-worker-code.yml"
CANON="$HERE/strip-build-command.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# A step's run: block, dedented by ten spaces (the runner-preflight convention, #112).
extract() { # <step-name-line> <outfile>
  awk -v step="$1" '
    $0 == step                     { f=1; next }
    f && /^      - (name|uses): /  { exit }
    f && /^        run: \|$/       { b=1; next }
    b && /^$/                      { print ""; next }
    b && /^          /             { sub(/^          /, ""); print; next }
    b                              { exit }
  ' "$WF" | sed -e '${/^$/d}' > "$2"
}

# The stubbed PATH: npx records argv one arg per line and never runs wrangler; a
# `versions upload` prints the version id line the shipped upload step greps for.
BIN="$WORK/bin"; mkdir -p "$BIN"
for u in sh bash sed grep date tee cat head tail cp; do ln -s "$(command -v "$u")" "$BIN/$u"; done
cat > "$BIN/npx" <<'SHIM'
#!/bin/sh
printf '%s\n' "$@" >> "${WORKER_CODE_NPX_LOG:?}"
case "$*" in
  *versions*upload*) echo "Worker Version ID: 11111111-2222-3333-4444-555555555555" ;;
esac
exit 0
SHIM
chmod +x "$BIN/npx"

NPX_LOG="$WORK/npx.log"

# T1 — the release strip step is the canonical bytes, byte-identical (#112 rule).
extract "      - name: Strip build.command (the artifact is the only build)" "$WORK/strip.step.sh"
if [ ! -s "$WORK/strip.step.sh" ]; then
  bad "T1 no 'Strip build.command' run: block could be extracted (renamed or missing step?)"
elif cmp -s "$WORK/strip.step.sh" "$CANON"; then
  ok "T1 the release strip step is byte-identical to scripts/strip-build-command.sh"
else
  bad "T1 the release strip step differs from scripts/strip-build-command.sh"
  diff -u "$CANON" "$WORK/strip.step.sh" | sed -n '3,20p'
fi

# T2 — the validate step starts with the canonical bytes, then runs the dry-run.
extract "      - name: Validate the bundle (no upload)" "$WORK/validate.step.sh"
if [ ! -s "$WORK/validate.step.sh" ]; then
  bad "T2 no 'Validate the bundle' run: block could be extracted (renamed or missing step?)"
else
  n=$(wc -l < "$CANON" 2>/dev/null || echo 0)
  head -n "$n" "$WORK/validate.step.sh" > "$WORK/validate.head.sh" 2>/dev/null || : > "$WORK/validate.head.sh"
  if [ ! -s "$CANON" ]; then
    bad "T2 scripts/strip-build-command.sh is missing"
  elif ! cmp -s "$WORK/validate.head.sh" "$CANON"; then
    bad "T2 the validate step does not start with scripts/strip-build-command.sh bytes — it rebuilds"
    diff -u "$CANON" "$WORK/validate.head.sh" | sed -n '3,20p'
  elif ! tail -n "+$((n+1))" "$WORK/validate.step.sh" | grep -q 'deploy --dry-run --config'; then
    bad "T2 the validate step does not run 'deploy --dry-run --config' after the strip"
  else
    ok "T2 the validate step is the canonical strip + the dry-run against the artifact"
  fi
fi

# T3 — strip, multi-line JSONC build.command: command line removed, everything else intact.
cat > "$WORK/t3.jsonc" <<'EOF'
{
  "name": "fixture-worker",
  "main": "build/index.js",
  "compatibility_date": "2026-11-01",
  "build": {
    "command": "worker-build --release"
  },
  "vars": { "KEEP_ME": "kept" }
}
EOF
if [ ! -s "$WORK/strip.step.sh" ]; then
  bad "T3 no strip step to run against the JSONC fixture"
elif PATH="$BIN" CONFIG="$WORK/t3.jsonc" bash "$WORK/strip.step.sh" > "$WORK/t3.out" 2>&1; then
  if grep -q '"command"' "$WORK/t3.jsonc"; then
    bad "T3 the command line survived the strip"
  elif ! jq -e '.name == "fixture-worker" and .vars.KEEP_ME == "kept" and .main == "build/index.js"' "$WORK/t3.jsonc" > /dev/null; then
    bad "T3 the config broke beyond the command line"
  else
    ok "T3 multi-line JSONC: command removed, the rest of the config intact"
  fi
else
  rc=$?
  bad "T3 exit $rc on a multi-line JSONC config"; cat "$WORK/t3.out"
fi

# T4 — strip, TOML `command =` under [build].
cat > "$WORK/t4.toml" <<'EOF'
name = "fixture-worker"
main = "build/index.js"
compatibility_date = "2026-11-01"

[build]
command = "worker-build --release"
EOF
if [ ! -s "$WORK/strip.step.sh" ]; then
  bad "T4 no strip step to run against the TOML fixture"
elif PATH="$BIN" CONFIG="$WORK/t4.toml" bash "$WORK/strip.step.sh" > "$WORK/t4.out" 2>&1; then
  if grep -Eq '^[[:space:]]*command[[:space:]]*=' "$WORK/t4.toml"; then
    bad "T4 the TOML command line survived the strip"
  elif ! grep -q '^name = "fixture-worker"' "$WORK/t4.toml" || ! grep -q '^\[build\]$' "$WORK/t4.toml"; then
    bad "T4 the TOML config broke beyond the command line"
  else
    ok "T4 TOML: command removed, the rest of the config intact"
  fi
else
  rc=$?
  bad "T4 exit $rc on a TOML config"; cat "$WORK/t4.out"
fi

# T5 — strip, config with no build section: untouched (a static-assets bundle passes).
cat > "$WORK/t5.jsonc" <<'EOF'
{
  "name": "fixture-static",
  "assets": { "directory": "./dist" },
  "compatibility_date": "2026-11-01"
}
EOF
cp "$WORK/t5.jsonc" "$WORK/t5.before"
if [ ! -s "$WORK/strip.step.sh" ]; then
  bad "T5 no strip step to run against the static fixture"
elif PATH="$BIN" CONFIG="$WORK/t5.jsonc" bash "$WORK/strip.step.sh" > "$WORK/t5.out" 2>&1; then
  if cmp -s "$WORK/t5.before" "$WORK/t5.jsonc"; then
    ok "T5 a config with no build command passes untouched"
  else
    bad "T5 a config without build.command was modified"; diff -u "$WORK/t5.before" "$WORK/t5.jsonc"
  fi
else
  rc=$?
  bad "T5 exit $rc on a static-assets config"; cat "$WORK/t5.out"
fi

# T6 — strip, same-line JSONC shape: fails closed, the command stays in the file.
echo '{ "name": "w", "main": "m.js", "compatibility_date": "2026-11-01", "build": { "command": "x" } }' > "$WORK/t6.jsonc"
if [ ! -s "$WORK/strip.step.sh" ]; then
  bad "T6 no strip step to run against the same-line fixture"
elif PATH="$BIN" CONFIG="$WORK/t6.jsonc" bash "$WORK/strip.step.sh" > "$WORK/t6.out" 2>&1; then
  bad "T6 same-line JSONC shape was accepted — a rebuild would be left behind"
elif ! grep -q '^::error::' "$WORK/t6.out"; then
  bad "T6 failed without an ::error:: naming the shape"
elif ! grep -q '"command"' "$WORK/t6.jsonc"; then
  bad "T6 the fail-closed path mutated the config anyway"
else
  ok "T6 same-line JSONC shape: exit 1 with ::error::, config untouched"
fi

# T7 — validate step end to end: the shipped bytes strip the config before wrangler runs.
cat > "$WORK/t7.jsonc" <<'EOF'
{
  "name": "fixture-worker",
  "main": "build/index.js",
  "compatibility_date": "2026-11-01",
  "build": {
    "command": "sh -c 'touch WOULD_REBUILD_MARKER'"
  }
}
EOF
: > "$NPX_LOG"
if [ ! -s "$WORK/validate.step.sh" ]; then
  bad "T7 no validate step to run against the fixture"
elif PATH="$BIN" WORKER_CODE_NPX_LOG="$NPX_LOG" CONFIG="$WORK/t7.jsonc" \
     bash "$WORK/validate.step.sh" > "$WORK/t7.out" 2>&1; then
  if grep -q '"command"' "$WORK/t7.jsonc"; then
    bad "T7 the shipped validate step did not strip the config — wrangler would rebuild"
  elif ! grep -qx deploy "$NPX_LOG" || ! grep -qx -- --dry-run "$NPX_LOG" || ! grep -qx -- --config "$NPX_LOG"; then
    bad "T7 the validate step did not run 'deploy --dry-run --config'"
  else
    ok "T7 validate: config stripped in place, wrangler dry-run reads the artifact"
  fi
else
  rc=$?
  bad "T7 exit $rc"; cat "$WORK/t7.out"
fi

run_upload() { # <deploy_var-value> <outfile>   (empty value = unset)
  local var="$1" out="$2" gout="$WORK/gh-output"
  : > "$NPX_LOG"; : > "$gout"; : > "$WORK/summary"
  local env_base="PATH=$BIN WORKER_CODE_NPX_LOG=$NPX_LOG MODE=build EXPECTED=abc WORKER=fixture-worker"
  env_base="$env_base GITHUB_SHA=0000000000000000000000000000000000000000"
  env_base="$env_base CONFIG=$WORK/upload.jsonc GITHUB_OUTPUT=$gout GITHUB_STEP_SUMMARY=$WORK/summary"
  # GitHub's env: block always defines DEPLOY_VAR — empty when the caller left the input off.
  env_base="$env_base DEPLOY_VAR=$var"
  eval env "$env_base" bash '"$WORK/upload.step.sh"' \> '"$out"' 2\>\&1
}
cat > "$WORK/upload.jsonc" <<'EOF'
{
  "name": "fixture-worker",
  "main": "build/index.js",
  "compatibility_date": "2026-11-01"
}
EOF

# T8 — upload with deploy_var: --var NAME:<unix seconds> as ONE argv pair, version parsed.
extract "      - name: Upload Worker Version" "$WORK/upload.step.sh"
if [ ! -s "$WORK/upload.step.sh" ]; then
  bad "T8 no 'Upload Worker Version' run: block could be extracted (renamed or missing step?)"
elif run_upload "CHAT_DEPLOYED_AT" "$WORK/t8.out"; then
  if ! grep -qx -- '--var' "$NPX_LOG" || ! grep -Eqx 'CHAT_DEPLOYED_AT:[0-9]+' "$NPX_LOG"; then
    bad "T8 argv does not carry '--var CHAT_DEPLOYED_AT:<unix seconds>' as one pair"
    sed -n '1,20p' "$NPX_LOG"
  elif ! grep -q 'version=11111111-2222-3333-4444-555555555555' "$WORK/gh-output"; then
    bad "T8 the version id was not parsed into GITHUB_OUTPUT"; cat "$WORK/t8.out"
  else
    ok "T8 upload: --var CHAT_DEPLOYED_AT:<unix seconds> injected, version id parsed"
  fi
else
  rc=$?
  bad "T8 exit $rc"; cat "$WORK/t8.out"
fi

# T9 — upload without deploy_var: no --var at all (the caller has not adopted the fact).
if [ ! -s "$WORK/upload.step.sh" ]; then
  bad "T9 no upload step to run"
elif run_upload "" "$WORK/t9.out"; then
  if grep -qx -- '--var' "$NPX_LOG"; then
    bad "T9 --var was injected although deploy_var is empty"
  elif ! grep -q 'version=11111111-2222-3333-4444-555555555555' "$WORK/gh-output"; then
    bad "T9 the version id was not parsed into GITHUB_OUTPUT"; cat "$WORK/t9.out"
  else
    ok "T9 upload: no deploy_var, no --var, upload still works"
  fi
else
  rc=$?
  bad "T9 exit $rc"; cat "$WORK/t9.out"
fi

# T10 — malformed deploy_var: fails closed before wrangler is invoked.
if [ ! -s "$WORK/upload.step.sh" ]; then
  bad "T10 no upload step to run"
elif run_upload "CHAT-DEPLOYED" "$WORK/t10.out"; then
  bad "T10 a malformed deploy_var name was accepted"
elif ! grep -q '^::error::' "$WORK/t10.out"; then
  bad "T10 failed without an ::error:: naming the bad name"
elif [ -s "$NPX_LOG" ]; then
  bad "T10 wrangler was invoked despite the malformed name"
else
  ok "T10 malformed deploy_var: exit 1 with ::error::, wrangler never invoked"
fi

echo
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
