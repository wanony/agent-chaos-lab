#!/usr/bin/env python3
"""Offline, stdlib-only adapters for Agent Chaos Lab schema-v1 evidence receipts.

Local format normalizer only: makes no network calls, never executes commands
from input files, and provides no cryptographic attestation.
"""
import argparse
import datetime as dt
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import unicodedata
import uuid
import xml.etree.ElementTree as ET

# Single-pass linear-time scrubber so overlapping patterns never double-count
# and unmatched text, repeated keys, repeated paths, or long values stay O(n).
_CRED_NAMES = r'(?:api[_-]?key|access[_-]?token|auth[_-]?token|refresh[_-]?token|token|secret|password|passwd|pwd|private[_-]?key)'
_PROMPT_NAMES = r'(?:raw[_\-\s]?)?(?:system[_\-\s]?|user[_\-\s]?)?prompt'
CRED_KEY_RE = r'(?:"' + _CRED_NAMES + r'"|\'' + _CRED_NAMES + r'\'|' + _CRED_NAMES + r')\s*[:=]'
PROMPT_KEY_RE = r'(?:"' + _PROMPT_NAMES + r'"|\'' + _PROMPT_NAMES + r'\'|' + _PROMPT_NAMES + r')\s*[:=]'
CRED_START_RE = re.compile(CRED_KEY_RE, re.I)
PROMPT_START_RE = re.compile(PROMPT_KEY_RE, re.I)
KEY_START_RE = re.compile(r'(?:' + CRED_KEY_RE + r'|' + PROMPT_KEY_RE + r')', re.I)

PATH_START_RE = re.compile(r'(?:[A-Za-z]:\\users\\|/users/|/home/)(?=[^\s\'"<>|;,\]}])', re.I)
BEARER_PREFIX_RE = re.compile(r'Bearer\s+(?=[^\s,;])', re.I)
BEARER_TOKEN_RE = re.compile(r'[A-Za-z0-9._~+/=-]{8,}')
DQ_VAL_RE = re.compile(r'"(?:\\[\s\S]|[^"\\]|\\$)*"?')
SQ_VAL_RE = re.compile(r"'(?:\\[\s\S]|[^'\\]|\\$)*'?")
PROMPT_CHAR_RE = re.compile(r'["\'\r\n]')
PROMPT_TRAILING_CONT_RE = re.compile(r'(?:[:=]|\bBearer)$', re.I)
NEXT_LINE_DELIM_RE = re.compile(r'\s*[:=]')

BOUNDARY_CHARS = frozenset(']}[{(<>)|&:/=?#+~!')
UNQUOTED_STOP_RE = re.compile(
    r'[\s,;]|'
    r'(?:[^A-Za-z0-9_\s,;](?:'
    + CRED_KEY_RE
    + r'|'
    + PROMPT_KEY_RE
    + r'|Bearer\s+[^\s,;]'
    + r')|[A-Za-z]:\\users\\|/users/|/home/)',
    re.I,
)

TOKEN_START_RE = re.compile(
    r'|'.join([
        r'(?P<cred>' + CRED_KEY_RE + r'\s*)',
        r'(?P<prompt>' + PROMPT_KEY_RE + r'\s*)',
        r'gh[pous]_[A-Za-z0-9_]{16,}',
        r'github_pat_[A-Za-z0-9_]{16,}',
        r'sk-[A-Za-z0-9_-]{12,}',
        r'AKIA[0-9A-Z]{16}',
        r'(?P<bearer>Bearer\s+)',
        r'(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}',
        r'"[A-Za-z]:\\users\\[^"\r\n]*"',
        r'\'[A-Za-z]:\\users\\[^\'\r\n]*\'',
        r'"(?:/users/|/home/)[^"\r\n]*"',
        r'\'(?:/users/|/home/)[^\'\r\n]*\'',
        r'(?P<path>(?:[A-Za-z]:\\users\\|/users/|/home/)(?=[^\s\'"<>|;,\]}]))',
    ]),
    re.I,
)

PATH_STOP_RE = re.compile(
    r'|'.join([
        r'[\r\n\'"<>|;,(){}\[\]]',
        CRED_KEY_RE,
        PROMPT_KEY_RE,
        r'gh[pous]_[A-Za-z0-9_]{16,}',
        r'github_pat_[A-Za-z0-9_]{16,}',
        r'sk-[A-Za-z0-9_-]{12,}',
        r'AKIA[0-9A-Z]{16}',
        r'Bearer\s+(?:"|\'|[A-Za-z0-9._~+/=-]{8,})',
        r'(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}',
        r'(?:[A-Za-z]:\\users\\|/users/|/home/)(?=[^\s\'"<>|;,\]}])',
    ]),
    re.I,
)

VALID_KINDS = {'build', 'test', 'review'}
BAD_GH_CONCLUSIONS = {'failure', 'timed_out', 'cancelled', 'action_required', 'startup_failure'}
UNKNOWN_GH_CONCLUSIONS = {None, '', 'skipped', 'neutral', 'stale'}


def _key_has_value(text: str, start: int) -> bool:
    n = len(text)
    pm = PROMPT_START_RE.match(text, start)
    if pm is not None:
        j = pm.end()
        while j < n and text[j].isspace():
            j += 1
        return j < n
    cm = CRED_START_RE.match(text, start)
    if cm is None:
        return False
    j = cm.end()
    while j < n and text[j].isspace():
        j += 1
    if j >= n or text[j] in ',;':
        return False
    if KEY_START_RE.match(text, j) or PATH_START_RE.match(text, j):
        return False
    if text[j] in ('"', "'"):
        return True
    bm = BEARER_PREFIX_RE.match(text, j)
    if bm is not None:
        k = bm.end()
        if k >= n or KEY_START_RE.match(text, k) or PATH_START_RE.match(text, k) or BEARER_PREFIX_RE.match(text, k):
            return False
        if text[k] in ('"', "'"):
            return True
        return _scan_unquoted_cred(text, k) > k
    return _scan_unquoted_cred(text, j) > j


def _is_relinquish_target(text: str, pos: int) -> bool:
    return pos < len(text) and bool(
        _key_has_value(text, pos) or PATH_START_RE.match(text, pos) or BEARER_PREFIX_RE.match(text, pos)
    )


def _scan_unquoted_cred(text: str, start: int) -> int:
    sm = UNQUOTED_STOP_RE.search(text, start)
    if sm is None:
        return len(text)
    cut = sm.start()
    if cut > start and not text[cut].isspace() and text[cut] not in ',;':
        while cut > start and text[cut - 1] in BOUNDARY_CHARS:
            cut -= 1
    return cut


def _scan_unquoted_path(text: str, start: int) -> int:
    n = len(text)
    pos = start
    paren_depth = 0
    bracket_depth = 0
    brace_depth = 0
    bound = n
    while pos < n:
        sm = PATH_STOP_RE.search(text, pos)
        if sm is None:
            bound = n
            break
        idx = sm.start()
        if sm.end() == idx + 1:
            ch = text[idx]
            if ch == '(':
                paren_depth += 1
                pos = idx + 1
                continue
            if ch == '[':
                bracket_depth += 1
                pos = idx + 1
                continue
            if ch == '{':
                brace_depth += 1
                pos = idx + 1
                continue
            if ch == ')' and paren_depth > 0:
                paren_depth -= 1
                pos = idx + 1
                continue
            if ch == ']' and bracket_depth > 0:
                bracket_depth -= 1
                pos = idx + 1
                continue
            if ch == '}' and brace_depth > 0:
                brace_depth -= 1
                pos = idx + 1
                continue
        bound = idx
        break
    while bound > start and text[bound - 1] in ' \t':
        bound -= 1
    return bound


def _bearer_value_end(text: str, v: int, *, allow_short_unquoted: bool) -> int | None:
    n = len(text)
    if v >= n or _is_relinquish_target(text, v):
        return None
    if text[v] == '"':
        qm = DQ_VAL_RE.match(text, v)
        return qm.end() if qm is not None else None
    if text[v] == "'":
        qm = SQ_VAL_RE.match(text, v)
        return qm.end() if qm is not None else None
    if allow_short_unquoted:
        end = _scan_unquoted_cred(text, v)
        return end if end > v else None
    tm = BEARER_TOKEN_RE.match(text, v)
    if tm is None:
        return None
    end = min(tm.end(), _scan_unquoted_cred(text, v))
    return end if end - v >= 8 else None


def _cred_value_end(text: str, v: int) -> int | None:
    n = len(text)
    if v >= n or _key_has_value(text, v) or PATH_START_RE.match(text, v):
        return None
    if text[v] == '"':
        qm = DQ_VAL_RE.match(text, v)
        return qm.end() if qm is not None else None
    if text[v] == "'":
        qm = SQ_VAL_RE.match(text, v)
        return qm.end() if qm is not None else None
    bm = BEARER_PREFIX_RE.match(text, v)
    if bm is not None:
        return _bearer_value_end(text, bm.end(), allow_short_unquoted=True)
    end = _scan_unquoted_cred(text, v)
    return end if end > v else None


def _scan_prompt_unquoted(text: str, v: int) -> int:
    n = len(text)
    if v >= n:
        return v
    pos = v
    while pos < n:
        m = PROMPT_CHAR_RE.search(text, pos)
        if m is None:
            return n
        idx = m.start()
        ch = text[idx]
        if ch == '"':
            qm = DQ_VAL_RE.match(text, idx)
            pos = qm.end() if qm is not None else idx + 1
            continue
        if ch == "'":
            if idx == v or not text[idx - 1].isalnum():
                qm = SQ_VAL_RE.match(text, idx)
                pos = qm.end() if qm is not None else idx + 1
            else:
                pos = idx + 1
            continue
        t = idx
        while t > v and text[t - 1] in ' \t':
            t -= 1
        nl_end = idx + 2 if (ch == '\r' and idx + 1 < n and text[idx + 1] == '\n') else idx + 1
        if PROMPT_TRAILING_CONT_RE.search(text, max(v, t - 8), t):
            nxt = nl_end
            while nxt < n and text[nxt].isspace():
                nxt += 1
            if nxt < n:
                pos = nxt
                continue
        dm = NEXT_LINE_DELIM_RE.match(text, nl_end)
        if dm is not None:
            pos = dm.end()
            continue
        return idx
    return n


def scrub_text(text: str) -> tuple[str, int]:
    out: list[str] = []
    hits = 0
    pos = 0
    n = len(text)
    while pos < n:
        m = TOKEN_START_RE.search(text, pos)
        if m is None:
            out.append(text[pos:])
            break
        out.append(text[pos:m.start()])
        v = m.end()
        group = m.lastgroup
        if group == 'cred':
            end = _cred_value_end(text, v)
            if end is not None:
                out.append('[REDACTED]')
                hits += 1
                pos = end
            else:
                bm = BEARER_PREFIX_RE.match(text, v)
                if bm is not None and _is_relinquish_target(text, bm.end()):
                    out.append(text[m.start():bm.end()])
                    pos = bm.end()
                else:
                    out.append(text[m.start():v])
                    pos = v
        elif group == 'prompt':
            if v < n and text[v] == '"' and not KEY_START_RE.match(text, v):
                qm = DQ_VAL_RE.match(text, v)
                out.append('[REDACTED]')
                hits += 1
                pos = qm.end() if qm is not None else v
            elif v < n and text[v] == "'" and not KEY_START_RE.match(text, v):
                qm = SQ_VAL_RE.match(text, v)
                out.append('[REDACTED]')
                hits += 1
                pos = qm.end() if qm is not None else v
            else:
                end = _scan_prompt_unquoted(text, v)
                if end > v:
                    out.append('[REDACTED]')
                    hits += 1
                    pos = end
                else:
                    out.append(text[m.start():v])
                    pos = v
        elif group == 'bearer':
            end = _bearer_value_end(text, v, allow_short_unquoted=False)
            if end is not None:
                out.append('[REDACTED]')
                hits += 1
                pos = end
            else:
                out.append(text[m.start():v])
                pos = v
        elif group == 'path':
            end = _scan_unquoted_path(text, v)
            out.append('[REDACTED]')
            hits += 1
            pos = end
        else:
            out.append('[REDACTED]')
            hits += 1
            pos = v
    return ''.join(out), hits


def require_nonempty(value: object, field: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f'{field} must be a non-empty string')
    return value


def reject_sensitive_identity(value: object, field: str) -> str:
    s = require_nonempty(value, field)
    if any(ch in s for ch in ('\r', '\n', '\t')):
        raise ValueError(f'{field} must not contain control whitespace')
    _, hits = scrub_text(s)
    if hits > 0:
        raise ValueError(f'{field} contains sensitive email, path, token, or prompt material')
    return s


def validate_revision_token(value: object, field: str) -> str:
    s = reject_sensitive_identity(value, field)
    if not re.fullmatch(r'[A-Za-z0-9._-]{4,128}', s):
        raise ValueError(f'{field} must be a safe revision identifier matching [A-Za-z0-9._-]{{4,128}}')
    return s


def git_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env.update(
        GIT_CONFIG_NOSYSTEM='1',
        GIT_CONFIG_GLOBAL=os.devnull,
        GIT_TERMINAL_PROMPT='0',
        GIT_OPTIONAL_LOCKS='0',
    )
    return env


def inspect_git_repo(repo_path: str) -> tuple[str, bool]:
    def git(*args: str) -> str:
        return subprocess.run(
            ['git', '--no-optional-locks', '-C', str(repo_path), *args],
            env=git_env(),
            check=True,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        ).stdout.strip()

    revision = validate_revision_token(git('rev-parse', 'HEAD'), 'git HEAD')
    status_out = git(
        '-c', 'status.showUntrackedFiles=normal',
        '-c', 'diff.ignoreSubmodules=none',
        'status', '--porcelain=v1', '--untracked-files=normal', '--ignore-submodules=none',
    )
    clean = not bool(status_out)
    return revision, clean


def parse_timestamp(value: str | None) -> str:
    if value is None:
        return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).strftime('%Y-%m-%dT%H:%M:%SZ')
    m = re.fullmatch(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?Z', value)
    if not m:
        raise ValueError('recorded-at must be RFC-3339 UTC (YYYY-MM-DDTHH:MM:SS[.frac]Z)')
    dt.datetime.strptime(m.group(1), '%Y-%m-%dT%H:%M:%S')
    return value


def no_duplicate_keys_hook(pairs: list[tuple[str, object]]) -> dict[str, object]:
    obj: dict[str, object] = {}
    for key, val in pairs:
        if key in obj:
            raise ValueError(f'duplicate JSON object key: {key}')
        obj[key] = val
    return obj


def dump_json(path: str, value: object) -> None:
    out_path = Path(path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(value, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')


def load_json(path: str) -> object:
    raw = Path(path).read_text(encoding='utf-8')
    return json.loads(raw, object_pairs_hook=no_duplicate_keys_hook)


def parse_nonneg_int(val: object, field: str) -> int:
    if isinstance(val, bool):
        raise ValueError(f'{field} must be a non-negative integer')
    if isinstance(val, int):
        if val < 0:
            raise ValueError(f'{field} must be non-negative')
        return val
    if isinstance(val, str) and re.fullmatch(r'\d+', val.strip()):
        return int(val.strip())
    raise ValueError(f'{field} must be a non-negative integer')


def parse_json_nonneg_int(val: object, field: str) -> int:
    if isinstance(val, bool) or not isinstance(val, int) or val < 0:
        raise ValueError(f'{field} must be a non-negative JSON integer')
    return val


def build_receipt(
    args: argparse.Namespace,
    *,
    kind: str,
    status: str,
    project: str,
    revision: str,
    clean: bool,
    summary: str,
    default_artifact: str = '',
    default_origin: str = 'offline-adapter',
    extra_redactions: int = 0,
    summary_already_scrubbed: bool = False,
) -> dict[str, object]:
    check_id = reject_sensitive_identity(args.check_id, '--check-id')
    producer = reject_sensitive_identity(args.producer, '--producer')
    source_origin = reject_sensitive_identity(args.source_origin, '--source-origin')
    project_id = reject_sensitive_identity(project, 'project_id')
    rev = validate_revision_token(revision, 'revision')
    receipt_id = reject_sensitive_identity(args.receipt_id, '--receipt-id') if args.receipt_id is not None else str(uuid.uuid4())
    raw_origin = getattr(args, 'origin', None)
    origin = reject_sensitive_identity(raw_origin, '--origin') if raw_origin is not None else default_origin

    if summary_already_scrubbed:
        clean_summary, n_sum = summary, 0
    else:
        clean_summary, n_sum = scrub_text(summary)
    raw_artifact = args.artifact_ref if args.artifact_ref is not None else default_artifact
    clean_artifact, n_art = scrub_text(raw_artifact)
    redactions = extra_redactions + n_sum + n_art
    if redactions > 0:
        clean_summary = f'{clean_summary} (redacted {redactions} sensitive token(s)/path(s))'

    return {
        'schema_version': 1,
        'receipt_id': receipt_id,
        'check_id': check_id,
        'kind': kind,
        'status': status,
        'project_id': project_id,
        'revision': rev,
        'working_tree_clean': bool(clean),
        'producer': producer,
        'source_origin': source_origin,
        'origin': origin,
        'recorded_at_utc': parse_timestamp(args.recorded_at),
        'summary': clean_summary,
        'artifact_ref': clean_artifact,
    }


def add_common_receipt_args(p: argparse.ArgumentParser, *, allow_origin: bool = True) -> None:
    p.add_argument('--check-id', required=True)
    p.add_argument('--producer', required=True)
    p.add_argument('--source-origin', required=True)
    p.add_argument('--out', required=True)
    p.add_argument('--receipt-id')
    if allow_origin:
        p.add_argument('--origin')
    p.add_argument('--artifact-ref')
    p.add_argument('--recorded-at')


def parse_bool(raw: str) -> bool:
    if raw not in ('true', 'false'):
        raise argparse.ArgumentTypeError('expected true or false')
    return raw == 'true'


def cmd_candidate(args: argparse.Namespace) -> None:
    policy = load_json(args.policy)
    if not isinstance(policy, dict):
        raise ValueError('policy must be a JSON object')
    expected_keys = {'project_id', 'source_origin', 'required_checks'}
    if set(policy.keys()) != expected_keys:
        raise ValueError('policy has unknown or missing keys')
    project_id = reject_sensitive_identity(policy['project_id'], 'policy.project_id')
    source_origin = reject_sensitive_identity(policy['source_origin'], 'policy.source_origin')
    checks = policy['required_checks']
    if not isinstance(checks, list) or not checks:
        raise ValueError('policy.required_checks must be a non-empty array')

    seen_ids: set[str] = set()
    normalized_checks: list[dict[str, object]] = []
    for item in checks:
        if not isinstance(item, dict):
            raise ValueError('required check entry must be an object')
        if set(item.keys()) != {'check_id', 'kind', 'allowed_producers'}:
            raise ValueError('required check has unknown or missing keys')
        check_id = reject_sensitive_identity(item['check_id'], 'required_check.check_id')
        if check_id in seen_ids:
            raise ValueError(f'duplicate check_id in policy: {check_id}')
        seen_ids.add(check_id)
        kind = item['kind']
        if not isinstance(kind, str) or kind not in VALID_KINDS:
            raise ValueError(f'invalid required check kind: {kind!r}')
        producers = item['allowed_producers']
        if not isinstance(producers, list):
            raise ValueError('allowed_producers must be an array of non-empty strings')
        clean_producers = [reject_sensitive_identity(pr, 'allowed_producers[]') for pr in producers]
        normalized_checks.append({
            'check_id': check_id,
            'kind': kind,
            'allowed_producers': clean_producers,
        })

    rev, clean = inspect_git_repo(args.repo)
    candidate = {
        'schema_version': 1,
        'project_id': project_id,
        'candidate_revision': rev,
        'working_tree_clean': clean,
        'source_origin': source_origin,
        'required_checks': normalized_checks,
    }
    dump_json(args.out, candidate)


def collect_junit_counts(elem: ET.Element) -> tuple[int, int, int, int]:
    attr_t = parse_nonneg_int(elem.attrib['tests'], f'{elem.tag}.tests') if 'tests' in elem.attrib else None
    attr_f = parse_nonneg_int(elem.attrib['failures'], f'{elem.tag}.failures') if 'failures' in elem.attrib else None
    attr_e = parse_nonneg_int(elem.attrib['errors'], f'{elem.tag}.errors') if 'errors' in elem.attrib else None
    attr_s = parse_nonneg_int(elem.attrib['skipped'], f'{elem.tag}.skipped') if 'skipped' in elem.attrib else None
    if attr_t is not None and attr_s is not None and attr_s > attr_t:
        raise ValueError(f'inconsistent JUnit counts on <{elem.tag}>: skipped exceeds tests')

    child_suites = [c for c in elem if c.tag in ('testsuite', 'testsuites')]
    sub_t = 0
    sub_f = 0
    sub_e = 0
    sub_s = 0
    for child_suite in child_suites:
        ct, cf, ce, cs = collect_junit_counts(child_suite)
        sub_t += ct
        sub_f += cf
        sub_e += ce
        sub_s += cs

    direct_cases = elem.findall('testcase')
    direct_tests = len(direct_cases)
    direct_failures = sum(len(tc.findall('failure')) for tc in direct_cases) + len(elem.findall('failure'))
    direct_errors = sum(len(tc.findall('error')) for tc in direct_cases) + len(elem.findall('error'))
    direct_skipped = sum(len(tc.findall('skipped')) for tc in direct_cases) + len(elem.findall('skipped'))

    has_children = bool(child_suites) or bool(direct_cases)
    observed_t = sub_t + direct_tests
    observed_f = sub_f + direct_failures
    observed_e = sub_e + direct_errors
    observed_s = sub_s + direct_skipped

    if has_children and attr_t is not None and attr_t != observed_t:
        raise ValueError(f'inconsistent JUnit tests attribute on <{elem.tag}>: declared {attr_t}, observed {observed_t}')
    if elem.tag == 'testsuites' and not has_children and (attr_t or 0) > 0:
        raise ValueError('inconsistent JUnit counts: <testsuites> declares tests without any testsuite or testcase')

    tests = max(attr_t if attr_t is not None else 0, observed_t)
    failures = max(attr_f if attr_f is not None else 0, observed_f)
    errors = max(attr_e if attr_e is not None else 0, observed_e)
    skipped = max(attr_s if attr_s is not None else 0, observed_s)
    if skipped > tests:
        raise ValueError(f'inconsistent JUnit counts on <{elem.tag}>: skipped exceeds tests')
    return tests, failures, errors, skipped


def _is_within_dir(path: Path, directory: Path) -> bool:
    try:
        path.relative_to(directory)
        return True
    except ValueError:
        return False


def _path_is_within_dir_fs(path: Path, root_dir: Path) -> bool:
    root_real = Path(os.path.realpath(str(root_dir)))
    root_norm = Path(os.path.normcase(str(root_real)))
    for candidate_str in (os.path.abspath(str(path)), os.path.realpath(str(path))):
        cur = Path(candidate_str)
        if _is_within_dir(Path(os.path.normcase(candidate_str)), root_norm):
            return True
        if os.path.exists(root_dir):
            for anc in (cur, *cur.parents):
                if os.path.exists(anc):
                    try:
                        if os.path.samefile(anc, root_dir):
                            return True
                    except OSError:
                        pass
    return False


def git_repo_roots(repo_path: str) -> list[Path]:
    repo_real = Path(repo_path).resolve()
    candidates: list[Path] = [repo_real]
    for git_args in (
        ('rev-parse', '--show-toplevel'),
        ('rev-parse', '--path-format=absolute', '--git-dir'),
        ('rev-parse', '--path-format=absolute', '--git-common-dir'),
    ):
        proc = subprocess.run(
            ['git', '--no-optional-locks', '-C', str(repo_path), *git_args],
            env=git_env(),
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if proc.returncode == 0:
            raw_bytes = proc.stdout[:-1] if proc.stdout.endswith(b'\n') else proc.stdout
            if raw_bytes:
                p = Path(os.fsdecode(raw_bytes))
                if not p.is_absolute():
                    p = repo_real / p
                candidates.append(p.resolve())
    roots: list[Path] = []
    for cand in candidates:
        if any(os.path.exists(cand) and os.path.exists(existing) and os.path.samefile(cand, existing) for existing in roots):
            continue
        if cand not in roots:
            roots.append(cand)
    return roots


def _validate_run_output_path(raw_path: str, flag_name: str, protected_roots: list[Path]) -> None:
    if not raw_path or raw_path.endswith((os.sep, os.altsep or os.sep)) or os.path.basename(raw_path) in ('', '.', '..'):
        raise ValueError(f'{flag_name} must be a file path, not a directory')
    if os.path.islink(raw_path):
        raise ValueError(f'{flag_name} must not be a symlink')
    if os.path.isdir(raw_path):
        raise ValueError(f'{flag_name} must not be a directory')
    if os.path.lexists(raw_path) and not stat.S_ISREG(os.lstat(raw_path).st_mode):
        raise ValueError(f'{flag_name} must be a regular non-symlink file')
    target_path = Path(raw_path)
    for root in protected_roots:
        if _path_is_within_dir_fs(target_path, root):
            raise ValueError(f'{flag_name} must not resolve inside the repository worktree or git directory')


def _split_existing_ancestor(path_str: str) -> tuple[Path, list[str]]:
    cur = Path(os.path.realpath(path_str))
    tail: list[str] = []
    while not cur.exists() and cur != cur.parent:
        tail.append(cur.name)
        cur = cur.parent
    tail.reverse()
    return cur, tail


def _paths_alias(path_a: str, path_b: str) -> bool:
    if os.path.exists(path_a) and os.path.exists(path_b):
        try:
            if os.path.samefile(path_a, path_b):
                return True
        except OSError:
            pass
    real_a = os.path.realpath(path_a)
    real_b = os.path.realpath(path_b)
    if real_a == real_b or os.path.normcase(real_a) == os.path.normcase(real_b):
        return True
    anc_a, tail_a = _split_existing_ancestor(path_a)
    anc_b, tail_b = _split_existing_ancestor(path_b)
    same_anc = anc_a == anc_b
    if not same_anc and anc_a.exists() and anc_b.exists():
        try:
            same_anc = os.path.samefile(anc_a, anc_b)
        except OSError:
            same_anc = False
    if same_anc and len(tail_a) == len(tail_b):
        norm_a = [unicodedata.normalize('NFC', part).casefold() for part in tail_a]
        norm_b = [unicodedata.normalize('NFC', part).casefold() for part in tail_b]
        if norm_a == norm_b:
            return True
    return False


def _resolve_parent_path(raw_file_path: str) -> str:
    raw_parent = os.path.dirname(raw_file_path) or '.'
    return raw_parent if os.path.isabs(raw_parent) else os.path.join(os.getcwd(), raw_parent)


def _plan_parent_dir(raw_file_path: str, flag_name: str, protected_roots: list[Path]) -> tuple[str, str, list[str]]:
    parent_path = _resolve_parent_path(raw_file_path)
    if os.path.exists(parent_path):
        if not os.path.isdir(parent_path):
            raise ValueError(f'{flag_name} parent path is not a directory')
        parent_real = os.path.realpath(parent_path)
        for root in protected_roots:
            if _path_is_within_dir_fs(Path(parent_path), root) or _path_is_within_dir_fs(Path(parent_real), root):
                raise ValueError(f'{flag_name} parent directory must not resolve inside the repository worktree or git directory')
        return parent_path, parent_path, []

    cur = parent_path.rstrip(os.sep) or os.sep
    missing_parts: list[str] = []
    while not os.path.exists(cur):
        head, tail = os.path.split(cur)
        if tail in ('.', '..'):
            raise ValueError(f'{flag_name} parent contains non-existent traversal component')
        if not tail:
            break
        missing_parts.append(tail)
        next_cur = head.rstrip(os.sep) or os.sep
        if next_cur == cur:
            break
        cur = next_cur
    if not os.path.exists(cur) or not os.path.isdir(cur):
        raise ValueError(f'{flag_name} parent path is not a directory')
    cur_real = os.path.realpath(cur)
    for root in protected_roots:
        if _path_is_within_dir_fs(Path(cur), root) or _path_is_within_dir_fs(Path(cur_real), root):
            raise ValueError(f'{flag_name} parent directory must not resolve inside the repository worktree or git directory')
    missing_parts.reverse()
    return parent_path, cur, missing_parts


def _open_verified_dir(raw_file_path: str, flag_name: str, protected_roots: list[Path]) -> tuple[int, str, str, tuple[int, int]]:
    parent_path = _resolve_parent_path(raw_file_path)
    parent_real = os.path.realpath(parent_path)
    for root in protected_roots:
        if _path_is_within_dir_fs(Path(parent_path), root) or _path_is_within_dir_fs(Path(parent_real), root):
            raise ValueError(f'{flag_name} parent directory must not resolve inside the repository worktree or git directory')
    st_path = os.stat(parent_path)
    if not stat.S_ISDIR(st_path.st_mode):
        raise ValueError(f'{flag_name} parent path is not a directory')
    fd = os.open(parent_path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        st_fd = os.fstat(fd)
        if (st_fd.st_dev, st_fd.st_ino) != (st_path.st_dev, st_path.st_ino):
            raise ValueError(f'{flag_name} parent directory changed while opening')
    except Exception:
        os.close(fd)
        raise
    return fd, parent_path, parent_real, (st_fd.st_dev, st_fd.st_ino)


def _unlink_stale_in_dir(dir_fd: int, leaf: str, flag_name: str) -> None:
    try:
        st = os.lstat(leaf, dir_fd=dir_fd)
    except FileNotFoundError:
        return
    if stat.S_ISLNK(st.st_mode):
        raise ValueError(f'{flag_name} must not be a symlink')
    if stat.S_ISDIR(st.st_mode):
        raise ValueError(f'{flag_name} must not be a directory')
    if not stat.S_ISREG(st.st_mode):
        raise ValueError(f'{flag_name} must be a regular non-symlink file')
    os.unlink(leaf, dir_fd=dir_fd)


def _parent_dir_intact(
    parent_abs: str,
    expected_real: str,
    expected_id: tuple[int, int],
    dir_fd: int,
    protected_roots: list[Path],
) -> bool:
    try:
        st_fd = os.fstat(dir_fd)
        if st_fd.st_nlink == 0:
            return False
        st_cur = os.stat(parent_abs)
        cur_real = os.path.realpath(parent_abs)
    except OSError:
        return False
    if (st_fd.st_dev, st_fd.st_ino) != expected_id or (st_cur.st_dev, st_cur.st_ino) != expected_id:
        return False
    if cur_real != expected_real:
        return False
    for root in protected_roots:
        if _path_is_within_dir_fs(Path(parent_abs), root) or _path_is_within_dir_fs(Path(cur_real), root):
            return False
    return True


def _parse_junit_text(raw: str, allow_skipped: bool) -> tuple[str, str, int, tuple[int, int, int, int]]:
    if re.search(r'<!DOCTYPE|<!ENTITY', raw, re.I):
        raise ValueError('DTD and entity declarations are forbidden in JUnit XML')
    root = ET.fromstring(raw)
    if root.tag not in ('testsuite', 'testsuites'):
        raise ValueError('expected <testsuite> or <testsuites> root element')

    tests, failures, errors, skipped = collect_junit_counts(root)
    failures = max(failures, len(root.findall('.//failure')))
    errors = max(errors, len(root.findall('.//error')))

    if failures > 0 or errors > 0:
        status = 'failed'
    elif tests == 0 or skipped >= tests or (skipped > 0 and not allow_skipped):
        status = 'unknown'
    else:
        status = 'passed'

    # Scrub raw message attributes BEFORE truncating so secrets crossing char 160 cannot leak a prefix.
    headlines: list[str] = []
    pre_redactions = 0
    for elem in list(root.findall('.//failure')) + list(root.findall('.//error')):
        raw_msg = ' '.join((elem.get('message') or '').splitlines()).strip()
        if not raw_msg:
            continue
        clean_msg, n_msg = scrub_text(raw_msg)
        pre_redactions += n_msg
        if len(clean_msg) > 160:
            head = clean_msg[:157]
            open_idx = head.rfind('[')
            if open_idx != -1 and '[REDACTED]'.startswith(head[open_idx:]) and ']' not in head[open_idx:]:
                cut = open_idx if open_idx <= 147 else 147
                prev_open = head[:cut].rfind('[')
                if prev_open != -1 and '[REDACTED]'.startswith(head[prev_open:cut]) and ']' not in head[prev_open:cut]:
                    cut = prev_open
                head = head[:cut] + '[REDACTED]'
            clean_msg = head + '...'
        if clean_msg not in headlines:
            headlines.append(clean_msg)
        if len(headlines) >= 3:
            break

    summary_body = f'JUnit: {tests} tests, {failures} failures, {errors} errors, {skipped} skipped.'
    if headlines:
        summary_body = f"{summary_body} {'; '.join(headlines)}"
    return status, summary_body, pre_redactions, (tests, failures, errors, skipped)


def _parse_junit_file(junit_path: str, allow_skipped: bool) -> tuple[str, str, int, tuple[int, int, int, int]]:
    return _parse_junit_text(Path(junit_path).read_text(encoding='utf-8'), allow_skipped)


def cmd_from_junit(args: argparse.Namespace) -> None:
    status, summary_body, pre_redactions, _ = _parse_junit_file(args.junit, args.allow_skipped)
    # Never stamp live HEAD or emit 'passed' for an imported pre-existing JUnit file.
    if status != 'failed':
        status = 'unknown'
    summary = f'Unbound JUnit import (revision not captured at execution): {summary_body}'

    rcpt = build_receipt(
        args,
        kind='test',
        status=status,
        project=args.project_id,
        revision='unbound-imported-junit',
        clean=False,
        summary=summary,
        default_artifact=args.junit,
        default_origin='unbound-imported-junit',
        extra_redactions=pre_redactions,
        summary_already_scrubbed=True,
    )
    dump_json(args.out, rcpt)


def cmd_run_junit(args: argparse.Namespace) -> None:
    cmd = list(args.command)
    if cmd and cmd[0] == '--':
        cmd = cmd[1:]
    if not cmd:
        raise ValueError('run-junit requires a non-empty command after --')

    repo_real = Path(args.repo).resolve()
    if not repo_real.is_dir():
        raise ValueError(f'--repo is not a directory: {args.repo}')

    protected_roots = git_repo_roots(args.repo)
    rev_before, clean_before = inspect_git_repo(args.repo)

    project = args.project_id if args.project_id is not None else repo_real.name
    reject_sensitive_identity(args.check_id, '--check-id')
    reject_sensitive_identity(args.producer, '--producer')
    reject_sensitive_identity(args.source_origin, '--source-origin')
    reject_sensitive_identity(project, 'project_id')
    if args.receipt_id is not None:
        reject_sensitive_identity(args.receipt_id, '--receipt-id')
    if getattr(args, 'origin', None) is not None:
        reject_sensitive_identity(args.origin, '--origin')
    parse_timestamp(args.recorded_at)

    junit_out = args.junit_out
    if not os.path.isabs(junit_out):
        raise ValueError('--junit-out must be an absolute path outside the repository')
    _validate_run_output_path(junit_out, '--junit-out', protected_roots)
    _validate_run_output_path(args.out, '--out', protected_roots)

    if _paths_alias(junit_out, args.out):
        raise ValueError('--junit-out must not alias --out')

    # Plan and validate both missing parent dirs before creating anything, then re-verify before opening dir_fds.
    junit_plan = _plan_parent_dir(junit_out, '--junit-out', protected_roots)
    out_plan = _plan_parent_dir(args.out, '--out', protected_roots)
    for _, base_dir, parts in (junit_plan, out_plan):
        cur_dir = base_dir
        for part in parts:
            cur_dir = os.path.join(cur_dir, part)
            if not os.path.exists(cur_dir):
                os.mkdir(cur_dir)
    _validate_run_output_path(junit_out, '--junit-out', protected_roots)
    _validate_run_output_path(args.out, '--out', protected_roots)
    if _paths_alias(junit_out, args.out):
        raise ValueError('--junit-out must not alias --out')

    junit_leaf = os.path.basename(junit_out)
    out_leaf = os.path.basename(args.out)
    junit_parent_fd: int | None = None
    out_parent_fd: int | None = None
    try:
        junit_parent_fd, junit_parent_abs, junit_parent_real, junit_parent_id = _open_verified_dir(
            junit_out, '--junit-out', protected_roots
        )
        out_parent_fd, out_parent_abs, out_parent_real, out_parent_id = _open_verified_dir(
            args.out, '--out', protected_roots
        )

        # Invalidate stale XML and receipt files before execution so old green output cannot survive a failed rerun.
        _unlink_stale_in_dir(junit_parent_fd, junit_leaf, '--junit-out')
        _unlink_stale_in_dir(out_parent_fd, out_leaf, '--out')

        child_env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_') and k != 'PYTHONOPTIMIZE'}
        proc = subprocess.run(cmd, cwd=str(repo_real), env=child_env, shell=False, check=False)
        rev_after, clean_after = inspect_git_repo(args.repo)

        pre_redactions = 0
        summary_already_scrubbed = False

        if rev_before != rev_after:
            revision = 'unbound-checkout-drift'
            clean = False
            status = 'unknown'
            summary = f'Execution-bound JUnit aborted binding: checkout drifted from {rev_before[:12]} to {rev_after[:12]}.'
        else:
            revision = rev_before
            clean = clean_before and clean_after
            if not _parent_dir_intact(junit_parent_abs, junit_parent_real, junit_parent_id, junit_parent_fd, protected_roots):
                status = 'failed' if proc.returncode != 0 else 'unknown'
                summary = (
                    'Execution-bound JUnit output parent directory changed or resolved inside repository '
                    f'during execution (command exited with code {proc.returncode}).'
                )
            else:
                jfd: int | None = None
                try:
                    jfd = os.open(junit_leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=junit_parent_fd)
                except FileNotFoundError:
                    status = 'failed' if proc.returncode != 0 else 'unknown'
                    summary = f'Execution-bound JUnit output missing (command exited with code {proc.returncode}).'
                except OSError:
                    status = 'failed' if proc.returncode != 0 else 'unknown'
                    summary = f'Execution-bound JUnit output is not a regular non-symlink file (command exited with code {proc.returncode}).'
                else:
                    try:
                        with os.fdopen(jfd, 'rb') as jf:
                            jfd = None
                            fst = os.fstat(jf.fileno())
                            if not stat.S_ISREG(fst.st_mode) or fst.st_nlink != 1 or fst.st_dev != junit_parent_id[0]:
                                status = 'failed' if proc.returncode != 0 else 'unknown'
                                summary = (
                                    'Execution-bound JUnit output is not an unlinked-safe regular single-link file '
                                    f'(command exited with code {proc.returncode}).'
                                )
                            else:
                                raw_xml = jf.read().decode('utf-8')
                                status, summary_body, pre_redactions, _ = _parse_junit_text(raw_xml, args.allow_skipped)
                                summary = f'Execution-bound JUnit (local runner, no cryptographic attestation): {summary_body}'
                                if proc.returncode != 0 and status != 'failed':
                                    status = 'failed'
                                    summary = f'{summary} Command exited with non-zero code {proc.returncode}.'
                                summary_already_scrubbed = True
                    except (ValueError, ET.ParseError, OSError, UnicodeDecodeError):
                        status = 'failed' if proc.returncode != 0 else 'unknown'
                        summary = f'Execution-bound JUnit output malformed or unreadable (command exited with code {proc.returncode}).'
                        pre_redactions = 0
                        summary_already_scrubbed = False
                    finally:
                        if jfd is not None:
                            os.close(jfd)

        rcpt = build_receipt(
            args,
            kind='test',
            status=status,
            project=project,
            revision=revision,
            clean=clean,
            summary=summary,
            default_artifact=junit_out,
            default_origin='execution-bound-local-runner',
            extra_redactions=pre_redactions,
            summary_already_scrubbed=summary_already_scrubbed,
        )
        if not _parent_dir_intact(out_parent_abs, out_parent_real, out_parent_id, out_parent_fd, protected_roots):
            raise ValueError('--out parent directory changed or resolved inside repository during execution')
        try:
            out_fd = os.open(out_leaf, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=out_parent_fd)
        except FileExistsError as exc:
            raise ValueError('--out was created or replaced during command execution') from exc
        with os.fdopen(out_fd, 'w', encoding='utf-8') as f:
            f.write(json.dumps(rcpt, indent=2, ensure_ascii=False) + '\n')
    finally:
        if junit_parent_fd is not None:
            os.close(junit_parent_fd)
        if out_parent_fd is not None:
            os.close(out_parent_fd)


def cmd_from_review(args: argparse.Namespace) -> None:
    summary = require_nonempty(args.summary, '--summary')
    if args.repo:
        rev, clean = inspect_git_repo(args.repo)
        if args.revision is not None and args.revision != rev:
            raise ValueError('--revision conflicts with repository HEAD')
        if args.clean is not None and args.clean != clean:
            raise ValueError('--clean conflicts with repository status')
    else:
        if args.revision is None or args.clean is None:
            raise ValueError('offline mode without --repo requires both --revision and --clean')
        rev = validate_revision_token(args.revision, '--revision')
        clean = args.clean

    rcpt = build_receipt(
        args,
        kind='review',
        status=args.status,
        project=args.project_id,
        revision=rev,
        clean=clean,
        summary=summary,
    )
    dump_json(args.out, rcpt)


def cmd_from_gh_checks(args: argparse.Namespace) -> None:
    data = load_json(args.input)
    declared_total: int | None = None
    if isinstance(data, list):
        runs = data
    elif isinstance(data, dict) and isinstance(data.get('check_runs'), list):
        runs = data['check_runs']
        if 'total_count' in data:
            declared_total = parse_json_nonneg_int(data['total_count'], 'total_count')
    else:
        raise ValueError('input must be a JSON array or an object with a check_runs array')

    shas: set[str] = set()
    missing_sha = False
    for run in runs:
        if not isinstance(run, dict):
            raise ValueError('every check run entry must be a JSON object')
        st = run.get('status')
        if st is not None and not isinstance(st, str):
            raise ValueError('check run status must be a string or null')
        conc = run.get('conclusion')
        if conc is not None and not isinstance(conc, str):
            raise ValueError('check run conclusion must be a string or null')
        head_sha = run.get('head_sha')
        if head_sha is not None and not isinstance(head_sha, str):
            raise ValueError('check run head_sha must be a string or null')
        if isinstance(head_sha, str) and head_sha.strip():
            sha = head_sha.strip()
            if not re.fullmatch(r'[0-9a-fA-F]{6,64}', sha):
                raise ValueError(f'invalid head_sha value: expected 6-64 hex characters')
            shas.add(sha)
        else:
            missing_sha = True

    summary = f'GitHub checks: {len(runs)} run(s).'
    if not runs:
        status = 'unknown'
        rev = 'unknown-head-sha'
        summary += ' No check runs.'
    elif declared_total is not None and declared_total != len(runs):
        status = 'unknown'
        rev = next(iter(shas)) if (not missing_sha and len(shas) == 1) else 'unknown-head-sha'
        summary += f' Incomplete export: total_count={declared_total}, received={len(runs)}.'
    elif missing_sha or len(shas) != 1:
        status = 'unknown'
        rev = 'unknown-head-sha'
        summary += ' Missing or mixed head_sha values.'
    else:
        rev = next(iter(shas))
        if any(r.get('conclusion') in BAD_GH_CONCLUSIONS for r in runs):
            status = 'failed'
        elif any(r.get('status') != 'completed' or r.get('conclusion') in UNKNOWN_GH_CONCLUSIONS for r in runs):
            status = 'unknown'
        elif all(r.get('status') == 'completed' and r.get('conclusion') == 'success' for r in runs):
            status = 'passed'
        else:
            status = 'unknown'

    rcpt = build_receipt(
        args,
        kind='build',
        status=status,
        project=args.project_id,
        revision=rev,
        clean=args.working_tree_clean,
        summary=summary,
        default_artifact=args.input,
    )
    dump_json(args.out, rcpt)


def main() -> int:
    parser = argparse.ArgumentParser(description='Offline schema-v1 receipt adapters for Agent Chaos Lab.')
    sub = parser.add_subparsers(dest='cmd', required=True)

    c = sub.add_parser('candidate')
    c.add_argument('--repo', required=True)
    c.add_argument('--policy', required=True)
    c.add_argument('--out', required=True)

    j = sub.add_parser('from-junit')
    add_common_receipt_args(j, allow_origin=False)
    j.add_argument('--junit', required=True)
    j.add_argument('--project-id', required=True)
    j.add_argument('--allow-skipped', action='store_true')

    rj = sub.add_parser('run-junit')
    add_common_receipt_args(rj)
    rj.add_argument('--repo', required=True)
    rj.add_argument('--project-id')
    rj.add_argument('--junit-out', required=True)
    rj.add_argument('--allow-skipped', action='store_true')
    rj.add_argument('command', nargs=argparse.REMAINDER)

    r = sub.add_parser('from-review')
    add_common_receipt_args(r)
    r.add_argument('--repo')
    r.add_argument('--project-id', required=True)
    r.add_argument('--status', choices=['passed', 'failed', 'interrupted', 'unknown'], required=True)
    r.add_argument('--summary', required=True)
    r.add_argument('--revision')
    r.add_argument('--clean', type=parse_bool)

    g = sub.add_parser('from-gh-checks')
    add_common_receipt_args(g)
    g.add_argument('--project-id', required=True)
    g.add_argument('--input', required=True)
    g.add_argument('--working-tree-clean', type=parse_bool, default=True)

    args = parser.parse_args()
    if args.cmd == 'candidate':
        cmd_candidate(args)
    elif args.cmd == 'from-junit':
        cmd_from_junit(args)
    elif args.cmd == 'run-junit':
        cmd_run_junit(args)
    elif args.cmd == 'from-review':
        cmd_from_review(args)
    else:
        cmd_from_gh_checks(args)
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.CalledProcessError, ET.ParseError, json.JSONDecodeError) as exc:
        print(f'acl_receipt: {exc}', file=sys.stderr)
        sys.exit(2)
