#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PY=${PYTHON:-python3}
CLI=""

while (($#)); do
  case "$1" in
    --cli)
      (($# >= 2)) || { echo "--cli requires a path" >&2; exit 2; }
      CLI=$2
      if [[ "$CLI" != /* ]]; then
        CLI="$PWD/$CLI"
      fi
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--cli PATH]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

# Isolate all Git operations before creating disposable repositories.
while IFS='=' read -r key _; do
  if [[ "$key" == GIT_* ]]; then
    unset "$key"
  fi
done < <(env)
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0

TMP=$(mktemp -d "${TMPDIR:-/tmp}/acl-adapters.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

AD="$ROOT/fixtures/adapters"
A="$ROOT/scripts/acl_receipt.py"
U="$ROOT/scripts/run_unittest_junit.py"
export PYTHONPYCACHEPREFIX="$TMP/pycache"
mkdir -p "$PYTHONPYCACHEPREFIX"

fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok - $*"; }

repo="$TMP/repo"
mkdir -p "$repo"
git -C "$repo" -c init.defaultBranch=main init -q
printf 'tracked\n' > "$repo/tracked.txt"
git -C "$repo" add tracked.txt
GIT_AUTHOR_NAME='Fixture Bot' GIT_AUTHOR_EMAIL='fixture@example.invalid' \
  GIT_COMMITTER_NAME='Fixture Bot' GIT_COMMITTER_EMAIL='fixture@example.invalid' \
  git -C "$repo" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm 'init'
sha=$(git -C "$repo" rev-parse HEAD)

# 1. candidate clean, dirty, showUntrackedFiles=no, index preservation, and policy validation
"$PY" "$A" candidate --repo "$repo" --policy "$AD/policy.json" --out "$TMP/c_clean.json"
"$PY" - "$TMP/c_clean.json" "$sha" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (set(d) == {'schema_version', 'project_id', 'candidate_revision', 'working_tree_clean', 'source_origin', 'required_checks'}): raise SystemExit("set(d) == {'schema_version', 'project_id', 'candidate_revision', 'working_tree_clean', 'source_origin', 'required_checks'}")
if not (d['candidate_revision'] == sys.argv[2] and d['working_tree_clean'] is True): raise SystemExit("d['candidate_revision'] == sys.argv[2] and d['working_tree_clean'] is True")
PY
ok candidate-clean

# M2: changing tracked file mtime must not rewrite .git/index
idx_before=$("$PY" - "$repo/.git/index" <<'PY'
import hashlib, sys
print(hashlib.sha256(open(sys.argv[1], 'rb').read()).hexdigest())
PY
)
touch -t 202001010000 "$repo/tracked.txt"
"$PY" "$A" candidate --repo "$repo" --policy "$AD/policy.json" --out "$TMP/c_mtime.json"
idx_after=$("$PY" - "$repo/.git/index" <<'PY'
import hashlib, sys
print(hashlib.sha256(open(sys.argv[1], 'rb').read()).hexdigest())
PY
)
[[ "$idx_before" == "$idx_after" ]] || fail 'candidate modified .git/index'
ok index-preserved

# H3: status.showUntrackedFiles=no must not conceal untracked files
git -C "$repo" config status.showUntrackedFiles no
printf 'dirty\n' > "$repo/dirty.txt"
"$PY" "$A" candidate --repo "$repo" --policy "$AD/policy.json" --out "$TMP/c_dirty.json"
"$PY" - "$TMP/c_dirty.json" <<'PY'
import json, sys
if not (json.load(open(sys.argv[1], encoding='utf-8'))['working_tree_clean'] is False): raise SystemExit("json.load(open(sys.argv[1], encoding='utf-8'))['working_tree_clean'] is False")
PY
rm -f "$repo/dirty.txt"
git -C "$repo" config --unset status.showUntrackedFiles
ok candidate-dirty

printf '{"project_id":"p","source_origin":"s","extra":1,"required_checks":[{"check_id":"a","kind":"test","allowed_producers":[]}]}\n' > "$TMP/bad_extra_pol.json"
printf '{"project_id":"p","source_origin":"s","required_checks":[{"check_id":"a","kind":"test","allowed_producers":[]},{"check_id":"a","kind":"review","allowed_producers":[]}]}\n' > "$TMP/bad_dup_pol.json"
printf '{"project_id":"p","source_origin":"s","required_checks":[{"check_id":"a","kind":"test","allowed_producers":[]}],"required_checks":[{"check_id":"b","kind":"review","allowed_producers":[]}]}\n' > "$TMP/bad_dup_key_pol.json"
printf '{"project_id":"p","source_origin":"s","required_checks":[{"check_id":"a","kind":["test"],"allowed_producers":[]}]}\n' > "$TMP/bad_kind_type_pol.json"
for bad in "$TMP/bad_extra_pol.json" "$TMP/bad_dup_pol.json" "$TMP/bad_dup_key_pol.json" "$TMP/bad_kind_type_pol.json"; do
  set +e; "$PY" "$A" candidate --repo "$repo" --policy "$bad" --out "$TMP/bad_out.json" 2>"$TMP/err.log"; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for invalid policy $bad, got $rc"
  if grep -Fq 'Traceback' "$TMP/err.log"; then fail "uncaught traceback for $bad"; fi
done
ok policy-validation

# 2. from-junit mapping (unbound import), nested suites, parent-level errors, inconsistent counts, artifact-ref, DTD rejection
base=(--project-id fictional-service --check-id unit-tests --producer junit --source-origin local-ci-demo)
set +e; "$PY" "$A" from-junit --repo "$repo" "${base[@]}" --junit "$AD/junit_pass.xml" --out "$TMP/bad_repo_flag.json" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 when --repo is passed to from-junit, got $rc"

for fixture in junit_pass junit_fail junit_empty junit_skipped; do
  "$PY" "$A" from-junit "${base[@]}" --junit "$AD/$fixture.xml" --out "$TMP/$fixture.json"
done
"$PY" - "$TMP" <<'PY'
import json, sys
d = sys.argv[1]
docs = [json.load(open(f'{d}/{n}.json', encoding='utf-8')) for n in ('junit_pass', 'junit_fail', 'junit_empty', 'junit_skipped')]
statuses = [doc['status'] for doc in docs]
if not (statuses == ['unknown', 'failed', 'unknown', 'unknown']): raise SystemExit(str(statuses))
for doc in docs:
    if not (doc['revision'] == 'unbound-imported-junit'): raise SystemExit(str(doc))
    if not (doc['working_tree_clean'] is False): raise SystemExit(str(doc))
    if not (doc['origin'] == 'unbound-imported-junit'): raise SystemExit(str(doc))
    if not (doc['summary'].startswith('Unbound JUnit import (revision not captured at execution): ')): raise SystemExit(str(doc))
PY

"$PY" "$A" from-junit "${base[@]}" --junit "$AD/junit_skipped.xml" --allow-skipped --out "$TMP/allow_skip.json"
"$PY" - "$TMP/allow_skip.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding='utf-8'))
if not (doc['status'] == 'unknown'): raise SystemExit(str(doc))
if not (doc['revision'] == 'unbound-imported-junit'): raise SystemExit(str(doc))
if not (doc['working_tree_clean'] is False): raise SystemExit(str(doc))
if not (doc['origin'] == 'unbound-imported-junit'): raise SystemExit(str(doc))
PY

# LOW 1: from-junit must reject --origin override
set +e; "$PY" "$A" from-junit "${base[@]}" --origin execution-bound-local-runner --junit "$AD/junit_pass.xml" --out "$TMP/bad_origin.json" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for from-junit --origin override, got $rc"

# H1: nested failing testsuite inside outer testsuite & parent-level error above passing leaf suite
printf '<testsuite tests="1"><testsuite tests="1" failures="1"><testcase><failure>broken</failure></testcase></testsuite></testsuite>\n' > "$TMP/nested_fail.xml"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/nested_fail.xml" --out "$TMP/nested_fail.json"
"$PY" - "$TMP/nested_fail.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['status'] == 'failed' and '1 failures' in d['summary']): raise SystemExit(str(d))
PY

printf '<testsuite tests="1"><error message="setup boom"/><testsuite tests="1"><testcase name="ok"/></testsuite></testsuite>\n' > "$TMP/parent_err.xml"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/parent_err.xml" --out "$TMP/parent_err.json"
"$PY" - "$TMP/parent_err.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['status'] == 'failed' and '1 errors' in d['summary']): raise SystemExit(str(d))
PY

# H1: negative & inconsistent aggregate counts rejected + nested testsuites wrapper
printf '<testsuites tests="1"><testsuites><testsuite tests="1" failures="1"/></testsuites></testsuites>\n' > "$TMP/nested_ts_fail.xml"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/nested_ts_fail.xml" --out "$TMP/nested_ts_fail.json"
"$PY" - "$TMP/nested_ts_fail.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['status'] == 'failed' and '1 failures' in d['summary']): raise SystemExit(str(d))
PY

printf '<testsuite tests="-1"/>\n' > "$TMP/neg_tests.xml"
printf '<testsuite tests="1" failures="-1"/>\n' > "$TMP/neg_fail.xml"
printf '<testsuite tests="1" skipped="2"/>\n' > "$TMP/over_skip.xml"
printf '<testsuites tests="2"><testsuite tests="1" skipped="1"><testcase><skipped/></testcase></testsuite></testsuites>\n' > "$TMP/mismatch_agg.xml"
printf '<testsuites tests="2"/>\n' > "$TMP/empty_agg.xml"
for badxml in "$TMP/neg_tests.xml" "$TMP/neg_fail.xml" "$TMP/over_skip.xml" "$TMP/mismatch_agg.xml" "$TMP/empty_agg.xml"; do
  set +e; "$PY" "$A" from-junit "${base[@]}" --allow-skipped --junit "$badxml" --out "$TMP/bad_xml.json" 2>/dev/null; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for invalid JUnit counts in $badxml, got $rc"
done

# H4: quoted credential crossing char 160 must be scrubbed BEFORE truncation, and headline stays <= 160 chars
long_pad=$(printf 'x%.0s' $(seq 1 150))
printf '<testsuite tests="1" failures="1"><testcase name="t1"><failure message="%s password=&quot;FAKE_LONG_SECRET_CROSSING_LIMIT&quot;">body</failure></testcase></testsuite>\n' "$long_pad" > "$TMP/long_secret.xml"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/long_secret.xml" --out "$TMP/long_secret.json"
printf '<testsuite tests="1" errors="1"><testcase name="t1"><error message="%s password=&quot;FAKE_LONG_SECRET_CROSSING_LIMIT&quot;">body</error></testcase></testsuite>\n' "$long_pad" > "$TMP/long_secret_err.xml"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/long_secret_err.xml" --out "$TMP/long_secret_err.json"
"$PY" - "$TMP/long_secret.json" "$TMP/long_secret_err.json" <<'PY'
import json, sys
for path, prefix in (
    (sys.argv[1], 'Unbound JUnit import (revision not captured at execution): JUnit: 1 tests, 1 failures, 0 errors, 0 skipped. '),
    (sys.argv[2], 'Unbound JUnit import (revision not captured at execution): JUnit: 1 tests, 0 failures, 1 errors, 0 skipped. '),
):
    summary = json.load(open(path, encoding='utf-8'))['summary']
    if not ('FAKE_LONG_SECRET' not in summary): raise SystemExit(str(summary))
    if not (summary.startswith(prefix)): raise SystemExit(str(summary))
    headline = summary[len(prefix):].split(' (redacted ', 1)[0]
    if not ('[REDACTED]' in headline): raise SystemExit(str(headline))
    if not (len(headline) <= 160): raise SystemExit(str((len(headline), headline)))
    if not (headline.endswith('[REDACTED]...')): raise SystemExit(str(headline))
PY
# Adjacent redacted tokens spanning index 147..160 must also stay <= 160 without slicing [REDACTED]
adj_pad=$(printf 'x%.0s' $(seq 1 142))
printf '<testsuite tests="1" failures="1"><testcase name="t1"><failure message="%s token=FAKE_ADJ_1 token=FAKE_ADJ_2">body</failure></testcase></testsuite>\n' "$adj_pad" > "$TMP/adj_secret.xml"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/adj_secret.xml" --out "$TMP/adj_secret.json"
"$PY" - "$TMP/adj_secret.json" <<'PY'
import json, sys
prefix = 'Unbound JUnit import (revision not captured at execution): JUnit: 1 tests, 1 failures, 0 errors, 0 skipped. '
summary = json.load(open(sys.argv[1], encoding='utf-8'))['summary']
headline = summary[len(prefix):].split(' (redacted ', 1)[0]
if not ('FAKE_ADJ_' not in headline and '[REDACTED]' in headline): raise SystemExit(str(headline))
if not (len(headline) <= 160): raise SystemExit(str((len(headline), headline)))
if not ('[REDACT[REDACTED]' not in headline): raise SystemExit(str(headline))
if not (headline.endswith('[REDACTED]...')): raise SystemExit(str(headline))
PY

# Adjacent bracketed sensitive fields in JUnit failure & error messages
printf '<testsuite tests="1" failures="1"><testcase name="t1"><failure message="[password=FAKE][prompt: &quot;FAKE PRIVATE&quot;]">body</failure></testcase></testsuite>\n' > "$TMP/adj_fields_fail.xml"
printf '<testsuite tests="1" errors="1"><testcase name="t1"><error message="[password=FAKE][prompt: &quot;FAKE PRIVATE&quot;]">body</error></testcase></testsuite>\n' > "$TMP/adj_fields_err.xml"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/adj_fields_fail.xml" --out "$TMP/adj_fields_fail.json"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/adj_fields_err.xml" --out "$TMP/adj_fields_err.json"
for p in "$TMP/adj_fields_fail.json" "$TMP/adj_fields_err.json"; do
  for s in 'FAKE' 'PRIVATE'; do
    if grep -Fq "$s" "$p"; then fail "privacy leak in adjacent JUnit fields ($p): $s"; fi
  done
done

# Embedded sensitive patterns inside unquoted credential values in JUnit failure & error messages
printf '<testsuite tests="1" failures="1"><testcase name="t1"><failure message="password=FAKEghp_1234567890123456-PRIVATE_SUFFIX">body</failure></testcase></testsuite>\n' > "$TMP/emb_cred_fail.xml"
printf '<testsuite tests="1" errors="1"><testcase name="t1"><error message="password=FAKEghp_1234567890123456-PRIVATE_SUFFIX">body</error></testcase></testsuite>\n' > "$TMP/emb_cred_err.xml"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/emb_cred_fail.xml" --out "$TMP/emb_cred_fail.json"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/emb_cred_err.xml" --out "$TMP/emb_cred_err.json"
for p in "$TMP/emb_cred_fail.json" "$TMP/emb_cred_err.json"; do
  for s in 'FAKE' 'ghp_' 'PRIVATE_SUFFIX'; do
    if grep -Fq "$s" "$p"; then fail "privacy leak in embedded JUnit credential ($p): $s"; fi
  done
done

# Colon-separated & spaced adjacent sensitive fields in JUnit failure & error messages
"$PY" - "$TMP" <<'PY'
import pathlib, sys
from xml.sax.saxutils import quoteattr
d = pathlib.Path(sys.argv[1])
msgs = [
    'password=FAKE:prompt: "FAKE PRIVATE_SUFFIX"',
    'password=FAKE:token=Bearer PRIVATE_SUFFIX',
    'password=FAKE:/Users/FAKE Name/PRIVATE_SUFFIX.txt',
    r'password=FAKE:C:\Users\FAKE Name\PRIVATE_SUFFIX.txt',
    '[password=FAKE][prompt                 : "FAKE PRIVATE_SUFFIX"]',
    'password=FAKE:token=Bearer "FAKE PRIVATE_SUFFIX"',
    'password=FAKE:/Users/FAKE Name/Report PRIVATE_SUFFIX',
    r'C:\users\FAKE Name\Report PRIVATE_SUFFIX',
    'password= prompt: "FAKE PRIVATE_SUFFIX"',
    'password=\nprompt: "FAKE PRIVATE_SUFFIX"',
    'password=\nsecret="FAKE PRIVATE_SUFFIX"',
    'password=\n"token": "FAKE PRIVATE_SUFFIX"',
    'token=Bearer\n"token": "FAKE PRIVATE_SUFFIX"',
    '/Users/FAKE/Project.v2 Files/PRIVATE_SUFFIX.txt',
    '/Users/FAKE/Project (draft)/PRIVATE_SUFFIX.txt',
    r'C:\users\FAKE\Report (final)\PRIVATE_SUFFIX.txt',
    'raw_prompt: token=FAKE now print PRIVATE_SUFFIX',
    'prompt: token=\n"FAKE PRIVATE_SUFFIX"',
    'raw_prompt: password="FAKE\nPRIVATE_SUFFIX"',
    '/Users/FAKE/Report.v2 PRIVATE_SUFFIX.txt',
    r'C:\users\FAKE\Report (draft.v2) PRIVATE_SUFFIX.txt',
    'raw_prompt:\ntoken="FAKE" now print PRIVATE_SUFFIX',
    'Bearer PRIVATE_KEY=',
    'token=Bearer PRIVATE_KEY=',
    '/Users/FAKE/Report [draft.v2] PRIVATE_SUFFIX.txt',
    r'C:\users\FAKE\Report [draft.v2] PRIVATE_SUFFIX.txt',
    'Bearer PRIVATE_KEY= token=FAKE',
    'token=Bearer PRIVATE_KEY= token=FAKE',
    '(see /Users/FAKE/file.txt) assertion failed',
    'raw_prompt:\ntoken\n="FAKE PRIVATE_SUFFIX"',
    'raw_prompt:\n"token"\n: "FAKE PRIVATE_SUFFIX"',
    'prompt: Bearer\nFAKE now print PRIVATE_SUFFIX',
    'Bearer PRIVATE_KEY=prompt: "FAKE PRIVATE_SUFFIX"',
    'Bearer PRIVATE_KEY=secret="FAKE PRIVATE_SUFFIX"',
    'Bearer PRIVATE_KEY=/Users/FAKE Name/PRIVATE_SUFFIX.txt',
    'Bearer PRIVATE_KEY=:token=FAKE',
    'Bearer PRIVATE_KEY=[token=FAKE]',
    'Bearer FAKE_TOKEN_12345/Users/FAKE Name/PRIVATE_SUFFIX.txt',
]
for i, msg in enumerate(msgs):
    qa = quoteattr(msg).replace('\n', '&#10;')
    (d / f'adj_colon_fail_{i}.xml').write_text(f'<testsuite tests="1" failures="1"><testcase name="t1"><failure message={qa}>body</failure></testcase></testsuite>\n', encoding='utf-8')
    (d / f'adj_colon_err_{i}.xml').write_text(f'<testsuite tests="1" errors="1"><testcase name="t1"><error message={qa}>body</error></testcase></testsuite>\n', encoding='utf-8')
PY
for i in $(seq 0 37); do
  "$PY" "$A" from-junit "${base[@]}" --artifact-ref clean.xml --junit "$TMP/adj_colon_fail_$i.xml" --out "$TMP/adj_colon_fail_$i.json"
  "$PY" "$A" from-junit "${base[@]}" --artifact-ref clean.xml --junit "$TMP/adj_colon_err_$i.xml" --out "$TMP/adj_colon_err_$i.json"
  for p in "$TMP/adj_colon_fail_$i.json" "$TMP/adj_colon_err_$i.json"; do
    for s in 'FAKE' 'Name' 'Report' 'Project' 'Files' 'draft' 'final' 'PRIVATE_SUFFIX' 'PRIVATE_KEY'; do
      if grep -Fq "$s" "$p"; then fail "privacy leak in adjacent JUnit ($p): $s"; fi
    done
  done
done
# LOW: JUnit must not double-count already-scrubbed [REDACTED] markers preceded by an empty assignment
grep -Fq 'redacted 1 sensitive' "$TMP/adj_colon_fail_10.json" || fail 'double-counted redactions in JUnit failure'
grep -Fq 'redacted 1 sensitive' "$TMP/adj_colon_err_10.json" || fail 'double-counted redactions in JUnit error'
grep -Fq 'redacted 1 sensitive' "$TMP/adj_colon_fail_22.json" || fail 'missed Bearer PRIVATE_KEY= in JUnit failure'
grep -Fq 'redacted 1 sensitive' "$TMP/adj_colon_err_22.json" || fail 'missed Bearer PRIVATE_KEY= in JUnit error'
grep -Fq 'redacted 1 sensitive' "$TMP/adj_colon_fail_23.json" || fail 'missed token=Bearer PRIVATE_KEY= in JUnit failure'
grep -Fq 'redacted 1 sensitive' "$TMP/adj_colon_err_23.json" || fail 'missed token=Bearer PRIVATE_KEY= in JUnit error'
grep -Fq 'redacted 2 sensitive' "$TMP/adj_colon_fail_26.json" || fail 'unexpected redaction count for Bearer PRIVATE_KEY= token=FAKE in JUnit failure'
grep -Fq 'redacted 2 sensitive' "$TMP/adj_colon_err_26.json" || fail 'unexpected redaction count for Bearer PRIVATE_KEY= token=FAKE in JUnit error'
grep -Fq 'redacted 2 sensitive' "$TMP/adj_colon_fail_27.json" || fail 'unexpected redaction count for token=Bearer PRIVATE_KEY= token=FAKE in JUnit failure'
grep -Fq 'redacted 2 sensitive' "$TMP/adj_colon_err_27.json" || fail 'unexpected redaction count for token=Bearer PRIVATE_KEY= token=FAKE in JUnit error'
grep -Fq '(see [REDACTED]) assertion failed' "$TMP/adj_colon_fail_28.json" || fail 'lost outer diagnostic text in JUnit failure'
grep -Fq '(see [REDACTED]) assertion failed' "$TMP/adj_colon_err_28.json" || fail 'lost outer diagnostic text in JUnit error'
grep -Fq 'redacted 1 sensitive' "$TMP/adj_colon_fail_28.json" || fail 'unexpected redaction count for parenthesized path in JUnit failure'
grep -Fq 'redacted 1 sensitive' "$TMP/adj_colon_err_28.json" || fail 'unexpected redaction count for parenthesized path in JUnit error'
for i in 32 33 34 35 36 37; do
  grep -Fq 'redacted 2 sensitive' "$TMP/adj_colon_fail_$i.json" || fail "unexpected redaction count for touching Bearer case $i in JUnit failure"
  grep -Fq 'redacted 2 sensitive' "$TMP/adj_colon_err_$i.json" || fail "unexpected redaction count for touching Bearer case $i in JUnit error"
done

# H4: raw multi-line .text failure bodies are NOT copied into receipt summary
printf '<testsuite><testcase name="t1"><failure message="short boom">RAW_MULTILINE_BODY_SENTINEL\nline2</failure></testcase></testsuite>\n' > "$TMP/child_fail.xml"
"$PY" "$A" from-junit "${base[@]}" --junit "$TMP/child_fail.xml" --artifact-ref 'custom/path/junit.xml' --out "$TMP/child_fail.json"
"$PY" - "$TMP/child_fail.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['status'] == 'failed' and d['artifact_ref'] == 'custom/path/junit.xml'): raise SystemExit(str(d))
if not ('RAW_MULTILINE_BODY_SENTINEL' not in d['summary']): raise SystemExit(str(d))
if not ('short boom' in d['summary']): raise SystemExit(str(d))
PY
ok junit-mapping

printf '<!DOCTYPE x [<!ENTITY e SYSTEM "file:///etc/passwd">]><testsuite/>\n' > "$TMP/dtd.xml"
set +e; "$PY" "$A" from-junit "${base[@]}" --junit "$TMP/dtd.xml" --out "$TMP/dtd_out.json" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for DTD XML, got $rc"
ok junit-dtd-rejected

# 3. H4 privacy scrubbing & identity rejection
"$PY" "$A" from-junit "${base[@]}" --junit "$AD/junit_fail.xml" --artifact-ref '/Users/example-dev/junit.xml' --out "$TMP/privacy_junit.json"
for s in 'ghp_FAKE00000000000000000000000000000000' 'alice@example.invalid' '/Users/example-dev/secret-repo/app.py' '/Users/example-dev/junit.xml'; do
  if grep -Fq "$s" "$TMP/privacy_junit.json"; then fail "privacy leak in junit receipt: $s"; fi
done
grep -Fq '[REDACTED]' "$TMP/privacy_junit.json" || fail 'missing [REDACTED] marker in junit receipt'
grep -Fq 'redacted 4 sensitive' "$TMP/privacy_junit.json" || fail 'unexpected redaction count in junit receipt'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'review password="FAKE multi word" prompt: FAKE RAW PROMPT' \
  --artifact-ref 'C:\Users\Fake Person\notes.txt' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_a.json"
for s in 'FAKE multi word' 'FAKE RAW PROMPT' 'Fake Person' 'notes.txt'; do
  if grep -Fq "$s" "$TMP/privacy_review_a.json"; then fail "privacy leak in review A: $s"; fi
done
grep -Fq 'redacted 3 sensitive' "$TMP/privacy_review_a.json" || fail 'unexpected redaction count in review A'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'path C:\users\Fake\secret.txt and sk-FAKE00000000000000000000 alice@example.invalid' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_b.json"
for s in 'secret.txt' 'sk-FAKE00000000000000000000' 'alice@example.invalid'; do
  if grep -Fq "$s" "$TMP/privacy_review_b.json"; then fail "privacy leak in review B: $s"; fi
done
grep -Fq 'redacted 3 sensitive' "$TMP/privacy_review_b.json" || fail 'unexpected redaction count in review B'

# Email or JSON credential supplied as producer must be rejected with exit 2
set +e; "$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer 'alice@example.invalid' \
  --source-origin local-ci-demo --status passed --summary 'Clean.' --revision "$sha" --clean true --out "$TMP/bad_prod.json" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for email producer, got $rc"
set +e; "$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer '{"password":"FAKE multi word"}' \
  --source-origin local-ci-demo --status passed --summary 'Clean.' --revision "$sha" --clean true --out "$TMP/bad_prod2.json" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for JSON password producer, got $rc"

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'hdr token=Bearer FAKEVALUE12345678 body {"password":"FAKE multi word"}' \
  --artifact-ref '/Users/Fake Person/Notes File.xml' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_c.json"
for s in 'FAKEVALUE12345678' 'FAKE multi word' 'Fake Person' 'Notes File.xml'; do
  if grep -Fq "$s" "$TMP/privacy_review_c.json"; then fail "privacy leak in review C: $s"; fi
done
grep -Fq 'redacted 3 sensitive' "$TMP/privacy_review_c.json" || fail 'unexpected redaction count in review C'

# H4 regressions: unquoted values with ]/}, producer starting with ], and escaped quotes in prompt/credential
"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'val password=FAKE]PRIVATE_SUFFIX prompt: "FAKE \"escaped\" trailing secret" cred password="FAKE \"inner\" secret2"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_d.json"
for s in 'PRIVATE_SUFFIX' 'trailing secret' 'secret2' 'FAKE'; do
  if grep -Fq "$s" "$TMP/privacy_review_d.json"; then fail "privacy leak in review D: $s"; fi
done
grep -Fq 'redacted 3 sensitive' "$TMP/privacy_review_d.json" || fail 'unexpected redaction count in review D'
set +e; "$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer 'password=]FAKE_PRIVATE' \
  --source-origin local-ci-demo --status passed --summary 'Clean.' --revision "$sha" --clean true --out "$TMP/bad_prod3.json" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for bracket credential producer, got $rc"

# H4 regressions: adjacent bracketed sensitive fields & unterminated escaped-quote credentials
"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary '[password=FAKE][prompt: "FAKE PRIVATE"]' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_e1.json"
for s in 'FAKE' 'PRIVATE'; do
  if grep -Fq "$s" "$TMP/privacy_review_e1.json"; then fail "privacy leak in review E1: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_e1.json" || fail 'unexpected redaction count in review E1'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary '[password=FAKE][token=Bearer FAKE_TOKEN]' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_e2.json"
for s in 'FAKE' 'FAKE_TOKEN'; do
  if grep -Fq "$s" "$TMP/privacy_review_e2.json"; then fail "privacy leak in review E2: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_e2.json" || fail 'unexpected redaction count in review E2'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'password="FAKE \"inner\" ending' \
  --artifact-ref "password='FAKE \\'inner\\' ending" \
  --revision "$sha" --clean true --out "$TMP/privacy_review_e3.json"
for s in 'FAKE' 'inner' 'ending'; do
  if grep -Fq "$s" "$TMP/privacy_review_e3.json"; then fail "privacy leak in review E3: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_e3.json" || fail 'unexpected redaction count in review E3'

set +e; "$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer 'password="FAKE \"inner\" ending' \
  --source-origin local-ci-demo --status passed --summary 'Clean.' --revision "$sha" --clean true --out "$TMP/bad_prod4.json" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for unterminated double-quoted producer, got $rc"
set +e; "$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer "password='FAKE \\'inner\\' ending" \
  --source-origin local-ci-demo --status passed --summary 'Clean.' --revision "$sha" --clean true --out "$TMP/bad_prod5.json" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for unterminated single-quoted producer, got $rc"

# H4 regressions: embedded sensitive patterns inside unquoted creds, multiline quotes & linear-time scaling
"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'password=alice@example.invalid!PRIVATE_SUFFIX' \
  --artifact-ref 'password=FAKEghp_1234567890123456-PRIVATE_SUFFIX' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_f1.json"
for s in 'alice@example.invalid' 'FAKE' 'ghp_' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_f1.json"; then fail "privacy leak in review F1: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_f1.json" || fail 'unexpected redaction count in review F1'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'password="FAKE\nPRIVATE_SUFFIX"' \
  --artifact-ref $'prompt: "FAKE\nPRIVATE_SUFFIX"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_f2.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_f2.json"; then fail "privacy leak in review F2: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_f2.json" || fail 'unexpected redaction count in review F2'

# H4 regressions: newline delimiters, colon/spaced adjacent fields & general linear-time scaling
"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'password=\n"FAKE PRIVATE_SUFFIX"' \
  --artifact-ref $'prompt:\n\'FAKE PRIVATE_SUFFIX\'' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_g1.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_g1.json"; then fail "privacy leak in review G1: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_g1.json" || fail 'unexpected redaction count in review G1'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'token=Bearer\nPRIVATE_SUFFIX' \
  --artifact-ref 'password=FAKE:prompt: "FAKE PRIVATE_SUFFIX"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_g2.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_g2.json"; then fail "privacy leak in review G2: $s"; fi
done
grep -Fq 'redacted 3 sensitive' "$TMP/privacy_review_g2.json" || fail 'unexpected redaction count in review G2'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'password=FAKE:token=Bearer PRIVATE_SUFFIX' \
  --artifact-ref '[password=FAKE][prompt                 : "FAKE PRIVATE_SUFFIX"]' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_g3.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_g3.json"; then fail "privacy leak in review G3: $s"; fi
done
grep -Fq 'redacted 4 sensitive' "$TMP/privacy_review_g3.json" || fail 'unexpected redaction count in review G3'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'password=FAKE:/Users/FAKE Name/PRIVATE_SUFFIX.txt' \
  --artifact-ref 'password=FAKE:C:\Users\FAKE Name\PRIVATE_SUFFIX.txt' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_g4.json"
for s in 'FAKE' 'Name' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_g4.json"; then fail "privacy leak in review G4: $s"; fi
done
grep -Fq 'redacted 4 sensitive' "$TMP/privacy_review_g4.json" || fail 'unexpected redaction count in review G4'

# H4 regressions: empty creds before next field, quoted Bearer & extensionless spaced paths
"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'password=\nprompt: "FAKE PRIVATE_SUFFIX"' \
  --artifact-ref $'password=\nsecret="FAKE PRIVATE_SUFFIX"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_h1.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_h1.json"; then fail "privacy leak in review H1: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_h1.json" || fail 'unexpected redaction count in review H1'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'password=\n"token": "FAKE PRIVATE_SUFFIX"' \
  --artifact-ref 'password=FAKE:token=Bearer "FAKE PRIVATE_SUFFIX"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_h2.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_h2.json"; then fail "privacy leak in review H2: $s"; fi
done
grep -Fq 'redacted 3 sensitive' "$TMP/privacy_review_h2.json" || fail 'unexpected redaction count in review H2'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'password=FAKE:/Users/FAKE Name/Report PRIVATE_SUFFIX' \
  --artifact-ref 'C:\users\FAKE Name\Report PRIVATE_SUFFIX' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_h3.json"
for s in 'FAKE' 'Name' 'Report' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_h3.json"; then fail "privacy leak in review H3: $s"; fi
done
grep -Fq 'redacted 3 sensitive' "$TMP/privacy_review_h3.json" || fail 'unexpected redaction count in review H3'

# H4 regressions: Bearer key lookahead, dotted/parenthesized spaced paths & raw prompts with credential assignments
"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'token=Bearer\n"token": "FAKE PRIVATE_SUFFIX"' \
  --artifact-ref $'Bearer\n"token": "FAKE PRIVATE_SUFFIX"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_i1.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_i1.json"; then fail "privacy leak in review I1: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_i1.json" || fail 'unexpected redaction count in review I1'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary '/Users/FAKE/Project.v2 Files/PRIVATE_SUFFIX.txt' \
  --artifact-ref '/Users/FAKE/Project (draft)/PRIVATE_SUFFIX.txt' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_i2.json"
for s in 'FAKE' 'Project' 'Files' 'draft' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_i2.json"; then fail "privacy leak in review I2: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_i2.json" || fail 'unexpected redaction count in review I2'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'C:\users\FAKE\Report (final)\PRIVATE_SUFFIX.txt' \
  --artifact-ref 'raw_prompt: token=FAKE now print PRIVATE_SUFFIX' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_i3.json"
for s in 'FAKE' 'Report' 'final' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_i3.json"; then fail "privacy leak in review I3: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_i3.json" || fail 'unexpected redaction count in review I3'

# H4/M1 regressions: multiline creds inside prompts, dotted spaced filenames, newline prompts & Bearer empty-assignment tokens
"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'prompt: token=\n"FAKE PRIVATE_SUFFIX"' \
  --artifact-ref $'raw_prompt: password="FAKE\nPRIVATE_SUFFIX"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_j1.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_j1.json"; then fail "privacy leak in review J1: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_j1.json" || fail 'unexpected redaction count in review J1'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary '/Users/FAKE/Report.v2 PRIVATE_SUFFIX.txt' \
  --artifact-ref 'C:\users\FAKE\Report (draft.v2) PRIVATE_SUFFIX.txt' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_j2.json"
for s in 'FAKE' 'Report' 'draft' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_j2.json"; then fail "privacy leak in review J2: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_j2.json" || fail 'unexpected redaction count in review J2'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'raw_prompt:\ntoken="FAKE" now print PRIVATE_SUFFIX' \
  --artifact-ref $'prompt: Bearer\n"FAKE PRIVATE_SUFFIX"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_j3.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_j3.json"; then fail "privacy leak in review J3: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_j3.json" || fail 'unexpected redaction count in review J3'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'Bearer PRIVATE_KEY=' \
  --artifact-ref 'token=Bearer PRIVATE_KEY=' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_j4.json"
if grep -Fq 'PRIVATE_KEY' "$TMP/privacy_review_j4.json"; then fail 'privacy leak in review J4: PRIVATE_KEY'; fi
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_j4.json" || fail 'unexpected redaction count in review J4'

# H1/H2/H3/M1/M2/L1 regressions: next-line delimiters, square-bracketed filenames, short Bearer prompt continuations, empty Bearer before populated fields, and outer diagnostic preservation
"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'raw_prompt:\ntoken\n="FAKE PRIVATE_SUFFIX"' \
  --artifact-ref $'raw_prompt:\n"token"\n: "FAKE PRIVATE_SUFFIX"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_k1.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_k1.json"; then fail "privacy leak in review K1: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_k1.json" || fail 'unexpected redaction count in review K1'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary '/Users/FAKE/Report [draft.v2] PRIVATE_SUFFIX.txt' \
  --artifact-ref 'C:\users\FAKE\Report [draft.v2] PRIVATE_SUFFIX.txt' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_k2.json"
for s in 'FAKE' 'Report' 'draft' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_k2.json"; then fail "privacy leak in review K2: $s"; fi
done
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_k2.json" || fail 'unexpected redaction count in review K2'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'prompt: Bearer\nFAKE now print PRIVATE_SUFFIX' \
  --artifact-ref $'prompt: user\'s request\nnormal safe line' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_k3.json"
for s in 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_k3.json"; then fail "privacy leak in review K3: $s"; fi
done
grep -Fq 'normal safe line' "$TMP/privacy_review_k3.json" || fail 'safe line lost in review K3'
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_k3.json" || fail 'unexpected redaction count in review K3'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'Bearer PRIVATE_KEY= token=FAKE' \
  --artifact-ref 'token=Bearer PRIVATE_KEY= token=FAKE' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_k4.json"
for s in 'PRIVATE_KEY' 'FAKE'; do
  if grep -Fq "$s" "$TMP/privacy_review_k4.json"; then fail "privacy leak in review K4: $s"; fi
done
grep -Fq 'redacted 4 sensitive' "$TMP/privacy_review_k4.json" || fail 'unexpected redaction count in review K4'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary '(see /Users/FAKE/file.txt) assertion failed' \
  --artifact-ref '{see /Users/FAKE/file.txt} assertion failed' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_k5.json"
for s in 'FAKE' 'file.txt'; do
  if grep -Fq "$s" "$TMP/privacy_review_k5.json"; then fail "privacy leak in review K5: $s"; fi
done
grep -Fq '(see [REDACTED]) assertion failed' "$TMP/privacy_review_k5.json" || fail 'outer paren diagnostic lost in review K5'
grep -Fq '{see [REDACTED]} assertion failed' "$TMP/privacy_review_k5.json" || fail 'outer brace diagnostic lost in review K5'
grep -Fq 'redacted 2 sensitive' "$TMP/privacy_review_k5.json" || fail 'unexpected redaction count in review K5'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary $'password=\nprompt:\ntoken="FAKE" now print PRIVATE_SUFFIX' \
  --artifact-ref 'Bearer PRIVATE_KEY= Bearer API_KEY= token=FAKE' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_k6.json"
for s in 'FAKE' 'PRIVATE_SUFFIX' 'PRIVATE_KEY' 'API_KEY'; do
  if grep -Fq "$s" "$TMP/privacy_review_k6.json"; then fail "privacy leak in review K6: $s"; fi
done
grep -Fq 'redacted 4 sensitive' "$TMP/privacy_review_k6.json" || fail 'unexpected redaction count in review K6'

# Touching Bearer PRIVATE_KEY= and Bearer <token>/path boundary regressions
"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'Bearer PRIVATE_KEY=prompt: "FAKE PRIVATE_SUFFIX"' \
  --artifact-ref 'Bearer PRIVATE_KEY=secret="FAKE PRIVATE_SUFFIX"' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_l1.json"
for s in 'PRIVATE_KEY' 'FAKE' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_l1.json"; then fail "privacy leak in review L1: $s"; fi
done
grep -Fq 'redacted 4 sensitive' "$TMP/privacy_review_l1.json" || fail 'unexpected redaction count in review L1'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'Bearer PRIVATE_KEY=/Users/FAKE Name/PRIVATE_SUFFIX.txt' \
  --artifact-ref 'Bearer PRIVATE_KEY=:token=FAKE' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_l2.json"
for s in 'PRIVATE_KEY' 'FAKE' 'Name' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_l2.json"; then fail "privacy leak in review L2: $s"; fi
done
grep -Fq 'redacted 4 sensitive' "$TMP/privacy_review_l2.json" || fail 'unexpected redaction count in review L2'

"$PY" "$A" from-review --project-id fictional-service --check-id peer-review --producer reviewer \
  --source-origin local-ci-demo --status passed \
  --summary 'Bearer PRIVATE_KEY=[token=FAKE]' \
  --artifact-ref 'Bearer FAKE_TOKEN_12345/Users/FAKE Name/PRIVATE_SUFFIX.txt' \
  --revision "$sha" --clean true --out "$TMP/privacy_review_l3.json"
for s in 'PRIVATE_KEY' 'FAKE' 'Name' 'PRIVATE_SUFFIX'; do
  if grep -Fq "$s" "$TMP/privacy_review_l3.json"; then fail "privacy leak in review L3: $s"; fi
done
grep -Fq 'redacted 4 sensitive' "$TMP/privacy_review_l3.json" || fail 'unexpected redaction count in review L3'

PYTHONDONTWRITEBYTECODE=1 "$PY" - "$A" <<'PY'
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location('acl_receipt', sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
checks = [
    ('password=' + 'X' * 32000, '[REDACTED]', 1),
    ('X' * 32000, 'X' * 32000, 0),
    ('[password=X]' * 32000, '[[REDACTED]]' * 31999 + '[[REDACTED]', 32000),
    ('password=' + '[' * 32000, '[REDACTED]', 1),
    ('Bearer of ' * 3200, 'Bearer of ' * 3200, 0),
    ('/Users/a/' + ')' * 32000, '[REDACTED]' + ')' * 32000, 1),
    ('/Users/a/' + ']' * 32000, '[REDACTED]' + ']' * 32000, 1),
    ('/Users/a/' + '[' * 16000 + ']' * 16000, '[REDACTED]', 1),
    ('(see /Users/FAKE/file.txt) ' * 4000, '(see [REDACTED]) ' * 4000, 4000),
    ('Bearer PRIVATE_KEY= ' * 4000, '[REDACTED] ' * 4000, 4000),
    ('Bearer PRIVATE_KEY=token=X ' * 4000, '[REDACTED]=[REDACTED] ' * 4000, 8000),
    ('Bearer PRIVATE_KEY=:token=X ' * 4000, '[REDACTED]=:[REDACTED] ' * 4000, 8000),
    ('Bearer PRIVATE_KEY=' + ':' * 16000 + 'token=X', '[REDACTED]=' + ':' * 16000 + '[REDACTED]', 2),
    ('prompt: ' + 'token=X ' * 4000, '[REDACTED]', 1),
    ('prompt: ' + 'token=\n' * 4000, '[REDACTED]\n', 1),
    ('prompt: ' + 'token=X' * 8000 + 'X', '[REDACTED]', 1),
    ('prompt: ' + 'token=' * 8000 + 'X', '[REDACTED]', 1),
]
for payload, exp_out, exp_hits in checks:
    t0 = time.perf_counter()
    out, hits = mod.scrub_text(payload)
    elapsed = time.perf_counter() - t0
    if not ((out, hits) == (exp_out, exp_hits)): raise SystemExit(str((len(payload), hits, out[:40])))
    if not (elapsed < 0.5): raise SystemExit(str(f'scrub_text too slow ({elapsed:.3f}s) for len={len(payload)}'))
t0 = time.perf_counter()
out_p, hits_p = mod.scrub_text('/Users/a ' * 3555)
elapsed_p = time.perf_counter() - t0
if not ('/Users/' not in out_p and hits_p == 3555 and (elapsed_p < 0.5)): raise SystemExit(str((hits_p, elapsed_p)))
PY

"$PY" "$A" from-review --repo "$repo" --project-id fictional-service --check-id peer-review \
  --producer reviewer --source-origin local-ci-demo --status passed --summary 'Clean review.' --out "$TMP/repo_review.json"
ok privacy-review

# 4. GitHub check-runs offline normalization + H2/H4/M1/L1 edge cases
for f in pass fail stale mixed_sha; do
  "$PY" "$A" from-gh-checks --check-id gh-ci --producer github-actions --source-origin local-ci-demo \
    --project-id fictional-service --input "$AD/gh_checks_$f.json" --out "$TMP/gh_$f.json"
done
printf '{"check_runs":[{"head_sha":"abc123","status":"completed","conclusion":"success"},{"status":"completed","conclusion":"success"}]}\n' > "$TMP/gh_missing_one.json"
"$PY" "$A" from-gh-checks --check-id gh-ci --producer github-actions --source-origin local-ci-demo \
  --project-id fictional-service --input "$TMP/gh_missing_one.json" --out "$TMP/gh_missing_one_out.json"
printf '{"total_count":2,"check_runs":[{"head_sha":"abc123","status":"completed","conclusion":"success"}]}\n' > "$TMP/gh_incomplete.json"
"$PY" "$A" from-gh-checks --check-id gh-ci --producer github-actions --source-origin local-ci-demo \
  --project-id fictional-service --input "$TMP/gh_incomplete.json" --out "$TMP/gh_incomplete_out.json"
"$PY" - "$TMP" <<'PY'
import json, sys
d = sys.argv[1]
got = [json.load(open(f'{d}/gh_{n}.json', encoding='utf-8'))['status'] for n in ('pass', 'fail', 'stale', 'mixed_sha')]
if not (got == ['passed', 'failed', 'passed', 'unknown']): raise SystemExit(str(got))
if not (json.load(open(f'{d}/gh_stale.json', encoding='utf-8'))['revision'] == 'def456'): raise SystemExit("json.load(open(f'{d}/gh_stale.json', encoding='utf-8'))['revision'] == 'def456'")
if not (json.load(open(f'{d}/gh_missing_one_out.json', encoding='utf-8'))['status'] == 'unknown'): raise SystemExit("json.load(open(f'{d}/gh_missing_one_out.json', encoding='utf-8'))['status'] == 'unknown'")
inc = json.load(open(f'{d}/gh_incomplete_out.json', encoding='utf-8'))
if not (inc['status'] == 'unknown' and 'total_count=2' in inc['summary']): raise SystemExit(str(inc))
PY

printf '{"check_runs":["not-an-object"]}\n' > "$TMP/gh_bad_elem.json"
printf '{"check_runs":[{"head_sha":"abc123","status":"completed","conclusion":"failure","conclusion":"success"}]}\n' > "$TMP/gh_dup_key.json"
printf '{"check_runs":[{"head_sha":"/Users/FAKE/project","status":"completed","conclusion":"success"}]}\n' > "$TMP/gh_bad_sha.json"
printf '{"check_runs":[{"head_sha":"abc123","status":"completed","conclusion":["success"]}]}\n' > "$TMP/gh_bad_conc.json"
printf '{"total_count":"1","check_runs":[{"head_sha":"abc123","status":"completed","conclusion":"success"}]}\n' > "$TMP/gh_str_total.json"
for badgh in "$TMP/gh_bad_elem.json" "$TMP/gh_dup_key.json" "$TMP/gh_bad_sha.json" "$TMP/gh_bad_conc.json" "$TMP/gh_str_total.json"; do
  set +e; "$PY" "$A" from-gh-checks --check-id gh-ci --producer github-actions --source-origin local-ci-demo \
    --project-id fictional-service --input "$badgh" --out "$TMP/gh_bad_out.json" 2>"$TMP/err.log"; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for invalid GH checks $badgh, got $rc"
  if grep -Fq 'Traceback' "$TMP/err.log"; then fail "uncaught traceback for $badgh"; fi
done
ok github-checks

# 5. Git isolation under polluted GIT_* overrides
foreign="$TMP/foreign"
mkdir -p "$foreign"
git -C "$foreign" -c init.defaultBranch=main init -q
GIT_AUTHOR_NAME='Foreign Owner' GIT_AUTHOR_EMAIL='foreign@example.invalid' \
  GIT_COMMITTER_NAME='Foreign Owner' GIT_COMMITTER_EMAIL='foreign@example.invalid' \
  git -C "$foreign" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit --allow-empty -qm 'foreign init'
printf 'staged\n' > "$foreign/staged.txt"
git -C "$foreign" add staged.txt
f_before=$(git -C "$foreign" status --porcelain)
f_head=$(git -C "$foreign" rev-parse HEAD)
f_cfg=$(git -C "$foreign" config --local --list)
env GIT_DIR="$foreign/.git" GIT_WORK_TREE="$foreign" GIT_INDEX_FILE="$foreign/.git/index" \
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0='user.name' GIT_CONFIG_VALUE_0='corrupt' \
  "$PY" "$A" candidate --repo "$repo" --policy "$AD/policy.json" --out "$TMP/iso.json"
[[ "$(git -C "$foreign" status --porcelain)" == "$f_before" ]] || fail 'foreign repo status changed'
[[ "$(git -C "$foreign" rev-parse HEAD)" == "$f_head" ]] || fail 'foreign repo HEAD changed'
[[ "$(git -C "$foreign" config --local --list)" == "$f_cfg" ]] || fail 'foreign repo config changed'
ok git-isolation

# 6. Execution-bound run-junit checks
rj_repo="$TMP/rj_repo"
mkdir -p "$rj_repo"
git -C "$rj_repo" -c init.defaultBranch=main init -q
cat > "$rj_repo/test_sample.py" <<'PY'
import unittest

class SampleTests(unittest.TestCase):
    def test_ok(self):
        self.assertEqual(2 + 2, 4)
PY
git -C "$rj_repo" add test_sample.py
GIT_AUTHOR_NAME='Fixture Bot' GIT_AUTHOR_EMAIL='fixture@example.invalid' \
  GIT_COMMITTER_NAME='Fixture Bot' GIT_COMMITTER_EMAIL='fixture@example.invalid' \
  git -C "$rj_repo" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm 'rj commit 1'
rj_sha1=$(git -C "$rj_repo" rev-parse HEAD)

# 6a. Execution-bound passing run using run_unittest_junit.py
"$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_pass.xml" \
  --out "$TMP/rj_pass.json" -- \
  "$PY" "$U" --start-dir "$rj_repo" --junit-out "$TMP/rj_pass.xml" 2>/dev/null
"$PY" - "$TMP/rj_pass.json" "$rj_sha1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['revision'] == sys.argv[2]): raise SystemExit(str(d))
if not (d['working_tree_clean'] is True): raise SystemExit(str(d))
if not (d['status'] == 'passed'): raise SystemExit(str(d))
if not (d['origin'] == 'execution-bound-local-runner'): raise SystemExit(str(d))
PY

# 6b. Execution-bound failing run & non-zero exit code with green XML forced to failed
mkdir -p "$TMP/rj_fail_tests"
cat > "$TMP/rj_fail_tests/test_fail.py" <<'PY'
import unittest

class FailingTests(unittest.TestCase):
    def test_boom(self):
        self.assertEqual(1, 2)
PY
"$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_fail.xml" \
  --out "$TMP/rj_fail.json" -- \
  "$PY" "$U" --start-dir "$TMP/rj_fail_tests" --junit-out "$TMP/rj_fail.xml" 2>/dev/null
"$PY" - "$TMP/rj_fail.json" "$rj_sha1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['revision'] == sys.argv[2]): raise SystemExit(str(d))
if not (d['working_tree_clean'] is True): raise SystemExit(str(d))
if not (d['status'] == 'failed'): raise SystemExit(str(d))
PY

"$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_nonzero.xml" \
  --out "$TMP/rj_nonzero.json" -- \
  "$PY" -c "import shutil, sys; shutil.copyfile(sys.argv[1], sys.argv[2]); sys.exit(7)" "$AD/junit_pass.xml" "$TMP/rj_nonzero.xml"
"$PY" - "$TMP/rj_nonzero.json" "$rj_sha1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['revision'] == sys.argv[2]): raise SystemExit(str(d))
if not (d['status'] == 'failed'): raise SystemExit(str(d))
if not ('non-zero code 7' in d['summary']): raise SystemExit(str(d))
PY

# 6c. Execution-bound dirty tree (untracked file created during run)
"$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_dirty.xml" \
  --out "$TMP/rj_dirty.json" -- \
  "$PY" -c "import pathlib, shutil, sys; pathlib.Path('dirty.tmp').write_text('x', encoding='utf-8'); shutil.copyfile(sys.argv[1], sys.argv[2])" "$AD/junit_pass.xml" "$TMP/rj_dirty.xml"
"$PY" - "$TMP/rj_dirty.json" "$rj_sha1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['revision'] == sys.argv[2]): raise SystemExit(str(d))
if not (d['working_tree_clean'] is False): raise SystemExit(str(d))
if not (d['status'] == 'passed'): raise SystemExit(str(d))
PY
rm -f "$rj_repo/dirty.tmp"

# 6d. Execution-bound mid-run checkout drift
GIT_AUTHOR_NAME='Fixture Bot' GIT_AUTHOR_EMAIL='fixture@example.invalid' \
  GIT_COMMITTER_NAME='Fixture Bot' GIT_COMMITTER_EMAIL='fixture@example.invalid' \
  git -C "$rj_repo" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit --allow-empty -qm 'rj commit 2'
rj_sha2=$(git -C "$rj_repo" rev-parse HEAD)
"$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_drift.xml" \
  --out "$TMP/rj_drift.json" -- \
  "$PY" -c "import shutil, subprocess, sys; subprocess.check_call(['git', 'checkout', '--detach', '-q', sys.argv[1]]); shutil.copyfile(sys.argv[2], sys.argv[3])" "$rj_sha1" "$AD/junit_pass.xml" "$TMP/rj_drift.xml"
"$PY" - "$TMP/rj_drift.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['revision'] == 'unbound-checkout-drift'): raise SystemExit(str(d))
if not (d['working_tree_clean'] is False): raise SystemExit(str(d))
if not (d['status'] == 'unknown'): raise SystemExit(str(d))
if not ('drifted' in d['summary']): raise SystemExit(str(d))
PY
git -C "$rj_repo" checkout -q main
[[ "$(git -C "$rj_repo" rev-parse HEAD)" == "$rj_sha2" ]] || fail 'failed to restore rj_repo main'

# 6e. Refusals: junit-out inside repo, symlink junit-out, alias with --out, empty command
set +e; "$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$rj_repo/out.xml" \
  --out "$TMP/rj_bad.json" -- "$PY" -c 'pass' 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for junit-out inside repo, got $rc"

ln -s "$TMP/rj_pass.xml" "$TMP/rj_symlink.xml"
set +e; "$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_symlink.xml" \
  --out "$TMP/rj_bad.json" -- "$PY" -c 'pass' 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for symlink junit-out, got $rc"

set +e; "$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_alias.json" \
  --out "$TMP/rj_alias.json" -- "$PY" -c 'pass' 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for junit-out aliasing --out, got $rc"

set +e; "$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_empty_cmd.xml" \
  --out "$TMP/rj_bad.json" -- 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for empty run-junit command, got $rc"

# 6f. Pre-existing stale green XML is unlinked before execution
cp "$AD/junit_pass.xml" "$TMP/rj_stale_pre.xml"
"$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_stale_pre.xml" \
  --out "$TMP/rj_stale_pre.json" -- "$PY" -c 'pass'
"$PY" - "$TMP/rj_stale_pre.json" "$TMP/rj_stale_pre.xml" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if not (d['status'] == 'unknown'): raise SystemExit(str(d))
if not (not os.path.exists(sys.argv[2])): raise SystemExit(str('stale junit-out should have been unlinked'))
PY

# run_unittest_junit.py refuses symlink output
set +e; "$PY" "$U" --start-dir "$rj_repo" --junit-out "$TMP/rj_symlink.xml" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for symlink junit-out in run_unittest_junit.py, got $rc"

# 6g. HIGH 1: stale ignored __pycache__ bytecode with identical size/mtime must NOT mask failing source
bc_repo="$TMP/bc_repo"
mkdir -p "$bc_repo"
git -C "$bc_repo" -c init.defaultBranch=main init -q
printf '__pycache__/\n' > "$bc_repo/.gitignore"
"$PY" - "$bc_repo/test_bc.py" <<'PY'
import os, py_compile, sys
p = sys.argv[1]
src_pass = 'import unittest\nclass T(unittest.TestCase):\n    def test_ok(self): self.assertEqual(1, 1)\n'
src_fail = 'import unittest\nclass T(unittest.TestCase):\n    def test_ok(self): self.assertEqual(1, 2)\n'
if len(src_pass) != len(src_fail):
    raise SystemExit('source lengths must match')
open(p, 'w', encoding='utf-8').write(src_pass)
st = os.stat(p)
py_compile.compile(p, doraise=True)
open(p, 'w', encoding='utf-8').write(src_fail)
os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
PY
git -C "$bc_repo" add .gitignore test_bc.py
GIT_AUTHOR_NAME='Fixture Bot' GIT_AUTHOR_EMAIL='fixture@example.invalid' \
  GIT_COMMITTER_NAME='Fixture Bot' GIT_COMMITTER_EMAIL='fixture@example.invalid' \
  git -C "$bc_repo" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm 'stale pyc failing source'
"$PY" "$A" run-junit --repo "$bc_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/bc_fail.xml" \
  --out "$TMP/bc_fail.json" -- \
  "$PY" "$U" --start-dir "$bc_repo" --junit-out "$TMP/bc_fail.xml" 2>/dev/null
"$PY" - "$TMP/bc_fail.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if d['status'] != 'failed':
    raise SystemExit(f'stale __pycache__ masked failing source: {d}')
PY

# 6h. HIGH 2: failed rerun or malformed post-run XML must invalidate stale passing receipt at --out
cp "$TMP/rj_pass.json" "$TMP/rj_rerun.json"
"$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_rerun.xml" \
  --out "$TMP/rj_rerun.json" -- \
  "$PY" -c "import pathlib, sys; pathlib.Path(sys.argv[1]).write_text('<testsuite', encoding='utf-8'); sys.exit(1)" "$TMP/rj_rerun.xml"
"$PY" - "$TMP/rj_rerun.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if d['status'] != 'failed':
    raise SystemExit(f'malformed failed rerun did not invalidate passing receipt: {d}')
PY
"$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_rerun2.xml" \
  --out "$TMP/rj_rerun.json" -- \
  "$PY" -c "import pathlib, sys; pathlib.Path(sys.argv[1]).write_text('<testsuite', encoding='utf-8')" "$TMP/rj_rerun2.xml"
"$PY" - "$TMP/rj_rerun.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if d['status'] != 'unknown':
    raise SystemExit(f'malformed zero-exit rerun did not emit unknown: {d}')
PY

# 6i. HIGH 3: case-variant and subdir --repo output refusals must never delete repo files
mkdir -p "$TMP/Work/sub"
git -C "$TMP/Work" -c init.defaultBranch=main init -q
printf 'ignored.xml\n' > "$TMP/Work/.gitignore"
git -C "$TMP/Work" add .gitignore
GIT_AUTHOR_NAME='Fixture Bot' GIT_AUTHOR_EMAIL='fixture@example.invalid' \
  GIT_COMMITTER_NAME='Fixture Bot' GIT_COMMITTER_EMAIL='fixture@example.invalid' \
  git -C "$TMP/Work" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm 'work init'
printf 'KEEP\n' > "$TMP/Work/ignored.xml"
set +e; "$PY" "$A" run-junit --repo "$TMP/Work/sub" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/Work/ignored.xml" \
  --out "$TMP/rj_sub_bad.json" -- "$PY" -c 'pass' 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for subdir repo junit-out in worktree root, got $rc"
[[ "$(cat "$TMP/Work/ignored.xml")" == "KEEP" ]] || fail 'subdir repo refusal deleted Work/ignored.xml'
set +e; "$PY" "$A" run-junit --repo "$TMP/Work/sub" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_sub_ok.xml" \
  --out "$TMP/Work/ignored.xml" -- "$PY" -c 'pass' 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for subdir repo --out in worktree root, got $rc"
[[ "$(cat "$TMP/Work/ignored.xml")" == "KEEP" ]] || fail 'subdir repo refusal deleted Work/ignored.xml via --out'
if [[ -e "$TMP/work/ignored.xml" ]]; then
  set +e; "$PY" "$A" run-junit --repo "$TMP/Work" --project-id fictional-service --check-id unit-tests \
    --producer junit --source-origin local-ci-demo --junit-out "$TMP/work/ignored.xml" \
    --out "$TMP/rj_case_bad.json" -- "$PY" -c 'pass' 2>/dev/null; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for case-variant junit-out inside repo, got $rc"
  [[ "$(cat "$TMP/Work/ignored.xml")" == "KEEP" ]] || fail 'case-variant refusal deleted Work/ignored.xml'
fi

# 6j. Regression: trailing whitespace in worktree/git dir names must stay protected
mkdir -p "$TMP/Work /sub"
git -C "$TMP/Work " -c init.defaultBranch=main init -q
printf 'KEEP_TRACKED\n' > "$TMP/Work /tracked"
git -C "$TMP/Work " add tracked
GIT_AUTHOR_NAME='Fixture Bot' GIT_AUTHOR_EMAIL='fixture@example.invalid' \
  GIT_COMMITTER_NAME='Fixture Bot' GIT_COMMITTER_EMAIL='fixture@example.invalid' \
  git -C "$TMP/Work " -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm 'work space init'
set +e; "$PY" "$A" run-junit --repo "$TMP/Work /sub" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/Work /tracked" \
  --out "$TMP/rj_ws_bad1.json" -- /usr/bin/false 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for trailing-space repo junit-out targeting tracked file, got $rc"
[[ "$(cat "$TMP/Work /tracked")" == "KEEP_TRACKED" ]] || fail 'trailing-space repo refusal deleted Work /tracked via --junit-out'
set +e; "$PY" "$A" run-junit --repo "$TMP/Work /sub" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/rj_ws_ok.xml" \
  --out "$TMP/Work /tracked" -- /usr/bin/false 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 for trailing-space repo --out targeting tracked file, got $rc"
[[ "$(cat "$TMP/Work /tracked")" == "KEEP_TRACKED" ]] || fail 'trailing-space repo refusal overwrote Work /tracked via --out'
if [[ -e "$TMP/work /tracked" ]]; then
  set +e; "$PY" "$A" run-junit --repo "$TMP/Work " --project-id fictional-service --check-id unit-tests \
    --producer junit --source-origin local-ci-demo --junit-out "$TMP/work /tracked" \
    --out "$TMP/rj_ws_bad2.json" -- /usr/bin/false 2>/dev/null; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for case-variant trailing-space junit-out, got $rc"
  [[ "$(cat "$TMP/Work /tracked")" == "KEEP_TRACKED" ]] || fail 'case-variant trailing-space refusal modified Work /tracked'
fi

# 6k. Regression: parent-dir symlink swap & hardlink replacement during run-junit
mkdir -p "$TMP/swap_repo" "$TMP/swap_out_dir" "$TMP/hl_out_dir" "$TMP/swap_xml_dir" "$TMP/hl_xml_dir"
git -C "$TMP/swap_repo" -c init.defaultBranch=main init -q
printf 'ignored_pass.xml\n' > "$TMP/swap_repo/.gitignore"
printf 'KEEP_SWAP\n' > "$TMP/swap_repo/tracked.txt"
git -C "$TMP/swap_repo" add .gitignore tracked.txt
GIT_AUTHOR_NAME='Fixture Bot' GIT_AUTHOR_EMAIL='fixture@example.invalid' \
  GIT_COMMITTER_NAME='Fixture Bot' GIT_COMMITTER_EMAIL='fixture@example.invalid' \
  git -C "$TMP/swap_repo" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm 'swap init'
printf '<?xml version="1.0"?><testsuite tests="1" failures="0" errors="0" skipped="0"><testcase classname="t" name="ok"/></testsuite>\n' > "$TMP/swap_repo/ignored_pass.xml"

set +e; "$PY" "$A" run-junit --repo "$TMP/swap_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/swap_xml_ok.xml" \
  --out "$TMP/swap_out_dir/tracked.txt" -- \
  "$PY" -c "import os, shutil, sys; shutil.rmtree(sys.argv[1]); os.symlink(sys.argv[2], sys.argv[1])" "$TMP/swap_out_dir" "$TMP/swap_repo" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 when --out parent is replaced with symlink to repo, got $rc"
[[ "$(cat "$TMP/swap_repo/tracked.txt")" == "KEEP_SWAP" ]] || fail 'parent swap on --out overwrote tracked.txt'

set +e; "$PY" "$A" run-junit --repo "$TMP/swap_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/hl_xml_ok.xml" \
  --out "$TMP/hl_out_dir/receipt.json" -- \
  "$PY" -c "import os, sys; os.link(sys.argv[1], sys.argv[2])" "$TMP/swap_repo/tracked.txt" "$TMP/hl_out_dir/receipt.json" 2>/dev/null; rc=$?; set -e
[[ "$rc" -eq 2 ]] || fail "expected exit 2 when --out is hardlinked to tracked file, got $rc"
[[ "$(cat "$TMP/swap_repo/tracked.txt")" == "KEEP_SWAP" ]] || fail 'hardlink on --out overwrote tracked.txt'

"$PY" "$A" run-junit --repo "$TMP/swap_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/swap_xml_dir/ignored_pass.xml" \
  --out "$TMP/swap_xml_receipt.json" -- \
  "$PY" -c "import os, shutil, sys; shutil.rmtree(sys.argv[1]); os.symlink(sys.argv[2], sys.argv[1])" "$TMP/swap_xml_dir" "$TMP/swap_repo"
"$PY" - "$TMP/swap_xml_receipt.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if d['status'] != 'unknown':
    raise SystemExit(f'parent swap on --junit-out must emit unknown, got {d}')
PY

"$PY" "$A" run-junit --repo "$TMP/swap_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/hl_xml_dir/unit.xml" \
  --out "$TMP/hl_xml_receipt.json" -- \
  "$PY" -c "import os, sys; os.link(sys.argv[1], sys.argv[2])" "$TMP/swap_repo/ignored_pass.xml" "$TMP/hl_xml_dir/unit.xml"
"$PY" - "$TMP/hl_xml_receipt.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
if d['status'] != 'unknown':
    raise SystemExit(f'hardlink on --junit-out must emit unknown, got {d}')
PY

# 6l. Regression: optimized Python must never strip failing assert statements in run_unittest_junit.py
mkdir -p "$TMP/opt_repo"
git -C "$TMP/opt_repo" -c init.defaultBranch=main init -q
cat > "$TMP/opt_repo/test_truth.py" <<'PY'
import unittest

class TruthTests(unittest.TestCase):
    def test_truth(self):
        assert False
PY
git -C "$TMP/opt_repo" add test_truth.py
GIT_AUTHOR_NAME='Fixture Bot' GIT_AUTHOR_EMAIL='fixture@example.invalid' \
  GIT_COMMITTER_NAME='Fixture Bot' GIT_COMMITTER_EMAIL='fixture@example.invalid' \
  git -C "$TMP/opt_repo" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm 'opt test init'

PYTHONOPTIMIZE=1 "$PY" "$A" run-junit --repo "$TMP/opt_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/opt_rj1.xml" \
  --out "$TMP/opt_rj1.json" -- \
  "$PY" "$U" --start-dir "$TMP/opt_repo" --junit-out "$TMP/opt_rj1.xml" 2>/dev/null
"$PY" "$A" run-junit --repo "$TMP/opt_repo" --project-id fictional-service --check-id unit-tests \
  --producer junit --source-origin local-ci-demo --junit-out "$TMP/opt_rj2.xml" \
  --out "$TMP/opt_rj2.json" -- \
  "$PY" -O "$U" --start-dir "$TMP/opt_repo" --junit-out "$TMP/opt_rj2.xml" 2>/dev/null
set +e; PYTHONOPTIMIZE=1 "$PY" "$U" --start-dir "$TMP/opt_repo" --junit-out "$TMP/opt_direct.xml" 2>/dev/null; opt_rc=$?; set -e
[[ "$opt_rc" -eq 1 ]] || fail "expected exit 1 from PYTHONOPTIMIZE=1 run_unittest_junit.py on assert False, got $opt_rc"
"$PY" - "$TMP/opt_rj1.json" "$TMP/opt_rj2.json" "$TMP/opt_direct.xml" <<'PY'
import json, pathlib, sys
for p in sys.argv[1:3]:
    d = json.load(open(p, encoding='utf-8'))
    if d['status'] != 'failed' or '1 failures' not in d['summary']:
        raise SystemExit(f'optimized unittest run did not record failure for {p}: {d}')
xml = pathlib.Path(sys.argv[3]).read_text(encoding='utf-8')
if 'failures="1"' not in xml:
    raise SystemExit(f'direct PYTHONOPTIMIZE=1 run_unittest_junit.py missed failure: {xml}')
PY

# 6m. Regression: missing case-variant output parents must be rejected as aliases before mkdir
mkdir -p "$TMP/case_probe_dir"
touch "$TMP/case_probe_dir/probe"
rj_case_ins=0
if [[ -e "$TMP/case_probe_dir/PROBE" ]]; then
  rj_case_ins=1
fi
if [[ "$rj_case_ins" -eq 1 ]]; then
  set +e; "$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
    --producer junit --source-origin local-ci-demo --junit-out "$TMP/newdir/same.json" \
    --out "$TMP/NEWDIR/same.json" -- "$PY" -c 'pass' 2>/dev/null; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for missing case-variant parent alias, got $rc"
  [[ ! -e "$TMP/newdir" && ! -e "$TMP/NEWDIR" ]] || fail 'missing case-variant parent alias created directory'
  set +e; "$PY" "$A" run-junit --repo "$rj_repo" --project-id fictional-service --check-id unit-tests \
    --producer junit --source-origin local-ci-demo --junit-out "$TMP/deep/sub/same.json" \
    --out "$TMP/DEEP/SUB/SAME.JSON" -- "$PY" -c 'pass' 2>/dev/null; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for deep missing case-variant parent alias, got $rc"
  [[ ! -e "$TMP/deep" && ! -e "$TMP/DEEP" ]] || fail 'deep missing case-variant parent alias created directory'
fi

# 6n. Regression: symlink/../ paths must resolve symlinks before collapsing ..
"$PY" - "$PY" "$A" "$U" "$TMP" <<'PY'
import json, os, pathlib, subprocess, sys
py, adapter, runner, tmp = sys.argv[1:5]
base = pathlib.Path(tmp) / 'sym_dotdot'
repo = base / 'repo'
link_a = base / 'link_a'
link_b = base / 'link_b'
(repo).mkdir(parents=True)
link_a.mkdir()
(link_b / 'sub').mkdir(parents=True)
os.symlink(str(link_b / 'sub'), str(link_a / 'link'))
(link_a / 'receipt.json').write_text('UNRELATED_A_RCPT\n', encoding='utf-8')
(link_a / 'unit.xml').write_text('UNRELATED_A_XML\n', encoding='utf-8')
(repo / 'test_pass.py').write_text(
    'import unittest\nclass PassTests(unittest.TestCase):\n    def test_ok(self):\n        self.assertTrue(True)\n',
    encoding='utf-8',
)
(repo / 'test_fail.py').write_text(
    'import unittest\nclass FailTests(unittest.TestCase):\n    def test_bad(self):\n        self.assertEqual(1, 2)\n',
    encoding='utf-8',
)
env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
env.update(
    GIT_AUTHOR_NAME='Fixture Bot', GIT_AUTHOR_EMAIL='fixture@example.invalid',
    GIT_COMMITTER_NAME='Fixture Bot', GIT_COMMITTER_EMAIL='fixture@example.invalid',
)
subprocess.run(['git', '-C', str(repo), '-c', 'init.defaultBranch=main', 'init', '-q'], env=env, check=True)
subprocess.run(['git', '-C', str(repo), 'add', 'test_pass.py', 'test_fail.py'], env=env, check=True)
subprocess.run(['git', '-C', str(repo), '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'init'], env=env, check=True)

rcpt_b = link_b / 'receipt.json'
xml_b = link_b / 'unit.xml'
subprocess.run(
    [py, adapter, 'run-junit', '--repo', str(repo), '--project-id', 'fictional-service',
     '--check-id', 'unit-tests', '--producer', 'junit', '--source-origin', 'local-ci-demo',
     '--junit-out', str(xml_b), '--out', str(rcpt_b), '--',
     py, runner, '--start-dir', str(repo), '--pattern', 'test_pass.py', '--junit-out', str(xml_b)],
    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
)
if json.loads(rcpt_b.read_text(encoding='utf-8'))['status'] != 'passed':
    raise SystemExit('expected initial passing receipt at link_b/receipt.json')

sym_rcpt = str(link_a / 'link' / '..' / 'receipt.json')
sym_xml = str(link_a / 'link' / '..' / 'unit.xml')
subprocess.run(
    [py, adapter, 'run-junit', '--repo', str(repo), '--project-id', 'fictional-service',
     '--check-id', 'unit-tests', '--producer', 'junit', '--source-origin', 'local-ci-demo',
     '--junit-out', sym_xml, '--out', sym_rcpt, '--',
     py, runner, '--start-dir', str(repo), '--pattern', 'test_fail.py', '--junit-out', sym_xml],
    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
)
if json.loads(rcpt_b.read_text(encoding='utf-8'))['status'] != 'failed':
    raise SystemExit(f'stale passing receipt survived symlink/.. failing rerun: {rcpt_b.read_text(encoding="utf-8")}')
if 'failures="1"' not in xml_b.read_text(encoding='utf-8'):
    raise SystemExit(f'stale passing XML survived symlink/.. failing rerun: {xml_b.read_text(encoding="utf-8")}')
if (link_a / 'receipt.json').read_text(encoding='utf-8') != 'UNRELATED_A_RCPT\n':
    raise SystemExit('unrelated link_a/receipt.json was modified')
if (link_a / 'unit.xml').read_text(encoding='utf-8') != 'UNRELATED_A_XML\n':
    raise SystemExit('unrelated link_a/unit.xml was modified')

missing_dotdot = str(link_a / 'missing' / '..' / 'receipt.json')
res = subprocess.run(
    [py, adapter, 'run-junit', '--repo', str(repo), '--project-id', 'fictional-service',
     '--check-id', 'unit-tests', '--producer', 'junit', '--source-origin', 'local-ci-demo',
     '--junit-out', str(base / 'unused.xml'), '--out', missing_dotdot, '--',
     py, '-c', 'pass'],
    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
if res.returncode != 2:
    raise SystemExit(f'expected exit 2 for missing/../traversal path, got {res.returncode}')
if (link_a / 'missing').exists():
    raise SystemExit('missing traversal directory was created')
PY

# 6o. Regression: carriage-return worktree names must stay protected
"$PY" - "$PY" "$A" "$TMP" <<'PY'
import os, pathlib, subprocess, sys
py, adapter, tmp = sys.argv[1:4]
env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
env.update(
    GIT_AUTHOR_NAME='Fixture Bot', GIT_AUTHOR_EMAIL='fixture@example.invalid',
    GIT_COMMITTER_NAME='Fixture Bot', GIT_COMMITTER_EMAIL='fixture@example.invalid',
)
for idx, dirname in enumerate(('Return\r', 'End\rHere')):
    repo = pathlib.Path(tmp) / dirname
    sub = repo / 'sub'
    sub.mkdir(parents=True)
    sentinel = repo / 'tracked'
    sentinel.write_text(f'KEEP_CR_{idx}\n', encoding='utf-8')
    subprocess.run(['git', '-C', str(repo), '-c', 'init.defaultBranch=main', 'init', '-q'], env=env, check=True)
    subprocess.run(['git', '-C', str(repo), 'add', 'tracked'], env=env, check=True)
    subprocess.run(['git', '-C', str(repo), '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'cr init'], env=env, check=True)
    for flag in ('--junit-out', '--out'):
        other = str(pathlib.Path(tmp) / f'cr_other_{idx}_{flag[2:]}.tmp')
        cmd = [
            py, adapter, 'run-junit', '--repo', str(sub), '--project-id', 'fictional-service',
            '--check-id', 'unit-tests', '--producer', 'junit', '--source-origin', 'local-ci-demo',
            '--junit-out', str(sentinel) if flag == '--junit-out' else other,
            '--out', str(sentinel) if flag == '--out' else other,
            '--', '/usr/bin/false',
        ]
        res = subprocess.run(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if res.returncode != 2:
            raise SystemExit(f'expected exit 2 for {dirname!r} {flag}, got {res.returncode}')
        if sentinel.read_text(encoding='utf-8') != f'KEEP_CR_{idx}\n':
            raise SystemExit(f'sentinel damaged for {dirname!r} {flag}')
PY

# 6p. Regression: run_unittest_junit.py must refuse parent swaps, hardlinks, and FIFOs without hanging
"$PY" - "$PY" "$A" "$U" "$TMP" <<'PY'
import json, os, pathlib, subprocess, sys
py, adapter, runner, tmp = sys.argv[1:5]
base = pathlib.Path(tmp) / 'writer_protect'
repo = base / 'repo'
repo.mkdir(parents=True)
sentinel = repo / 'sentinel.txt'
sentinel.write_text('KEEP_SENTINEL\n', encoding='utf-8')
(repo / 'test_swap_parent.py').write_text(
    'import os, shutil, unittest\n'
    'class SwapParentTests(unittest.TestCase):\n'
    '    def test_swap(self):\n'
    '        d = os.environ["ACL_T_DIR"]\n'
    '        shutil.rmtree(d)\n'
    '        os.symlink(os.environ["ACL_T_REPO"], d)\n',
    encoding='utf-8',
)
(repo / 'test_hardlink.py').write_text(
    'import os, unittest\n'
    'class HardlinkTests(unittest.TestCase):\n'
    '    def test_link(self):\n'
    '        os.link(os.environ["ACL_T_SENTINEL"], os.environ["ACL_T_OUT"])\n',
    encoding='utf-8',
)
(repo / 'test_fifo.py').write_text(
    'import os, unittest\n'
    'class FifoTests(unittest.TestCase):\n'
    '    def test_fifo(self):\n'
    '        os.mkfifo(os.environ["ACL_T_OUT"])\n',
    encoding='utf-8',
)
base_env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
base_env.update(
    GIT_AUTHOR_NAME='Fixture Bot', GIT_AUTHOR_EMAIL='fixture@example.invalid',
    GIT_COMMITTER_NAME='Fixture Bot', GIT_COMMITTER_EMAIL='fixture@example.invalid',
)
subprocess.run(['git', '-C', str(repo), '-c', 'init.defaultBranch=main', 'init', '-q'], env=base_env, check=True)
subprocess.run(['git', '-C', str(repo), 'add', 'sentinel.txt', 'test_swap_parent.py', 'test_hardlink.py', 'test_fifo.py'], env=base_env, check=True)
subprocess.run(['git', '-C', str(repo), '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'writer init'], env=base_env, check=True)

for label, pattern, out_leaf in (
    ('swap', 'test_swap_parent.py', 'sentinel.txt'),
    ('hardlink', 'test_hardlink.py', 'unit.xml'),
    ('fifo', 'test_fifo.py', 'unit.xml'),
):
    out_dir = base / f'dir_{label}'
    out_dir.mkdir()
    out_file = out_dir / out_leaf
    env = dict(base_env, ACL_T_DIR=str(out_dir), ACL_T_REPO=str(repo), ACL_T_SENTINEL=str(sentinel), ACL_T_OUT=str(out_file))
    res = subprocess.run(
        [py, runner, '--start-dir', str(repo), '--pattern', pattern, '--junit-out', str(out_file)],
        env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5,
    )
    if res.returncode != 2:
        raise SystemExit(f'expected exit 2 from run_unittest_junit.py for {label}, got {res.returncode}')
    if sentinel.read_text(encoding='utf-8') != 'KEEP_SENTINEL\n':
        raise SystemExit(f'sentinel damaged by run_unittest_junit.py {label}')

wrap_dir = base / 'dir_wrap_swap'
wrap_dir.mkdir()
wrap_xml = wrap_dir / 'sentinel.txt'
wrap_rcpt = base / 'wrap_swap_receipt.json'
wrap_env = dict(base_env, ACL_T_DIR=str(wrap_dir), ACL_T_REPO=str(repo), ACL_T_SENTINEL=str(sentinel), ACL_T_OUT=str(wrap_xml))
subprocess.run(
    [py, adapter, 'run-junit', '--repo', str(repo), '--project-id', 'fictional-service',
     '--check-id', 'unit-tests', '--producer', 'junit', '--source-origin', 'local-ci-demo',
     '--junit-out', str(wrap_xml), '--out', str(wrap_rcpt), '--',
     py, runner, '--start-dir', str(repo), '--pattern', 'test_swap_parent.py', '--junit-out', str(wrap_xml)],
    env=wrap_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5, check=True,
)
if json.loads(wrap_rcpt.read_text(encoding='utf-8'))['status'] != 'failed':
    raise SystemExit(f'wrapped writer swap did not emit failed: {wrap_rcpt.read_text(encoding="utf-8")}')
if sentinel.read_text(encoding='utf-8') != 'KEEP_SENTINEL\n':
    raise SystemExit('sentinel damaged by wrapped writer swap')
PY

# 6q. Regression: run_unittest_junit.py must resolve physical --start-dir before unittest discovery
"$PY" - "$PY" "$A" "$U" "$TMP" <<'PY'
import json, os, pathlib, subprocess, sys
py, adapter, runner, tmp = sys.argv[1:5]
base = pathlib.Path(tmp) / 'discover_dotdot'
repo = base / 'repo'
(repo / 'a').mkdir(parents=True)
(repo / 'b' / 'sub').mkdir(parents=True)
(repo / 'a' / 'test_choice.py').write_text(
    'import unittest\nclass PassChoice(unittest.TestCase):\n    def test_ok(self):\n        self.assertTrue(True)\n',
    encoding='utf-8',
)
(repo / 'b' / 'test_choice.py').write_text(
    'import unittest\nclass FailChoice(unittest.TestCase):\n    def test_bad(self):\n        self.assertEqual(1, 2)\n',
    encoding='utf-8',
)
os.symlink('../b/sub', str(repo / 'a' / 'link'))
env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
env.update(
    GIT_AUTHOR_NAME='Fixture Bot', GIT_AUTHOR_EMAIL='fixture@example.invalid',
    GIT_COMMITTER_NAME='Fixture Bot', GIT_COMMITTER_EMAIL='fixture@example.invalid',
)
subprocess.run(['git', '-C', str(repo), '-c', 'init.defaultBranch=main', 'init', '-q'], env=env, check=True)
subprocess.run(['git', '-C', str(repo), 'add', 'a/test_choice.py', 'b/test_choice.py', 'a/link'], env=env, check=True)
subprocess.run(['git', '-C', str(repo), '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'choice init'], env=env, check=True)

xml_out = base / 'choice.xml'
rcpt_b = base / 'choice_b.json'
rcpt_sym = base / 'choice_sym.json'
for label, start_arg, rcpt_path in (
    ('b', 'b', rcpt_b),
    ('a/link/..', 'a/link/..', rcpt_sym),
):
    subprocess.run(
        [py, adapter, 'run-junit', '--repo', str(repo), '--project-id', 'fictional-service',
         '--check-id', 'unit-tests', '--producer', 'junit', '--source-origin', 'local-ci-demo',
         '--junit-out', str(xml_out), '--out', str(rcpt_path), '--',
         py, runner, '--start-dir', start_arg, '--pattern', 'test_choice.py', '--junit-out', str(xml_out)],
        env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
    )
    d = json.loads(rcpt_path.read_text(encoding='utf-8'))
    if d['status'] != 'failed':
        raise SystemExit(f'--start-dir {label} did not execute failing test in b: {d}')
    if 'failures="1"' not in xml_out.read_text(encoding='utf-8'):
        raise SystemExit(f'--start-dir {label} XML missing failures="1"')

res_missing = subprocess.run(
    [py, runner, '--start-dir', str(repo / 'a' / 'missing' / '..'), '--junit-out', str(base / 'missing.xml')],
    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
if res_missing.returncode != 2:
    raise SystemExit(f'expected exit 2 for missing traversal --start-dir, got {res_missing.returncode}')
PY

# 6r. Regression: run-junit must refuse relative --junit-out before touching disk
"$PY" - "$PY" "$A" "$U" "$TMP" <<'PY'
import os, pathlib, subprocess, sys
py, adapter, runner, tmp = sys.argv[1:5]
base = pathlib.Path(tmp) / 'rel_junit_out'
repo = base / 'repo'
repo.mkdir(parents=True)
(repo / 'unit.xml').write_text('KEEP_UNIT_XML\n', encoding='utf-8')
(repo / 'test_ok.py').write_text(
    'import unittest\nclass OkTests(unittest.TestCase):\n    def test_ok(self):\n        self.assertTrue(True)\n',
    encoding='utf-8',
)
env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
env.update(
    GIT_AUTHOR_NAME='Fixture Bot', GIT_AUTHOR_EMAIL='fixture@example.invalid',
    GIT_COMMITTER_NAME='Fixture Bot', GIT_COMMITTER_EMAIL='fixture@example.invalid',
)
subprocess.run(['git', '-C', str(repo), '-c', 'init.defaultBranch=main', 'init', '-q'], env=env, check=True)
subprocess.run(['git', '-C', str(repo), 'add', 'unit.xml', 'test_ok.py'], env=env, check=True)
subprocess.run(['git', '-C', str(repo), '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'rel init'], env=env, check=True)

ext_rcpt = base / 'receipt.json'
res = subprocess.run(
    [py, adapter, 'run-junit', '--repo', 'repo', '--project-id', 'fictional-service',
     '--check-id', 'unit-tests', '--producer', 'junit', '--source-origin', 'local-ci-demo',
     '--junit-out', 'unit.xml', '--out', str(ext_rcpt), '--',
     py, runner, '--start-dir', '.', '--junit-out', 'unit.xml'],
    cwd=str(base), env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
if res.returncode != 2:
    raise SystemExit(f'expected exit 2 for relative --junit-out in run-junit, got {res.returncode}')
if (repo / 'unit.xml').read_text(encoding='utf-8') != 'KEEP_UNIT_XML\n':
    raise SystemExit('relative --junit-out modified tracked repo/unit.xml')
status = subprocess.run(
    ['git', '-C', str(repo), 'status', '--porcelain'],
    env=env, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
).stdout
if status:
    raise SystemExit(f'repo dirtied by relative --junit-out: {status!r}')
if ext_rcpt.exists():
    raise SystemExit('external receipt should not be created when relative --junit-out is refused')
PY

ok run-junit

# 7. End-to-end Blood CLI --gate-dir + --markdown + M3 conflict check when --cli is supplied
if [[ -n "$CLI" ]]; then
  [[ -x "$CLI" ]] || fail "CLI is not executable: $CLI"
  printf '{"check_runs":[{"head_sha":"%s","status":"completed","conclusion":"success"}]}\n' "$sha" > "$TMP/gh_live_pass.json"

  mkdir -p "$TMP/rcpts_pass" "$TMP/rcpts_unbound" "$TMP/rcpts_stale" "$TMP/rcpts_fail" "$TMP/rcpts_nested" "$TMP/rcpts_empty" "$TMP/rcpts_sym" "$TMP/e2e_tests"
  cat > "$TMP/e2e_tests/test_ok.py" <<'PY'
import unittest

class E2eOkTests(unittest.TestCase):
    def test_pass(self):
        self.assertTrue(True)
PY
  "$PY" "$A" run-junit --repo "$repo" --project-id fictional-service --check-id unit-tests --producer junit \
    --source-origin local-ci-demo --junit-out "$TMP/e2e_junit.xml" --receipt-id r-unit-pass --artifact-ref fixtures/adapters/junit_pass.xml \
    --out "$TMP/rcpts_pass/01_junit.json" -- \
    "$PY" "$U" --start-dir "$TMP/e2e_tests" --junit-out "$TMP/e2e_junit.xml" 2>/dev/null
  "$PY" "$A" from-review --repo "$repo" --project-id fictional-service --check-id peer-review --producer reviewer \
    --source-origin local-ci-demo --status passed --summary 'Reviewed clean commit.' --receipt-id r-rev-pass \
    --out "$TMP/rcpts_pass/02_review.json"
  "$PY" "$A" from-gh-checks --project-id fictional-service --check-id gh-ci --producer github-actions \
    --source-origin local-ci-demo --input "$TMP/gh_live_pass.json" --receipt-id r-gh-pass \
    --out "$TMP/rcpts_pass/03_gh.json"

  "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out "$TMP/rep_pass.json" --markdown "$TMP/rep_pass.md" >/dev/null
  grep -Fq '**Decision:** ALLOW' "$TMP/rep_pass.md" || fail 'pass markdown missing ALLOW'
  grep -Fq 'no cryptographic attestation' "$TMP/rep_pass.md" || fail 'pass markdown missing caveat'

  # Unbound from-junit import of passing XML must HOLD (exit 3)
  cp "$TMP/rcpts_pass/02_review.json" "$TMP/rcpts_pass/03_gh.json" "$TMP/rcpts_unbound/"
  "$PY" "$A" from-junit --project-id fictional-service --check-id unit-tests --producer junit \
    --source-origin local-ci-demo --junit "$AD/junit_pass.xml" --receipt-id r-unit-unbound \
    --artifact-ref fixtures/adapters/junit_pass.xml --out "$TMP/rcpts_unbound/01_junit.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_unbound" --markdown "$TMP/rep_unbound.md" >/dev/null; rc=$?; set -e
  [[ "$rc" -eq 3 ]] || fail "expected exit 3 for unbound from-junit import dir, got $rc"
  grep -Fq '**Decision:** HOLD' "$TMP/rep_unbound.md" || fail 'unbound markdown missing HOLD'

  # M3: identical, dot-dot, and relative-vs-absolute --out and --markdown must exit 2 without clobbering
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out "$TMP/same.out" --markdown "$TMP/same.out" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for identical --out and --markdown, got $rc"
  [[ ! -e "$TMP/same.out" ]] || fail 'identical --out/--markdown created output file'

  mkdir -p "$TMP/rel/sub"
  (
    cd "$TMP/rel"
    set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out report --markdown sub/../report >/dev/null 2>&1; rc=$?; set -e
    [[ "$rc" -eq 2 ]] || fail "expected exit 2 for dot-dot equivalent paths, got $rc"
    set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out report --markdown "$PWD/report" >/dev/null 2>&1; rc=$?; set -e
    [[ "$rc" -eq 2 ]] || fail "expected exit 2 for relative vs absolute equivalent paths, got $rc"
    [[ ! -e report ]] || fail 'equivalent --out/--markdown created report file'

    # Portable symlink & hardlink collisions plus filesystem-aware case-alias checks
    "$PY" - "$TMP/rcpts_pass" "$TMP/rcpts_array.json" <<'PY'
import json, pathlib, sys
items = [json.loads(p.read_text(encoding='utf-8')) for p in sorted(pathlib.Path(sys.argv[1]).glob('*.json'))]
pathlib.Path(sys.argv[2]).write_text(json.dumps(items), encoding='utf-8')
PY
    printf 'KEEP\n' > sym_target
    ln -s sym_target sym_link
    for pair in 'sym_link sym_target' 'sym_target sym_link'; do
      read -r out_arg md_arg <<< "$pair"
      set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
      [[ "$rc" -eq 2 ]] || fail "expected exit 2 for symlink --gate-dir ($out_arg/$md_arg), got $rc"
      set +e; "$CLI" --gate --candidate "$TMP/c_clean.json" --receipts "$TMP/rcpts_array.json" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
      [[ "$rc" -eq 2 ]] || fail "expected exit 2 for symlink --gate ($out_arg/$md_arg), got $rc"
      [[ -L sym_link && "$(cat sym_target)" == "KEEP" ]] || fail "symlink/target altered for $out_arg/$md_arg"
    done
    printf 'KEEP\n' > hl_a
    ln hl_a hl_b
    set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out hl_a --markdown hl_b >/dev/null 2>&1; rc=$?; set -e
    [[ "$rc" -eq 2 ]] || fail "expected exit 2 for hardlink collision, got $rc"
    [[ "$(cat hl_a)" == "KEEP" ]] || fail 'hardlink target hl_a was modified'

    touch fs_case_probe
    is_case_insensitive=0
    if [[ -e FS_CASE_PROBE ]]; then
      is_case_insensitive=1
    fi
    rm -f fs_case_probe

    if [[ "$is_case_insensitive" -eq 1 ]]; then
      set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out case --markdown CASE >/dev/null 2>&1; rc=$?; set -e
      [[ "$rc" -eq 2 ]] || fail "expected exit 2 for case-aliased --gate-dir outputs, got $rc"
      [[ ! -e case && ! -e CASE ]] || fail 'case-aliased --gate-dir outputs left file behind'
      set +e; "$CLI" --gate --candidate "$TMP/c_clean.json" --receipts "$TMP/rcpts_array.json" --out gcase --markdown GCASE >/dev/null 2>&1; rc=$?; set -e
      [[ "$rc" -eq 2 ]] || fail "expected exit 2 for case-aliased --gate outputs, got $rc"
      [[ ! -e gcase && ! -e GCASE ]] || fail 'case-aliased --gate outputs left file behind'
      printf 'KEEP\n' > keep_case
      set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out keep_case --markdown KEEP_CASE >/dev/null 2>&1; rc=$?; set -e
      [[ "$rc" -eq 2 ]] || fail "expected exit 2 for existing case-aliased outputs, got $rc"
      [[ "$(cat keep_case)" == "KEEP" ]] || fail 'existing keep_case was modified'

      for pair in 'sym_link SYM_TARGET' 'SYM_TARGET sym_link' 'SYM_LINK sym_target' 'sym_target SYM_LINK'; do
        read -r out_arg md_arg <<< "$pair"
        set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
        [[ "$rc" -eq 2 ]] || fail "expected exit 2 for symlink+case --gate-dir ($out_arg/$md_arg), got $rc"
        set +e; "$CLI" --gate --candidate "$TMP/c_clean.json" --receipts "$TMP/rcpts_array.json" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
        [[ "$rc" -eq 2 ]] || fail "expected exit 2 for symlink+case --gate ($out_arg/$md_arg), got $rc"
        [[ -L sym_link && "$(cat sym_target)" == "KEEP" ]] || fail "symlink/target altered for $out_arg/$md_arg"
      done

      ln -s missing dangling
      for pair in 'dangling MISSING' 'MISSING dangling'; do
        read -r out_arg md_arg <<< "$pair"
        set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
        [[ "$rc" -eq 2 ]] || fail "expected exit 2 for dangling+case --gate-dir ($out_arg/$md_arg), got $rc"
        set +e; "$CLI" --gate --candidate "$TMP/c_clean.json" --receipts "$TMP/rcpts_array.json" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
        [[ "$rc" -eq 2 ]] || fail "expected exit 2 for dangling+case --gate ($out_arg/$md_arg), got $rc"
        [[ -L dangling && ! -e missing && ! -e MISSING ]] || fail "dangling symlink/target altered for $out_arg/$md_arg"
      done

      # Empty numeric dir, Unicode case folding & APFS NFD/NFC canonical equivalence
      mkdir -p 123
      ln -s 123/missing dangling_num
      for pair in 'dangling_num 123/MISSING' '123/MISSING dangling_num'; do
        read -r out_arg md_arg <<< "$pair"
        set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
        [[ "$rc" -eq 2 ]] || fail "expected exit 2 for numeric-dir dangling+case --gate-dir ($out_arg/$md_arg), got $rc"
        set +e; "$CLI" --gate --candidate "$TMP/c_clean.json" --receipts "$TMP/rcpts_array.json" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
        [[ "$rc" -eq 2 ]] || fail "expected exit 2 for numeric-dir dangling+case --gate ($out_arg/$md_arg), got $rc"
        [[ -L dangling_num && ! -e 123/missing && ! -e 123/MISSING ]] || fail "dangling_num altered for $out_arg/$md_arg"
      done

      "$PY" - "$CLI" "$TMP/c_clean.json" "$TMP/rcpts_pass" "$TMP/rcpts_array.json" <<'PY'
import os, subprocess, sys
cli, cand, rdir, rarr = sys.argv[1:5]
for link_name, target, alias in (
    ('dangling_uni', 'r\u00e9sum\u00e9', 'R\u00c9SUM\u00c9'),
    ('dangling_nfd', 'caf\u00e9', 'cafe\u0301'),
):
    os.symlink(target, link_name)
    for out_arg, md_arg in ((link_name, alias), (alias, link_name)):
        for mode_args in (('--gate-dir', '--receipt-dir', rdir), ('--gate', '--receipts', rarr)):
            res = subprocess.run([cli, mode_args[0], '--candidate', cand, mode_args[1], mode_args[2], '--out', out_arg, '--markdown', md_arg], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if not (res.returncode == 2): raise SystemExit(str((link_name, out_arg, md_arg, mode_args[0], res.returncode)))
            if not (os.path.islink(link_name)): raise SystemExit(str(link_name))
            if not (not os.path.exists(target) and (not os.path.exists(alias))): raise SystemExit(str((link_name, target, alias)))
PY

      ln -s unwritten linkA
      ln -s UNWRITTEN linkB
      for pair in 'linkA linkB' 'linkB linkA'; do
        read -r out_arg md_arg <<< "$pair"
        set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
        [[ "$rc" -eq 2 ]] || fail "expected exit 2 for dual dangling symlinks --gate-dir ($out_arg/$md_arg), got $rc"
        set +e; "$CLI" --gate --candidate "$TMP/c_clean.json" --receipts "$TMP/rcpts_array.json" --out "$out_arg" --markdown "$md_arg" >/dev/null 2>&1; rc=$?; set -e
        [[ "$rc" -eq 2 ]] || fail "expected exit 2 for dual dangling symlinks --gate ($out_arg/$md_arg), got $rc"
        [[ -L linkA && -L linkB && ! -e unwritten && ! -e UNWRITTEN ]] || fail "dual dangling symlinks altered for $out_arg/$md_arg"
      done
    else
      "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out case --markdown CASE >/dev/null
      [[ -f case && -f CASE ]] || fail 'case-sensitive distinct outputs were not created'
      for pair in 'dangling_cs MISSING_CS' 'MISSING_CS dangling_cs'; do
        read -r out_arg md_arg <<< "$pair"
        rm -f dangling_cs missing_cs MISSING_CS
        ln -s missing_cs dangling_cs
        "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out "$out_arg" --markdown "$md_arg" >/dev/null
        [[ -f dangling_cs && -f MISSING_CS ]] || fail "case-sensitive --gate-dir outputs missing for $out_arg/$md_arg"
        rm -f dangling_cs missing_cs MISSING_CS
        ln -s missing_cs dangling_cs
        "$CLI" --gate --candidate "$TMP/c_clean.json" --receipts "$TMP/rcpts_array.json" --out "$out_arg" --markdown "$md_arg" >/dev/null
        [[ -f dangling_cs && -f MISSING_CS ]] || fail "case-sensitive --gate outputs missing for $out_arg/$md_arg"
      done
      rm -f linkA_cs linkB_cs unwritten_cs UNWRITTEN_CS
      ln -s unwritten_cs linkA_cs
      ln -s UNWRITTEN_CS linkB_cs
      "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" --out linkA_cs --markdown linkB_cs >/dev/null
      [[ -f linkA_cs && -f linkB_cs ]] || fail 'case-sensitive distinct dangling symlinks were not written'
    fi
  )

  cp "$TMP/rcpts_pass/01_junit.json" "$TMP/rcpts_pass/02_review.json" "$TMP/rcpts_stale/"
  cp "$TMP/gh_stale.json" "$TMP/rcpts_stale/03_gh.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_stale" --markdown "$TMP/rep_stale.md" >/dev/null; rc=$?; set -e
  [[ "$rc" -eq 3 ]] || fail "expected exit 3 for stale dir, got $rc"
  grep -Fq '**Decision:** HOLD' "$TMP/rep_stale.md" || fail 'stale markdown missing HOLD'
  grep -Fq 'WrongRevisionStale' "$TMP/rep_stale.md" || fail 'stale markdown missing WrongRevisionStale'

  "$PY" "$A" run-junit --repo "$repo" --project-id fictional-service --check-id unit-tests --producer junit \
    --source-origin local-ci-demo --junit-out "$TMP/e2e_fail.xml" --artifact-ref '/Users/example-dev/junit.xml' \
    --out "$TMP/rcpts_fail/01_junit.json" -- \
    "$PY" -c "import shutil, sys; shutil.copyfile(sys.argv[1], sys.argv[2]); sys.exit(1)" "$AD/junit_fail.xml" "$TMP/e2e_fail.xml"
  cp "$TMP/rcpts_pass/02_review.json" "$TMP/rcpts_pass/03_gh.json" "$TMP/rcpts_fail/"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_fail" --markdown "$TMP/rep_fail.md" >/dev/null; rc=$?; set -e
  [[ "$rc" -eq 1 ]] || fail "expected exit 1 for fail dir, got $rc"
  grep -Fq '**Decision:** BLOCK' "$TMP/rep_fail.md" || fail 'fail markdown missing BLOCK'
  grep -Fq 'CheckFailed' "$TMP/rep_fail.md" || fail 'fail markdown missing CheckFailed'
  for s in 'ghp_FAKE00000000000000000000000000000000' 'alice@example.invalid' '/Users/example-dev/secret-repo/app.py'; do
    if grep -Fq "$s" "$TMP/rep_fail.md"; then fail "privacy leak in markdown report: $s"; fi
  done

  # H1 end-to-end: nested failing JUnit suite & nested testsuites wrapper block CLI gate when execution-bound
  "$PY" "$A" run-junit --repo "$repo" --project-id fictional-service --check-id unit-tests --producer junit \
    --source-origin local-ci-demo --junit-out "$TMP/e2e_nested_fail.xml" \
    --out "$TMP/rcpts_nested/01_junit.json" -- \
    "$PY" -c "import shutil, sys; shutil.copyfile(sys.argv[1], sys.argv[2]); sys.exit(1)" "$TMP/nested_fail.xml" "$TMP/e2e_nested_fail.xml"
  cp "$TMP/rcpts_pass/02_review.json" "$TMP/rcpts_pass/03_gh.json" "$TMP/rcpts_nested/"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_nested" >/dev/null; rc=$?; set -e
  [[ "$rc" -eq 1 ]] || fail "expected exit 1 for nested failing JUnit dir, got $rc"
  "$PY" "$A" run-junit --repo "$repo" --project-id fictional-service --check-id unit-tests --producer junit \
    --source-origin local-ci-demo --junit-out "$TMP/e2e_nested_ts_fail.xml" \
    --out "$TMP/rcpts_nested/01_junit.json" -- \
    "$PY" -c "import shutil, sys; shutil.copyfile(sys.argv[1], sys.argv[2]); sys.exit(1)" "$TMP/nested_ts_fail.xml" "$TMP/e2e_nested_ts_fail.xml"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_nested" >/dev/null; rc=$?; set -e
  [[ "$rc" -eq 1 ]] || fail "expected exit 1 for nested testsuites wrapper failure, got $rc"

  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_empty" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 3 ]] || fail "expected exit 3 for empty receipt dir, got $rc"

  ln -s "$TMP/rcpts_pass/01_junit.json" "$TMP/rcpts_sym/01_link.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_sym" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for symlink receipt entry, got $rc"

  mkdir -p "$TMP/rcpts_pass/notes" "$TMP/rcpts_jsondir/ignored.json" "$TMP/rcpts_hidden_fail" "$TMP/rcpts_sym_hidden"
  printf 'ignored\n' > "$TMP/rcpts_pass/.DS_Store"
  cp "$TMP/rcpts_pass"/*.json "$TMP/rcpts_jsondir/"
  "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_pass" >/dev/null
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_jsondir" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for .json directory entry, got $rc"

  # Hidden .json receipts and hidden .json symlinks must NOT be ignored
  cp "$TMP/rcpts_pass"/*.json "$TMP/rcpts_hidden_fail/"
  cp "$TMP/rcpts_fail/01_junit.json" "$TMP/rcpts_hidden_fail/.failed.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_hidden_fail" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 1 ]] || fail "expected exit 1 for hidden failing .failed.json receipt, got $rc"
  ln -s "$TMP/rcpts_pass/01_junit.json" "$TMP/rcpts_sym_hidden/.01_link.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_clean.json" --receipt-dir "$TMP/rcpts_sym_hidden" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 2 ]] || fail "expected exit 2 for hidden symlink .01_link.json, got $rc"

  # End-to-end regressions: swapped/hardlinked --junit-out HOLDs, optimized assert False BLOCKs,
  # and --gate-bundle agrees with observation priority for duplicate+malformed receipts
  printf '{"project_id":"fictional-service","source_origin":"local-ci-demo","required_checks":[{"check_id":"unit-tests","kind":"test","allowed_producers":["junit"]}]}\n' > "$TMP/unit_only_policy.json"
  "$PY" "$A" candidate --repo "$TMP/swap_repo" --policy "$TMP/unit_only_policy.json" --out "$TMP/c_swap.json"
  mkdir -p "$TMP/rcpts_swap_xml" "$TMP/rcpts_hl_xml" "$TMP/rcpts_opt_fail"
  cp "$TMP/swap_xml_receipt.json" "$TMP/rcpts_swap_xml/01_junit.json"
  cp "$TMP/hl_xml_receipt.json" "$TMP/rcpts_hl_xml/01_junit.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_swap.json" --receipt-dir "$TMP/rcpts_swap_xml" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 3 ]] || fail "expected exit 3 (HOLD) for parent-swapped --junit-out, got $rc"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_swap.json" --receipt-dir "$TMP/rcpts_hl_xml" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 3 ]] || fail "expected exit 3 (HOLD) for hardlinked --junit-out, got $rc"

  "$PY" "$A" candidate --repo "$TMP/opt_repo" --policy "$TMP/unit_only_policy.json" --out "$TMP/c_opt.json"
  cp "$TMP/opt_rj1.json" "$TMP/rcpts_opt_fail/01_junit.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_opt.json" --receipt-dir "$TMP/rcpts_opt_fail" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 1 ]] || fail "expected exit 1 (BLOCK) for PYTHONOPTIMIZE=1 assert False, got $rc"

  "$PY" - "$TMP/prio_bundle.json" <<'PY'
import json, pathlib, sys
cand = {
    'schema_version': 1,
    'project_id': 'fictional-ledger',
    'candidate_revision': 'rev2',
    'working_tree_clean': True,
    'source_origin': 'test',
    'required_checks': [{'check_id': 'unit-tests', 'kind': 'test', 'allowed_producers': ['junit']}],
}
r_pass = {
    'schema_version': 1, 'receipt_id': 'r1', 'check_id': 'unit-tests', 'kind': 'test',
    'status': 'passed', 'project_id': 'fictional-ledger', 'revision': 'rev2',
    'working_tree_clean': True, 'producer': 'junit', 'source_origin': 'test',
    'origin': 'test', 'recorded_at_utc': '2026-12-27T00:00:00Z',
    'summary': 'ok', 'artifact_ref': 'a.xml',
}
r_bad_ts = dict(r_pass, recorded_at_utc='not-a-timestamp')
bundle = {
    'schema_version': 1,
    'bundle_title': 'priority test',
    'source_origin': 'test',
    'disclaimer': 'synthetic',
    'cases': [{
        'case_id': 'dup_plus_bad_ts',
        'title': 'dup plus bad ts',
        'description': 'priority agreement',
        'origin_label': 'test',
        'expected_decision': 'Hold',
        'expected_exit_code': 3,
        'candidate': cand,
        'receipts': [r_pass, r_bad_ts],
    }],
}
pathlib.Path(sys.argv[1]).write_text(json.dumps(bundle), encoding='utf-8')
PY
  "$CLI" --gate-bundle "$TMP/prio_bundle.json" --out "$TMP/prio_summary.json" >/dev/null
  "$PY" - "$TMP/prio_summary.json" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1], encoding='utf-8'))
if len(rows) != 1 or rows[0]['primary_reason'] != 'MalformedReceipt' or not rows[0]['matches_expected']:
    raise SystemExit(f'bundle priority mismatch: {rows}')
PY

  # End-to-end regressions: symlink/.. failing rerun BLOCKs and wrapped writer swap BLOCKs
  "$PY" "$A" candidate --repo "$TMP/sym_dotdot/repo" --policy "$TMP/unit_only_policy.json" --out "$TMP/c_sym_dotdot.json"
  mkdir -p "$TMP/rcpts_sym_dotdot" "$TMP/rcpts_wrap_swap"
  cp "$TMP/sym_dotdot/link_b/receipt.json" "$TMP/rcpts_sym_dotdot/01_junit.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_sym_dotdot.json" --receipt-dir "$TMP/rcpts_sym_dotdot" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 1 ]] || fail "expected exit 1 (BLOCK) for symlink/.. failing rerun, got $rc"

  "$PY" "$A" candidate --repo "$TMP/writer_protect/repo" --policy "$TMP/unit_only_policy.json" --out "$TMP/c_writer_protect.json"
  cp "$TMP/writer_protect/wrap_swap_receipt.json" "$TMP/rcpts_wrap_swap/01_junit.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_writer_protect.json" --receipt-dir "$TMP/rcpts_wrap_swap" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 1 ]] || fail "expected exit 1 (BLOCK) for wrapped writer parent swap, got $rc"

  # End-to-end regression: --start-dir a/link/.. executes failing b/test_choice.py and BLOCKs
  "$PY" "$A" candidate --repo "$TMP/discover_dotdot/repo" --policy "$TMP/unit_only_policy.json" --out "$TMP/c_discover_dotdot.json"
  mkdir -p "$TMP/rcpts_discover_dotdot"
  cp "$TMP/discover_dotdot/choice_sym.json" "$TMP/rcpts_discover_dotdot/01_junit.json"
  set +e; "$CLI" --gate-dir --candidate "$TMP/c_discover_dotdot.json" --receipt-dir "$TMP/rcpts_discover_dotdot" >/dev/null 2>&1; rc=$?; set -e
  [[ "$rc" -eq 1 ]] || fail "expected exit 1 (BLOCK) for --start-dir a/link/.. failing test, got $rc"

  ok cli-gate-dir-e2e
fi

echo 'All adapter tests passed.'
