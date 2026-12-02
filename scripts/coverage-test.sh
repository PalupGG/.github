#!/usr/bin/env bash
# Local fixture harness for scripts/coverage-gate.sh (issue #44).
# Runs the real gate against synthetic lcov and coverage.toml fixtures.
# No cargo, no network: green in this repository and in the selftest.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# 70% measured coverage: LF=20 LH=14 across two files.
cat > "$WORK/measured.lcov" <<'EOF'
TN:
SF:src/lib.rs
LF:10
LH:9
end_of_record
SF:src/main.rs
LF:10
LH:5
end_of_record
EOF

# T1 — no coverage.toml: informational only, the gate never fails the run
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/absent.toml" 2>&1); rc=$?
if [ $rc -eq 0 ] && echo "$out" | grep -q "informational"; then
  ok "T1 no coverage.toml is informational, exit 0"
else bad "T1 no coverage.toml rc=$rc: $out"; fi

# T2 — coverage.toml present without a line key: still informational
printf '# floors live here, none set yet\n' > "$WORK/nofloor.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/nofloor.toml" 2>&1); rc=$?
if [ $rc -eq 0 ] && echo "$out" | grep -q "informational"; then
  ok "T2 coverage.toml without a line key is informational"
else bad "T2 no line key rc=$rc: $out"; fi

# T3 — measured exactly at the floor passes: fail-BELOW, not fail-not-equal
printf 'line = 70.0\n' > "$WORK/atfloor.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/atfloor.toml" 2>&1); rc=$?
if [ $rc -eq 0 ] && echo "$out" | grep -q "70.00"; then
  ok "T3 measured at the floor passes (70.00 >= 70.0)"
else bad "T3 at-floor rc=$rc: $out"; fi

# T4 — one tenth below the floor fails the gate
printf 'line = 70.1\n' > "$WORK/justabove.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/justabove.toml" 2>&1); rc=$?
if [ $rc -eq 1 ] && echo "$out" | grep -q "below the floor"; then
  ok "T4 below the floor fails with exit 1"
else bad "T4 below floor rc=$rc: $out"; fi

# T5 — just above the floor passes
printf 'line = 69.9\n' > "$WORK/justbelow.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/justbelow.toml" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "T5 floor just below measured passes" || bad "T5 rc=$rc: $out"

# T6 — the only-rises ratchet: lowering the floor is rejected regardless of coverage
printf 'line = 80.0\n' > "$WORK/base-higher.toml"
printf 'line = 70.0\n' > "$WORK/cur-lower.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/cur-lower.toml" "$WORK/base-higher.toml" 2>&1); rc=$?
if [ $rc -eq 2 ] && echo "$out" | grep -q "only goes up"; then
  ok "T6 lowered floor rejected with exit 2 (AGENTS section 3)"
else bad "T6 ratchet rc=$rc: $out"; fi

# T7 — raising the floor is allowed (staying below the measured coverage)
printf 'line = 69.0\n' > "$WORK/base-lower.toml"
printf 'line = 69.5\n' > "$WORK/cur-higher.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/cur-higher.toml" "$WORK/base-lower.toml" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "T7 raised floor allowed" || bad "T7 rc=$rc: $out"

# T8 — deleting the floor file while the base had one is a lowering, not an opt-out
printf 'line = 70.0\n' > "$WORK/base-file.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/absent.toml" "$WORK/base-file.toml" 2>&1); rc=$?
if [ $rc -eq 2 ] && echo "$out" | grep -q "only goes up"; then
  ok "T8 deleted coverage.toml rejected while the base had a floor"
else bad "T8 deletion rc=$rc: $out"; fi

# T9 — removing just the line key is the same lowering
printf 'line = 70.0\n' > "$WORK/base-file.toml"
printf '# floor withdrawn\n' > "$WORK/cur-nofloor.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/cur-nofloor.toml" "$WORK/base-file.toml" 2>&1); rc=$?
[ $rc -eq 2 ] && ok "T9 withdrawn floor key rejected" || bad "T9 rc=$rc: $out"

# T10 — introducing a floor where the base had none is allowed
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/atfloor.toml" "$WORK/absent.toml" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "T10 new floor introduced allowed" || bad "T10 rc=$rc: $out"

# T11 — a malformed floor value is a hard error, never silently informational
printf 'line = eighty\n' > "$WORK/badvalue.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/badvalue.toml" 2>&1); rc=$?
if [ $rc -eq 3 ] && echo "$out" | grep -q "malformed"; then
  ok "T11 malformed floor value rejected with exit 3"
else bad "T11 malformed value rc=$rc: $out"; fi

# T12 — a floor outside 0..100 is malformed too
printf 'line = 120.0\n' > "$WORK/outofrange.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/outofrange.toml" 2>&1); rc=$?
[ $rc -eq 3 ] && ok "T12 floor out of 0..100 rejected" || bad "T12 rc=$rc: $out"

# T13 — an lcov file with no LF records is malformed
: > "$WORK/empty.lcov"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/empty.lcov" "$WORK/absent.toml" 2>&1); rc=$?
if [ $rc -eq 3 ] && echo "$out" | grep -q "no LF"; then
  ok "T13 lcov without LF records rejected with exit 3"
else bad "T13 empty lcov rc=$rc: $out"; fi

# T14 — trailing comments on the floor line parse cleanly
printf 'line = 70.0 # measured 70.0 on 2026-12-02, issue #44\n' > "$WORK/comment.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/measured.lcov" "$WORK/comment.toml" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "T14 trailing comment on the floor line tolerated" || bad "T14 rc=$rc: $out"

# T15 — aggregation is across every file, not the last section
cat > "$WORK/threefiles.lcov" <<'EOF'
SF:a.rs
LF:100
LH:0
end_of_record
SF:b.rs
LF:100
LH:100
end_of_record
SF:c.rs
LF:100
LH:50
end_of_record
EOF
printf 'line = 50.0\n' > "$WORK/fifty.toml"
printf 'line = 50.1\n' > "$WORK/fifty1.toml"
out=$(sh "$HERE/coverage-gate.sh" "$WORK/threefiles.lcov" "$WORK/fifty.toml" 2>&1); rc=$?
if [ $rc -eq 0 ] && echo "$out" | grep -q "50.00"; then
  ok "T15 aggregate percent is summed across files (150/300 = 50.00)"
else bad "T15 aggregation rc=$rc: $out"; fi
out=$(sh "$HERE/coverage-gate.sh" "$WORK/threefiles.lcov" "$WORK/fifty1.toml" 2>&1); rc=$?
[ $rc -eq 1 ] && ok "T15b one tenth over the aggregate fails" || bad "T15b rc=$rc: $out"

echo "----"; echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
