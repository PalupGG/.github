#!/usr/bin/env bash
# Fixture harness for the musl-tools install step in fleet-image.yml (issue #54).
#
# The step used to run `sudo apt-get ...` unconditionally and died on the
# self-hosted build pool, whose job user has no sudo but already has musl-gcc.
# This harness executes the SHIPPED run: block (extracted from the workflow, not a
# copy) under a stubbed PATH, so both runner shapes are proven without a runner:
#   A  provisioned pool  — musl-gcc present, no passwordless sudo  -> ok, no sudo
#   B  hosted image      — no musl-gcc, sudo works                 -> ok, installs
# No network, no cargo, no runner: green in this repository and in the selftest.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WF="${1:-$HERE/../.github/workflows/fleet-image.yml}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# The shipped step body, dedented by its two-space YAML offset.
awk '
  /^      - name: Install the pinned toolchain \+ musl target$/ { f=1; next }
  f && /^      - name: / { exit }
  f && /^        run: \|$/ { b=1; next }
  b && /^          / { sub(/^          /, ""); print; next }
  b { exit }
' "$WF" > "$WORK/step.sh"

# Fixture integrity: a renamed or restructured step must red here, never test nothing.
if ! grep -q 'rustup target add' "$WORK/step.sh"; then
  bad "T0 the install step could not be extracted from $WF (renamed step?)"
  echo "---- extracted ----"; cat "$WORK/step.sh"
  echo "musl-guard: passed=$pass failed=$fail"
  exit 1
fi
ok "T0 the install step is extracted from the workflow"

mkdir -p "$WORK/bin"
cat > "$WORK/bin/sudo" <<'SHIM'
#!/bin/sh
echo "$*" >> "${SUDO_LOG:?}"
SHIM
cat > "$WORK/bin/rustup" <<'SHIM'
#!/bin/sh
exit 0
SHIM
chmod +x "$WORK/bin/sudo" "$WORK/bin/rustup"
# The step runs with PATH="$WORK/bin" ALONE: a real musl-gcc on the harness host would
# otherwise make T2 pass vacuously (command -v finds it and the install is skipped).
SH_BIN="$(command -v sh)"

# T1 — the pool: musl-gcc present, sudo would fail (no passwordless sudo).
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/musl-gcc"; chmod +x "$WORK/bin/musl-gcc"
PATH="$WORK/bin" SUDO_LOG="$WORK/sudo-a.log" "$SH_BIN" "$WORK/step.sh" >"$WORK/a.out" 2>&1; rc=$?
if [ $rc -ne 0 ]; then
  bad "T1 present musl-gcc, no sudo: step exit $rc"; cat "$WORK/a.out"
elif [ -e "$WORK/sudo-a.log" ]; then
  bad "T1 present musl-gcc, no sudo: sudo was called ($(cat "$WORK/sudo-a.log"))"
else
  ok "T1 present musl-gcc, no sudo: step passes and never calls sudo"
fi

# T2 — a hosted image: no musl-gcc, sudo works — the install must still happen.
rm -f "$WORK/bin/musl-gcc"
PATH="$WORK/bin" SUDO_LOG="$WORK/sudo-b.log" "$SH_BIN" "$WORK/step.sh" >"$WORK/b.out" 2>&1; rc=$?
if [ $rc -ne 0 ]; then
  bad "T2 absent musl-gcc: step exit $rc"; cat "$WORK/b.out"
elif ! grep -q 'apt-get update' "$WORK/sudo-b.log" 2>/dev/null \
  || ! grep -q 'apt-get install -y --no-install-recommends musl-tools' "$WORK/sudo-b.log" 2>/dev/null; then
  bad "T2 absent musl-gcc: the install did not run ($(cat "$WORK/sudo-b.log" 2>/dev/null))"
else
  ok "T2 absent musl-gcc: the step installs musl-tools through sudo"
fi

echo "musl-guard: passed=$pass failed=$fail"
[ $fail -eq 0 ]
