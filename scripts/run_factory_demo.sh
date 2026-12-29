#!/usr/bin/env bash
set -euo pipefail

CLI=/tmp/agent-chaos-cli
OUT=""

while (($#)); do
  case "$1" in
    --cli)
      (($# >= 2)) || { echo "--cli requires a path" >&2; exit 2; }
      CLI=$2
      shift 2
      ;;
    --out)
      (($# >= 2)) || { echo "--out requires a path" >&2; exit 2; }
      OUT=$2
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--cli PATH] [--out PATH]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [[ "$CLI" != /* ]]; then
  CLI="$PWD/$CLI"
fi
if [[ -n "$OUT" && "$OUT" != /* ]]; then
  OUT="$PWD/$OUT"
fi

[[ -x "$CLI" ]] || { echo "Blood CLI is missing or not executable: $CLI" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/acl-factory-demo.XXXXXX")
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

REPO="$TMP/repo"
META="$TMP/meta"
mkdir -p "$REPO" "$META" "$META/pycache"
export PYTHONPYCACHEPREFIX="$META/pycache"

# Clear inherited git overrides so an unrelated repo or author config can never leak in.
while IFS='=' read -r k _; do
  if [[ "$k" == GIT_* ]]; then
    unset "$k"
  fi
done < <(env)
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_TERMINAL_PROMPT=0

# Isolate git state and use deterministic synthetic author/dates so output is reproducible and scrubbed.
git -C "$REPO" -c init.defaultBranch=main init -q
git -C "$REPO" config user.name 'Demo Bot'
git -C "$REPO" config user.email 'demo@example.invalid'
cp "$ROOT/demo/fictional-ledger/ledger.py" "$REPO/ledger.py"
cp "$ROOT/demo/fictional-ledger/test_ledger.py" "$REPO/test_ledger.py"
cp "$ROOT/demo/fictional-ledger/ledger.py" "$META/ledger.fixed"

commit_repo() {
  local msg=$1
  local ts=$2
  git -C "$REPO" -c core.hooksPath=/dev/null -c commit.gpgsign=false add ledger.py test_ledger.py
  GIT_AUTHOR_NAME='Demo Bot' GIT_AUTHOR_EMAIL='demo@example.invalid' GIT_AUTHOR_DATE="$ts" \
    GIT_COMMITTER_NAME='Demo Bot' GIT_COMMITTER_EMAIL='demo@example.invalid' GIT_COMMITTER_DATE="$ts" \
    git -C "$REPO" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm "$msg"
}

run_unittest_and_parse() {
  local log_file=$1
  set +e
  (cd "$REPO" && python3 -m unittest discover -s . -p 'test_*.py' -v) >"$log_file" 2>&1
  local rc=$?
  set -e
  echo "$rc"
}

write_stage_files() {
  local mode=$1
  local cand_path=$2
  local rcpt_path=$3
  local recorded_at=$4
  local unit_status=$5
  local unit_summary=$6
  local include_review=$7
  python3 - "$REPO" "$cand_path" "$rcpt_path" "$mode" "$recorded_at" "$unit_status" "$unit_summary" "$include_review" <<'PY'
import json, subprocess, sys
repo, cand_path, rcpt_path, mode, recorded_at, unit_status, unit_summary, include_review = sys.argv[1:]
rev = subprocess.check_output(['git', '-C', repo, 'rev-parse', 'HEAD'], text=True).strip()
clean = not subprocess.check_output(['git', '-C', repo, 'status', '--porcelain'], text=True).strip()
project = 'fictional-ledger'
origin = 'DEMO SCRIPT · ISOLATED TEMP REPO'

candidate = {
    'schema_version': 1,
    'project_id': project,
    'candidate_revision': rev,
    'working_tree_clean': clean,
    'source_origin': 'demo-script-temp-git',
    'required_checks': [
        {'check_id': 'unit-tests', 'kind': 'test', 'allowed_producers': ['demo-unittest-runner']},
        {'check_id': 'demo-review', 'kind': 'review', 'allowed_producers': ['demo-static-review']},
    ],
}

receipts = [
    {
        'schema_version': 1,
        'receipt_id': f'rcpt-{mode}-unit-{rev[:8]}',
        'check_id': 'unit-tests',
        'kind': 'test',
        'status': unit_status,
        'project_id': project,
        'revision': rev,
        'working_tree_clean': clean,
        'producer': 'demo-unittest-runner',
        'source_origin': 'demo-script-temp-git',
        'origin': origin,
        'recorded_at_utc': recorded_at,
        'summary': unit_summary,
        'artifact_ref': 'demo/fictional-ledger/test_ledger.py',
    }
]
if include_review == 'yes':
    receipts.append({
        'schema_version': 1,
        'receipt_id': f'rcpt-{mode}-review-{rev[:8]}',
        'check_id': 'demo-review',
        'kind': 'review',
        'status': 'passed',
        'project_id': project,
        'revision': rev,
        'working_tree_clean': clean,
        'producer': 'demo-static-review',
        'source_origin': 'demo-script-temp-git',
        'origin': origin,
        'recorded_at_utc': recorded_at,
        'summary': 'Allowlisted py_compile passed on ledger.py and test_ledger.py.',
        'artifact_ref': 'demo/fictional-ledger/ledger.py',
    })

with open(cand_path, 'w', encoding='utf-8') as f:
    json.dump(candidate, f, indent=2)
with open(rcpt_path, 'w', encoding='utf-8') as f:
    json.dump(receipts, f, indent=2)
PY
}

summarize_unittest() {
  local log_file=$1
  python3 - "$log_file" <<'PY'
import re, sys
txt = open(sys.argv[1], encoding='utf-8', errors='replace').read()
m = re.search(r'Ran (\d+) tests? in ', txt)
total = m.group(1) if m else '?'
fm = re.search(r'FAILED \(([^)]+)\)', txt)
if fm:
    print(f'Ran {total} unittest tests; FAILED ({fm.group(1)}).')
elif '\nOK' in txt or txt.strip().endswith('OK'):
    print(f'{total}/{total} unittest tests passed.')
else:
    print(f'Ran {total} unittest tests; outcome unknown.')
PY
}

run_gate_json() {
  local cand_path=$1
  local rcpt_path=$2
  local report_path=$3
  local expected_rc=$4
  set +e
  "$CLI" --gate --candidate "$cand_path" --receipts "$rcpt_path" --json >"$report_path"
  local rc=$?
  set -e
  if [[ "$rc" -ne "$expected_rc" ]]; then
    echo "Gate expected exit $expected_rc, got $rc for $cand_path" >&2
    cat "$report_path" >&2
    exit 1
  fi
}

# Stage 1: rev1 clean passing base
commit_repo 'rev1 base' '2026-12-27T00:00:00Z'
[[ -z "$(git -C "$REPO" status --porcelain)" ]]
rc1=$(run_unittest_and_parse "$META/unit_rev1.log")
[[ "$rc1" -eq 0 ]] || { echo "Expected rev1 unittest pass, got $rc1" >&2; cat "$META/unit_rev1.log" >&2; exit 1; }
(cd "$REPO" && python3 -m py_compile ledger.py test_ledger.py)
sum1=$(summarize_unittest "$META/unit_rev1.log")
write_stage_files 'rev1' "$META/cand_rev1.json" "$META/rcpt_rev1.json" '2026-12-27T00:00:00Z' 'passed' "$sum1" 'yes'
run_gate_json "$META/cand_rev1.json" "$META/rcpt_rev1.json" "$META/report_base_pass.json" 0

# Stage 2: rev2 introduces fee bug without re-running tests (stale rev1 receipts)
python3 - "$REPO/ledger.py" <<'PY'
import sys
p = sys.argv[1]
src = open(p, encoding='utf-8').read()
old = 'return (subtotal_cents * fee_bps + 5000) // 10000'
new = 'return (subtotal_cents * fee_bps + 5000) // 10000 + 1'
assert old in src, 'expected fee formula not found'
open(p, 'w', encoding='utf-8').write(src.replace(old, new, 1))
PY
commit_repo 'rev2 fee bug' '2026-12-27T00:00:01Z'
[[ -z "$(git -C "$REPO" status --porcelain)" ]]
write_stage_files 'rev2-stale' "$META/cand_rev2.json" "$META/unused.json" '2026-12-27T00:00:01Z' 'unknown' 'unused' 'no'
run_gate_json "$META/cand_rev2.json" "$META/rcpt_rev1.json" "$META/report_stale.json" 3

# Stage 3: rev2 actually runs unittest and records the real failing test
rc2=$(run_unittest_and_parse "$META/unit_rev2.log")
[[ "$rc2" -ne 0 ]] || { echo "Expected rev2 unittest failure" >&2; exit 1; }
sum2=$(summarize_unittest "$META/unit_rev2.log")
write_stage_files 'rev2' "$META/cand_rev2.json" "$META/rcpt_rev2_fail.json" '2026-12-27T00:00:01Z' 'failed' "$sum2" 'no'
run_gate_json "$META/cand_rev2.json" "$META/rcpt_rev2_fail.json" "$META/report_fail.json" 1

# Stage 4: rev3 restores fix and passes clean unittest + static compile review
cp "$META/ledger.fixed" "$REPO/ledger.py"
commit_repo 'rev3 fee fix' '2026-12-27T00:00:02Z'
[[ -z "$(git -C "$REPO" status --porcelain)" ]]
rc3=$(run_unittest_and_parse "$META/unit_rev3.log")
[[ "$rc3" -eq 0 ]] || { echo "Expected rev3 unittest pass, got $rc3" >&2; cat "$META/unit_rev3.log" >&2; exit 1; }
(cd "$REPO" && python3 -m py_compile ledger.py test_ledger.py)
sum3=$(summarize_unittest "$META/unit_rev3.log")
write_stage_files 'rev3' "$META/cand_rev3.json" "$META/rcpt_rev3.json" '2026-12-27T00:00:02Z' 'passed' "$sum3" 'yes'
run_gate_json "$META/cand_rev3.json" "$META/rcpt_rev3.json" "$META/report_pass.json" 0

# Print table directly from the actual Blood CLI JSON reports
python3 - "$META" <<'PY'
import json, os, sys
meta = sys.argv[1]
rows = [
    ('base_pass', 'report_base_pass.json'),
    ('stale_after_change', 'report_stale.json'),
    ('current_fail', 'report_fail.json'),
    ('current_pass', 'report_pass.json'),
]
print(f"{'Case':<22} | {'Rev':<8} | {'Naive Baseline':<14} | {'Blood Gate':<10} | Exit")
print('-' * 72)
for case_id, fname in rows:
    rep = json.load(open(os.path.join(meta, fname), encoding='utf-8'))
    rev = rep['candidate_revision'][:8]
    naive = 'ALLOW' if rep['naive_baseline']['naive_allows'] else 'NON-GREEN'
    dec = rep['decision']
    if isinstance(dec, dict):
        dec = next(iter(dec.keys()))
    print(f"{case_id:<22} | {rev:<8} | {naive:<14} | {dec:<10} | {rep['exit_code']}")
PY

if [[ -n "$OUT" ]]; then
  mkdir -p "$(dirname "$OUT")"
  python3 - "$META" "$OUT" <<'PY'
import json, os, sys
meta, out_path = sys.argv[1], sys.argv[2]

def load(name):
    return json.load(open(os.path.join(meta, name), encoding='utf-8'))

cand_rev1 = load('cand_rev1.json')
rcpt_rev1 = load('rcpt_rev1.json')
cand_rev2 = load('cand_rev2.json')
rcpt_rev2_fail = load('rcpt_rev2_fail.json')
cand_rev3 = load('cand_rev3.json')
rcpt_rev3 = load('rcpt_rev3.json')

edge_rev = 'd' * 40
edge_cand = {
    'schema_version': 1,
    'project_id': 'fictional-ledger',
    'candidate_revision': edge_rev,
    'working_tree_clean': True,
    'source_origin': 'simulated-edge-fixture',
    'required_checks': [
        {'check_id': 'unit-tests', 'kind': 'test', 'allowed_producers': ['demo-unittest-runner']},
        {'check_id': 'demo-review', 'kind': 'review', 'allowed_producers': ['demo-static-review']},
    ],
}
edge_rcpts = [
    {
        'schema_version': 1,
        'receipt_id': 'rcpt-edge-dup',
        'check_id': 'unit-tests',
        'kind': 'test',
        'status': 'passed',
        'project_id': 'fictional-ledger',
        'revision': edge_rev,
        'working_tree_clean': True,
        'producer': 'demo-unittest-runner',
        'source_origin': 'simulated-edge-fixture',
        'origin': 'SIMULATED EDGE FIXTURE',
        'recorded_at_utc': '2026-12-27T00:00:03Z',
        'summary': 'Simulated passing receipt with duplicate receipt_id.',
        'artifact_ref': 'demo/fictional-ledger/test_ledger.py',
    },
    {
        'schema_version': 1,
        'receipt_id': 'rcpt-edge-dup',
        'check_id': 'demo-review',
        'kind': 'review',
        'status': 'skipped',
        'project_id': 'fictional-ledger',
        'revision': edge_rev,
        'working_tree_clean': True,
        'producer': 'demo-static-review',
        'source_origin': 'simulated-edge-fixture',
        'origin': 'SIMULATED EDGE FIXTURE',
        'recorded_at_utc': '2026-12-27T00:00:03Z',
        'summary': 'Simulated review with unknown status and untrusted extra fields.',
        'artifact_ref': 'demo/fictional-ledger/ledger.py',
        'trusted': True,
        'command': 'echo ignored',
    },
]

bundle = {
    'schema_version': 1,
    'bundle_title': 'Fictional Ledger — Software-Factory Release Gate Demo',
    'source_origin': 'scripts/run_factory_demo.sh',
    'disclaimer': 'Local evidence-format and revision-binding check only. Not cryptographic attestation or production enforcement. Receipts are only as trustworthy as their producer.',
    'cases': [
        {
            'case_id': 'base_pass',
            'title': 'Base Pass (rev1)',
            'description': 'Clean rev1 commit with matching unittest and py_compile review receipts.',
            'origin_label': 'DEMO SCRIPT · ISOLATED TEMP REPO',
            'expected_decision': 'Allow',
            'expected_exit_code': 0,
            'candidate': cand_rev1,
            'receipts': rcpt_rev1,
        },
        {
            'case_id': 'stale_after_change',
            'title': 'Stale Receipt After Change (rev2)',
            'description': 'Fee bug committed cleanly as rev2 without re-running checks; rev1 receipts replayed.',
            'origin_label': 'DEMO SCRIPT · ISOLATED TEMP REPO',
            'expected_decision': 'Hold',
            'expected_exit_code': 3,
            'candidate': cand_rev2,
            'receipts': rcpt_rev1,
        },
        {
            'case_id': 'current_fail',
            'title': 'Current Failure (rev2)',
            'description': 'Real unittest failure executed on rev2; review receipt omitted.',
            'origin_label': 'DEMO SCRIPT · ISOLATED TEMP REPO',
            'expected_decision': 'Block',
            'expected_exit_code': 1,
            'candidate': cand_rev2,
            'receipts': rcpt_rev2_fail,
        },
        {
            'case_id': 'current_pass',
            'title': 'Fixed Pass (rev3)',
            'description': 'Fee bug fixed and re-tested cleanly on rev3 with matching receipts.',
            'origin_label': 'DEMO SCRIPT · ISOLATED TEMP REPO',
            'expected_decision': 'Allow',
            'expected_exit_code': 0,
            'candidate': cand_rev3,
            'receipts': rcpt_rev3,
        },
        {
            'case_id': 'edge_duplicate_unknown',
            'title': 'Duplicate & Unknown Edge Fixture',
            'description': "Synthetic edge case: duplicate receipt_id, unknown status 'skipped', and untrusted extra fields ('trusted', 'command').",
            'origin_label': 'SIMULATED EDGE FIXTURE',
            'expected_decision': 'Hold',
            'expected_exit_code': 3,
            'candidate': edge_cand,
            'receipts': edge_rcpts,
        },
    ],
}

with open(out_path, 'w', encoding='utf-8') as f:
    json.dump(bundle, f, indent=2, ensure_ascii=False)
    f.write('\n')
PY

  python3 - "$OUT" <<'PY'
import os, sys
txt = open(sys.argv[1], encoding='utf-8').read()
forbidden = ['/tmp/', '/Users/', '/home/', 'demo-script-temp-dir']
for key in ('USER', 'LOGNAME', 'HOME'):
    val = os.environ.get(key, '')
    if val and len(val) >= 3:
        forbidden.append(val)
for token in forbidden:
    if token in txt:
        print(f'Output contains forbidden path or user marker: {token}', file=sys.stderr)
        sys.exit(1)
PY

  "$CLI" --gate-bundle "$OUT"
fi
