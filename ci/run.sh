#!/usr/bin/env bash
# CI entry point — aeb IS the CI here (no GitHub Actions).
#
# Ensures the pinned toolchain, builds the engine, runs the full presubmit
# (engine probe + all 18 binding tests + the consumer-install examples), and
# prints an honest summary: which nodes actually EXECUTED vs SKIPPED because
# their toolchain/driver is absent on this box. A skip is green — the binding is
# fine, the box is under-provisioned — but CI must not let a wall of skips read
# as "everything ran", so the tally is explicit.
#
# Usage:
#   ci/run.sh                 # toolchain + full presubmit
#   ci/run.sh --offline       # engine probe only (fast, no per-binding toolchain)
#   ci/run.sh --no-toolchain  # assume ae/aeb already on PATH (skip install)
#   ci/run.sh --strict        # ALSO fail if this box could not test every binding
#   TARGET=php/.tests.ae ci/run.sh --no-toolchain   # run one node
#
# Exit non-zero iff a node actually FAILED (a skip never fails the run).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT"

OFFLINE=0
DO_TOOLCHAIN=1
STRICT=0
for arg in "$@"; do
  case "$arg" in
    --offline)      OFFLINE=1 ;;
    --no-toolchain) DO_TOOLCHAIN=0 ;;
    --strict)       STRICT=1 ;;
    *) echo "ci/run: unknown arg '$arg'"; exit 2 ;;
  esac
done

if [ "$DO_TOOLCHAIN" = "1" ]; then
  "$HERE/toolchain.sh"
fi
# The toolchain this run installed goes first. With --no-toolchain the caller's
# PATH wins (a lab host runs a pinned aeb from a private prefix), and the default
# prefix is only a fallback behind it.
if [ "$DO_TOOLCHAIN" = "1" ]; then
  export PATH="${PREFIX:-$HOME/.local}/bin:$HOME/.aether/bin:$PATH"
else
  export PATH="$PATH:${PREFIX:-$HOME/.local}/bin:$HOME/.aether/bin"
fi
command -v aeb >/dev/null 2>&1 || { echo "ci/run: aeb not on PATH (run ci/toolchain.sh)"; exit 1; }

# Pick the target set.
TARGET="${TARGET:-}"
if [ -z "$TARGET" ]; then
  if [ "$OFFLINE" = "1" ]; then
    TARGET="selenium_core/tests/.tests.ae"   # pure-Aether engine probe, no FFI, no browser
  else
    TARGET=".presubmit.ae"                    # everything (toolchain-gated skips)
  fi
fi

echo "=================================================================="
echo " ci/run: aeb $TARGET"
echo "         $(aeb --version 2>&1 | head -1)"
echo "=================================================================="

# Always (re)build the engine first — every binding deps its .so.
aeb selenium_core/.build.ae >/dev/null 2>&1 || { echo "ci/run: FATAL — engine build failed"; aeb selenium_core/.build.ae; exit 1; }

# Fresh per-node logs each run, so the summary can't read a stale FAILED.
rm -rf target/.aeb/logs 2>/dev/null || true

LOG="$(mktemp)"
trap 'rm -f "$LOG"' EXIT
aeb "$TARGET" 2>&1 | tee "$LOG"
RC="${PIPESTATUS[0]}"

# aeb DOES propagate a node's non-zero return to its own exit code (fixed in aeb
# 97e189d — a `.tests.ae` that `return`s non-zero now reddens the run; this had
# been silently swallowed, filed + resolved as REQUEST 4 in
# ~/scm/aeb/selenium-porting-needs-for-aeb.md). So RC is now authoritative. As
# belt-and-suspenders we ALSO scan every per-node log for a FAILED marker and
# fail on it — cheap insurance against a node that prints failure but returns 0,
# and against running on an older aeb that predates the fix.
LOGDIR="target/.aeb/logs"
FAILS=""
SKIPS=""
if [ -d "$LOGDIR" ]; then
  # A node marks failure by printing "<name> ... FAILED" (see the .tests.ae
  # nodes). SKIPPED (toolchain/driver absent) is green and only listed.
  FAILS="$(grep -rliE '(tests|example|package|build)[^:]*: .*FAILED|: FAILED' "$LOGDIR" 2>/dev/null || true)"
  SKIPS="$(grep -riE 'SKIPPED' "$LOGDIR" 2>/dev/null || true)"
fi

echo
echo "------------------------------- summary --------------------------"
node_logs=$(find "$LOGDIR" -name '*.log' 2>/dev/null | wc -l | tr -d ' ')
fail_ct=$(printf '%s' "$FAILS" | grep -c . || true)
skip_ct=$(printf '%s' "$SKIPS" | grep -c . || true)
printf '  node logs written : %s\n' "$node_logs"
printf '  failed nodes      : %s\n' "$fail_ct"
printf '  skip markers      : %s (toolchain/driver absent — green, verify elsewhere)\n' "$skip_ct"
if [ -n "$SKIPS" ]; then
  echo "  --- skips ---"
  printf '%s\n' "$SKIPS" | sed 's/^/    /' | head -30
fi
if [ -n "$FAILS" ]; then
  echo "  --- FAILED nodes (log → offending line) ---"
  for f in $FAILS; do
    echo "    $f:"
    grep -iE 'FAILED|Error|No module|not found' "$f" | sed 's/^/      /' | head -4
  done
fi

# A node whose toolchain is absent can report "tests PASSED" with no marker at
# all (see ci/coverage.sh and asks/aeb-missing-toolchain-reports-tests-passed.md),
# so the grep above cannot see it. Ask coverage.sh what this box could actually
# have tested, independently of what aeb said.
echo "  --- coverage (what this box could actually test) ---"
"$HERE/coverage.sh" | tail -4 | sed 's/^/  /'
COVERAGE_RC=0
"$HERE/coverage.sh" --strict >/dev/null 2>&1 || COVERAGE_RC=1
echo "------------------------------------------------------------------"

if [ "$RC" -ne 0 ] || [ -n "$FAILS" ]; then
  echo "ci/run: FAILED (aeb exit $RC; failed node logs: ${fail_ct})"
  exit 1
fi
if [ "$COVERAGE_RC" -ne 0 ]; then
  if [ "$STRICT" = "1" ]; then
    echo "ci/run: FAILED — --strict and this box could not test every binding"
    echo "        (run ci/coverage.sh for the per-node table)"
    exit 1
  fi
  echo "ci/run: GREEN, but INCOMPLETE — some bindings could not be tested here."
  echo "        Run ci/coverage.sh to see which; use --strict in CI to make this fail."
  exit 0
fi
echo "ci/run: GREEN (every binding on this box was actually tested)"
