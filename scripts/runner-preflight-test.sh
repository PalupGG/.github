#!/usr/bin/env bash
# Fixture harness for scripts/runner-preflight.sh and the three copies inlined in the
# workflows (issue #112).
#
# The SHIPPED script runs here under a stubbed PATH, so all four shipped shapes are proven
# without a runner, without sudo and without apt:
#   T1  everything present      — exit 0, apt-get never called, wall time under 2 s
#   T2  one tool missing        — one apt-get install for it, re-check passes, exit 0
#   T3  one tool missing, sudo refuses — exit 1, an ::error:: naming the tool
#   T4  --check with one missing — exit 1, nothing installed
#   T5  each inlined copy is byte-identical to scripts/runner-preflight.sh
#   T6  each inlined copy names its own tool list (the bytes take the list from
#       PREFLIGHT_TOOLS, so a copy without one would fail at its first job)
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/runner-preflight.sh"
WF_ROOT="$HERE/../.github/workflows"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

TOOLS="git:git gh:gh musl-gcc:musl-tools"
BIN="$WORK/bin"; mkdir -p "$BIN"
tool() { printf '#!/bin/sh\nexit 0\n' > "$BIN/$1"; chmod +x "$BIN/$1"; }
tool git; tool gh; tool musl-gcc
# A FAKE PATH ALONE: a real gh on the harness host (or on ubuntu-latest) would otherwise
# satisfy the check and prove nothing. The utilities the script itself needs come along as
# symlinks, so the missing-tool cases cannot fall back to the host's PATH.
for u in sh date find head env chmod; do ln -s "$(command -v "$u")" "$BIN/$u"; done

# sudo: records the call and runs it, so the apt-get stub below is reached like the real one.
# `shift` drops the -n this script always passes (never prompt on a runner).
cat > "$BIN/sudo" <<'SHIM'
#!/bin/sh
echo "sudo $*" >> "${SUDO_LOG:?}"
shift
exec "$@"
SHIM
# apt-get: `install` "installs" each package it is told about as a binary of that name —
# enough for the missing tool whose package shares its name (gh) to appear on the re-check.
cat > "$BIN/apt-get" <<'SHIM'
#!/bin/sh
echo "apt-get $*" >> "${SUDO_LOG:?}"
case "${1:-}" in
  install)
    for a in "$@"; do
      case "$a" in -*) continue ;; esac
      printf '#!/bin/sh\nexit 0\n' > "${BIN_DIR:?}/$a"; chmod +x "${BIN_DIR:?}/$a"
    done ;;
esac
exit 0
SHIM
chmod +x "$BIN/sudo" "$BIN/apt-get"

run() { # <log file> — the shipped script against the fake PATH ALONE
  PATH="$BIN" SUDO_LOG="$1" BIN_DIR="$BIN" PREFLIGHT_TOOLS="$TOOLS" \
    sh "$SCRIPT" > "$WORK/out" 2>&1
}

# T1 — a fully provisioned runner: no apt, no network, and quick.
# T0 first: every tool must resolve INSIDE the fake PATH, or a real gh on the harness host
# would satisfy the check below and the case would prove nothing.
for t in git gh musl-gcc; do
  if [ "$(PATH="$BIN" command -v "$t" 2>/dev/null)" != "$BIN/$t" ]; then
    echo "FAIL: T0 $t does not resolve inside the fake PATH — a host binary would satisfy the check"
    echo "runner-preflight: passed=$pass failed=$((fail+1))"
    exit 1
  fi
done
ok "T0 the three tools resolve inside the fake PATH"
s=$(date +%s%N); run "$WORK/t1.log"; rc=$?; e=$(date +%s%N); ms=$(( (e - s) / 1000000 ))
elapsed=$(sed -n 's/.*elapsed=\([0-9]*\)ms.*/\1/p' "$WORK/out")
if [ $rc -ne 0 ]; then
  bad "T1 complete PATH: exit $rc"; cat "$WORK/out"
elif [ -e "$WORK/t1.log" ]; then
  bad "T1 complete PATH: apt-get was called ($(cat "$WORK/t1.log"))"
elif [ -z "$elapsed" ]; then
  bad "T1 complete PATH: the step printed no elapsed= line"; cat "$WORK/out"
elif [ "$ms" -ge 2000 ] || [ "$elapsed" -ge 2000 ]; then
  bad "T1 complete PATH: took ${ms}ms (printed ${elapsed}ms), over the 2 s budget"
else
  ok "T1 complete PATH: exit 0, apt-get never called, ${ms}ms (printed ${elapsed}ms)"
fi

# T2 — gh missing: ONE install carrying the package, then the re-check passes.
rm -f "$BIN/gh"
run "$WORK/t2.log"; rc=$?
n=$(grep -c '^apt-get install' "$WORK/t2.log" 2>/dev/null || true)
if [ $rc -ne 0 ]; then
  bad "T2 one tool missing: exit $rc"; cat "$WORK/out"
elif [ ! -x "$BIN/gh" ]; then
  bad "T2 one tool missing: gh was not installed ($(cat "$WORK/t2.log" 2>/dev/null))"
elif [ "$n" -ne 1 ] || ! grep -q 'apt-get install .*gh' "$WORK/t2.log"; then
  bad "T2 one tool missing: expected exactly one apt-get install naming gh, got $(cat "$WORK/t2.log" 2>/dev/null)"
else
  ok "T2 one tool missing: one apt-get install for gh, re-check passes, exit 0"
fi

# T3 — gh missing and sudo -n refused: fails at step one, naming the tool.
rm -f "$BIN/gh"
cat > "$BIN/sudo" <<'SHIM'
#!/bin/sh
echo "sudo $*" >> "${SUDO_LOG:?}"
echo "sudo: a password is required" >&2
exit 1
SHIM
chmod +x "$BIN/sudo"
run "$WORK/t3.log"; rc=$?
if [ $rc -ne 1 ]; then
  bad "T3 sudo refused: exit $rc, expected 1"; cat "$WORK/out"
elif ! grep -q '^::error::.*gh' "$WORK/out"; then
  bad "T3 sudo refused: no ::error:: naming gh"; cat "$WORK/out"
else
  ok "T3 sudo refused: exit 1 with $(grep '^::error::' "$WORK/out" | head -n 1)"
fi

# T4 — --check never installs, even when a tool is missing.
PATH="$BIN" SUDO_LOG="$WORK/t4.log" BIN_DIR="$BIN" PREFLIGHT_TOOLS="$TOOLS" \
  sh "$SCRIPT" --check > "$WORK/out" 2>&1; rc=$?
if [ $rc -ne 1 ]; then
  bad "T4 --check: exit $rc, expected 1"; cat "$WORK/out"
elif grep -q 'apt-get install' "$WORK/t4.log" 2>/dev/null; then
  bad "T4 --check: it installed anyway ($(cat "$WORK/t4.log"))"
elif ! grep -q '^::error::.*gh' "$WORK/out"; then
  bad "T4 --check: no ::error:: naming gh"; cat "$WORK/out"
else
  ok "T4 --check: exit 1, names gh, installs nothing"
fi

# T5 — every inlined copy is byte-identical to the source of truth.
extract() { # <workflow> — the `Runner preflight` step's run: block, dedented by ten spaces
  awk '
    /^      - name: Runner preflight$/ { f=1; next }
    f && /^      - (name|uses): /      { exit }
    f && /^        run: \|$/          { b=1; next }
    b && /^$/                         { print ""; next }
    b && /^          /                { sub(/^          /, ""); print; next }
    b                                 { exit }
  ' "$1"
}
for wf in fleet-ci.yml fleet-image.yml fleet-worker-code.yml fleet-nightly-promote.yml; do
  extract "$WF_ROOT/$wf" > "$WORK/$wf.step.sh"
  if [ ! -s "$WORK/$wf.step.sh" ]; then
    bad "T5 $wf: no 'Runner preflight' run: block could be extracted (renamed step?)"
  elif cmp -s "$WORK/$wf.step.sh" "$SCRIPT"; then
    ok "T5 $wf: the inlined block is byte-identical to scripts/runner-preflight.sh"
  else
    bad "T5 $wf: the inlined block differs from scripts/runner-preflight.sh"
    diff -u "$SCRIPT" "$WORK/$wf.step.sh" | sed -n '3,20p'
  fi
done

# T6 — each copy carries the list of what its job actually invokes.
want_list() { # <workflow> <expected substring>
  local wf="$WF_ROOT/$1" got
  got=$(grep -o 'PREFLIGHT_TOOLS: "[^"]*"' "$wf" | head -n 1)
  if [ -z "$got" ]; then
    bad "T6 $1: no PREFLIGHT_TOOLS for the inlined block"
  elif [[ "$got" != *"$2"* ]]; then
    bad "T6 $1: PREFLIGHT_TOOLS is $got, expected it to name $2"
  else
    ok "T6 $1: $got"
  fi
}
want_list fleet-ci.yml gh:gh
want_list fleet-image.yml musl-gcc:musl-tools
want_list fleet-worker-code.yml tar:tar
want_list fleet-nightly-promote.yml jq:jq

echo "runner-preflight: passed=$pass failed=$fail"
[ $fail -eq 0 ]
