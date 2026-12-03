#!/bin/sh
# The coverage floor gate (issue #44; fleet AGENTS section 3: "a coverage
# threshold (it only goes up)"). Reads what cargo-llvm-cov produced plus the
# calling repo's own threshold file, and decides.
#
# usage: coverage-gate.sh <lcov-file> [coverage.toml] [base-coverage.toml]
#
#   <lcov-file>          lcov tracefile from `cargo llvm-cov --lcov`
#   [coverage.toml]      the repo's threshold file at its root, owned by that
#                        repo; `line = <percent>` is the floor, an absent file
#                        or key is informational-only (the per-repo ratchet plan)
#   [base-coverage.toml] the same file on the PR's base branch; when given, the
#                        only-rises ratchet rejects a lowered or withdrawn floor
#                        (exit 2) regardless of the measured coverage
#
# exit: 0 pass or informational | 1 below floor | 2 only-rises violation
#       | 3 malformed input
#
# Aggregation is summed LH/LF across every file, so the percent is the whole
# suite's line coverage, not any section's. POSIX sh + awk only.

set -u

LCOV_FILE="${1:-}"
CUR="${2:-coverage.toml}"
BASE="${3:-}"

die() { echo "coverage: $1" >&2; exit "${2:-3}"; }

[ -n "$LCOV_FILE" ] || die "usage: coverage-gate.sh <lcov-file> [coverage.toml] [base-coverage.toml]"
[ -f "$LCOV_FILE" ] || die "lcov file not found: $LCOV_FILE"

# --- aggregate the measured line coverage -------------------------------------
lh=$(awk -F: '/^LH:/{s+=$2} END{print s+0}' "$LCOV_FILE")
lf=$(awk -F: '/^LF:/{s+=$2} END{print s+0}' "$LCOV_FILE")
[ "$lf" -gt 0 ] 2>/dev/null || die "no LF records in $LCOV_FILE — not an lcov tracefile"
pct=$(awk -v lh="$lh" -v lf="$lf" 'BEGIN{printf "%.2f", lh*100/lf}')

# --- floor parsing -------------------------------------------------------------
# `line = 70.0 # comment` -> 70.0. Last matching key wins; anything that does not
# reduce to a number in 0..100 is malformed (hard error, never silently ignored).
floor_of() { # <file>; prints the number or nothing
  [ -f "$1" ] || return 0
  val=$(sed -n 's/^[[:space:]]*line[[:space:]]*=[[:space:]]*//p' "$1" | sed 's/#.*//' | tr -d '[:space:]')
  [ -n "$val" ] || return 0
  case "$val" in
    *[!0-9.]*) die "malformed coverage.toml: 'line = $val' is not a number" ;;
  esac
  case "$val" in *.*.*) die "malformed coverage.toml: 'line = $val'";; esac
  awk -v v="$val" 'BEGIN{ if (v < 0 || v > 100) exit 1 }' \
    || die "malformed coverage.toml: 'line = $val' outside 0..100"
  echo "$val"
}

cur_floor=$(floor_of "$CUR") || exit $? # floor_of dies in the subshell; re-raise its exit in the parent
base_floor=$(floor_of "$BASE") || exit $?

# --- the only-rises ratchet (PRs only: the caller passes the base file) --------
if [ -n "$base_floor" ]; then
  if [ -z "$cur_floor" ]; then
    echo "coverage: FAIL — the base branch floors line coverage at ${base_floor}% and this branch withdraws it (AGENTS section 3: a coverage threshold only goes up). A threshold change is its own PR with the reason and a recovery plan; lowering is a red gate." >&2
    exit 2
  fi
  if awk -v c="$cur_floor" -v b="$base_floor" 'BEGIN{ exit !(c+0 >= b+0) }'; then
    : # raised or unchanged: fine
  else
    echo "coverage: FAIL — the floor dropped from ${base_floor}% to ${cur_floor}% (AGENTS section 3: a coverage threshold only goes up). A threshold change is its own PR with the reason and a recovery plan; lowering is a red gate." >&2
    exit 2
  fi
fi

# --- the floor gate -------------------------------------------------------------
if [ -n "$cur_floor" ]; then
  if awk -v p="$pct" -v f="$cur_floor" 'BEGIN{ exit !(p+0 >= f+0) }'; then
    echo "coverage: line coverage ${pct}% — floor ${cur_floor}% met"
  else
    echo "coverage: FAIL — line coverage ${pct}% is below the floor of ${cur_floor}% (coverage.toml; a threshold only goes up)" >&2
    exit 1
  fi
else
  echo "coverage: informational — line coverage ${pct}%, no floor set (no coverage.toml at the repo root; floors land per repo, money/auth repos first)"
fi
