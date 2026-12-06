#!/usr/bin/env bash
# Fixture harness for scripts/nightly-promote.sh (issue #43).
#
# The SHIPPED script runs here against a stub `gh` — no network, no token, no repository —
# with the clock pinned (`--today`), so every gate's decision is observed as the workflow
# would see it:
#   T1  a green week (today included)       — dispatched, with the artifact tar's own sha256
#   T2  today has no run yet                — dispatched; the row says so, never silent
#   T3  today's run failed                  — skipped, the day and the conclusion named
#   T4  one earlier day with no run         — skipped, the day named
#   T5  one earlier day with a failed run   — skipped, the day and the conclusion named
#   T6  an open issue carrying the label    — skipped, the issue named
#   T7  no green build run                  — skipped, nothing downloaded, nothing dispatched
#   T8  the newest build run's job failed   — the NEXT green run is the source run
#   T9  the dispatch is refused             — exit 1, never a quiet green
#   T10 --dry-run                           — every gate decided, nothing dispatched
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/nightly-promote.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

TODAY=2026-12-06
REPO=PalupGG/web
BUNDLE_BYTES="the bytes that travel ${TODAY}"
day() { date -u -d "$TODAY -$1 days" +%F; }

# ── the stub `gh`: four api shapes, one download, one dispatch ─────────────────────────
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
fx=${FIX:?stub gh: FIX unset}
first_arg() { local a; for a in "$@"; do case "$a" in --*) ;; *) printf '%s' "$a"; return ;; esac; done; }
case "${1:-}" in
  api)
    shift
    url=$(first_arg "$@")
    case "$url" in
      */actions/workflows/*/runs*)
        wf=$(printf '%s' "$url" | sed -E 's#.*/actions/workflows/([^/]+)/runs.*#\1#'); f="$fx/runs-$wf.json" ;;
      */actions/runs/*/jobs*)
        id=$(printf '%s' "$url" | sed -E 's#.*/actions/runs/([0-9]+)/jobs.*#\1#'); f="$fx/jobs-$id.json" ;;
      */actions/runs/*/artifacts*)
        id=$(printf '%s' "$url" | sed -E 's#.*/actions/runs/([0-9]+)/artifacts.*#\1#'); f="$fx/artifacts-$id.json" ;;
      */issues*)
        f="$fx/issues.json" ;;
      *) echo "stub gh: unhandled api url: $url" >&2; exit 1 ;;
    esac
    [ -f "$f" ] || { echo "stub gh: no fixture $f" >&2; exit 1; }
    cat "$f"
    ;;
  run)
    case "${2:-}" in
      download)
        id=${3:-}; name=""; dir=""
        shift 3
        while [ $# -gt 0 ]; do
          case "$1" in
            -n) name=${2:-}; shift 2 ;;
            -D) dir=${2:-}; shift 2 ;;
            -R) shift 2 ;;
            *) shift ;;
          esac
        done
        [ -f "$fx/download/$name.tar" ] || { echo "stub gh: no artifact $name in run $id" >&2; exit 1; }
        mkdir -p "$dir"
        cp "$fx/download/$name.tar" "$dir/$name.tar"
        echo "downloaded $name from run $id"
        ;;
      *) echo "stub gh: unhandled run command: $*" >&2; exit 1 ;;
    esac
    ;;
  workflow)
    [ "${2:-}" = "run" ] || { echo "stub gh: unhandled workflow command: $*" >&2; exit 1; }
    printf '%s\n' "$*" >> "$fx/dispatch.log"
    [ -f "$fx/dispatch-refused" ] && { echo "stub gh: refusing the dispatch (fixture)" >&2; exit 1; }
    echo "created workflow_dispatch event"
    ;;
  *) echo "stub gh: unhandled command: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$WORK/bin/gh"

# ── fixtures ───────────────────────────────────────────────────────────────────────────
# mk_smoke <dir> <green|no-run-today|red-today|missed|red>: one run on each of the seven
# days of the window (today backwards), minus or with the day its mode changes.
mk_smoke() { # <dir> <mode>
  local dir=$1 mode=$2 out sep='' i d conc
  mkdir -p "$dir"
  out="$dir/runs-smoke.yml.json"
  { printf '{"workflow_runs":['
    for i in 0 1 2 3 4 5 6; do
      d=$(day "$i"); conc=success
      if [ "$mode" = no-run-today ] && [ "$i" = 0 ]; then continue; fi
      if [ "$mode" = red-today ] && [ "$i" = 0 ]; then conc=failure; fi
      if [ "$mode" = missed ] && [ "$i" = 3 ]; then continue; fi
      if [ "$mode" = red ] && [ "$i" = 5 ]; then conc=failure; fi
      printf '%s{"id":%s,"created_at":"%sT03:00:00Z","conclusion":"%s","status":"completed"}' \
        "$sep" "$((100 + i))" "$d" "$conc"
      sep=','
    done
    printf ']}\n'
  } > "$out"
}
mk_issues() { # <dir> <blocker-number|""> — an empty string means no open blocker
  local dir=$1 n=$2
  mkdir -p "$dir"
  if [ -z "$n" ]; then echo '[]' > "$dir/issues.json"
  else printf '[{"number":%s,"title":"release blocked","pull_request":null,"state":"open"}]\n' "$n" > "$dir/issues.json"; fi
}
# mk_build <dir> <green|failed-job|none>: runs 501 (newest) then 500.
mk_build() { # <dir> <mode>
  local dir=$1 mode=$2
  mkdir -p "$dir/download"
  printf '{"workflow_runs":[{"id":501,"created_at":"%sT05:00:00Z","head_sha":"bbbbbbb1"},{"id":500,"created_at":"%sT04:00:00Z","head_sha":"aaaaaaa0"}]}\n' \
    "$(day 1)" "$(day 2)" > "$dir/runs-site.yml.json"
  printf '{"jobs":[{"name":"proto / build","conclusion":"success"}]}\n' > "$dir/jobs-500.json"
  printf '{"artifacts":[{"name":"web-bundle","expired":false,"digest":"sha256:deadbeef"}]}\n' > "$dir/artifacts-500.json"
  case "$mode" in
    green)
      printf '{"jobs":[{"name":"proto / build","conclusion":"success"}]}\n' > "$dir/jobs-501.json"
      printf '{"artifacts":[{"name":"web-bundle","expired":false,"digest":"sha256:deadbeef"}]}\n' > "$dir/artifacts-501.json" ;;
    failed-job)
      printf '{"jobs":[{"name":"proto / build","conclusion":"failure"}]}\n' > "$dir/jobs-501.json" ;;
    none)
      printf '{"jobs":[{"name":"proto / build","conclusion":"failure"}]}\n' > "$dir/jobs-501.json"
      printf '{"jobs":[{"name":"proto / build","conclusion":"failure"}]}\n' > "$dir/jobs-500.json" ;;
  esac
  printf '%s\n' "$BUNDLE_BYTES" > "$dir/download/web-bundle.tar"
}

run_case() { # <fixture dir> [extra args] — the shipped script, the stub gh ahead of any real one
  local d=$1; shift
  FIX="$d" GITHUB_STEP_SUMMARY="$d/summary.md" PATH="$WORK/bin:$PATH" \
    bash "$SCRIPT" \
      --repo "$REPO" --smoke-workflow smoke.yml --streak-days 7 \
      --build-workflow site.yml --build-job "proto / build" --artifact web-bundle \
      --executor site-release.yml --environment test --blocking-label release-blocker \
      --today "$TODAY" "$@" > "$d/out.log" 2>&1
}

# T1 — a green week, today included: dispatched, with the tar's own sha256.
d="$WORK/t1"; mk_smoke "$d" green; mk_issues "$d" ""; mk_build "$d" green
want=$(sha256sum "$d/download/web-bundle.tar" | cut -d' ' -f1)
run_case "$d"; rc=$?
if [ $rc -ne 0 ]; then
  bad "T1 green week: exit $rc"; sed -n '1,20p' "$d/out.log"
elif [ ! -f "$d/dispatch.log" ]; then
  bad "T1 green week: nothing dispatched"; sed -n '1,20p' "$d/out.log"
elif ! grep -q "workflow run site-release.yml -R $REPO -f mode=promote -f environment=test -f source_run_id=501 -f expected_digest=$want" "$d/dispatch.log"; then
  bad "T1 green week: dispatch was $(cat "$d/dispatch.log")"
elif grep -q 'deadbeef' "$d/dispatch.log"; then
  bad "T1 green week: dispatched the artifact's zip digest, not the tar's sha256"
elif ! grep -q 'DISPATCHED' "$d/summary.md"; then
  bad "T1 green week: no summary block"; cat "$d/summary.md" 2>/dev/null
elif ! grep -q "smoke streak (7-day window, $(day 6)…$(day 0))" "$d/summary.md"; then
  bad "T1 green week: the window is not the seven days ending today"; cat "$d/summary.md"
else
  ok "T1 green week: dispatched run 501 with the tar's sha256 ($want), window $(day 6)…$(day 0)"
fi

# T2 — today's smoke has not run yet: still dispatched, and the row says so.
d="$WORK/t2"; mk_smoke "$d" no-run-today; mk_issues "$d" ""; mk_build "$d" green
run_case "$d"; rc=$?
if [ $rc -ne 0 ]; then
  bad "T2 no run today: exit $rc"; sed -n '1,20p' "$d/out.log"
elif [ ! -f "$d/dispatch.log" ]; then
  bad "T2 no run today: nothing dispatched"; cat "$d/summary.md" 2>/dev/null
elif ! grep -q "today's smoke has not run yet" "$d/summary.md"; then
  bad "T2 no run today: the row does not mention today"; cat "$d/summary.md"
else
  ok "T2 no run today: dispatched, and the row says today's smoke has not run yet"
fi

# T3 — today's smoke run failed: skipped, the day and the conclusion named.
d="$WORK/t3"; mk_smoke "$d" red-today; mk_issues "$d" ""; mk_build "$d" green
run_case "$d"; rc=$?
if [ $rc -ne 0 ]; then
  bad "T3 red today: exit $rc"; sed -n '1,20p' "$d/out.log"
elif [ -e "$d/dispatch.log" ]; then
  bad "T3 red today: dispatched anyway"
elif ! grep -q "$(day 0): failure" "$d/summary.md"; then
  bad "T3 red today: the summary does not name $(day 0) failure"; cat "$d/summary.md"
elif ! grep -q '^::notice .*skipped' "$d/out.log"; then
  bad "T3 red today: no ::notice:: skip line"; cat "$d/out.log"
else
  ok "T3 red today: skipped, $(day 0) failure named"
fi

# T4 — an earlier day with no smoke run: skipped, the day named, nothing dispatched.
d="$WORK/t4"; mk_smoke "$d" missed; mk_issues "$d" ""; mk_build "$d" green
run_case "$d"; rc=$?
if [ $rc -ne 0 ]; then
  bad "T4 missed day: exit $rc"; sed -n '1,20p' "$d/out.log"
elif [ -e "$d/dispatch.log" ]; then
  bad "T4 missed day: dispatched anyway ($(cat "$d/dispatch.log"))"
elif ! grep -q "$(day 3): no run" "$d/summary.md"; then
  bad "T4 missed day: the summary does not name $(day 3)"; cat "$d/summary.md"
elif ! grep -q 'SKIPPED' "$d/summary.md"; then
  bad "T4 missed day: no SKIPPED summary"; cat "$d/summary.md"
else
  ok "T4 missed day: skipped, $(day 3) named, nothing dispatched"
fi

# T5 — an earlier day whose smoke run failed: skipped, the conclusion named.
d="$WORK/t5"; mk_smoke "$d" red; mk_issues "$d" ""; mk_build "$d" green
run_case "$d"; rc=$?
if [ $rc -ne 0 ]; then
  bad "T5 red day: exit $rc"; sed -n '1,20p' "$d/out.log"
elif [ -e "$d/dispatch.log" ]; then
  bad "T5 red day: dispatched anyway"
elif ! grep -q "$(day 5): failure" "$d/summary.md"; then
  bad "T5 red day: the summary does not name $(day 5) failure"; cat "$d/summary.md"
else
  ok "T5 red day: skipped, $(day 5) failure named"
fi

# T6 — an open issue carrying the blocking label: skipped, the issue named.
d="$WORK/t6"; mk_smoke "$d" green; mk_issues "$d" 42; mk_build "$d" green
run_case "$d"; rc=$?
if [ $rc -ne 0 ]; then
  bad "T6 blocker: exit $rc"; sed -n '1,20p' "$d/out.log"
elif [ -e "$d/dispatch.log" ]; then
  bad "T6 blocker: dispatched anyway"
elif ! grep -q '#42 release blocked' "$d/summary.md"; then
  bad "T6 blocker: the summary does not name #42"; cat "$d/summary.md"
else
  ok "T6 blocker: skipped, #42 named"
fi

# T7 — no green build run: skipped, and no artifact was even downloaded.
d="$WORK/t7"; mk_smoke "$d" green; mk_issues "$d" ""; mk_build "$d" none
run_case "$d"; rc=$?
if [ $rc -ne 0 ]; then
  bad "T7 no green build: exit $rc"; sed -n '1,20p' "$d/out.log"
elif [ -e "$d/dispatch.log" ]; then
  bad "T7 no green build: dispatched anyway"
elif ! grep -q 'no successful run carries an unexpired `web-bundle`' "$d/summary.md"; then
  bad "T7 no green build: the summary does not say why"; cat "$d/summary.md"
else
  ok "T7 no green build: skipped, reason named"
fi

# T8 — the newest successful run's build job failed: the next green run is the source.
d="$WORK/t8"; mk_smoke "$d" green; mk_issues "$d" ""; mk_build "$d" failed-job
run_case "$d"; rc=$?
if [ $rc -ne 0 ]; then
  bad "T8 newest job failed: exit $rc"; sed -n '1,20p' "$d/out.log"
elif ! grep -q 'source_run_id=500' "$d/dispatch.log" 2>/dev/null; then
  bad "T8 newest job failed: dispatch was $(cat "$d/dispatch.log" 2>/dev/null)"
elif grep -q 'source_run_id=501' "$d/dispatch.log"; then
  bad "T8 newest job failed: run 501 (failed build job) was used anyway"
else
  ok "T8 newest job failed: fell through to run 500"
fi

# T9 — the dispatch is refused: exit 1 and a FAILED summary, never a quiet green.
d="$WORK/t9"; mk_smoke "$d" green; mk_issues "$d" ""; mk_build "$d" green; touch "$d/dispatch-refused"
run_case "$d"; rc=$?
if [ $rc -eq 0 ]; then
  bad "T9 dispatch refused: exit 0"; cat "$d/out.log"
elif ! grep -q 'FAILED' "$d/summary.md"; then
  bad "T9 dispatch refused: no FAILED summary"; cat "$d/summary.md"
else
  ok "T9 dispatch refused: exit $rc with a FAILED summary"
fi

# T10 — --dry-run: every gate decided, the digest computed, nothing dispatched.
d="$WORK/t10"; mk_smoke "$d" green; mk_issues "$d" ""; mk_build "$d" green
run_case "$d" --dry-run; rc=$?
want=$(sha256sum "$d/download/web-bundle.tar" | cut -d' ' -f1)
if [ $rc -ne 0 ]; then
  bad "T10 dry run: exit $rc"; sed -n '1,20p' "$d/out.log"
elif [ -e "$d/dispatch.log" ]; then
  bad "T10 dry run: dispatched anyway ($(cat "$d/dispatch.log"))"
elif ! grep -q 'DRY RUN' "$d/summary.md"; then
  bad "T10 dry run: no DRY RUN summary"; cat "$d/summary.md"
elif ! grep -q "$want" "$d/summary.md"; then
  bad "T10 dry run: the would-be digest is not in the summary"; cat "$d/summary.md"
else
  ok "T10 dry run: all gates decided, would-be digest $want, nothing dispatched"
fi

echo "nightly-promote: passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
