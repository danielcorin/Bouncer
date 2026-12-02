#!/usr/bin/env python3
"""Compile one allowed UI call, then prove direct configuration mutation is inaccessible.
A failed import/build is never accepted as proof of access control.

An app adds probes for its own stores in scripts/compiler-boundary-probes.py, which runs here with
`compile(source)` (type-checks Swift source that imports Foundation and the app's core module) in scope.
"""
import builtins
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from macapp import ROOT, generation  # noqa: E402

MODULE = generation()['coreModule']
with tempfile.TemporaryDirectory(prefix='ui-access-probe-', dir='/tmp') as temporary:
    root = Path(temporary)
    probe = root/'Probe.swift'
    command = ['xcrun', 'swiftc', '-typecheck', '-module-cache-path', str(root/'cache'), '-I', str(ROOT/'build/Build/Products/Debug')]
    for modulemap in sorted((ROOT/'build/Build/Intermediates.noindex/GeneratedModuleMaps').glob('*.modulemap')):
        command += ['-Xcc', '-fmodule-map-file='+str(modulemap)]

    def compile(source):
        probe.write_text('import Foundation\nimport '+MODULE+'\n'+source+'\n')
        return subprocess.run(command+[str(probe)], capture_output=True, text=True)

    allowed = compile('func read(_ store: AppConfigurationStore) throws { _ = try store.load() }')
    assert allowed.returncode == 0, 'The positive import/read probe must compile: '+allowed.stderr
    forbidden = compile('func write(_ store: AppConfigurationStore) throws { _ = try store.set(AppConfigurationKey.allCases[0], value: "probe") }')
    assert forbidden.returncode != 0 and "'set' is inaccessible due to 'internal' protection level" in forbidden.stderr, forbidden.stderr
    probes = ROOT/'scripts/compiler-boundary-probes.py'
    if probes.is_file():
        exec(builtins.compile(probes.read_text(), str(probes), 'exec'), {'compile': compile})
print('PASS: compiler accepts service calls and rejects direct UI persistence mutations.')
