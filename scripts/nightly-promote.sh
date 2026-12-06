#!/usr/bin/env bash
# The nightly test-promotion gate (issue #43 — ADR-PLT-0028's named future trigger:
# "nightly automation, gated on the smoke suite being green for a week").
#
# Three gates, then one dispatch:
#   1. the smoke streak — every one of the last N days carries at least one run of the
#      smoke workflow and none of that day's runs concluded anything but `success`;
#   2. no open issue carries the blocking label (`release-blocker` by default — a label
#      that does not exist is a pass, and neither this repository nor web has one today);
#   3. the newest green build run — a run of the build workflow whose named job concluded
#      success and whose artifact is unexpired — and the sha256 of that artifact's tar,
#      which is the digest the promote verifies before it deploys those same bytes
#      (fleet-worker-code.yml, "Verify the artifact and unpack it").
#
# Any gate failing SKIPS the night LOUDLY — one summary row per gate, naming the day, the
# issue or the run, an `::notice::` line, and nothing dispatched. A skipped night is exit 0
# (a missing smoke day is a fact about the fleet, not a broken workflow); an API or dispatch
# error is non-zero, so a real failure can never read as a quiet skip.
#
# This script is the CALLEE's half. It reads the caller's repository through `gh`, so the
# caller is the repository the smoke suite, the build and the executor live in: a scheduled
# run of the workflow repository itself could not read a private caller's runs, issues or
# dispatch (this repository is public and holds no secrets — ADR-PLT-0015 #1), which is why
# the `schedule:` trigger belongs in the consuming repository's caller.
#
# Determinism: the clock is an argument (`--today`), so a fixture can pin the streak window.
set -euo pipefail

REPO=""
SMOKE_WORKFLOW=""
STREAK_DAYS=7
BUILD_WORKFLOW=""
BUILD_JOB=""
ARTIFACT=""
EXECUTOR=""
ENVIRONMENT=""
BLOCKING_LABEL="release-blocker"
TODAY=""
DRY=0

usage() {
  cat <<'USAGE'
usage: nightly-promote.sh --repo OWNER/NAME --smoke-workflow smoke.yml
         --build-workflow site.yml --build-job "proto / build" --artifact web-bundle
         --executor site-release.yml --environment test
         [--streak-days 7] [--blocking-label release-blocker] [--today YYYY-MM-DD] [--dry-run]
USAGE
}

die() { echo "::error::nightly-promote: $*" >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --smoke-workflow) SMOKE_WORKFLOW="${2:-}"; shift 2 ;;
    --streak-days) STREAK_DAYS="${2:-}"; shift 2 ;;
    --build-workflow) BUILD_WORKFLOW="${2:-}"; shift 2 ;;
    --build-job) BUILD_JOB="${2:-}"; shift 2 ;;
    --artifact) ARTIFACT="${2:-}"; shift 2 ;;
    --executor) EXECUTOR="${2:-}"; shift 2 ;;
    --environment) ENVIRONMENT="${2:-}"; shift 2 ;;
    --blocking-label) BLOCKING_LABEL="${2:-}"; shift 2 ;;
    --today) TODAY="${2:-}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

for pair in "repo:$REPO" "smoke-workflow:$SMOKE_WORKFLOW" "build-workflow:$BUILD_WORKFLOW" \
            "build-job:$BUILD_JOB" "artifact:$ARTIFACT" "executor:$EXECUTOR" \
            "environment:$ENVIRONMENT"; do
  [ -n "${pair#*:}" ] || die "missing --${pair%%:*}"
done
case "$STREAK_DAYS" in
  ''|*[!0-9]*|0) die "--streak-days must be a positive integer, got '$STREAK_DAYS'" ;;
esac
TODAY="${TODAY:-$(date -u +%F)}"

# One markdown table row per gate, emitted once at the end (the step summary when the job
# has one, always the log, so a human reading either sees the same block).
ROWS=""
REASONS=""
row() { ROWS+="| $1 | $2 | $3 |"$'\n'; }
reason() { REASONS+="${REASONS:+ · }$1"; }
emit() { # <verdict>
  local body
  body=$(printf '## Nightly test promotion — %s\n\n| gate | verdict | detail |\n|---|---|---|\n%s\n' "$1" "$ROWS")
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "$body" >> "$GITHUB_STEP_SUMMARY"
  fi
  printf '%s\n' "$body"
}

# ── Gate 1: the smoke streak ────────────────────────────────────────────────────────────
# The window is the N days ENDING TODAY (UTC). Today's smoke may not have run yet when the
# nightly fires, so a day with no run is only a miss before today — but a run that HAS landed
# today counts: a suite that is red an hour before the promotion must not be promoted over.
window_end=$TODAY
window_start=$(date -u -d "$TODAY -$((STREAK_DAYS - 1)) days" +%F)
runs_json=$(gh api --paginate "repos/$REPO/actions/workflows/$SMOKE_WORKFLOW/runs?per_page=100") \
  || die "could not list $SMOKE_WORKFLOW runs in $REPO"
smoke_runs=$(printf '%s' "$runs_json" | jq -r '.workflow_runs[] | "\(.created_at[0:10])\t\(.conclusion // .status)"') \
  || die "$SMOKE_WORKFLOW runs: not a run list"

not_green=""
today_note=""
checked=0
for i in $(seq 0 $((STREAK_DAYS - 1))); do
  day=$(date -u -d "$TODAY -$i days" +%F)
  checked=$((checked + 1))
  day_runs=$(printf '%s\n' "$smoke_runs" | awk -F'\t' -v d="$day" '$1 == d')
  if [ -z "$day_runs" ]; then
    if [ "$i" -eq 0 ]; then
      today_note="; today's smoke has not run yet"
      continue # not a miss — but the row says so, so the gap is never silent
    fi
    not_green+=" $day: no run"
    continue
  fi
  not_ok=$(printf '%s\n' "$day_runs" | awk -F'\t' '$2 != "success" { printf "%s ", $2 }')
  if [ -n "$not_ok" ]; then
    not_green+=" $day: $not_ok"
  fi
done
if [ -n "$not_green" ]; then
  row "smoke streak ($STREAK_DAYS-day window, $window_start…$window_end)" "SKIP" "not green:$not_green"
  reason "smoke streak not green:$not_green"
  streak_ok=0
else
  row "smoke streak ($STREAK_DAYS-day window, $window_start…$window_end)" "PASS" \
    "$checked day(s), every $SMOKE_WORKFLOW run success$today_note"
  streak_ok=1
fi

# ── Gate 2: a release blocker anywhere in the open issues ──────────────────────────────
blockers=$(gh api "repos/$REPO/issues?state=open&labels=$BLOCKING_LABEL&per_page=100" \
  | jq -r '.[] | select(.pull_request == null) | "#\(.number) \(.title)"') \
  || die "could not list open issues labelled $BLOCKING_LABEL in $REPO"
blockers=$(printf '%s' "$blockers" | sed '/^$/d')
if [ -n "$blockers" ]; then
  row "release blockers (label \`$BLOCKING_LABEL\`)" "SKIP" "$(printf '%s' "$blockers" | paste -sd'; ' -)"
  reason "open blocker(s): $(printf '%s' "$blockers" | paste -sd', ' -)"
  label_ok=0
else
  row "release blockers (label \`$BLOCKING_LABEL\`)" "PASS" "none open"
  label_ok=1
fi

# ── Gate 3: the newest green build run, and the digest of the bytes it carries ─────────
SOURCE_RUN=""
SOURCE_AT=""
SOURCE_SHA=""
DIGEST=""
if [ "$streak_ok" -eq 0 ] || [ "$label_ok" -eq 0 ]; then
  row "newest green $BUILD_JOB run of $BUILD_WORKFLOW" "not reached" "an earlier gate did not pass"
  row "dispatch $EXECUTOR mode=promote → $ENVIRONMENT" "not dispatched" "an earlier gate did not pass"
  emit "SKIPPED"
  echo "::notice title=nightly test promotion::skipped — $REASONS"
  exit 0
fi

candidates=$(gh api "repos/$REPO/actions/workflows/$BUILD_WORKFLOW/runs?status=success&per_page=30" \
  | jq -r '.workflow_runs[] | "\(.id)\t\(.created_at)\t\(.head_sha)"') \
  || die "could not list $BUILD_WORKFLOW runs in $REPO"
while IFS=$'\t' read -r run_id run_at run_sha; do
  [ -n "$run_id" ] || continue
  job_conclusion=$(gh api "repos/$REPO/actions/runs/$run_id/jobs?per_page=100" \
    | jq -r --arg n "$BUILD_JOB" '[.jobs[] | select(.name == $n)] | if length == 0 then "absent" else (.[0].conclusion // "running") end') \
    || die "could not read the jobs of run $run_id"
  [ "$job_conclusion" = "success" ] || continue
  artifact=$(gh api "repos/$REPO/actions/runs/$run_id/artifacts?name=$ARTIFACT&per_page=100" \
    | jq -r '.artifacts[] | select(.expired == false) | .name' | head -n 1) \
    || die "could not list the artifacts of run $run_id"
  [ -n "$artifact" ] || continue
  SOURCE_RUN=$run_id
  SOURCE_AT=$run_at
  SOURCE_SHA=$run_sha
  break
done <<< "$candidates"

if [ -z "$SOURCE_RUN" ]; then
  row "newest green $BUILD_JOB run of $BUILD_WORKFLOW" "SKIP" "no successful run carries an unexpired \`$ARTIFACT\`"
  reason "no green build run with an unexpired $ARTIFACT artifact"
  row "dispatch $EXECUTOR mode=promote → $ENVIRONMENT" "not dispatched" "nothing to promote"
  emit "SKIPPED"
  echo "::notice title=nightly test promotion::skipped — $REASONS"
  exit 0
fi
row "newest green $BUILD_JOB run of $BUILD_WORKFLOW" "PASS" "run $SOURCE_RUN ($SOURCE_AT, ${SOURCE_SHA:0:7})"

# The digest is the artifact tar's own sha256: the bytes that travel, not the directory
# they were packed from (ADR-PLT-0025 §8). The download is the only way to hash exactly
# what the promote will hash.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
gh run download "$SOURCE_RUN" -R "$REPO" -n "$ARTIFACT" -D "$work" >/dev/null \
  || die "could not download artifact $ARTIFACT from run $SOURCE_RUN"
tarball="$work/$ARTIFACT.tar"
[ -f "$tarball" ] || die "artifact $ARTIFACT from run $SOURCE_RUN carries no $ARTIFACT.tar"
DIGEST=$(sha256sum "$tarball" | cut -d' ' -f1)
row "artifact digest" "PASS" "\`$DIGEST\` (sha256 of $ARTIFACT.tar)"

if [ "$DRY" -eq 1 ]; then
  row "dispatch $EXECUTOR mode=promote → $ENVIRONMENT" "DRY RUN" \
    "would run: gh workflow run $EXECUTOR -f mode=promote -f environment=$ENVIRONMENT -f source_run_id=$SOURCE_RUN -f expected_digest=$DIGEST"
  emit "DRY RUN"
  echo "dry run: would dispatch $EXECUTOR mode=promote environment=$ENVIRONMENT source_run_id=$SOURCE_RUN expected_digest=$DIGEST"
  exit 0
fi

if ! gh workflow run "$EXECUTOR" -R "$REPO" -f mode=promote -f environment="$ENVIRONMENT" \
     -f source_run_id="$SOURCE_RUN" -f expected_digest="$DIGEST"; then
  row "dispatch $EXECUTOR mode=promote → $ENVIRONMENT" "FAILED" "gh workflow run refused"
  emit "FAILED"
  echo "::error::nightly test promotion: the dispatch of $EXECUTOR mode=promote failed"
  exit 1
fi
row "dispatch $EXECUTOR mode=promote → $ENVIRONMENT" "DISPATCHED" \
  "source_run_id=$SOURCE_RUN, expected_digest=$DIGEST"
emit "DISPATCHED"
echo "dispatched: $EXECUTOR mode=promote environment=$ENVIRONMENT source_run_id=$SOURCE_RUN expected_digest=$DIGEST"
