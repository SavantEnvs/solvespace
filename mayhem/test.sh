#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# SolveSpace's own test suite (test/harness.cpp): every test case loads/edits sketches and compares
# rendered PNGs, saved .slvs files and solver results against committed golden files (CHECK_RENDER,
# CHECK_SAVE, CHECK_EQ_EPS). It prints one line per case: "OK   test <name>" / "NG   test <name>" /
# "??   test <name> (empty)" (no checks ran), then a "Success!"/"Failure!" summary.
RUNNER="$SRC/build-tests/bin/solvespace-testsuite"
if [ ! -x "$RUNNER" ]; then
  echo "missing $RUNNER — mayhem/build.sh should have built it" >&2
  emit_ctrf "solvespace-testsuite" 0 1 0
  exit 1
fi

log="$(mktemp)"
( cd "$SRC" && "$RUNNER" ) >"$log" 2>&1
rc=$?
clean="$(sed -e 's/\x1b\[[0-9;]*m//g' "$log")"
printf '%s\n' "$clean" | tail -n 40
passed=$(printf '%s\n' "$clean" | grep -cE '^ *OK +test ' || true)
failed=$(printf '%s\n' "$clean" | grep -cE '^ *(NG|\?\?) +test ' || true)
skipped=$(printf '%s\n' "$clean" | sed -nE 's/.*Success! [0-9]+ test cases \(([0-9]+) skipped\).*/\1/p' | tail -n1)
skipped=${skipped:-0}
# A non-zero exit, a missing "Success!" summary, or no passing case at all is a failure too.
if [ "$rc" -ne 0 ] || ! printf '%s\n' "$clean" | grep -q 'Success!' || [ "$passed" -eq 0 ]; then
  [ "$failed" -gt 0 ] || failed=1
fi
rm -f "$log"
emit_ctrf "solvespace-testsuite" "$passed" "$failed" "$skipped"
