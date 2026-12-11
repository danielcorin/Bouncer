#!/usr/bin/env python3
"""Print what a passing test run ran, from its Xcode result bundle: the counts, the bundle's path, and the test classes
in files this change touches (each with how many of its tests ran, or that it didn't run).

A passing gate used to say nothing about its tests, so agents that added one dug through the gate's copies and result
bundles to learn whether it ran, or ran the whole gate again (three chats on 2026-12-09). `--names` lists every test
with its result, for a closer look.
"""
import json
import os
import re
import subprocess
import sys

args = [a for a in sys.argv[1:] if not a.startswith('--')]
if len(args) != 1:
    sys.exit('usage: test-summary.py <bundle.xcresult> [--names]')
bundle = args[0]
tests = json.loads(subprocess.check_output(['xcrun', 'xcresulttool', 'get', 'test-results', 'tests', '--path', bundle]))

cases = []  # (class, test, result)


def walk(node, suite=None):
    kind = node.get('nodeType')
    if kind == 'Test Suite':
        suite = node['name']
    elif kind == 'Test Case':
        cases.append((suite or '?', node['name'], node.get('result', '?')))
        return
    for child in node.get('children', []):
        walk(child, suite)


for node in tests.get('testNodes', []):
    walk(node)

if '--names' in sys.argv:
    for suite, name, result in cases:
        print(f'{suite}.{name} {result}')
    sys.exit(0)

counts = {}
for _, _, result in cases:
    counts[result] = counts.get(result, 0) + 1
classes = {suite for suite, _, _ in cases}
parts = ', '.join(f'{n} {result.lower()}' for result, n in sorted(counts.items(), key=lambda item: -item[1]))
print(f'VERIFY TESTS {parts or "none"} in {len(classes)} classes; bundle {os.path.abspath(bundle)} '
      f'(list them: python3 {os.path.relpath(__file__)} <bundle> --names)')

# The test types declared in Swift test files this change touches, read from each file. A file's name isn't enough:
# a DomainTests.swift holding CalculatorTests had a gate that ran all four of its tests report "DomainTests didn't run"
# (2026-12-10).
try:
    root = subprocess.run(['git', 'rev-parse', '--show-toplevel'], capture_output=True, text=True, check=True).stdout.strip()
    changed = subprocess.run(['git', 'diff', '--name-only', 'HEAD'], capture_output=True, text=True, check=True, cwd=root).stdout.split()
    changed += subprocess.run(['git', 'ls-files', '--others', '--exclude-standard'], capture_output=True, text=True, check=True,
                              cwd=root).stdout.split()
except (subprocess.CalledProcessError, FileNotFoundError):
    sys.exit(0)
ran = {}
for suite, _, _ in cases:
    ran[suite] = ran.get(suite, 0) + 1
# A class, struct, enum, or actor declared at any level (XCTestCase subclasses, Swift Testing suites, nested suites).
# Types that ran no tests (helpers, fixtures) are left out, unless none of the file's types ran.
declaration = re.compile(r'^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|final|open)\s+)*'
                         r'(?:class|struct|enum|actor)\s+(\w+)', re.MULTILINE)
reports = []
for path in sorted(set(changed)):
    if not path.endswith('.swift') or not ('Tests' in path.split('/')[:-1] or path.endswith('Tests.swift')):
        continue
    try:
        with open(os.path.join(root, path), encoding='utf-8') as file:
            types = list(dict.fromkeys(declaration.findall(file.read())))
    except OSError:
        continue  # deleted
    hit = [name for name in types if name in ran]
    if hit:
        reports += [f'{name} {ran[name]} ran' for name in hit]
    elif types:
        reports.append(f"{os.path.basename(path)} didn't run ({', '.join(types)})")
if reports:
    print('VERIFY TESTS in changed files: ' + ', '.join(reports))
