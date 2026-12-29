#!/usr/bin/env bash
set -euo pipefail

CLI=""
OUT_EVIDENCE=""

while (($#)); do
  case "$1" in
    --cli)
      (($# >= 2)) || { echo "--cli requires a path" >&2; exit 2; }
      CLI=$2
      shift 2
      ;;
    --out-evidence-dir)
      (($# >= 2)) || { echo "--out-evidence-dir requires a path" >&2; exit 2; }
      OUT_EVIDENCE=$2
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 --cli PATH [--out-evidence-dir DIR]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

[[ -n "$CLI" ]] || { echo "--cli is required" >&2; exit 2; }
if [[ "$CLI" != /* ]]; then
  CLI="$PWD/$CLI"
fi
if [[ -n "$OUT_EVIDENCE" && "$OUT_EVIDENCE" != /* ]]; then
  OUT_EVIDENCE="$PWD/$OUT_EVIDENCE"
fi
[[ -x "$CLI" ]] || { echo "Blood CLI is missing or not executable: $CLI" >&2; exit 2; }

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PY=${PYTHON:-python3}
ACL="$ROOT/scripts/acl_receipt.py"
RUNNER="$ROOT/scripts/run_unittest_junit.py"
LEDGER_SRC="$ROOT/demo/fictional-ledger"

# Clear inherited GIT_* overrides before any Git commands.
while IFS='=' read -r key _; do
  if [[ "$key" == GIT_* ]]; then
    unset "$key"
  fi
done < <(env)
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_TERMINAL_PROMPT=0
export GIT_OPTIONAL_LOCKS=0

TMP=$(mktemp -d "${TMPDIR:-/tmp}/acl-parity.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

PYCACHE_DIR="$TMP/pycache"
mkdir -p "$PYCACHE_DIR"
export PYTHONPYCACHEPREFIX="$PYCACHE_DIR"

fail() { echo "FAIL: $*" >&2; exit 1; }

POLICY="$TMP/policy.json"
cat > "$POLICY" <<'JSON'
{
  "project_id": "fictional-ledger",
  "source_origin": "local-ci-parity-harness",
  "required_checks": [
    {
      "check_id": "unit-tests",
      "kind": "test",
      "allowed_producers": ["unittest-junit-runner"]
    },
    {
      "check_id": "static-review",
      "kind": "review",
      "allowed_producers": ["static-review"]
    }
  ]
}
JSON

commit_at() {
  local repo=$1
  local msg=$2
  local ts=$3
  git -C "$repo" -c core.hooksPath=/dev/null -c commit.gpgsign=false add ledger.py test_ledger.py
  GIT_AUTHOR_NAME='Parity Bot' GIT_AUTHOR_EMAIL='parity@example.invalid' GIT_AUTHOR_DATE="$ts" \
    GIT_COMMITTER_NAME='Parity Bot' GIT_COMMITTER_EMAIL='parity@example.invalid' GIT_COMMITTER_DATE="$ts" \
    git -C "$repo" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm "$msg"
}

mutate_fee_bug() {
  local ledger_file=$1
  "$PY" - "$ledger_file" <<'PY'
import sys
p = sys.argv[1]
src = open(p, encoding='utf-8').read()
old = 'return (subtotal_cents * fee_bps + 5000) // 10000'
new = 'return (subtotal_cents * fee_bps + 5000) // 10000 + 1'
if old not in src: raise SystemExit('expected fee formula not found')
open(p, 'w', encoding='utf-8').write(src.replace(old, new, 1))
PY
}

run_gate_expect() {
  local expected_rc=$1
  local cand=$2
  local rdir=$3
  local out_json=$4
  local out_md=$5
  shift 5
  set +e
  "$@" "$CLI" --gate-dir --candidate "$cand" --receipt-dir "$rdir" --out "$out_json" --markdown "$out_md" >/dev/null 2>"$out_json.stderr"
  local rc=$?
  set -e
  if [[ "$rc" -ne "$expected_rc" ]]; then
    echo "Expected gate exit $expected_rc, got $rc for $rdir" >&2
    cat "$out_json.stderr" >&2 || true
    cat "$out_json" >&2 || true
    exit 1
  fi
}

# Build and run the identical Commit A -> B -> C pipeline in a given workdir and env prefix.
run_pipeline() {
  local label=$1
  local workdir=$2
  shift 2
  local -a env_cmd=("$@")

  local repo="$workdir/repo"
  local meta="$workdir/meta"
  mkdir -p "$repo" "$meta/rcpt_a" "$meta/rcpt_b_unbound" "$meta/rcpt_b_fail" "$meta/rcpt_b_drift" "$meta/rcpt_c"

  git -C "$repo" -c init.defaultBranch=main init -q
  cp "$LEDGER_SRC/ledger.py" "$repo/ledger.py"
  cp "$LEDGER_SRC/test_ledger.py" "$repo/test_ledger.py"
  commit_at "$repo" 'commit A clean ledger' '2026-12-28T00:00:00Z'
  local sha_a
  sha_a=$(git -C "$repo" rev-parse HEAD)

  # Commit A: candidate + execution-bound passing junit + matching review -> ALLOW (0)
  "${env_cmd[@]}" "$PY" "$ACL" candidate --repo "$repo" --policy "$POLICY" --out "$meta/cand_a.json"
  "${env_cmd[@]}" "$PY" "$ACL" run-junit --repo "$repo" --project-id fictional-ledger \
    --check-id unit-tests --producer unittest-junit-runner --source-origin local-ci-parity-harness \
    --receipt-id r-unit-a --origin execution-bound-local-runner \
    --artifact-ref demo/fictional-ledger/test_ledger.py --recorded-at 2026-12-28T00:00:00Z \
    --junit-out "$meta/junit_a.xml" --out "$meta/rcpt_a/01_junit.json" -- \
    "$PY" "$RUNNER" --start-dir "$repo" --junit-out "$meta/junit_a.xml" 2>/dev/null
  "${env_cmd[@]}" "$PY" "$ACL" from-review --repo "$repo" --project-id fictional-ledger \
    --check-id static-review --producer static-review --source-origin local-ci-parity-harness \
    --status passed --summary 'Static check clean at commit A.' \
    --receipt-id r-rev-a --origin execution-bound-local-runner \
    --artifact-ref demo/fictional-ledger/ledger.py --recorded-at 2026-12-28T00:00:00Z \
    --out "$meta/rcpt_a/02_review.json"
  run_gate_expect 0 "$meta/cand_a.json" "$meta/rcpt_a" "$meta/rep_a_pass.json" "$meta/rep_a_pass.md" "${env_cmd[@]}"

  # Commit B: fee bug (+ 1)
  mutate_fee_bug "$repo/ledger.py"
  commit_at "$repo" 'commit B fee bug' '2026-12-28T00:00:01Z'
  local sha_b
  sha_b=$(git -C "$repo" rev-parse HEAD)
  "${env_cmd[@]}" "$PY" "$ACL" candidate --repo "$repo" --policy "$POLICY" --out "$meta/cand_b.json"

  # (a) from-junit importing Commit A's passing XML -> unbound, status unknown -> HOLD (3)
  cp "$meta/rcpt_a/02_review.json" "$meta/rcpt_b_unbound/02_review.json"
  "${env_cmd[@]}" "$PY" "$ACL" from-junit --project-id fictional-ledger \
    --check-id unit-tests --producer unittest-junit-runner --source-origin local-ci-parity-harness \
    --receipt-id r-unit-b-unbound --artifact-ref demo/fictional-ledger/test_ledger.py \
    --recorded-at 2026-12-28T00:00:01Z --junit "$meta/junit_a.xml" \
    --out "$meta/rcpt_b_unbound/01_junit.json"
  "$PY" - "$meta/rcpt_b_unbound/01_junit.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if d['revision'] != 'unbound-imported-junit': raise SystemExit(f'unexpected revision: {d}')
if d['working_tree_clean'] is not False: raise SystemExit(f'unexpected cleanliness: {d}')
if d['status'] != 'unknown': raise SystemExit(f'unexpected status: {d}')
PY
  run_gate_expect 3 "$meta/cand_b.json" "$meta/rcpt_b_unbound" "$meta/rep_b_unbound.json" "$meta/rep_b_unbound.md" "${env_cmd[@]}"

  # (b) Replaying Commit A's execution-bound receipt at B -> HOLD (3, WrongRevisionStale)
  run_gate_expect 3 "$meta/cand_b.json" "$meta/rcpt_a" "$meta/rep_b_stale.json" "$meta/rep_b_stale.md" "${env_cmd[@]}"
  "$PY" - "$meta/rep_b_stale.json" <<'PY'
import json, sys
rep = json.load(open(sys.argv[1], encoding='utf-8'))
if rep['exit_code'] != 3: raise SystemExit(f'expected exit 3: {rep}')
if 'WrongRevisionStale' not in json.dumps(rep): raise SystemExit(f'missing WrongRevisionStale: {rep}')
PY

  # (c) Execution-bound run-junit at broken Commit B -> BLOCK (1, CheckFailed)
  "${env_cmd[@]}" "$PY" "$ACL" run-junit --repo "$repo" --project-id fictional-ledger \
    --check-id unit-tests --producer unittest-junit-runner --source-origin local-ci-parity-harness \
    --receipt-id r-unit-b-fail --origin execution-bound-local-runner \
    --artifact-ref demo/fictional-ledger/test_ledger.py --recorded-at 2026-12-28T00:00:01Z \
    --junit-out "$meta/junit_b_fail.xml" --out "$meta/rcpt_b_fail/01_junit.json" -- \
    "$PY" "$RUNNER" --start-dir "$repo" --junit-out "$meta/junit_b_fail.xml" 2>/dev/null
  "${env_cmd[@]}" "$PY" "$ACL" from-review --repo "$repo" --project-id fictional-ledger \
    --check-id static-review --producer static-review --source-origin local-ci-parity-harness \
    --status passed --summary 'Static check clean at commit B.' \
    --receipt-id r-rev-b --origin execution-bound-local-runner \
    --artifact-ref demo/fictional-ledger/ledger.py --recorded-at 2026-12-28T00:00:01Z \
    --out "$meta/rcpt_b_fail/02_review.json"
  run_gate_expect 1 "$meta/cand_b.json" "$meta/rcpt_b_fail" "$meta/rep_b_fail.json" "$meta/rep_b_fail.md" "${env_cmd[@]}"
  "$PY" - "$meta/rep_b_fail.json" <<'PY'
import json, sys
rep = json.load(open(sys.argv[1], encoding='utf-8'))
if rep['exit_code'] != 1: raise SystemExit(f'expected exit 1: {rep}')
if 'CheckFailed' not in json.dumps(rep): raise SystemExit(f'missing CheckFailed: {rep}')
PY

  # (d) Mid-run checkout drift during run-junit (B -> A) -> HOLD (3)
  if [[ "$label" == "primary" ]]; then
    cp "$meta/rcpt_b_fail/02_review.json" "$meta/rcpt_b_drift/02_review.json"
    "${env_cmd[@]}" "$PY" "$ACL" run-junit --repo "$repo" --project-id fictional-ledger \
      --check-id unit-tests --producer unittest-junit-runner --source-origin local-ci-parity-harness \
      --receipt-id r-unit-b-drift --origin execution-bound-local-runner \
      --artifact-ref demo/fictional-ledger/test_ledger.py --recorded-at 2026-12-28T00:00:01Z \
      --junit-out "$meta/junit_b_drift.xml" --out "$meta/rcpt_b_drift/01_junit.json" -- \
      "$PY" -c "import shutil, subprocess, sys; subprocess.check_call(['git', 'checkout', '--detach', '-q', sys.argv[1]]); shutil.copyfile(sys.argv[2], sys.argv[3])" \
      "$sha_a" "$meta/junit_a.xml" "$meta/junit_b_drift.xml"
    "$PY" - "$meta/rcpt_b_drift/01_junit.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if d['revision'] != 'unbound-checkout-drift': raise SystemExit(f'unexpected drift revision: {d}')
if d['working_tree_clean'] is not False: raise SystemExit(f'unexpected drift cleanliness: {d}')
if d['status'] != 'unknown': raise SystemExit(f'unexpected drift status: {d}')
PY
    run_gate_expect 3 "$meta/cand_b.json" "$meta/rcpt_b_drift" "$meta/rep_b_drift.json" "$meta/rep_b_drift.md" "${env_cmd[@]}"
    git -C "$repo" checkout -q main
    [[ "$(git -C "$repo" rev-parse HEAD)" == "$sha_b" ]] || fail 'failed to restore commit B after drift test'
  fi

  # Commit C: fixed ledger + matching execution-bound run-junit + review -> ALLOW (0)
  cp "$LEDGER_SRC/ledger.py" "$repo/ledger.py"
  commit_at "$repo" 'commit C fixed ledger' '2026-12-28T00:00:02Z'
  "${env_cmd[@]}" "$PY" "$ACL" candidate --repo "$repo" --policy "$POLICY" --out "$meta/cand_c.json"
  "${env_cmd[@]}" "$PY" "$ACL" run-junit --repo "$repo" --project-id fictional-ledger \
    --check-id unit-tests --producer unittest-junit-runner --source-origin local-ci-parity-harness \
    --receipt-id r-unit-c --origin execution-bound-local-runner \
    --artifact-ref demo/fictional-ledger/test_ledger.py --recorded-at 2026-12-28T00:00:02Z \
    --junit-out "$meta/junit_c.xml" --out "$meta/rcpt_c/01_junit.json" -- \
    "$PY" "$RUNNER" --start-dir "$repo" --junit-out "$meta/junit_c.xml" 2>/dev/null
  local rev_summary='Static check clean at commit C.'
  if [[ "$label" == "primary" ]]; then
    rev_summary='Static check clean at commit C. CANARY_RAW_SUMMARY_NEVER_FORWARD'
  fi
  "${env_cmd[@]}" "$PY" "$ACL" from-review --repo "$repo" --project-id fictional-ledger \
    --check-id static-review --producer static-review --source-origin local-ci-parity-harness \
    --status passed --summary "$rev_summary" \
    --receipt-id r-rev-c --origin execution-bound-local-runner \
    --artifact-ref demo/fictional-ledger/ledger.py --recorded-at 2026-12-28T00:00:02Z \
    --out "$meta/rcpt_c/02_review.json"
  run_gate_expect 0 "$meta/cand_c.json" "$meta/rcpt_c" "$meta/rep_c_pass.json" "$meta/rep_c_pass.md" "${env_cmd[@]}"
  "$PY" - "$meta/rep_c_pass.json" "$meta/rep_c_pass.md" "$meta/rep_b_stale.json" "$meta/rep_b_stale.md" "$meta/rep_b_fail.json" "$meta/rep_b_fail.md" <<'PY'
import json, pathlib, sys
c_json_txt = pathlib.Path(sys.argv[1]).read_text(encoding='utf-8')
c_md_txt = pathlib.Path(sys.argv[2]).read_text(encoding='utf-8')
b_stale_json_txt = pathlib.Path(sys.argv[3]).read_text(encoding='utf-8')
b_stale_md_txt = pathlib.Path(sys.argv[4]).read_text(encoding='utf-8')
b_fail_json_txt = pathlib.Path(sys.argv[5]).read_text(encoding='utf-8')
b_fail_md_txt = pathlib.Path(sys.argv[6]).read_text(encoding='utf-8')
rep = json.loads(c_json_txt)
if rep['exit_code'] != 0: raise SystemExit(f'expected exit 0: {rep}')
if 'AllRequiredChecksPassed' not in c_json_txt: raise SystemExit(f'missing AllRequiredChecksPassed: {rep}')
required_obs_keys = {
    'matched_receipts',
    'eligible_receipts',
    'rejected_receipts',
    'primary_reason',
    'evidence_note',
}
for obs in rep['check_observations']:
    if not required_obs_keys.issubset(obs.keys()): raise SystemExit(f'missing observation keys: {obs}')
    if 'summary' in obs or 'origin' in obs: raise SystemExit(f'raw summary/origin present: {obs}')
for label, txt in (
    ('rep_c_pass.json', c_json_txt),
    ('rep_c_pass.md', c_md_txt),
    ('rep_b_stale.json', b_stale_json_txt),
    ('rep_b_stale.md', b_stale_md_txt),
    ('rep_b_fail.json', b_fail_json_txt),
    ('rep_b_fail.md', b_fail_md_txt),
):
    for forbidden in (
        'CANARY_RAW_SUMMARY_NEVER_FORWARD',
        'Static check clean at commit C.',
        'Execution-bound JUnit',
    ):
        if forbidden in txt: raise SystemExit(f'raw summary leaked into {label}: {forbidden}')
PY
}

# Primary run verifies all three functional scenarios.
run_pipeline primary "$TMP/primary" env

echo "PASS: stale_commit_a_junit_at_commit_b_holds"
echo "PASS: current_matching_execution_bound_run_allows"

# Parity run compares clean local env vs simulated CI env.
run_pipeline local "$TMP/local_runner" \
  env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
  PYTHONPYCACHEPREFIX="$PYCACHE_DIR" \
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0

run_pipeline ci "$TMP/ci_runner" \
  env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
  PYTHONPYCACHEPREFIX="$PYCACHE_DIR" \
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0 \
  CI=true GITHUB_ACTIONS=true GITHUB_WORKFLOW=release-gate

"$PY" - "$TMP/local_runner/meta" "$TMP/ci_runner/meta" <<'PY'
import json, pathlib, sys
loc = pathlib.Path(sys.argv[1])
ci = pathlib.Path(sys.argv[2])
for label, stem, exp_exit in (
    ('stale', 'rep_b_stale', 3),
    ('fail', 'rep_b_fail', 1),
    ('pass', 'rep_c_pass', 0),
):
    l_json = (loc / f'{stem}.json').read_bytes()
    c_json = (ci / f'{stem}.json').read_bytes()
    if l_json != c_json: raise SystemExit(f'JSON mismatch for {label}')
    l_md = (loc / f'{stem}.md').read_bytes()
    c_md = (ci / f'{stem}.md').read_bytes()
    if l_md != c_md: raise SystemExit(f'Markdown mismatch for {label}')
    doc = json.loads(l_json.decode('utf-8'))
    if doc['exit_code'] != exp_exit: raise SystemExit(f'unexpected exit for {label}: {doc["exit_code"]} != {exp_exit}')
    print(f"PARITY {label}: exit={doc['exit_code']} report_hash_hex={doc['report_hash_hex']}")
PY

echo "PASS: local_and_ci_deterministic_policy_parity"

if [[ -n "$OUT_EVIDENCE" ]]; then
  rm -rf "$OUT_EVIDENCE/stale_a_at_b" "$OUT_EVIDENCE/current_pass"
  mkdir -p "$OUT_EVIDENCE/stale_a_at_b/receipts" "$OUT_EVIDENCE/current_pass/receipts"
  cp "$TMP/local_runner/meta/cand_b.json" "$OUT_EVIDENCE/stale_a_at_b/candidate.json"
  cp "$TMP/local_runner/meta/rcpt_a/"*.json "$OUT_EVIDENCE/stale_a_at_b/receipts/"
  cp "$TMP/local_runner/meta/cand_c.json" "$OUT_EVIDENCE/current_pass/candidate.json"
  cp "$TMP/local_runner/meta/rcpt_c/"*.json "$OUT_EVIDENCE/current_pass/receipts/"

  "$PY" - "$OUT_EVIDENCE" <<'PY'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
files = sorted(root.rglob('*.json'))
if not files: raise SystemExit('no exported evidence JSON files')
email_re = re.compile(r'[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}')
for p in files:
    txt = p.read_text(encoding='utf-8')
    if '/Users/' in txt or '/home/' in txt: raise SystemExit(f'absolute user path in {p}')
    if email_re.search(txt): raise SystemExit(f'email address in {p}')
    if re.search(r'(?:gh[pous]_|github_pat_|sk-|AKIA)', txt): raise SystemExit(f'secret-like token in {p}')
print(f'Sanitized evidence exported to {root} ({len(files)} JSON files verified)')
PY
fi
