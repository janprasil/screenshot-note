#!/usr/bin/env python3
"""Fails when tests disappear from the test host or test code reaches the app sources."""
import glob, re, sys

# State after the audit of 15 Dec: 61 test functions, 1657 checks.
# PASS prints are counted across the whole test host since --self-test moved out of main.swift (#194): 221.
FLOOR = {'functions': 61, 'checks': 1657, 'passes': 221}

def read(pattern):
    return {p: open(p, encoding='utf-8').read() for p in sorted(glob.glob(pattern, recursive=True))}

tests = read('Sources/ScreenshotNoteTestHost/**/*.swift')
found = {
    'functions': sum(len(re.findall(r'^(?:@MainActor )?func \w+Tests?\(\)', s, re.M)) for s in tests.values()),
    'checks': sum(len(re.findall(r'\bassert\(|\bcheck\(', s)) for s in tests.values()),
    'passes': sum(len(re.findall(r'print\(\s*"PASS:', s)) for s in tests.values()),
}
errors = [f'{k}: {found[k]} < {v}' for k, v in FLOOR.items() if found[k] < v]
for path, source in read('Sources/ScreenshotNote*/**/*.swift').items():
    if path.startswith('Sources/ScreenshotNoteTestHost/'):
        continue
    for marker in (r'^(?:@MainActor )?func \w+Tests?\(\)', r'"--[\w-]*self-test"', r'print\(\s*"PASS:'):
        if re.search(marker, source, re.M):
            errors.append(f'{path}: test code ({marker})')
if '--log' in sys.argv:
    log = open(sys.argv[sys.argv.index('--log') + 1], encoding='utf-8').read().splitlines()
    expected = [line for line in open('tests/expected-passes.txt', encoding='utf-8').read().splitlines() if line]
    ran = set(log)
    errors += [f'not reported: {line}' for line in expected if line not in ran]
    # A new PASS must also be added to expected-passes.txt, otherwise nobody would notice it disappearing later.
    listed = set(expected)
    errors += [f'not in tests/expected-passes.txt: {line}' for line in dict.fromkeys(log)
               if (line.startswith('PASS:') or line.endswith('self-test passed')) and line not in listed]
    errors += [f'duplicate in tests/expected-passes.txt: {line}' for line in sorted(listed) if expected.count(line) > 1]
    found['reported'] = sum(1 for line in log if line.startswith('PASS:') or line.endswith('self-test passed'))
print('Test inventory:', ', '.join(f'{k}={v}' for k, v in found.items()))
if errors:
    sys.exit('\n'.join(errors))
