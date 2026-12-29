#!/usr/bin/env python3
"""Stdlib-only unittest runner that emits JUnit XML.

Runs unittest discovery in-process and writes UTF-8 JUnit XML with concise,
escaped single-line messages. Refuses symlink or directory outputs.
"""
import argparse
import importlib
import os
from pathlib import Path
import stat
import sys
import tempfile
import time
import unittest
from xml.sax.saxutils import escape, quoteattr


def _short_single_line(text: str, limit: int = 200) -> str:
    flat = ' '.join((text or '').splitlines()).strip()
    if len(flat) > limit:
        return flat[: limit - 3] + '...'
    return flat


def _format_exc(err) -> tuple[str, str]:
    exc_type, exc_value, _ = err
    type_name = getattr(exc_type, '__name__', str(exc_type))
    detail = _short_single_line(str(exc_value))
    message = f'{type_name}: {detail}' if detail else type_name
    return type_name, _short_single_line(message)


def _split_testcase_id(test: unittest.TestCase) -> tuple[str, str]:
    test_id = test.id()
    if '.' in test_id:
        cls, name = test_id.rsplit('.', 1)
        return cls, name
    return test.__class__.__name__, test_id


class JUnitTestResult(unittest.TextTestResult):
    def __init__(self, stream, descriptions, verbosity):
        super().__init__(stream, descriptions, verbosity)
        self.records: list[dict[str, object]] = []
        self._start_times: dict[str, float] = {}

    def _elapsed(self, test: unittest.TestCase) -> float:
        started = self._start_times.pop(test.id(), None)
        if started is None:
            return 0.0
        return max(0.0, time.monotonic() - started)

    def startTest(self, test: unittest.TestCase) -> None:
        self._start_times[test.id()] = time.monotonic()
        super().startTest(test)

    def addSuccess(self, test: unittest.TestCase) -> None:
        elapsed = self._elapsed(test)
        super().addSuccess(test)
        cls, name = _split_testcase_id(test)
        self.records.append({
            'classname': cls,
            'name': name,
            'time': elapsed,
            'outcome': 'passed',
        })

    def addFailure(self, test: unittest.TestCase, err) -> None:
        elapsed = self._elapsed(test)
        super().addFailure(test, err)
        cls, name = _split_testcase_id(test)
        type_name, message = _format_exc(err)
        self.records.append({
            'classname': cls,
            'name': name,
            'time': elapsed,
            'outcome': 'failure',
            'type': type_name,
            'message': message,
        })

    def addError(self, test: unittest.TestCase, err) -> None:
        elapsed = self._elapsed(test)
        super().addError(test, err)
        cls, name = _split_testcase_id(test)
        type_name, message = _format_exc(err)
        self.records.append({
            'classname': cls,
            'name': name,
            'time': elapsed,
            'outcome': 'error',
            'type': type_name,
            'message': message,
        })

    def addSkip(self, test: unittest.TestCase, reason: str) -> None:
        elapsed = self._elapsed(test)
        super().addSkip(test, reason)
        cls, name = _split_testcase_id(test)
        self.records.append({
            'classname': cls,
            'name': name,
            'time': elapsed,
            'outcome': 'skipped',
            'message': _short_single_line(reason),
        })

    def addExpectedFailure(self, test: unittest.TestCase, err) -> None:
        elapsed = self._elapsed(test)
        super().addExpectedFailure(test, err)
        cls, name = _split_testcase_id(test)
        _, message = _format_exc(err)
        self.records.append({
            'classname': cls,
            'name': name,
            'time': elapsed,
            'outcome': 'skipped',
            'message': _short_single_line(f'expected failure: {message}'),
        })

    def addUnexpectedSuccess(self, test: unittest.TestCase) -> None:
        elapsed = self._elapsed(test)
        super().addUnexpectedSuccess(test)
        cls, name = _split_testcase_id(test)
        self.records.append({
            'classname': cls,
            'name': name,
            'time': elapsed,
            'outcome': 'failure',
            'type': 'UnexpectedSuccess',
            'message': 'Unexpected success',
        })

    def addSubTest(self, test: unittest.TestCase, subtest: unittest.TestCase, err) -> None:
        super().addSubTest(test, subtest, err)
        if err is None:
            return
        cls, name = _split_testcase_id(subtest)
        type_name, message = _format_exc(err)
        outcome = 'failure' if issubclass(err[0], test.failureException) else 'error'
        self.records.append({
            'classname': cls,
            'name': name,
            'time': 0.0,
            'outcome': outcome,
            'type': type_name,
            'message': message,
        })


class JUnitTestRunner(unittest.TextTestRunner):
    resultclass = JUnitTestResult


def render_junit_xml(records: list[dict[str, object]], total_time: float) -> str:
    tests = len(records)
    failures = sum(1 for r in records if r['outcome'] == 'failure')
    errors = sum(1 for r in records if r['outcome'] == 'error')
    skipped = sum(1 for r in records if r['outcome'] == 'skipped')

    lines = [
        '<?xml version="1.0" encoding="utf-8"?>',
        (
            f'<testsuite name="unittest" tests="{tests}" failures="{failures}" '
            f'errors="{errors}" skipped="{skipped}" time="{total_time:.6f}">'
        ),
    ]
    for rec in records:
        cls_attr = quoteattr(str(rec['classname']))
        name_attr = quoteattr(str(rec['name']))
        t_val = float(rec['time'])
        outcome = rec['outcome']
        if outcome == 'passed':
            lines.append(f'  <testcase classname={cls_attr} name={name_attr} time="{t_val:.6f}"/>')
        elif outcome in ('failure', 'error'):
            tag = 'failure' if outcome == 'failure' else 'error'
            type_attr = quoteattr(str(rec.get('type', tag)))
            msg_text = str(rec.get('message', ''))
            msg_attr = quoteattr(msg_text)
            body = escape(msg_text)
            lines.append(f'  <testcase classname={cls_attr} name={name_attr} time="{t_val:.6f}">')
            lines.append(f'    <{tag} type={type_attr} message={msg_attr}>{body}</{tag}>')
            lines.append('  </testcase>')
        else:
            msg_text = str(rec.get('message', ''))
            msg_attr = quoteattr(msg_text)
            lines.append(f'  <testcase classname={cls_attr} name={name_attr} time="{t_val:.6f}">')
            lines.append(f'    <skipped message={msg_attr}/>')
            lines.append('  </testcase>')
    lines.append('</testsuite>')
    return '\n'.join(lines) + '\n'


def validate_junit_out(junit_out: str) -> Path:
    if not junit_out or junit_out.endswith((os.sep, os.altsep or os.sep)) or os.path.basename(junit_out) in ('', '.', '..'):
        raise ValueError('--junit-out must be a file path, not a directory')
    if os.path.islink(junit_out):
        raise ValueError('--junit-out must not be a symlink')
    if os.path.isdir(junit_out):
        raise ValueError('--junit-out must not be a directory')
    if os.path.lexists(junit_out) and not stat.S_ISREG(os.lstat(junit_out).st_mode):
        raise ValueError('--junit-out must be a regular non-symlink file')
    return Path(junit_out)


def _resolve_parent_path(raw_file_path: str) -> str:
    raw_parent = os.path.dirname(raw_file_path) or '.'
    return raw_parent if os.path.isabs(raw_parent) else os.path.join(os.getcwd(), raw_parent)


def _ensure_parent_dir(raw_file_path: str) -> str:
    parent_path = _resolve_parent_path(raw_file_path)
    if os.path.exists(parent_path):
        if not os.path.isdir(parent_path):
            raise ValueError('--junit-out parent path is not a directory')
        return parent_path
    cur = parent_path.rstrip(os.sep) or os.sep
    missing_parts: list[str] = []
    while not os.path.exists(cur):
        head, tail = os.path.split(cur)
        if tail in ('.', '..'):
            raise ValueError('--junit-out parent contains non-existent traversal component')
        if not tail:
            break
        missing_parts.append(tail)
        next_cur = head.rstrip(os.sep) or os.sep
        if next_cur == cur:
            break
        cur = next_cur
    if not os.path.exists(cur) or not os.path.isdir(cur):
        raise ValueError('--junit-out parent path is not a directory')
    missing_parts.reverse()
    for part in missing_parts:
        cur = os.path.join(cur, part)
        if not os.path.exists(cur):
            os.mkdir(cur)
    return parent_path


def _open_verified_dir(raw_file_path: str) -> tuple[int, str, str, tuple[int, int]]:
    parent_path = _resolve_parent_path(raw_file_path)
    parent_real = os.path.realpath(parent_path)
    st_path = os.stat(parent_path)
    if not stat.S_ISDIR(st_path.st_mode):
        raise ValueError('--junit-out parent path is not a directory')
    fd = os.open(parent_path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        st_fd = os.fstat(fd)
        if (st_fd.st_dev, st_fd.st_ino) != (st_path.st_dev, st_path.st_ino):
            raise ValueError('--junit-out parent directory changed while opening')
    except Exception:
        os.close(fd)
        raise
    return fd, parent_path, parent_real, (st_fd.st_dev, st_fd.st_ino)


def _unlink_stale_in_dir(dir_fd: int, leaf: str) -> None:
    try:
        st = os.lstat(leaf, dir_fd=dir_fd)
    except FileNotFoundError:
        return
    if stat.S_ISLNK(st.st_mode):
        raise ValueError('--junit-out must not be a symlink')
    if stat.S_ISDIR(st.st_mode):
        raise ValueError('--junit-out must not be a directory')
    if not stat.S_ISREG(st.st_mode):
        raise ValueError('--junit-out must be a regular non-symlink file')
    os.unlink(leaf, dir_fd=dir_fd)


def _parent_dir_intact(
    parent_path: str,
    expected_real: str,
    expected_id: tuple[int, int],
    dir_fd: int,
) -> bool:
    try:
        st_fd = os.fstat(dir_fd)
        if st_fd.st_nlink == 0:
            return False
        st_cur = os.stat(parent_path)
        cur_real = os.path.realpath(parent_path)
    except OSError:
        return False
    if (st_fd.st_dev, st_fd.st_ino) != expected_id or (st_cur.st_dev, st_cur.st_ino) != expected_id:
        return False
    return cur_real == expected_real


def main() -> int:
    if sys.flags.optimize:
        if os.environ.get('_ACL_JUNIT_NOOPT_REEXEC') == '1':
            raise ValueError('Python optimization (-O / PYTHONOPTIMIZE) cannot be disabled')
        clean_env = {k: v for k, v in os.environ.items() if k != 'PYTHONOPTIMIZE'}
        clean_env['_ACL_JUNIT_NOOPT_REEXEC'] = '1'
        os.execve(sys.executable, [sys.executable, '-B', os.path.realpath(__file__), *sys.argv[1:]], clean_env)
    os.environ.pop('_ACL_JUNIT_NOOPT_REEXEC', None)
    os.environ.pop('PYTHONOPTIMIZE', None)

    parser = argparse.ArgumentParser(description='Run unittest discovery and emit JUnit XML.')
    parser.add_argument('--start-dir', required=True)
    parser.add_argument('--pattern', default='test_*.py')
    parser.add_argument('--junit-out', required=True)
    args = parser.parse_args()

    if not args.start_dir or not os.path.isdir(args.start_dir):
        raise ValueError(f'--start-dir is not a directory: {args.start_dir}')
    start_dir_real = os.path.realpath(args.start_dir)
    if not os.path.isdir(start_dir_real):
        raise ValueError(f'--start-dir is not a directory: {args.start_dir}')
    validate_junit_out(args.junit_out)
    _ensure_parent_dir(args.junit_out)
    leaf = os.path.basename(args.junit_out)
    parent_fd: int | None = None
    try:
        parent_fd, parent_path, parent_real, parent_id = _open_verified_dir(args.junit_out)
        _unlink_stale_in_dir(parent_fd, leaf)

        with tempfile.TemporaryDirectory(prefix='acl-junit-pycache-') as empty_pycache:
            sys.pycache_prefix = empty_pycache
            sys.dont_write_bytecode = True
            os.environ['PYTHONPYCACHEPREFIX'] = empty_pycache
            os.environ['PYTHONDONTWRITEBYTECODE'] = '1'
            importlib.invalidate_caches()
            loader = unittest.TestLoader()
            suite = loader.discover(start_dir=start_dir_real, pattern=args.pattern)
            runner = JUnitTestRunner(stream=sys.stderr, verbosity=1)
            t0 = time.monotonic()
            result = runner.run(suite)
            total_time = max(0.0, time.monotonic() - t0)

        xml_text = render_junit_xml(result.records, total_time)
        if not _parent_dir_intact(parent_path, parent_real, parent_id, parent_fd):
            raise ValueError('--junit-out parent directory changed during test execution')
        try:
            out_fd = os.open(
                leaf,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_NONBLOCK,
                0o644,
                dir_fd=parent_fd,
            )
        except FileExistsError as exc:
            raise ValueError('--junit-out was created or replaced during test execution') from exc
        with os.fdopen(out_fd, 'w', encoding='utf-8') as f:
            f.write(xml_text)
        return 0 if result.wasSuccessful() else 1
    finally:
        if parent_fd is not None:
            os.close(parent_fd)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, OSError) as exc:
        print(f'run_unittest_junit: {exc}', file=sys.stderr)
        sys.exit(2)
