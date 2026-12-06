#!/usr/bin/env bash
# Local fixture harness for scripts/proto-trigger-check.py (PalupGG/.github#118,
# ADR-PLT-0025 rev 2 §9). Runs the real checker against the tested example and
# against one fixture per way the auto-proto pattern can be got wrong: a push
# trigger absent, a path filter that deploys on a docs-only merge, a second
# `inputs.environment` reference without the proto fallback, a concurrency group
# that differs per trigger, the manual dial removed, and an unpinned executor.
# No network, no token, green in this repository (pyyaml is the only package, as
# in scripts/baseline-test.sh). Runs in `selftest`'s `proto-trigger-logic` job.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
EXAMPLE="$(cd "$HERE/.." && pwd)/.github/examples/proto-deploy.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
check() { uv run --quiet --with pyyaml python "$HERE/proto-trigger-check.py" "$@"; }

# <case> <fixture file> <expected exit> <a word the output must name>
expect() {
  local out rc
  out=$(check "$2" 2>&1); rc=$?
  if [ "$rc" -ne "$3" ]; then
    bad "$1: exit $rc, expected $3"; printf '    %s\n' "${out//$'\n'/$'\n'    }"; return
  fi
  if ! grep -qi -- "$4" <<<"$out"; then
    bad "$1: exit $rc right, but the output does not name '$4'"
    printf '    %s\n' "${out//$'\n'/$'\n'    }"; return
  fi
  ok "$1 (exit $rc; names '$4')"
}

# <name> <needle> <replacement> — one exact-string edit of the example into
# $WORK/<name>.yml. The needle must occur exactly once, so an edit to the example
# that moves a rule breaks the fixture loudly instead of testing nothing.
mutate() {
  if ! uv run --quiet --with pyyaml python - "$EXAMPLE" "$WORK/$1.yml" "$2" "$3" <<'PY'
import sys
src, dst, needle, repl = sys.argv[1:5]
text = open(src, encoding="utf-8").read()
if text.count(needle) != 1:
    raise SystemExit(f"fixture drifted: '{needle[:40]}' occurs {text.count(needle)} times, expected 1")
open(dst, "w", encoding="utf-8").write(text.replace(needle, repl))
PY
  then
    bad "fixture $1 could not be built"; return 1
  fi
}

# T1 — the documented example is the pattern.
expect "T1 the tested example passes" "$EXAMPLE" 0 "PASS"

# T2 — no push trigger: a merge sits on main until someone remembers (the defect).
mutate no-push "  push:
    branches: [main]
    paths:
      - 'src/**'
      - 'migrations/**'
      - 'wrangler.*'
      - 'Cargo.lock'
      - '.github/workflows/deploy.yml'
" "" && expect "T2 a missing push trigger fails" "$WORK/no-push.yml" 1 "push"

# T3 — a path filter that only names docs: every merge deploys, docs included.
mutate docs-paths "      - 'src/**'
      - 'migrations/**'
      - 'wrangler.*'
      - 'Cargo.lock'
      - '.github/workflows/deploy.yml'" "      - 'docs/**'" \
  && expect "T3 a docs-only path filter fails" "$WORK/docs-paths.yml" 1 "path"

# T4 — '**' is a path filter in disguise: nothing is filtered.
mutate wildcard-paths "      - 'src/**'
      - 'migrations/**'
      - 'wrangler.*'
      - 'Cargo.lock'
      - '.github/workflows/deploy.yml'" "      - '**'" \
  && expect "T4 a '**' path filter fails" "$WORK/wildcard-paths.yml" 1 "path"

# T5 — the second inputs.environment reference without the proto fallback: on a
# push it renders empty, so the Worker name becomes '-palupgg-chat'.
mutate no-fallback "      worker_name: \${{ inputs.environment || 'proto' }}-palupgg-chat" \
  "      worker_name: \${{ inputs.environment }}-palupgg-chat" \
  && expect "T5 an environment reference without the proto fallback fails" "$WORK/no-fallback.yml" 1 "proto"

# T6 — a group that varies by trigger: a merge and a dispatch then race.
mutate per-event-group "  group: deploy-chat" "  group: deploy-chat-\${{ github.event_name }}" \
  && expect "T6 a per-trigger concurrency group fails" "$WORK/per-event-group.yml" 1 "concurrency"

# T7 — the manual dial removed: test and prod promotion lose their entry point.
mutate no-dispatch "  workflow_dispatch:" "  repository_dispatch:" \
  && expect "T7 a missing workflow_dispatch fails" "$WORK/no-dispatch.yml" 1 "workflow_dispatch"

# T8 — an unpinned executor: a push deploys whatever main of the ladder holds.
mutate unpinned "@894561d7f3fc808607a1b967779c07be04a570c1" "@main" \
  && expect "T8 an unpinned executor fails" "$WORK/unpinned.yml" 1 "pin"

echo "---"
if [ "$fail" -ne 0 ]; then echo "FAILED: $fail, passed: $pass"; exit 1; fi
echo "OK: $pass cases passed"
