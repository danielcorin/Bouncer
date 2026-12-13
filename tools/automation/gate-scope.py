#!/usr/bin/env python3
"""Which of the gate's slower steps a change can affect, for `verify.sh --scope auto`.

Reads the changed files from stdin, one per line: `app <path>` for a file in the app's repository (relative to the app
folder) and `shared <path>` for one in the monorepo's shared code (relative to the monorepo root: tools/, Packages/).
Prints one line per step that has to run (`run <step>`), and one `why <text>` line saying what decided it.

The answer comes from the app's resolved project spec (`xcodegen dump`): each changed file belongs to the targets whose
sources hold it, a target is affected when one of its own files is or when a target or local package it depends on is,
and a step runs when a target it builds or runs is affected. A file no target holds and no rule below covers (a script,
project.yml, a config file) can affect anything, so it runs every step. The cheap checks (lint, the boundary and
compatibility checks, the target sources and signing checks, the icon, xcodegen) aren't decided here: they always run.

Skipping rests on HEAD having passed every step, which the nightly full gate checks (tools/README.md).
"""
import json
import subprocess
import sys
from pathlib import Path

APP = Path.cwd()
# The monorepo's root, where tools/ and Packages/ really are. Not APP's parent: a worktree's parent is
# `<App>-worktrees/`, whose `tools` and `Packages` are links back here, so a resolved shared path was never under it
# and `--scope auto` crashed in every worktree (2026-12-11).
MONOREPO = (APP / '..' / 'tools').resolve().parent
CONDITIONAL = ['generated', 'verification-fixtures', 'generator', 'automation-package', 'grammars-package',
               'mac-build', 'mac-tests', 'compiler-boundary', 'automation-fixture-build', 'automation', 'scenarios',
               'iphone-build']
# Files no target builds and no step reads: prose.
INERT_PREFIXES = ('docs/',)
INERT_SUFFIXES = ('.md',)
# The gate's own code and the code generator: a change there can change any step.
SHARED_EVERYTHING = ('tools/automation/', 'tools/lib/', 'Packages/AppAutomation/')


def everything(why):
    for step in CONDITIONAL:
        print('run', step)
    print('why', why)
    sys.exit(0)


def spec():
    result = subprocess.run(['mise', 'exec', '--', 'xcodegen', 'dump', '--type', 'json'], capture_output=True, text=True)
    if result.returncode:
        everything('xcodegen dump failed, so every step runs: ' + result.stderr.strip()[:200])
    return json.loads(result.stdout)


def norm(path):
    """A spec path as the change list names it: ('app', path) or ('shared', path)."""
    resolved = (APP / path).resolve()
    try:
        return 'app', str(resolved.relative_to(APP.resolve()))
    except ValueError:
        return 'shared', str(resolved.relative_to(MONOREPO))


def under(path, root):
    return path == root or path.startswith(root.rstrip('/') + '/')


def main():
    changes = [line.split(' ', 1) for line in sys.stdin.read().splitlines() if ' ' in line]
    if not changes:
        print('why no changed files, so only the cheap checks run')
        return
    for side, path in changes:
        if side == 'shared' and path.startswith(SHARED_EVERYTHING):
            everything(f'{path} is the gate or generator code, so every step runs')

    project = spec()
    targets = project['targets']
    generation = json.loads((APP / 'API/generation.json').read_text())
    app = generation['coreModule'].removesuffix('Core')
    cli_name = generation.get('cliName', app.lower())

    # Each target's own files (sources, plus its Info.plist and entitlements) and each local package's folder.
    owned = {}
    for name, target in targets.items():
        paths = []
        for source in target.get('sources', []):
            paths.append(source if isinstance(source, str) else source.get('path'))
        for key in ('info', 'entitlements'):
            if isinstance(target.get(key), dict) and target[key].get('path'):
                paths.append(target[key]['path'])
        owned[name] = [norm(p) for p in paths if p]
    packages = {name: norm(p['path']) for name, p in project.get('packages', {}).items() if 'path' in p}

    affected, packages_hit, unowned = set(), set(), []
    for side, path in changes:
        hit = False
        for name, roots in owned.items():
            if any(side == root_side and under(path, root) for root_side, root in roots):
                affected.add(name)
                hit = True
        for name, (root_side, root) in packages.items():
            if side == root_side and under(path, root):
                packages_hit.add(name)
                hit = True
        if hit:
            continue
        if side == 'app' and (path.startswith(INERT_PREFIXES) or (path.endswith(INERT_SUFFIXES) and '/' not in path)):
            continue
        if side == 'app' and path == '.swiftlint.yml':
            continue
        if side == 'shared' and (path.startswith('tools/') or path in ('Packages/.swiftlint.yml',) or path.endswith(INERT_SUFFIXES)):
            # Release and worktree scripts and shared docs: no gate step runs them.
            continue
        unowned.append(f'{side}:{path}')
    if unowned:
        everything(f'no target holds {", ".join(unowned[:3])}{" and more" if len(unowned) > 3 else ""}, so every step runs')

    # Dependents: a target is affected when anything it depends on is, transitively.
    def deps(name):
        for dep in targets[name].get('dependencies', []):
            yield ('target', dep['target']) if 'target' in dep else ('package', dep.get('package'))
    changed = True
    while changed:
        changed = False
        for name in targets:
            if name in affected:
                continue
            if any((kind == 'target' and dep in affected) or (kind == 'package' and dep in packages_hit) for kind, dep in deps(name)):
                affected.add(name)
                changed = True

    def closure(root):
        seen, stack = set(), [root]
        while stack:
            name = stack.pop()
            if name in seen or name not in targets:
                continue
            seen.add(name)
            stack.extend(dep for kind, dep in deps(name) if kind == 'target')
        return seen

    def setting(name, key):
        settings = targets[name].get('settings', {})
        base = settings.get('base', settings) if isinstance(settings, dict) else {}
        return base.get(key) if isinstance(base, dict) else None

    tests = [n for n, t in targets.items() if t['type'] == 'bundle.unit-test' and t.get('platform') == 'macOS']
    cli = [n for n in targets if setting(n, 'PRODUCT_NAME') == cli_name or n == app + 'CLI'][:1]
    fixture = app + 'AutomationFixture'
    mobile = app + 'Mobile'
    mac = closure(app).union(*(closure(t) for t in tests))
    tested = set().union(*(closure(t) for t in tests))
    automated = closure(fixture).union(*(closure(c) for c in cli))
    runs = set()
    if affected & mac:
        runs.add('mac-build')
    if affected & tested:
        runs.add('mac-tests')
    if affected & automated:
        runs |= {'mac-build', 'automation-fixture-build', 'automation', 'scenarios'}
    if affected & (automated | tested):
        runs |= {'mac-build', 'compiler-boundary'}
    if mobile in targets and affected & closure(mobile):
        runs.add('iphone-build')
    if 'Grammars' in packages_hit:
        runs.add('grammars-package')
    if any(side == 'app' and (under(path, 'API') or '/Generated/' in path) for side, path in changes):
        runs |= {'generated', 'generator', 'automation-package'}
    for step in CONDITIONAL:
        if step in runs:
            print('run', step)
    names = sorted(affected) + [f'package {p}' for p in sorted(packages_hit)]
    print('why', 'changes reach ' + (', '.join(names) if names else 'no target'))


if __name__ == '__main__':
    main()
