#!/usr/bin/env python3
"""Print what each failed test asserted, and where, from an Xcode result bundle.
With tests in parallel, xcodebuild names the tests that failed and nothing more: the messages are only in the
bundle, which an isolated gate run deletes with its copy.
"""
import json
import os
import subprocess
import sys

bundle = sys.argv[1]
tests = json.loads(subprocess.check_output(['xcrun', 'xcresulttool', 'get', 'test-results', 'tests', '--path', bundle]))


def failures(node, suite=None, case=None):
    kind = node.get('nodeType')
    if kind == 'Test Suite':
        suite = node['name']
    elif kind == 'Test Case':
        case = node['name']
    elif kind == 'Failure Message':
        place = node.get('sourceLocation') or {}
        where = ''
        if place.get('filePath'):
            where = f"{os.path.relpath(os.path.realpath(place['filePath']), os.path.realpath('.'))}:{place.get('lineNumber')}: "
        yield f"{where}{suite}.{case}: {node['name']}"
    for child in node.get('children', []):
        yield from failures(child, suite, case)


found = [line for node in tests.get('testNodes', []) for line in failures(node)]
if found:
    print(f'{len(found)} test failure{"s" if len(found) > 1 else ""}:')
    print('\n'.join(found))
