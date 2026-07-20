#!/usr/bin/env bash
# hq-core: public
# Regression tests for core/scripts/worker-durability-check.sh registry parsing.
#
# INCIDENT: the checker discovered participating workers by hand-parsing
# core/workers/registry.yaml with bash regex that did NOT strip the surrounding
# double quotes the (machine-generated) registry uses for scalar values. The
# captured id/path kept literal quote bytes, so the constructed worker.yaml path
# never existed and a real participant was silently dropped — leaving
# the fleet-wide durability tripwire GREEN while it checked nothing.
#
# These tests lock quote-tolerant discovery in BOTH `all` mode and single-id
# resolution, prove UNQUOTED entries still work, and assert the checker still
# FAILS loudly on a genuine missing artifact (so a fix can't just make everything
# pass).
#
# Fixtures live UNDER the real HQ root because `all`/id modes resolve worker and
# artifact paths relative to the script-derived HQ root (there is no HQ_ROOT env
# override). A disposable subdir under workspace/ is used and cleaned up.
#
# WDC_SCRIPT lets this run against a patched copy before the fix lands in core/.
set -euo pipefail

ROOT="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
SCRIPT="${WDC_SCRIPT:-$ROOT/core/scripts/worker-durability-check.sh}"
[ -f "$SCRIPT" ] || { echo "FAIL: checker not found at $SCRIPT" >&2; exit 1; }

pass=0 fail=0
ok()  { printf 'ok   - %s\n' "$1"; pass=$((pass+1)); }
bad() { printf 'FAIL - %s\n' "$1"; fail=$((fail+1)); }

TMPREL="workspace/.wdc-test-$$"
TMPABS="$ROOT/$TMPREL"
cleanup() { rm -rf "$TMPABS"; }
trap cleanup EXIT
rm -rf "$TMPABS"
mkdir -p "$TMPABS/workers/w1" "$TMPABS/workers/w2"

# w1 — participant with present corpus; registered with a QUOTED entry (the bug trigger).
cat > "$TMPABS/workers/w1/worker.yaml" <<YAML
id: w1
durability:
  artifacts:
    - path: $TMPREL/workers/w1/corpus.json
      type: file
      required: true
YAML
printf '{"ok":true}\n' > "$TMPABS/workers/w1/corpus.json"

# w2 — participant with present corpus; registered with a BARE (unquoted) entry.
cat > "$TMPABS/workers/w2/worker.yaml" <<YAML
id: w2
durability:
  artifacts:
    - path: $TMPREL/workers/w2/corpus.json
      type: file
      required: true
YAML
printf '{"ok":true}\n' > "$TMPABS/workers/w2/corpus.json"

REG="$TMPABS/registry.yaml"
cat > "$REG" <<YAML
workers:
  - id: "w1"
    path: "$TMPREL/workers/w1/"
  - id: w2
    path: $TMPREL/workers/w2/
YAML

# --- Test 1: `all` mode discovers the QUOTED participant and PASSes -----------
out="$(WDC_REGISTRY="$REG" bash "$SCRIPT" all 2>&1)" && rc=0 || rc=$?
if [[ "$rc" -eq 0 ]] && grep -q "PASS: worker 'w1'" <<<"$out" && ! grep -q "no participating workers" <<<"$out"; then
  ok "all mode: quoted registry entry w1 is discovered and checked"
else
  bad "all mode: quoted entry w1 not discovered (rc=$rc)"; printf '%s\n' "$out"
fi

# --- Test 2: unquoted entry still works (no regression) ----------------------
if grep -q "PASS: worker 'w2'" <<<"$out"; then
  ok "all mode: unquoted entry w2 still discovered"
else
  bad "all mode: unquoted entry w2 regressed"; printf '%s\n' "$out"
fi

# --- Test 3: single-id resolution tolerates the quoted registry --------------
out2="$(WDC_REGISTRY="$REG" bash "$SCRIPT" w1 2>&1)" && rc2=0 || rc2=$?
if [[ "$rc2" -eq 0 ]] && grep -q "PASS: worker 'w1'" <<<"$out2"; then
  ok "id mode: quoted id w1 resolves (not 'not found in registry')"
else
  bad "id mode: quoted id w1 did not resolve (rc=$rc2)"; printf '%s\n' "$out2"
fi

# --- Test 4: still FAILS loudly on a genuine missing artifact ----------------
rm -f "$TMPABS/workers/w1/corpus.json"
out3="$(WDC_REGISTRY="$REG" bash "$SCRIPT" all 2>&1)" && rc3=0 || rc3=$?
if [[ "$rc3" -ne 0 ]] && grep -q "required artifact missing or empty" <<<"$out3" && grep -q "w1/corpus.json" <<<"$out3"; then
  ok "all mode: genuine missing artifact still FAILS loudly (rc=$rc3)"
else
  bad "all mode: missing artifact did NOT fail as expected (rc=$rc3)"; printf '%s\n' "$out3"
fi

# --- Test 5: an `all` run that discovers ZERO participants is an ERROR --------
# The original defect made discovery silently find nobody and exit 0. Even once
# the quoting bug is fixed, any FUTURE discovery break must not look green — so
# "checked nothing" is a structural error (exit 2), not a pass.
EMPTY_REG="$TMPABS/registry-empty.yaml"
cat > "$EMPTY_REG" <<YAML
workers: []
YAML
out4="$(WDC_REGISTRY="$EMPTY_REG" bash "$SCRIPT" all 2>&1)" && rc4=0 || rc4=$?
if [[ "$rc4" -eq 2 ]] && grep -q "NO participating workers" <<<"$out4"; then
  ok "all mode: zero participants is a structural ERROR, not a silent pass (rc=$rc4)"
else
  bad "all mode: zero participants did not error as expected (rc=$rc4)"; printf '%s\n' "$out4"
fi

# --- Test 6: the zero-participant escape hatch still allows a clean pass ------
out5="$(WDC_ALLOW_ZERO_PARTICIPANTS=1 WDC_REGISTRY="$EMPTY_REG" bash "$SCRIPT" all 2>&1)" && rc5=0 || rc5=$?
if [[ "$rc5" -eq 0 ]] && grep -q "WDC_ALLOW_ZERO_PARTICIPANTS=1" <<<"$out5"; then
  ok "all mode: WDC_ALLOW_ZERO_PARTICIPANTS=1 opts an empty fleet back into PASS"
else
  bad "all mode: zero-participant escape hatch did not pass (rc=$rc5)"; printf '%s\n' "$out5"
fi

echo "----"
echo "passed: $pass  failed: $fail"
[[ "$fail" -eq 0 ]]
