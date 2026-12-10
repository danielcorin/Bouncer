#!/usr/bin/env python3
"""Print what a passing test run ran, from its Xcode result bundle: the counts, the bundle's path, and the test classes
in files this change touches (each with how many of its tests ran, or that it didn't run).

A passing gate used to say nothing about its tests, so agents that added one dug through the gate's copies and result
bundles to learn whether it ran, or ran the whole gate again (three chats on 2026-12-09). `--names` lists every test
with its result, for a closer look.
"""
import json
import os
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

# The test classes in Swift files this change touches, taken as a file's name (FooTests.swift holds FooTests).
try:
    changed = subprocess.run(['git', 'diff', '--name-only', 'HEAD'], capture_output=True, text=True, check=True).stdout.split()
    changed += subprocess.run(['git', 'ls-files', '--others', '--exclude-standard'], capture_output=True, text=True, check=True).stdout.split()
except (subprocess.CalledProcessError, FileNotFoundError):
    sys.exit(0)
ran = {}
for suite, _, _ in cases:
    ran[suite] = ran.get(suite, 0) + 1
touched = sorted({os.path.splitext(os.path.basename(path))[0] for path in changed
                  if path.endswith('Tests.swift') and os.path.basename(path) != 'Tests.swift'})
if touched:
    print('VERIFY TESTS in changed files: ' + ', '.join(
        f'{name} {ran[name]} ran' if name in ran else f"{name} didn't run" for name in touched))
