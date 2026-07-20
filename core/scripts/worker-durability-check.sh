#!/usr/bin/env bash
#
# worker-durability-check.sh — Shared worker durability integrity checker (tripwire core)
#
# US-003 of project fleet-worker-durability.
#
# Reads a worker's declarative `durability:` manifest (from its worker.yaml) and
# verifies every REQUIRED artifact exists and is NON-EMPTY at its canonical
# (vault-synced) home. A missing/empty required artifact is the exact silent-loss
# condition this tool exists to FAIL on, naming the worker id AND the missing path.
#
# Schema it parses (see core/knowledge/public/workers/durability-contract.md —
# field names are VERBATIM from that contract):
#
#   durability:
#     artifacts:
#       - path: <repo-root-relative canonical synced home>   # REQUIRED
#         type: file | dir                                   # REQUIRED
#         required: true | false                             # OPTIONAL, default true
#         description: <string>                              # OPTIONAL, ignored
#
# Presence semantics:
#   - file artifact present  iff it exists AND is non-empty (>0 bytes).
#   - dir  artifact present  iff it exists AND contains at least one entry.
#   - required: false        -> absence/emptiness is tolerated (reported, not a FAIL).
#
# A worker with NO `durability:` block is a non-participating worker: skipped,
# no error. But an `all` run that ends up with ZERO participating workers is
# NOT a clean pass — it is a structural error (exit 2), because a fleet-wide
# run that checks nothing cannot detect corpus loss and is far more likely to
# mean discovery broke than that the fleet is genuinely empty. Override with
# WDC_ALLOW_ZERO_PARTICIPANTS=1 for a genuinely opt-in-free fleet.
#
# USAGE
#   worker-durability-check.sh                 # check all participating workers (= "all")
#   worker-durability-check.sh all             # explicit all
#   worker-durability-check.sh <worker-id>     # check a single worker by registry id
#   worker-durability-check.sh /path/to/dir    # check a worker DIR containing worker.yaml
#   worker-durability-check.sh /path/worker.yaml  # check a worker.yaml FILE directly
#
# The path forms (dir / worker.yaml file) are the FIXTURE mechanism: they let the
# checker run against a disposable temp worker.yaml without touching the real
# fleet — used by the e2e tests. Artifact `path:` values are resolved relative to
# the HQ repo root for registry/id workers; for a fixture pointed at by an
# absolute path, artifact paths are resolved relative to HQ root as well (the
# contract defines `path` as repo-root-relative), but a fixture may also use
# paths relative to the fixture's own directory via WDC_FIXTURE_RELATIVE=1 so a
# self-contained temp fixture can declare local artifacts.
#
# Test seams (do not affect normal id/all runs):
#   WDC_REGISTRY            override registry path (default core/workers/registry.yaml)
#   WDC_FIXTURE_RELATIVE=1  resolve a fixture's artifact paths relative to the
#                           fixture worker.yaml's own directory instead of HQ root
#
# Operational override (NOT a test seam):
#   WDC_ALLOW_ZERO_PARTICIPANTS=1  accept an `all` run that discovers zero
#                           participating workers as a clean PASS instead of a
#                           structural error. Only for a fleet where nobody has
#                           opted into the durability contract yet.
#
# Exit codes:
#   0  all checked participating workers PASS (at least one was checked)
#   1  one or more required artifacts missing/empty (FAIL) -> gates a tripwire
#   2  usage / structural error (bad manifest, missing worker, ...) INCLUDING an
#      `all` run that discovered zero participants (a detector that checks
#      nothing must never look green)
#
set -euo pipefail

# --- Resolve HQ root (this script lives at core/scripts/) -------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HQ_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

REGISTRY="${WDC_REGISTRY:-$HQ_ROOT/core/workers/registry.yaml}"

if ! command -v yq >/dev/null 2>&1; then
  echo "ERROR: yq is required to parse durability manifests but was not found on PATH." >&2
  exit 2
fi

# --- Registry scalar dequoting ---------------------------------------------
# registry.yaml is machine-generated and stores DOUBLE-QUOTED scalars, e.g.
#   - id: "example-worker"
#     path: "companies/acme/workers/example-worker/"
# The hand-rolled registry regex below captures the value verbatim, quotes and
# all. Left unstripped, the quote bytes become literal path characters and the
# worker.yaml is never found — silently dropping a real participant (the exact
# defect that left the durability tripwire green while it checked nothing).
# Strip one optional pair of surrounding single/double quotes so both quoted and
# bare registry entries resolve.
_dequote() {
  local s="$1"
  s="${s%\"}"; s="${s#\"}"
  s="${s%\'}"; s="${s#\'}"
  printf '%s' "$s"
}

# --- Artifact presence checks ----------------------------------------------
# is_present_file <abs>  -> 0 if file exists and is non-empty
is_present_file() {
  [[ -f "$1" && -s "$1" ]]
}
# is_present_dir <abs>   -> 0 if dir exists and contains at least one entry
is_present_dir() {
  [[ -d "$1" && -n "$(ls -A "$1" 2>/dev/null)" ]]
}

# --- Registry resolution: worker id -> worker dir ---------------------------
# registry.yaml lists `  - id: <id>` then `    path: <path>`. Reuse the same
# discovery the US-001 audit uses so the two tools agree on the fleet.
resolve_worker_dir_from_registry() {
  local want="$1" cur_id="" line
  [[ -f "$REGISTRY" ]] || return 1
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*-[[:space:]]id:[[:space:]]*(.+)$ ]]; then
      cur_id="$(_dequote "${BASH_REMATCH[1]}")"
    elif [[ "$line" =~ ^[[:space:]]+path:[[:space:]]*(.+)$ ]] && [[ -n "$cur_id" ]]; then
      if [[ "$cur_id" == "$want" ]]; then
        local wpath; wpath="$(_dequote "${BASH_REMATCH[1]}")"
        echo "${wpath%/}"
        return 0
      fi
      cur_id=""
    fi
  done < "$REGISTRY"
  return 1
}

# Emit every participating worker id from the registry (has a durability: block).
list_participating_ids() {
  local cur_id="" line wpath yaml
  [[ -f "$REGISTRY" ]] || return 0
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*-[[:space:]]id:[[:space:]]*(.+)$ ]]; then
      cur_id="$(_dequote "${BASH_REMATCH[1]}")"
    elif [[ "$line" =~ ^[[:space:]]+path:[[:space:]]*(.+)$ ]] && [[ -n "$cur_id" ]]; then
      wpath="$(_dequote "${BASH_REMATCH[1]}")"; wpath="${wpath%/}"
      yaml="$HQ_ROOT/$wpath/worker.yaml"
      if [[ -f "$yaml" ]] && [[ "$(yq '.durability // ""' "$yaml" 2>/dev/null)" != "" ]]; then
        printf '%s\t%s\n' "$cur_id" "$yaml"
      fi
      cur_id=""
    fi
  done < "$REGISTRY"
}

# --- Core: check one worker.yaml -------------------------------------------
# check_one <worker-id> <abs-worker.yaml> <artifact-base-dir>
# Returns 0 if PASS (all required artifacts present), 1 if any required FAIL.
# Prints per-worker PASS/FAIL lines.
check_one() {
  local id="$1" yaml="$2" base="$3"
  local n art_path art_type art_req abs i
  local worker_failed=0 missing_list=()

  if [[ "$(yq '.durability // ""' "$yaml" 2>/dev/null)" == "" ]]; then
    # non-participating worker — silently skip (caller decides messaging)
    return 0
  fi

  n="$(yq '.durability.artifacts | length' "$yaml" 2>/dev/null || echo 0)"
  if ! [[ "$n" =~ ^[0-9]+$ ]] || [[ "$n" -eq 0 ]]; then
    echo "FAIL: worker '$id' — durability: block present but declares no artifacts (artifacts list empty/absent)."
    return 1
  fi

  for ((i = 0; i < n; i++)); do
    art_path="$(yq ".durability.artifacts[$i].path // \"\"" "$yaml")"
    art_type="$(yq ".durability.artifacts[$i].type // \"\"" "$yaml")"
    art_req="$(yq ".durability.artifacts[$i].required // \"true\"" "$yaml")"

    if [[ -z "$art_path" ]]; then
      echo "FAIL: worker '$id' — artifact index $i has no 'path' (required field)."
      worker_failed=1
      continue
    fi
    if [[ "$art_type" != "file" && "$art_type" != "dir" ]]; then
      echo "FAIL: worker '$id' — artifact '$art_path' has invalid type '$art_type' (must be file|dir)."
      worker_failed=1
      continue
    fi

    abs="$base/$art_path"

    local present=1
    if [[ "$art_type" == "dir" ]]; then
      is_present_dir "$abs" || present=0
    else
      is_present_file "$abs" || present=0
    fi

    if [[ "$present" -eq 0 ]]; then
      if [[ "$art_req" == "false" ]]; then
        echo "  note: worker '$id' — optional artifact absent/empty (tolerated): $art_path"
      else
        echo "FAIL: worker '$id' — required artifact missing or empty: $art_path"
        worker_failed=1
        missing_list+=("$art_path")
      fi
    fi
  done

  if [[ "$worker_failed" -eq 0 ]]; then
    echo "PASS: worker '$id' — all $n declared artifact(s) present and non-empty."
    return 0
  fi
  return 1
}

# --- Argument handling ------------------------------------------------------
TARGET="${1:-all}"

overall_rc=0
checked=0

run_one_by_id() {
  local id="$1" wdir yaml
  if ! wdir="$(resolve_worker_dir_from_registry "$id")"; then
    echo "ERROR: worker id '$id' not found in registry ($REGISTRY)." >&2
    exit 2
  fi
  yaml="$HQ_ROOT/$wdir/worker.yaml"
  if [[ ! -f "$yaml" ]]; then
    echo "ERROR: worker '$id' has no worker.yaml at $yaml" >&2
    exit 2
  fi
  if [[ "$(yq '.durability // ""' "$yaml" 2>/dev/null)" == "" ]]; then
    echo "SKIP: worker '$id' has no durability: block (non-participating)."
    return 0
  fi
  checked=$((checked + 1))
  check_one "$id" "$yaml" "$HQ_ROOT" || overall_rc=1
}

run_fixture_path() {
  local p="$1" yaml base id
  if [[ -d "$p" ]]; then
    yaml="$p/worker.yaml"
  else
    yaml="$p"
  fi
  if [[ ! -f "$yaml" ]]; then
    echo "ERROR: no worker.yaml found at fixture path '$p'." >&2
    exit 2
  fi
  # base dir for resolving artifact paths
  if [[ "${WDC_FIXTURE_RELATIVE:-0}" == "1" ]]; then
    base="$(cd "$(dirname "$yaml")" && pwd)"
  else
    base="$HQ_ROOT"
  fi
  # derive an id: prefer worker.yaml's id/name field, else dir basename
  id="$(yq '.id // .name // ""' "$yaml" 2>/dev/null)"
  [[ -z "$id" ]] && id="$(basename "$(cd "$(dirname "$yaml")" && pwd)")"
  if [[ "$(yq '.durability // ""' "$yaml" 2>/dev/null)" == "" ]]; then
    echo "SKIP: fixture worker '$id' has no durability: block (non-participating)."
    return 0
  fi
  checked=$((checked + 1))
  check_one "$id" "$yaml" "$base" || overall_rc=1
}

case "$TARGET" in
  all)
    while IFS=$'\t' read -r id yaml; do
      [[ -z "$id" ]] && continue
      checked=$((checked + 1))
      check_one "$id" "$yaml" "$HQ_ROOT" || overall_rc=1
    done < <(list_participating_ids)
    if [[ "$checked" -eq 0 ]]; then
      # A fleet-wide run that checks NOTHING is far more likely to be a broken
      # discovery pass than a genuinely empty fleet — that is exactly how the
      # registry-quoting defect kept this tripwire green while it watched no
      # one. Treat zero participants as a STRUCTURAL ERROR (exit 2) so the
      # wrapper escalates, rather than a silent clean pass.
      #
      # Escape hatch for a genuinely opt-in-free fleet (e.g. a fresh HQ install
      # where no worker has declared a durability: block yet):
      #   WDC_ALLOW_ZERO_PARTICIPANTS=1
      if [[ "${WDC_ALLOW_ZERO_PARTICIPANTS:-0}" == "1" ]]; then
        echo "PASS: no participating workers (no durability: blocks in the fleet) — nothing to check (WDC_ALLOW_ZERO_PARTICIPANTS=1)."
      else
        echo "ERROR: discovery found NO participating workers in $REGISTRY." >&2
        echo "       A fleet-wide run that checks nothing cannot detect corpus loss." >&2
        echo "       This usually means registry discovery is BROKEN (malformed or" >&2
        echo "       unreadable registry, moved worker paths), not that the fleet is" >&2
        echo "       genuinely empty. Verify with:" >&2
        echo "         grep -c 'durability:' companies/*/workers/*/worker.yaml" >&2
        echo "       If the fleet really has no participants, re-run with" >&2
        echo "       WDC_ALLOW_ZERO_PARTICIPANTS=1." >&2
        overall_rc=2
      fi
    fi
    ;;
  /*|./*|../*)
    # looks like a path -> fixture mode
    run_fixture_path "$TARGET"
    ;;
  *)
    # treat as a worker id, unless it is actually an existing path
    if [[ -e "$TARGET" ]]; then
      run_fixture_path "$TARGET"
    else
      run_one_by_id "$TARGET"
    fi
    ;;
esac

if [[ "$overall_rc" -eq 2 ]]; then
  echo "RESULT: ERROR — nothing was checked; treat this as a broken detector, not a pass."
elif [[ "$overall_rc" -ne 0 ]]; then
  echo "RESULT: FAIL — one or more required artifacts are missing or empty."
else
  echo "RESULT: PASS — all checked participating workers have their required artifacts."
fi
exit "$overall_rc"
