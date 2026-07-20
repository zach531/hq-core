#!/usr/bin/env bash
#
# worker-durability-tripwire.sh — Recurring fleet-wide durability tripwire wrapper
#
# US-006 of project fleet-worker-durability.
#
# A thin, recurring-schedule-friendly WRAPPER around the shared checker
# (core/scripts/worker-durability-check.sh, US-003). It runs the shared checker
# across ALL participating workers (every worker that declares a `durability:`
# block in its worker.yaml) and FAILS LOUDLY — non-zero exit — the moment any
# REQUIRED artifact is missing or empty at its canonical vault-synced home.
#
# This is the automated replacement for the human-remembered, single-worker
# bespoke corpus-integrity checks that tend to live inline in a worker's own
# weekly-review skill. That bespoke logic should DELEGATE to the shared checker,
# and this wrapper makes the same guarantee run on a schedule for the WHOLE fleet,
# so a silent corpus loss is caught even if no human ever opens the weekly review.
#
# WHY A WRAPPER (vs. calling the checker directly from the scheduler):
#   - Single, stable entrypoint the recurring task invokes (the checker's CLI may
#     gain flags; the schedule keeps calling this one path).
#   - Adds a loud, unmistakable banner + timestamp + summary line on FAIL so the
#     failure is obvious in scheduled-task logs / Slack, not buried in PASS noise.
#   - Centralizes the "all participating workers" intent so the schedule never has
#     to enumerate worker ids itself.
#
# INTENDED RECURRING SCHEDULE (registered separately by the orchestrator — this
# script does NOT register itself):
#   Cron:    0 8 * * *   (daily, 08:00 America/Los_Angeles)
#   Command: bash core/scripts/worker-durability-tripwire.sh
#   On non-zero exit, the scheduled task should escalate (Slack DM to Zach) —
#   exit 1 means a required artifact is GONE; treat it as a corpus-loss incident.
#   Rationale for daily: a corpus loss should be caught within ~24h, far tighter
#   than the previous weekly-review-only window that let the macOS-migration wipe
#   go a full week unnoticed.
#
# USAGE
#   worker-durability-tripwire.sh            # check the whole fleet (default)
#   worker-durability-tripwire.sh <target>   # pass-through to the checker (id / path)
#                                            # (used by the seeded-failure e2e fixture)
#
# Exit codes (inherited from the shared checker):
#   0  all participating workers PASS (incl. a fleet with zero participants)
#   1  one or more REQUIRED artifacts missing/empty -> CORPUS LOSS, escalate
#   2  usage / structural error (bad manifest, missing worker, missing yq, ...)
#
# Test seam: WDC_REGISTRY / WDC_FIXTURE_RELATIVE are honored transparently because
# they are read by the underlying checker; this wrapper sets nothing that would
# mask them.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECKER="$SCRIPT_DIR/worker-durability-check.sh"

if [[ ! -x "$CHECKER" && ! -f "$CHECKER" ]]; then
  echo "TRIPWIRE ERROR: shared checker not found at $CHECKER" >&2
  exit 2
fi

# Default target is the whole fleet; allow an explicit pass-through target so the
# e2e seeded-failure fixture can aim the same wrapper at a disposable worker.yaml.
TARGET="${1:-all}"

STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "=== worker-durability-tripwire @ ${STAMP} (target: ${TARGET}) ==="

rc=0
bash "$CHECKER" "$TARGET" || rc=$?

if [[ "$rc" -ne 0 ]]; then
  echo ""
  echo "############################################################"
  echo "# DURABILITY TRIPWIRE FAILED (exit ${rc}) @ ${STAMP}"
  if [[ "$rc" -eq 1 ]]; then
    echo "# A REQUIRED worker artifact is MISSING or EMPTY (corpus loss)."
    echo "# See the FAIL line(s) above for the worker id + missing path."
    echo "# ACTION: treat as a silent-loss incident — recover the artifact"
    echo "#         (US-004 relocate/restore) before the worker runs again."
  else
    echo "# Structural/usage error (exit 2) — a manifest is malformed or a"
    echo "# worker/tool is misconfigured. Fix the manifest, then re-run."
  fi
  echo "############################################################"
  exit "$rc"
fi

echo "OK: durability tripwire green — every participating worker has its required artifacts."
exit 0
