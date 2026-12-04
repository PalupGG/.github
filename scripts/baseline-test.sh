#!/usr/bin/env bash
# Local fixture harness for scripts/baseline.py (ADR-PLT-0028 V6).
# Runs the real script against real YAML records in a throwaway git repo.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
run() { uv run --quiet --with pyyaml python "$HERE/baseline.py" "$@"; }
# Same, with the child's `gh` replaced by scripts/test-stub/gh answering from $1
# (issue #56): no network, and BASELINE_TOKEN is a fixture string, never a real token.
# Only BASELINE_TOKEN counts (#70): an ambient GH_TOKEN is not a deploy credential.
stub_run() {
  STUB_DIR="$1" PATH="$HERE/test-stub:$PATH" BASELINE_TOKEN=stub-token \
    WAIT_SECONDS="${STUB_WAIT:-20}" \
    uv run --quiet --with pyyaml python "$HERE/baseline.py" "${@:2}"
}
# Assert a record's shape with the same PyYAML the script uses:
# <file> <partial components, csv or empty> <web observed digest> <chat observed digest>
assert_record() {
  uv run --quiet --with pyyaml python - "$@" <<'PY'
import sys, yaml

f, partial_csv, web, chat = sys.argv[1:5]
d = yaml.safe_load(open(f, encoding="utf-8"))
obs = {n: ((c or {}).get("observed") or {}).get("digest")
       for n, c in (d.get("components") or {}).items()}
mark = (d.get("partial") or {}).get("components") if d.get("partial") else []
want_mark = [c for c in partial_csv.split(",") if c]
bad = []
if mark != want_mark:
    bad.append(f"partial={mark!r} want {want_mark!r}")
for name, want in (("web", web), ("chat", chat)):
    if obs.get(name) != want:
        bad.append(f"{name} observed digest={obs.get(name)!r} want {want!r}")
if bad:
    raise SystemExit("; ".join(bad))
print("partial=" + (",".join(mark) or "-") + " observed=" +
      ",".join(f"{k}:{v}" for k, v in sorted(obs.items())))
PY
}

mkdir -p "$WORK/releases"
cd "$WORK"
git init -q . && git config user.email t@t && git config user.name t
printf 'order: [web]\n' > releases/baseline-order.yaml

# commit A -- deployed 0.1.0, digest d111, Worker version 32a8702c
cat > releases/prod.yaml <<'EOF'
env: prod
components:
  web:
    kind: worker
    repo: PalupGG/web
    executor: site-release.yml
    desired: {version: 0.1.0, commit: '0292562', digest: d111, build_run: '43857261233'}
    observed:
      version: 0.1.0
      commit: '0292562'
      digest: d111
      worker_version: 32a8702c-aaaa-bbbb-cccc-000000000001
      deployed_at: '2026-11-16T17:23:51Z'
      status: deployed
EOF
git add -A && git commit -qm A

# T1 -- observed matches desired: nothing to do
out=$(run plan --env prod --mode deploy --file releases/prod.yaml --components changed 2>&1)
echo "$out" | grep -q "nothing to do" && ok "T1 no-op when observed matches desired" || bad "T1 no-op ($out)"

# commit B -- desired moves to a new build, the environment has not moved yet
cat > releases/prod.yaml <<'EOF'
env: prod
components:
  web:
    kind: worker
    repo: PalupGG/web
    executor: site-release.yml
    desired: {version: 0.1.0, commit: aaa1111, digest: d222, build_run: '43857261233'}
    observed:
      version: 0.1.0
      commit: '0292562'
      digest: d111
      worker_version: 32a8702c-aaaa-bbbb-cccc-000000000001
      deployed_at: '2026-11-16T17:23:51Z'
      status: deployed
EOF
git add -A && git commit -qm B

# T2 -- deploy plan promotes exactly the changed component, carrying digest + build_run
out=$(run plan --env prod --mode deploy --file releases/prod.yaml --components changed 2>&1)
if echo "$out" | grep -q '"child_mode": "promote"' && echo "$out" | grep -q '"digest": "d222"' \
   && echo "$out" | grep -q '"build_run": "43857261233"' && echo "$out" | grep -q '"version_id": ""'; then
  ok "T2 deploy plan promotes the changed component (digest + build_run, no version id)"
else bad "T2 deploy plan: $out"; fi

# commit C -- the new build is live, so a rollback finally has something to do
cat > releases/prod.yaml <<'EOF'
env: prod
components:
  web:
    kind: worker
    repo: PalupGG/web
    executor: site-release.yml
    desired: {version: 0.1.0, commit: aaa1111, digest: d222, build_run: '43857261233'}
    observed:
      version: 0.1.0
      commit: aaa1111
      digest: d222
      worker_version: ffffffff-1111-2222-3333-444444444444
      deployed_at: '2026-11-16T19:00:00Z'
      status: deployed
EOF
git add -A && git commit -qm C

# T3 -- rollback to commit A restores by Worker version id (no artifact, no rebuild)
out=$(run plan --env prod --mode rollback --file releases/prod.yaml --to-ref HEAD~2 2>&1)
if echo "$out" | grep -q '"child_mode": "rollback"' \
   && echo "$out" | grep -q '32a8702c-aaaa-bbbb-cccc-000000000001'; then
  ok "T3 rollback restores by Worker version id (no artifact needed)"
else bad "T3 rollback by version id: $out"; fi

# T4 -- no version id anywhere: rollback falls back to a digest-pinned promote,
# carrying the build run of the artifact that digest names
cat > releases/prod.yaml <<'EOF'
env: prod
components:
  web:
    kind: worker
    repo: PalupGG/web
    executor: site-release.yml
    desired: {version: 0.1.0, commit: aaa1111, digest: d222, build_run: '1'}
    observed: {version: 0.1.0, commit: aaa1111, digest: d222, status: deployed}
    previous:
      observed: {version: 0.1.0, commit: c000, digest: d000, build_run: '9', status: deployed}
EOF
out=$(run plan --env prod --mode rollback --file releases/prod.yaml 2>&1)
if echo "$out" | grep -q '"child_mode": "promote"' && echo "$out" | grep -q '"digest": "d000"' \
   && echo "$out" | grep -q '"build_run": "9"'; then
  ok "T4 rollback without a version id falls back to a digest-pinned promote, carrying build_run"
else bad "T4 rollback fallback: $out"; fi

# T5 -- a component absent from the order file is refused, not skipped
printf 'order: []\n' > releases/baseline-order.yaml
out=$(run plan --env prod --mode deploy --file releases/prod.yaml 2>&1); rc=$?
if [ $rc -ne 0 ] && echo "$out" | grep -q "missing from releases/baseline-order.yaml"; then
  ok "T5 undeclared component is refused"
else bad "T5 order guard rc=$rc: $out"; fi
printf 'order: [web]\n' > releases/baseline-order.yaml

# T6 -- record moves the old observed into previous and writes the new row
cat > releases/prod.yaml <<'EOF'
env: prod
components:
  web:
    kind: worker
    repo: PalupGG/web
    executor: site-release.yml
    desired: {version: 0.1.0, commit: aaa1111, digest: d222, build_run: '2'}
    observed:
      version: 0.1.0
      commit: '0292562'
      digest: d111
      worker_version: 32a8702c-aaaa-bbbb-cccc-000000000001
      deployed_at: '2026-11-16T17:23:51Z'
      status: deployed
EOF
cat > "$WORK/results.json" <<'EOF'
{"ok":true,"mode":"deploy","env":"prod","finished_at":"2026-11-16T20:00:00Z","results":[
 {"name":"web","repo":"PalupGG/web","executor":"site-release.yml",
  "version":"0.1.0","commit":"aaa1111","digest":"d222","build_run":"2",
  "previous_version_id":"ffffffff-1111-2222-3333-444444444444",
  "run_id":999,"conclusion":"success","worker_version":"ffffffff-1111-2222-3333-444444444444"}]}
EOF
run record --file releases/prod.yaml --results "$WORK/results.json" >/dev/null 2>&1
grep -q "32a8702c-aaaa-bbbb-cccc-000000000001" releases/prod.yaml \
  && ok "T6a record keeps the previous Worker version (the rollback ledger)" \
  || bad "T6a previous not kept"
grep -q "ffffffff-1111-2222-3333-444444444444" releases/prod.yaml \
  && ok "T6b record writes the new observed row" || bad "T6b new observed missing"
build_run=$(uv run --quiet --with pyyaml python - <<'PY'
import yaml
d = yaml.safe_load(open("releases/prod.yaml", encoding="utf-8"))
print(((d.get("components") or {}).get("web") or {}).get("observed", {}).get("build_run") or "-")
PY
)
if [ "$build_run" = "2" ]; then
  ok "T6c record carries the build run into observed (the next rollback's artifact)"
else bad "T6c observed build_run=$build_run, want 2"; fi

# T7 -- dry-run dispatches nothing and succeeds
cat > "$WORK/plan.json" <<'EOF'
{"env":"prod","mode":"deploy","dry_run":true,"components":[
 {"name":"web","kind":"worker","repo":"PalupGG/web","executor":"site-release.yml",
  "environment":"prod","child_mode":"promote","version":"0.1.0","commit":"aaa1111",
  "digest":"d222","build_run":"2","version_id":"",
  "previous_version_id":"ffffffff-1111-2222-3333-444444444444","changed":true}]}
EOF
out=$(run apply --plan "$WORK/plan.json" --results "$WORK/dry.json" 2>&1); rc=$?
if [ $rc -eq 0 ] && grep -q '"dry_run": true' "$WORK/dry.json" && echo "$out" | grep -q "\[dry-run\] POST"; then
  ok "T7 dry-run prints the dispatch and changes nothing"
else bad "T7 dry-run rc=$rc: $out"; fi

# T8 -- a real apply with no credential fails closed with exit 2
cat > "$WORK/plan2.json" <<'EOF'
{"env":"prod","mode":"deploy","dry_run":false,"components":[
 {"name":"web","kind":"worker","repo":"PalupGG/web","executor":"site-release.yml",
  "environment":"prod","child_mode":"promote","version":"0.1.0","commit":"aaa1111",
  "digest":"d222","build_run":"2","version_id":"","changed":true}]}
EOF
out=$(env -u GH_TOKEN -u BASELINE_TOKEN uv run --quiet --with pyyaml python "$HERE/baseline.py" apply --plan "$WORK/plan2.json" --results "$WORK/real.json" 2>&1); rc=$?
if [ $rc -eq 2 ] && echo "$out" | grep -q "refusing: BASELINE_TOKEN is not set"; then
  ok "T8 missing credential fails closed before any dispatch (exit 2)"
else bad "T8 fail-closed rc=$rc: $out"; fi

# T29 -- an ambient GH_TOKEN is not the deploy credential: only BASELINE_TOKEN is (#70)
out=$(env -u BASELINE_TOKEN GH_TOKEN=ambient-token uv run --quiet --with pyyaml python "$HERE/baseline.py" apply --plan "$WORK/plan2.json" --results "$WORK/real.json" 2>&1); rc=$?
if [ $rc -eq 2 ] && echo "$out" | grep -q "refusing: BASELINE_TOKEN is not set"; then
  ok "T29 an ambient GH_TOKEN alone is refused (exit 2): one credential, the workflow's secret"
else bad "T29 ambient-GH_TOKEN rc=$rc: $out"; fi

# T10 -- release notes carry the version-id rollback for each component
run notes --plan "$WORK/plan.json" --results "$WORK/results.json" --out "$WORK/notes.md" >/dev/null 2>&1
if grep -q "version_id=ffffffff-1111-2222-3333-444444444444" "$WORK/notes.md"; then
  ok "T10 release notes carry the version-id rollback command"
else bad "T10 notes missing rollback: $(cat "$WORK/notes.md")"; fi

# T11 -- each component's rollback line names its own executor, taken from the results
# row, never a literal typed in the script (issue #74): a row whose executor is
# chat-release.yml must not print site-release.yml.
cat > "$WORK/plan-two.json" <<'EOF'
{"env":"prod","mode":"deploy","source":"deploy desired","planned_at":"2026-11-26T21:00:00Z","components":[
 {"name":"chat","repo":"PalupGG/chat","executor":"chat-release.yml"},
 {"name":"web","repo":"PalupGG/web","executor":"site-release.yml"}]}
EOF
cat > "$WORK/results-two.json" <<'EOF'
{"ok":true,"mode":"deploy","env":"prod","finished_at":"2026-11-26T22:00:00Z","results":[
 {"name":"chat","repo":"PalupGG/chat","version":"1.0.0","commit":"aaaaaaa","digest":"d222",
  "executor":"chat-release.yml",
  "previous_version_id":"11111111-1111-2222-3333-444444444444",
  "worker_version":"aaaaaaaa-1111-2222-3333-444444444444"},
 {"name":"web","repo":"PalupGG/web","version":"1.0.0","commit":"bbbbbbb","digest":"d333",
  "executor":"site-release.yml",
  "previous_version_id":"22222222-1111-2222-3333-444444444444",
  "worker_version":"bbbbbbbb-1111-2222-3333-444444444444"}]}
EOF
run notes --plan "$WORK/plan-two.json" --results "$WORK/results-two.json" --out "$WORK/notes-two.md" >/dev/null 2>&1
if grep -q 'workflow run chat-release\.yml -R PalupGG/chat' "$WORK/notes-two.md"; then
  ok "T11a the chat rollback line names chat's own executor (chat-release.yml)"
else bad "T11a chat rollback line: $(cat "$WORK/notes-two.md")"; fi
if grep -q 'workflow run site-release\.yml -R PalupGG/web' "$WORK/notes-two.md"; then
  ok "T11b the web rollback line still names site-release.yml"
else bad "T11b web rollback line: $(cat "$WORK/notes-two.md")"; fi
# T11c -- a row that names no executor cannot yield a rollback command: refused, named
cat > "$WORK/results-noexec.json" <<'EOF'
{"ok":true,"mode":"deploy","env":"prod","finished_at":"2026-11-26T22:00:00Z","results":[
 {"name":"chat","repo":"PalupGG/chat","version":"1.0.0","commit":"aaaaaaa","digest":"d222",
  "previous_version_id":"11111111-1111-2222-3333-444444444444",
  "worker_version":"aaaaaaaa-1111-2222-3333-444444444444"}]}
EOF
out=$(run notes --plan "$WORK/plan-two.json" --results "$WORK/results-noexec.json" --out "$WORK/notes-noexec.md" 2>&1); rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q "chat: results row carries no executor"; then
  ok "T11c a results row with no executor is refused, naming the component (exit $rc)"
else bad "T11c no-executor rc=$rc: $out"; fi

# ---- stub `gh` cases (issue #56): apply talks to a child run, record handles a
# ---- failed apply. Fixtures only: scripts/test-stub/gh never touches the network.

STUB="$WORK/stub"
mkdir -p "$STUB"
cat > "$STUB/runs-PalupGG.web.json" <<'EOF'
[{"id": 4242, "offset_s": 0, "conclusion": "success"}]
EOF
cat > "$STUB/log-PalupGG.web-4242.txt" <<'EOF'
release	release	2026-11-16T12:40:48.2641988Z Worker Version ID: 32a8702c-aaaa-bbbb-cccc-000000000001
EOF

# T12 -- apply dispatches once, follows that child run, and reports its id and the
# Worker version read from its log through version_from_log (stub list -> run -> log)
cat > "$WORK/plan-real.json" <<'EOF'
{"env":"prod","mode":"deploy","dry_run":false,"components":[
 {"name":"web","kind":"worker","repo":"PalupGG/web","executor":"site-release.yml",
  "environment":"prod","child_mode":"promote","version":"0.1.0","commit":"aaa1111",
  "digest":"d222","build_run":"2","version_id":"",
  "previous_version_id":"ffffffff-1111-2222-3333-444444444444","changed":true}]}
EOF
out=$(stub_run "$STUB" apply --plan "$WORK/plan-real.json" --results "$WORK/apply.json" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q '"run_id": 4242' "$WORK/apply.json" \
   && grep -q '32a8702c-aaaa-bbbb-cccc-000000000001' "$WORK/apply.json" \
   && grep -q '"partial": false' "$WORK/apply.json" \
   && [ "$(wc -l < "$STUB/posts.jsonl")" -eq 1 ]; then
  ok "T12 apply reports the run_id and worker_version of the child run it dispatched (nothing partial)"
else bad "T12 apply against the stub rc=$rc posts=$(cat "$STUB/posts.jsonl" 2>/dev/null): $out"; fi

# T13 -- record on a not-ok results.json writes nothing and exits 1
cp releases/prod.yaml "$WORK/frozen.yaml"
before=$(sha256sum "$WORK/frozen.yaml" | cut -d' ' -f1)
cat > "$WORK/results-notok.json" <<'EOF'
{"ok":false,"mode":"deploy","env":"prod","results":[{"name":"web","conclusion":"failure"}]}
EOF
out=$(run record --file "$WORK/frozen.yaml" --results "$WORK/results-notok.json" 2>&1); rc=$?
after=$(sha256sum "$WORK/frozen.yaml" | cut -d' ' -f1)
if [ "$rc" -eq 1 ] && [ "$before" = "$after" ]; then
  ok "T13 record on a failed run leaves the record byte-identical and exits 1"
else bad "T13 record not-ok rc=$rc unchanged=$([ "$before" = "$after" ] && echo yes || echo no): $out"; fi

# T14 -- a child run that concludes failure fails the apply and lands in results.json
STUB_FAIL="$WORK/stub-failure"
mkdir -p "$STUB_FAIL"
cat > "$STUB_FAIL/runs-PalupGG.web.json" <<'EOF'
[{"id": 5151, "offset_s": 0, "conclusion": "failure"}]
EOF
out=$(stub_run "$STUB_FAIL" apply --plan "$WORK/plan-real.json" --results "$WORK/apply-failure.json" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q '"conclusion": "failure"' "$WORK/apply-failure.json" \
   && grep -q '"ok": false' "$WORK/apply-failure.json"; then
  ok "T14 a child run concluding failure exits 1 and records the conclusion"
else bad "T14 failing child rc=$rc: $out"; fi

# ---- version_from_log (issue #58): the child prints wrangler's marker line for the
# ---- version it deployed, and actions/checkout's post-step prints a fresh random UUID
# ---- at the very end of the job. The last UUID is therefore never the deployed version.

marker_id=11111111-2222-4333-8444-555555555555
shapes=(
  "   Worker Version ID: $marker_id"
  "   Current Version ID: $marker_id"
  "Deployed web version ($marker_id) at 100%"
  "   Version(s):  (100%) $marker_id"
)
n=0
# T15 -- each marker shape alone yields its id, with the checkout line printed after it
for shape in "${shapes[@]}"; do
  n=$((n+1))
  d="$WORK/stub-marker$n"; mkdir -p "$d"
  rid=$((7400+n))
  printf '[{"id": %d, "offset_s": 0, "conclusion": "success"}]\n' "$rid" > "$d/runs-PalupGG.web.json"
  cat > "$d/log-PalupGG.web-$rid.txt" <<EOF
release\trelease\t2026-11-16T12:40:26.0000000Z $shape
release\trelease\t2026-11-16T12:40:48.0000000Z  Temporarily overriding HOME='/data/work/_temp/66666666-7777-4888-8999-aaaaaaaaaaaa' before making global git config changes
release\trelease\t2026-11-16T12:40:48.0000000Z  /data/work/_temp/git-credentials-bbbbbbbb-cccc-4ddd-8eee-ffffffffffff.config
release\trelease\t2026-11-16T12:40:48.0000000Z  Removing credentials config '/data/work/_temp/git-credentials-bbbbbbbb-cccc-4ddd-8eee-ffffffffffff.config'
EOF
  out=$(stub_run "$d" apply --plan "$WORK/plan-real.json" --results "$WORK/apply-marker$n.json" 2>&1); rc=$?
  if [ "$rc" -eq 0 ] && grep -q "\"worker_version\": \"$marker_id\"" "$WORK/apply-marker$n.json"; then
    ok "T15.$n marker shape $n records the deployed Worker Version, not the later checkout UUID"
  else bad "T15.$n marker shape $n rc=$rc got $(grep -o '"worker_version": "[^"]*"' "$WORK/apply-marker$n.json" 2>/dev/null): $out"; fi
done

# T16 -- a log whose only UUIDs are the checkout post-step: no marker, so no version id
d="$WORK/stub-nomarker"; mkdir -p "$d"
printf '[{"id": 7501, "offset_s": 0, "conclusion": "success"}]\n' > "$d/runs-PalupGG.web.json"
cat > "$d/log-PalupGG.web-7501.txt" <<'EOF'
release	release	2026-11-16T12:40:48.0000000Z  Temporarily overriding HOME='/data/work/_temp/66666666-7777-4888-8999-aaaaaaaaaaaa' before making global git config changes
release	release	2026-11-16T12:40:48.0000000Z  /data/work/_temp/git-credentials-bbbbbbbb-cccc-4ddd-8eee-ffffffffffff.config
release	release	2026-11-16T12:40:48.0000000Z  Removing credentials config '/data/work/_temp/git-credentials-bbbbbbbb-cccc-4ddd-8eee-ffffffffffff.config'
EOF
out=$(stub_run "$d" apply --plan "$WORK/plan-real.json" --results "$WORK/apply-nomarker.json" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q '"worker_version": ""' "$WORK/apply-nomarker.json"; then
  ok "T16 a log with no marker line yields no version id (digest-pinned rollback stays open)"
else bad "T16 no marker rc=$rc got $(grep -o '"worker_version": "[^"]*"' "$WORK/apply-nomarker.json" 2>/dev/null): $out"; fi

# ---- partial baseline (issue #59): a fail-fast after a deploy leaves a MIXED
# ---- environment, and ADR-PLT-0028 §6 says the record must say so: mark it
# ---- `partial`, keep the successes, and refuse to promote from it.

STUB_PARTIAL="$WORK/stub-partial"
mkdir -p "$STUB_PARTIAL"
printf '[{"id": 4242, "offset_s": 0, "conclusion": "success"}]\n' > "$STUB_PARTIAL/runs-PalupGG.web.json"
printf '[{"id": 4343, "offset_s": 0, "conclusion": "failure"}]\n' > "$STUB_PARTIAL/runs-PalupGG.chat.json"

printf 'order: [web, chat]\n' > releases/baseline-order.yaml
cat > releases/prod.yaml <<'EOF'
env: prod
components:
  web:
    kind: worker
    repo: PalupGG/web
    executor: site-release.yml
    desired: {version: 0.1.0, commit: aaa1111, digest: d222, build_run: '2'}
    observed:
      version: 0.1.0
      commit: '0292562'
      digest: d111
      worker_version: 32a8702c-aaaa-bbbb-cccc-000000000001
      deployed_at: '2026-11-16T17:23:51Z'
      status: deployed
    previous:
      observed: {version: 0.0.9, commit: b000, digest: d000, build_run: '1', status: deployed}
  chat:
    kind: worker
    repo: PalupGG/chat
    executor: site-release.yml
    desired: {version: 0.2.0, commit: ccc3333, digest: d444, build_run: '3'}
    observed:
      version: 0.1.5
      commit: c111
      digest: d555
      worker_version: 99999999-1111-4222-8333-444444444444
      deployed_at: '2026-11-16T17:23:51Z'
      status: deployed
    previous:
      observed: {version: 0.1.4, commit: c000, digest: d400, build_run: '7', status: deployed}
EOF
run plan --env prod --mode deploy --file releases/prod.yaml --components changed \
  > "$WORK/plan-partial.json" 2>/dev/null

# T17 -- web deploys, chat fails: fail-fast stops the run, and the results say partial
out=$(stub_run "$STUB_PARTIAL" apply --plan "$WORK/plan-partial.json" --results "$WORK/apply-partial.json" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q '"partial": true' "$WORK/apply-partial.json" \
   && [ "$(grep -c '"conclusion": "success"' "$WORK/apply-partial.json")" -eq 1 ] \
   && [ "$(grep -c '"conclusion": "failure"' "$WORK/apply-partial.json")" -eq 1 ] \
   && [ "$(wc -l < "$STUB_PARTIAL/posts.jsonl")" -eq 2 ]; then
  ok "T17 a fail-fast after a success flags the run partial (one success, one failure)"
else bad "T17 partial apply rc=$rc $(grep -o '\"partial\": [a-z]*' "$WORK/apply-partial.json" 2>/dev/null): $out"; fi

# T18 -- record on that partial results.json writes web's row and the mark, and exits 1
cp releases/prod.yaml "$WORK/partial-record.yaml"
out=$(run record --file "$WORK/partial-record.yaml" --results "$WORK/apply-partial.json" 2>&1); rc=$?
facts=$(assert_record "$WORK/partial-record.yaml" chat d222 d555 2>&1); ar=$?
if [ "$rc" -eq 1 ] && [ "$ar" -eq 0 ] && echo "$out" | grep -q "record marked partial: web deployed, chat not"; then
  ok "T18 record after a partial apply writes the successes and the mark ($facts)"
else bad "T18 partial record rc=$rc assert=$ar: $facts | $out"; fi

# T19 -- a partial record is no promotion source: deploy is refused, saying how to leave it
out=$(run plan --env prod --mode deploy --file "$WORK/partial-record.yaml" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && echo "$out" | grep -q "finish or roll back prod first"; then
  ok "T19 plan refuses to deploy from a partial record"
else bad "T19 partial plan guard rc=$rc: $out"; fi

# T20 -- ...but rollback is the way out, so it still plans
out=$(run plan --env prod --mode rollback --file "$WORK/partial-record.yaml" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && echo "$out" | grep -q '"mode": "rollback"'; then
  ok "T20 a partial record still rolls back (the way out of a partial environment)"
else bad "T20 partial rollback rc=$rc: $out"; fi

# T21 -- a fully successful run clears the mark and writes both rows
cat > "$WORK/results-full.json" <<'EOF'
{"ok":true,"mode":"deploy","env":"prod","partial":false,"finished_at":"2026-11-16T21:00:00Z","results":[
 {"name":"web","version":"0.1.0","commit":"aaa1111","digest":"d222","build_run":"2","run_id":4242,
  "conclusion":"success","worker_version":"eeeeeeee-1111-4222-8333-444444444444"},
 {"name":"chat","version":"0.2.0","commit":"ccc3333","digest":"d444","build_run":"3","run_id":4343,
  "conclusion":"success","worker_version":"ffffffff-1111-4222-8333-444444444444"}]}
EOF
cp "$WORK/partial-record.yaml" "$WORK/cleared.yaml"
out=$(run record --file "$WORK/cleared.yaml" --results "$WORK/results-full.json" 2>&1); rc=$?
facts=$(assert_record "$WORK/cleared.yaml" "" d222 d444 2>&1); ar=$?
if [ "$rc" -eq 0 ] && [ "$ar" -eq 0 ] && ! grep -q '^partial:' "$WORK/cleared.yaml"; then
  ok "T21 a fully successful run clears the partial mark and writes both rows ($facts)"
else bad "T21 clearing the mark rc=$rc assert=$ar: $facts | $out"; fi

# T22 -- no success at all: nothing was deployed, so the record stays byte-identical
cp "$WORK/partial-record.yaml" "$WORK/frozen-partial.yaml"
before=$(sha256sum "$WORK/frozen-partial.yaml" | cut -d' ' -f1)
cat > "$WORK/results-nosuccess.json" <<'EOF'
{"ok":false,"mode":"deploy","env":"prod","partial":false,"finished_at":"2026-11-16T21:05:00Z",
 "results":[{"name":"web","conclusion":"failure"}]}
EOF
out=$(run record --file "$WORK/frozen-partial.yaml" --results "$WORK/results-nosuccess.json" 2>&1); rc=$?
after=$(sha256sum "$WORK/frozen-partial.yaml" | cut -d' ' -f1)
if [ "$rc" -eq 1 ] && [ "$before" = "$after" ]; then
  ok "T22 a run with no success writes nothing (byte-identical) and exits 1"
else bad "T22 no-success record rc=$rc unchanged=$([ "$before" = "$after" ] && echo yes || echo no): $out"; fi

# ---- run identity (issue #60): the dispatch answers 204 with no run id, so the run
# ---- is found by proximity to our POST. A run that existed before the dispatch is
# ---- someone else's: adopting it writes their run and version into the record as our
# ---- success, and `max()` over two fresh runs picks a coin flip.

# T23 -- the only listed run was created 4 s BEFORE our dispatch: no candidate, so no
# run of ours appeared — `unknown`, exit 1, and the foreign run is not recorded
STUB_FOREIGN="$WORK/stub-foreign"
mkdir -p "$STUB_FOREIGN"
printf '[{"id": 5000, "offset_s": -4, "conclusion": "success"}]\n' > "$STUB_FOREIGN/runs-PalupGG.web.json"
printf 'release\trelease\t2026-11-16T12:40:48Z Worker Version ID: 22222222-2222-4222-8222-222222222222\n' \
  > "$STUB_FOREIGN/log-PalupGG.web-5000.txt"
out=$(STUB_WAIT=6 stub_run "$STUB_FOREIGN" apply --plan "$WORK/plan-real.json" --results "$WORK/apply-foreign.json" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q '"conclusion": "unknown"' "$WORK/apply-foreign.json" \
   && grep -q 'no dispatch run appeared' "$WORK/apply-foreign.json" \
   && ! grep -q '22222222-2222-4222-8222-222222222222' "$WORK/apply-foreign.json" \
   && ! grep -q '"run_id"' "$WORK/apply-foreign.json"; then
  ok "T23 a run created before the dispatch is never adopted: unknown, exit 1, no run id"
else bad "T23 foreign run adopted rc=$rc: $out"; fi

# T24 -- two fresh runs (a proto and a prod promotion of one executor, or a hand
# dispatch): refuse to guess instead of taking max()
STUB_RACE="$WORK/stub-race"
mkdir -p "$STUB_RACE"
cat > "$STUB_RACE/runs-PalupGG.web.json" <<'EOF'
[{"id": 6000, "offset_s": 0, "conclusion": "success"},
 {"id": 6001, "offset_s": 1, "conclusion": "success"}]
EOF
out=$(stub_run "$STUB_RACE" apply --plan "$WORK/plan-real.json" --results "$WORK/apply-race.json" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q '"conclusion": "unknown"' "$WORK/apply-race.json" \
   && grep -q '2 dispatch runs of site-release.yml since the dispatch at' "$WORK/apply-race.json" \
   && grep -q 'refusing to guess' "$WORK/apply-race.json" \
   && ! grep -q '"run_id"' "$WORK/apply-race.json"; then
  ok "T24 two fresh runs are ambiguous: no max(), unknown, exit 1"
else bad "T24 ambiguous window rc=$rc: $out"; fi

# T25 -- exactly one fresh run is still bound, and the dispatch payload is unchanged
# (ref main, the five inputs the pinned executors declare)
STUB_ONE="$WORK/stub-one"
mkdir -p "$STUB_ONE"
printf '[{"id": 4242, "offset_s": 0, "conclusion": "success"}]\n' > "$STUB_ONE/runs-PalupGG.web.json"
printf 'release\trelease\t2026-11-16T12:40:48Z Worker Version ID: 32a8702c-aaaa-bbbb-cccc-000000000001\n' \
  > "$STUB_ONE/log-PalupGG.web-4242.txt"
out=$(stub_run "$STUB_ONE" apply --plan "$WORK/plan-real.json" --results "$WORK/apply-one.json" 2>&1); rc=$?
payload=$(uv run --quiet python - "$STUB_ONE/posts.jsonl" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
want = {"ref": "main", "inputs": {"mode": "promote", "environment": "prod",
                                  "source_run_id": "2", "expected_digest": "d222",
                                  "version_id": ""}}
print("unchanged" if len(rows) == 1 and json.loads(rows[0]["stdin"]) == want
      else f"changed {rows!r}")
PY
)
if [ "$rc" -eq 0 ] && grep -q '"run_id": 4242' "$WORK/apply-one.json" \
   && [ "$payload" = unchanged ]; then
  ok "T25 one fresh run is still bound; the executor payload is unchanged (ref main, five inputs)"
else bad "T25 bound run rc=$rc payload=$payload: $out"; fi

# ---- rollback plan (issue #61): the component selection scopes the target check,
# ---- and a digest fallback without a build run is refused instead of dispatched
# ---- with an empty source_run_id.

# T26 -- rollback of one component by name while a sibling has no `previous`
# at all (a fresh environment: one deploy so far) is a plan for that one row
printf 'order: [web, chat]\n' > releases/baseline-order.yaml
cat > "$WORK/prod-sibling.yaml" <<'EOF'
env: prod
components:
  web:
    kind: worker
    repo: PalupGG/web
    executor: site-release.yml
    desired: {version: 1.1.0, commit: aaaaaaa, digest: d222, build_run: '4242'}
    observed: {version: 1.1.0, commit: aaaaaaa, digest: d222, status: deployed}
    previous:
      observed: {version: 1.0.0, commit: '0000000', digest: d111, build_run: '1111', status: deployed}
  chat:
    kind: worker
    repo: PalupGG/chat
    executor: site-release.yml
    desired: {version: 1.1.0, commit: bbbbbbb, digest: e222, build_run: '4343'}
    observed: {version: 1.1.0, commit: bbbbbbb, digest: e222, status: deployed}
EOF
out=$(run plan --env prod --mode rollback --file "$WORK/prod-sibling.yaml" --components web 2>&1); rc=$?
rows=$(echo "$out" | uv run --quiet python -c 'import json,sys; d=json.load(sys.stdin); print(",".join(c["name"] for c in d["components"]))' 2>/dev/null)
if [ "$rc" -eq 0 ] && [ "$rows" = "web" ]; then
  ok "T26 rollback --components web plans web alone while chat has no previous (exit 0, one row)"
else bad "T26 sibling without a target rc=$rc rows=$rows: $out"; fi

# T27 -- a digest fallback whose target has no build_run is refused, naming the
# digest, before any plan is emitted (so apply is never reached)
cat > "$WORK/prod-nobuild.yaml" <<'EOF'
env: prod
components:
  web:
    kind: worker
    repo: PalupGG/web
    executor: site-release.yml
    desired: {version: 1.1.0, commit: aaaaaaa, digest: d222, build_run: '4242'}
    observed: {version: 1.1.0, commit: aaaaaaa, digest: d222, status: deployed}
    previous:
      observed: {version: 1.0.0, commit: '0000000', digest: d111, status: deployed}
EOF
out=$(run plan --env prod --mode rollback --file "$WORK/prod-nobuild.yaml" --components web 2>&1); rc=$?
if [ "$rc" -eq 1 ] && echo "$out" | grep -q "rollback by digest needs the build run of digest d111" \
   && ! echo "$out" | grep -q '"components"'; then
  ok "T27 a digest fallback with no build_run is refused, naming the digest (no plan, no dispatch)"
else bad "T27 no build_run rc=$rc: $out"; fi

# T28 -- --components all still refuses a component with no target: the selection
# widens the check, it never weakens it
out=$(run plan --env prod --mode rollback --file "$WORK/prod-sibling.yaml" --components all 2>&1); rc=$?
if [ "$rc" -eq 1 ] && echo "$out" | grep -q "chat: no rollback target"; then
  ok "T28 --components all still refuses chat, which has no previous (exit 1)"
else bad "T28 all with a missing target rc=$rc: $out"; fi
printf 'order: [web]\n' > releases/baseline-order.yaml

echo "----"; echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]